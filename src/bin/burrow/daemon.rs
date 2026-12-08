use std::sync::Arc;

use burrow::app::App;
use tokio::{
    io::{AsyncBufReadExt, AsyncWriteExt, BufReader},
    net::{UnixListener, UnixStream},
    sync::{Mutex, broadcast},
};

use crate::{
    act::Daemon,
    folder::Folder,
    inbox::Inbox,
    wire::{Reply, Request},
};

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

type Stopping = Arc<std::sync::Mutex<Vec<UnixStream>>>;

async fn answer(daemon: Arc<Daemon>, mut stream: UnixStream, stop: Arc<tokio::sync::Notify>, stopping: Stopping) {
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
            let kept = daemon.inbox.all();
            follow(&mut stream, kept, live.then(|| daemon.inbox.follow())).await;
        }
        Request::RoomEvents { follow: live } => {
            let kept = daemon.room_events.all();
            follow(&mut stream, kept, live.then(|| daemon.room_events.follow())).await;
        }
        Request::DeviceLink { target, label, keeper, color } => {
            let (to, mut shown) = tokio::sync::mpsc::unbounded_channel();
            let linking = daemon.device_link(target, label, keeper, color, to);
            tokio::pin!(linking);
            let reply = loop {
                tokio::select! {
                    Some(words) = shown.recv() => {
                        send(&mut stream, &Reply::Line { text: serde_json::json!({ "words": words, "confirm": "on the new device" }).to_string() }).await;
                    }
                    result = &mut linking => break result,
                }
            };
            let reply = match reply {
                Ok(value) => Reply::Value { value },
                Err(error) => Reply::Error { error },
            };
            send(&mut stream, &reply).await;
        }
        Request::Stop => {
            stopping.lock().expect("stopping").push(stream);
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

pub struct Wired {
    pub inbox: Arc<Inbox>,
    pub room_events: Arc<Inbox>,
    pub reopened: tokio::sync::mpsc::UnboundedReceiver<()>,
}

pub async fn run(folder: Folder, app: Arc<App>, mut wired: Wired) -> Result<(), String> {
    let socket = folder.socket();
    let _ = std::fs::remove_file(&socket);
    let listener = UnixListener::bind(&socket).map_err(|e| format!("{}: {e}", socket.display()))?;
    #[cfg(unix)]
    std::fs::set_permissions(&socket, std::os::unix::fs::PermissionsExt::from_mode(0o600)).map_err(|e| e.to_string())?;
    let daemon = Arc::new(Daemon {
        app: app.clone(),
        inbox: wired.inbox,
        room_events: wired.room_events,
        listening: Mutex::new(None),
        public: Mutex::new(None),
        lobbies: Mutex::default(),
    });
    let stop = Arc::new(tokio::sync::Notify::new());
    let stopping = Stopping::default();
    let mut tasks = tokio::task::JoinSet::new();
    {
        let daemon = daemon.clone();
        tasks.spawn(async move {
            while wired.reopened.recv().await.is_some() {
                if let Some(room) = daemon.app.room().await {
                    daemon.listen(room).await;
                }
            }
        });
    }
    {
        let (daemon, stop, stopping) = (daemon.clone(), stop.clone(), stopping.clone());
        tasks.spawn(async move {
            while let Ok((stream, _)) = listener.accept().await {
                tokio::spawn(answer(daemon.clone(), stream, stop.clone(), stopping.clone()));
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
    let closed = app.close().await.map_err(|e| e.to_string());
    let waiting: Vec<UnixStream> = std::mem::take(&mut *stopping.lock().expect("stopping"));
    for mut stream in waiting {
        send(&mut stream, &Reply::Done).await;
    }
    closed
}
