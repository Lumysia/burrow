use std::{
    collections::HashMap,
    sync::{Arc, Mutex},
};

use tokio::{
    io::{AsyncBufReadExt, AsyncWriteExt, BufReader},
    net::{TcpListener, TcpStream},
};

use crate::{
    ShimError,
    mail::{MailAccount, MailSecurity, MailServer},
};

const PASSWORD: &str = "test-password";

#[derive(Default)]
struct Boxes {
    next: u32,
    mail: HashMap<String, Vec<(u32, Vec<u8>, bool)>>,
}

#[derive(uniffi::Object)]
pub struct LocalMailServer {
    boxes: Arc<Mutex<Boxes>>,
    imap: u16,
    smtp: u16,
    tasks: Vec<tokio::task::JoinHandle<()>>,
}

#[uniffi::export(async_runtime = "tokio")]
impl LocalMailServer {
    #[uniffi::constructor]
    pub async fn start() -> Result<Arc<Self>, ShimError> {
        let imap = TcpListener::bind("127.0.0.1:0").await.map_err(ShimError::failed)?;
        let smtp = TcpListener::bind("127.0.0.1:0").await.map_err(ShimError::failed)?;
        let boxes = Arc::new(Mutex::new(Boxes::default()));
        let ports = (imap.local_addr().map_err(ShimError::failed)?.port(), smtp.local_addr().map_err(ShimError::failed)?.port());
        let tasks = [(imap, true), (smtp, false)]
            .into_iter()
            .map(|(listener, is_imap)| {
                let boxes = boxes.clone();
                tokio::spawn(async move {
                    while let Ok((stream, _)) = listener.accept().await {
                        let boxes = boxes.clone();
                        tokio::spawn(async move {
                            let _ = if is_imap { serve_imap(stream, &boxes).await } else { serve_smtp(stream, &boxes).await };
                        });
                    }
                })
            })
            .collect();
        Ok(Arc::new(Self { boxes, imap: ports.0, smtp: ports.1, tasks }))
    }

    pub fn account(&self, address: String) -> MailAccount {
        let server = |port| MailServer { host: "127.0.0.1".into(), port, security: MailSecurity::Plain };
        MailAccount { login: address.clone(), address, password: PASSWORD.into(), imap: server(self.imap), smtp: server(self.smtp) }
    }

    pub fn held(&self, address: String) -> u32 {
        self.boxes.lock().expect("boxes").mail.get(&address.to_lowercase()).map_or(0, |mail| mail.len() as u32)
    }

    pub fn deliver(&self, address: String, raw: Vec<u8>) {
        deliver(&self.boxes, &address.to_lowercase(), raw);
    }

    pub fn stop(&self) {
        self.tasks.iter().for_each(|task| task.abort());
    }
}

fn deliver(boxes: &Mutex<Boxes>, address: &str, mail: Vec<u8>) {
    let mut boxes = boxes.lock().expect("boxes");
    boxes.next += 1;
    let uid = boxes.next;
    boxes.mail.entry(address.to_owned()).or_default().push((uid, mail, false));
}

fn listed(boxes: &Mutex<Boxes>, user: &str) -> Vec<(usize, u32, Vec<u8>)> {
    let boxes = boxes.lock().expect("boxes");
    boxes.mail.get(user).into_iter().flatten().enumerate().map(|(index, (uid, mail, _))| (index + 1, *uid, mail.clone())).collect()
}

async fn serve_smtp(stream: TcpStream, boxes: &Mutex<Boxes>) -> std::io::Result<()> {
    let (read, mut write) = stream.into_split();
    let mut lines = BufReader::new(read).lines();
    write.write_all(b"220 test ESMTP\r\n").await?;
    let mut to = Vec::new();
    while let Some(line) = lines.next_line().await? {
        let upper = line.to_ascii_uppercase();
        let answer: &[u8] = if upper.starts_with("EHLO") || upper.starts_with("HELO") {
            b"250-test\r\n250-AUTH PLAIN LOGIN\r\n250 8BITMIME\r\n"
        } else if upper.starts_with("AUTH PLAIN") {
            if upper.trim() == "AUTH PLAIN" {
                write.write_all(b"334 \r\n").await?;
                lines.next_line().await?;
            }
            b"235 2.7.0 accepted\r\n"
        } else if upper.starts_with("AUTH LOGIN") {
            for ask in [&b"334 VXNlcm5hbWU6\r\n"[..], b"334 UGFzc3dvcmQ6\r\n"] {
                write.write_all(ask).await?;
                lines.next_line().await?;
            }
            b"235 2.7.0 accepted\r\n"
        } else if upper.starts_with("RCPT TO:") {
            to.push(line[8..].trim().trim_start_matches('<').trim_end_matches('>').to_lowercase());
            b"250 ok\r\n"
        } else if upper == "DATA" {
            write.write_all(b"354 go on\r\n").await?;
            let mut mail = Vec::new();
            while let Some(line) = lines.next_line().await? {
                if line == "." {
                    break;
                }
                mail.extend_from_slice(line.strip_prefix('.').unwrap_or(&line).as_bytes());
                mail.extend_from_slice(b"\r\n");
            }
            for address in to.drain(..) {
                deliver(boxes, &address, mail.clone());
            }
            b"250 queued\r\n"
        } else if upper == "QUIT" {
            write.write_all(b"221 bye\r\n").await?;
            return Ok(());
        } else {
            b"250 ok\r\n"
        };
        write.write_all(answer).await?;
    }
    Ok(())
}

