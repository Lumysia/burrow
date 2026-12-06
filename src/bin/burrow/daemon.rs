use std::{sync::Arc, time::Duration};

use burrow::{Message, Node, Saved};
use tokio::{
    io::{AsyncBufReadExt, AsyncWriteExt, BufReader},
    net::{UnixListener, UnixStream},
    sync::{Mutex, broadcast},
};

use crate::{
    act::Daemon,
    folder::Folder,
    inbox::{Inbox, describe},
    wire::{Reply, Request},
};

const CATCH_UP: Duration = Duration::from_secs(15 * 60);

pub struct Running {
    pub auto_confirm: bool,
}

async fn send(stream: &mut UnixStream, reply: &Reply) -> bool {
    let mut line = serde_json::to_vec(reply).expect("a reply encodes");
    line.push(b'\n');
    stream.write_all(&line).await.is_ok()
}

async fn follow(stream: &mut UnixStream, kept: Vec<serde_json::Value>, mut live: Option<broadcast::Receiver<serde_json::Value>>) {
    for value in kept {
        if !send(stream, &Reply::Value { value }).await {
            return;
        }
    }
    let Some(live) = live.as_mut() else {
        send(stream, &Reply::Done).await;
        return;
    };
    loop {
        match live.recv().await {
            Ok(value) => {
                if !send(stream, &Reply::Value { value }).await {
                    return;
                }
            }
            Err(broadcast::error::RecvError::Lagged(_)) => continue,
            Err(broadcast::error::RecvError::Closed) => return,
        }
    }
}

async fn answer(daemon: Arc<Daemon>, mut stream: UnixStream, stop: Arc<tokio::sync::Notify>) {
    let mut line = String::new();
    if BufReader::new(&mut stream).read_line(&mut line).await.is_err() {
        return;
    }
    let request: Request = match serde_json::from_str(&line) {
        Ok(request) => request,
        Err(error) => {
            send(&mut stream, &Reply::Error { error: format!("not a request: {error}") }).await;
            return;
        }
    };
    match request {
        Request::Inbox { follow: live } => {
            let kept = daemon.inbox.all().await;
            follow(&mut stream, kept, live.then(|| daemon.inbox.follow())).await;
        }
        Request::RoomEvents { follow: live } => {
            let kept = daemon.room_events.all().await;
            follow(&mut stream, kept, live.then(|| daemon.room_events.follow())).await;
        }
        Request::Stop => {
            send(&mut stream, &Reply::Done).await;
            stop.notify_one();
        }
        request => {
            let reply = match daemon.act(request).await {
                Ok(value) => Reply::Value { value },
                Err(error) => Reply::Error { error },
            };
            send(&mut stream, &reply).await;
        }
    }
}

pub async fn not_running(folder: &Folder) -> Result<(), String> {
    if UnixStream::connect(folder.socket()).await.is_ok() {
        return Err(format!("burrow is already running on {}", folder.path().display()));
    }
    Ok(())
}

pub async fn run(folder: Folder, node: Arc<Node>, running: Running) -> Result<(), String> {
    let identity = folder.identity()?;
    if let Some(identity) = &identity {
        node.hold_recovery_key(identity);
    }
    let socket = folder.socket();
    not_running(&folder).await?;
    let _ = std::fs::remove_file(&socket);
    let listener = UnixListener::bind(&socket).map_err(|e| format!("{}: {e}", socket.display()))?;
    #[cfg(unix)]
    std::fs::set_permissions(&socket, std::os::unix::fs::PermissionsExt::from_mode(0o600)).map_err(|e| e.to_string())?;
    let daemon = Arc::new(Daemon {
        node: node.clone(),
        folder: Folder(folder.path().to_path_buf()),
        identity: std::sync::Mutex::new(identity),
        inbox: Arc::new(Inbox::new()),
        room: Mutex::new(None),
        room_events: Arc::new(Inbox::new()),
    });
    daemon.host_again().await;
    let stop = Arc::new(tokio::sync::Notify::new());
    let (kept, mut to_confirm) = tokio::sync::mpsc::unbounded_channel::<Vec<u8>>();
    let mut tasks = tokio::task::JoinSet::new();
    {
        let (node, folder) = (node.clone(), Folder(folder.path().to_path_buf()));
        tasks.spawn(async move {
            let mut written: Option<Vec<u8>> = None;
            loop {
                let ids = tokio::select! {
                    _ = node.next_saved() => Vec::new(),
                    Some(id) = to_confirm.recv() => vec![id],
                };
                let bytes = node.saved().to_bytes();
                if written.as_ref() == Some(&bytes) {
                    node.confirm(&ids).await;
                    continue;
                }
                match folder.save_bytes(&bytes) {
                    Ok(()) => {
                        written = Some(bytes);
                        node.confirm(&ids).await;
                    }
                    Err(error) => eprintln!("could not save: {error}"),
                }
            }
        });
    }
    {
        let node = node.clone();
        tasks.spawn(async move {
            loop {
                node.catch_up().await;
                tokio::time::sleep(CATCH_UP).await;
            }
        });
    }
    {
        let (node, inbox, auto) = (node.clone(), daemon.inbox.clone(), running.auto_confirm);
        tasks.spawn(async move {
            while let Some((peer, message)) = node.next_message().await {
                inbox.push(describe(&peer, &message)).await;
                let Message::Direct { id, mine, with, attachments, .. } = &message else { continue };
                if auto {
                    let _ = kept.send(id.clone());
                    let from = if *mine { node.person() } else { burrow::PersonId::from_text(with) };
                    for attachment in attachments.clone() {
                        let (node, from, inbox, id) = (node.clone(), from, inbox.clone(), id.clone());
                        tokio::spawn(async move {
                            if let Some(from) = from
                                && let Err(error) = node.prefetch_attachment(from, &attachment).await
                            {
                                eprintln!("could not fetch {}: {error}", attachment.name);
                                inbox
                                    .push(serde_json::json!({
                                        "event": "not_kept",
                                        "id": data_encoding::HEXLOWER.encode(&id),
                                        "attachment": attachment.name,
                                        "reason": error.to_string(),
                                    }))
                                    .await;
                            }
                        });
                    }
                }
            }
        });
    }
    {
        let (daemon, stop) = (daemon.clone(), stop.clone());
        tasks.spawn(async move {
            while let Ok((stream, _)) = listener.accept().await {
                tokio::spawn(answer(daemon.clone(), stream, stop.clone()));
            }
        });
    }
    tokio::select! {
        _ = crate::stopped() => {}
        _ = stop.notified() => {}
    }
    tasks.abort_all();
    while tasks.join_next().await.is_some() {}
    let _ = std::fs::remove_file(&socket);
    folder.save(&node.saved())?;
    node.close().await;
    Ok(())
}

pub fn saved_or_new(folder: &Folder) -> Result<Saved, String> {
    folder
        .saved()?
        .filter(|saved| saved.list.is_some())
        .ok_or_else(|| "this folder has no person yet: run `burrow init` or `burrow link` first".into())
}
