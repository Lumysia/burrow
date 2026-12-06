use std::io::Write;

use tokio::{
    io::{AsyncBufReadExt, AsyncWriteExt, BufReader},
    net::UnixStream,
};

use crate::{
    folder::Folder,
    wire::{Reply, Request},
};

pub async fn call(folder: &Folder, request: &Request) -> Result<(), String> {
    let socket = folder.socket();
    let mut stream = UnixStream::connect(&socket).await.map_err(|_| {
        format!("burrow is not running on {}; start it with `burrow run {}`", folder.path().display(), folder.path().display())
    })?;
    let mut line = serde_json::to_vec(request).expect("a request encodes");
    line.push(b'\n');
    stream.write_all(&line).await.map_err(|e| e.to_string())?;
    let mut lines = BufReader::new(stream).lines();
    let mut stdout = std::io::stdout();
    let mut answered = false;
    while let Some(line) = lines.next_line().await.map_err(|e| e.to_string())? {
        answered = true;
        match serde_json::from_str::<Reply>(&line).map_err(|e| e.to_string())? {
            Reply::Value { value } => {
                written(writeln!(stdout, "{value}").and_then(|()| stdout.flush()))?;
            }
            Reply::Line { text } => written(writeln!(stdout, "{text}"))?,
            Reply::Error { error } => return Err(error),
            Reply::Done => return Ok(()),
        }
    }
    if answered { Ok(()) } else { Err("burrow closed the connection without an answer".into()) }
}

fn written(result: std::io::Result<()>) -> Result<(), String> {
    match result {
        Err(error) if error.kind() == std::io::ErrorKind::BrokenPipe => std::process::exit(0),
        result => result.map_err(|e| e.to_string()),
    }
}