async fn serve_imap(stream: TcpStream, boxes: &Mutex<Boxes>) -> std::io::Result<()> {
    let (read, mut write) = stream.into_split();
    let mut lines = BufReader::new(read).lines();
    write.write_all(b"* OK test IMAP ready\r\n").await?;
    let mut user: Option<String> = None;
    while let Some(line) = lines.next_line().await? {
        let (tag, rest) = line.split_once(' ').unwrap_or((&line, ""));
        let words: Vec<&str> = rest.split(' ').collect();
        let command = words[0].to_ascii_uppercase();
        let command = if command == "UID" { format!("UID {}", words.get(1).unwrap_or(&"").to_ascii_uppercase()) } else { command };
        let mut out = String::new();
        match (command.as_str(), user.as_deref()) {
            ("CAPABILITY", _) => out.push_str("* CAPABILITY IMAP4rev1\r\n"),
            ("LOGIN", _) => {
                let quoted: Vec<&str> = rest.split('"').skip(1).step_by(2).collect();
                if quoted.get(1) != Some(&PASSWORD) {
                    write.write_all(format!("{tag} NO wrong password\r\n").as_bytes()).await?;
                    continue;
                }
                user = quoted.first().map(|name| name.to_lowercase());
            }
            ("LOGOUT", _) => {
                write.write_all(format!("* BYE\r\n{tag} OK bye\r\n").as_bytes()).await?;
                return Ok(());
            }
            ("NOOP", _) => {}
            (_, None) => {
                write.write_all(format!("{tag} NO log in first\r\n").as_bytes()).await?;
                continue;
            }
            ("SELECT", Some(user)) => {
                let count = listed(boxes, user).len();
                out.push_str(&format!("* FLAGS (\\Deleted \\Seen)\r\n* {count} EXISTS\r\n* 0 RECENT\r\n* OK [UIDVALIDITY 1] uids\r\n"));
                write.write_all(format!("{out}{tag} OK [READ-WRITE] selected\r\n").as_bytes()).await?;
                continue;
            }
            ("UID SEARCH", Some(user)) => {
                let uids: Vec<String> = listed(boxes, user).iter().map(|(_, uid, _)| uid.to_string()).collect();
                out.push_str(&format!("* SEARCH {}\r\n", uids.join(" ")).replace("SEARCH \r\n", "SEARCH\r\n"));
            }
            ("UID FETCH", Some(user)) => {
                let wanted = uid_set(words.get(2).unwrap_or(&""));
                let whole = rest.contains("BODY.PEEK[]");
                let mut bytes = Vec::new();
                for (seq, uid, mail) in listed(boxes, user).into_iter().filter(|(_, uid, _)| wanted(*uid)) {
                    if whole {
                        bytes.extend_from_slice(format!("* {seq} FETCH (UID {uid} BODY[] {{{}}}\r\n", mail.len()).as_bytes());
                        bytes.extend_from_slice(&mail);
                        bytes.extend_from_slice(b")\r\n");
                    } else {
                        bytes.extend_from_slice(format!("* {seq} FETCH (UID {uid} RFC822.SIZE {})\r\n", mail.len()).as_bytes());
                    }
                }
                bytes.extend_from_slice(format!("{tag} OK fetched\r\n").as_bytes());
                write.write_all(&bytes).await?;
                continue;
            }
            ("UID STORE", Some(user)) => {
                let wanted = uid_set(words.get(2).unwrap_or(&""));
                if let Some(mail) = boxes.lock().expect("boxes").mail.get_mut(user) {
                    mail.iter_mut().filter(|(uid, _, _)| wanted(*uid)).for_each(|entry| entry.2 = true);
                }
            }
            ("EXPUNGE", Some(user)) => {
                let mut boxes = boxes.lock().expect("boxes");
                let mail = boxes.mail.entry(user.to_owned()).or_default();
                for seq in (1..=mail.len()).rev() {
                    if mail[seq - 1].2 {
                        mail.remove(seq - 1);
                        out.push_str(&format!("* {seq} EXPUNGE\r\n"));
                    }
                }
            }
            _ => {
                write.write_all(format!("{tag} BAD unknown\r\n").as_bytes()).await?;
                continue;
            }
        }
        write.write_all(format!("{out}{tag} OK done\r\n").as_bytes()).await?;
    }
    Ok(())
}

fn uid_set(set: &str) -> impl Fn(u32) -> bool {
    let ranges: Vec<(u32, u32)> = set
        .split(',')
        .filter_map(|part| match part.split_once(':') {
            Some((from, to)) => Some((from.parse().ok()?, if to == "*" { u32::MAX } else { to.parse().ok()? })),
            None => part.parse().ok().map(|uid| (uid, uid)),
        })
        .collect();
    move |uid| ranges.iter().any(|(from, to)| (*from..=*to).contains(&uid))
}
