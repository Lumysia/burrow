use std::{
    collections::HashMap,
    sync::{Arc, Mutex},
};

use burrow::{MailAccount, MailSecurity, MailServer};
use tokio::{
    io::{AsyncBufReadExt, AsyncWriteExt, BufReader, Lines},
    net::{
        TcpListener, TcpStream,
        tcp::{OwnedReadHalf, OwnedWriteHalf},
    },
    sync::Notify,
};

const PASSWORD: &str = "test-password";

#[derive(Default)]
struct Boxes {
    next: u32,
    mail: HashMap<String, Vec<(u32, Vec<u8>, bool)>>,
}

#[derive(Clone)]
pub struct TestMail {
    boxes: Arc<Mutex<Boxes>>,
    arrived: Arc<Notify>,
    imap: u16,
    smtp: u16,
}

impl TestMail {
    pub async fn start() -> Self {
        let (imap, smtp) = (TcpListener::bind("127.0.0.1:0").await.unwrap(), TcpListener::bind("127.0.0.1:0").await.unwrap());
        let server = Self {
            boxes: Arc::default(),
            arrived: Arc::default(),
            imap: imap.local_addr().unwrap().port(),
            smtp: smtp.local_addr().unwrap().port(),
        };
        for (listener, imap) in [(imap, true), (smtp, false)] {
            let server = server.clone();
            tokio::spawn(async move {
                while let Ok((stream, _)) = listener.accept().await {
                    let server = server.clone();
                    tokio::spawn(async move {
                        let _ = if imap { server.imap(stream).await } else { server.smtp(stream).await };
                    });
                }
            });
        }
        server
    }

    pub fn account(&self, address: &str) -> MailAccount {
        let server = |port| MailServer { host: "127.0.0.1".into(), port, security: MailSecurity::Plain };
        MailAccount {
            address: address.into(),
            login: address.into(),
            password: PASSWORD.into(),
            imap: server(self.imap),
            smtp: server(self.smtp),
        }
    }

    pub fn mails(&self, address: &str) -> Vec<Vec<u8>> {
        self.boxes.lock().unwrap().mail.get(address).map(|m| m.iter().map(|(_, bytes, _)| bytes.clone()).collect()).unwrap_or_default()
    }

    pub fn deliver(&self, address: &str, mail: Vec<u8>) {
        let mut boxes = self.boxes.lock().unwrap();
        boxes.next += 1;
        let uid = boxes.next;
        boxes.mail.entry(address.into()).or_default().push((uid, mail, false));
        drop(boxes);
        self.arrived.notify_waiters();
    }

    async fn smtp(&self, stream: TcpStream) -> std::io::Result<()> {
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
                    self.deliver(&address, mail.clone());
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

    async fn imap(&self, stream: TcpStream) -> std::io::Result<()> {
        let (read, mut write) = stream.into_split();
        let mut lines = BufReader::new(read).lines();
        write.write_all(b"* OK test IMAP ready\r\n").await?;
        let mut user = None;
        while let Some(line) = lines.next_line().await? {
            let (tag, rest) = line.split_once(' ').unwrap_or((&line, ""));
            let words: Vec<&str> = rest.split(' ').collect();
            let command = words[0].to_ascii_uppercase();
            let command = if command == "UID" { format!("UID {}", words[1].to_ascii_uppercase()) } else { command };
            let mut out = String::new();
            match command.as_str() {
                "CAPABILITY" => out.push_str("* CAPABILITY IMAP4rev1 IDLE\r\n"),
                "LOGIN" => {
                    let quoted: Vec<&str> = rest.split('"').skip(1).step_by(2).collect();
                    if quoted.get(1) != Some(&PASSWORD) {
                        write.write_all(format!("{tag} NO wrong password\r\n").as_bytes()).await?;
                        continue;
                    }
                    user = quoted.first().map(|u| u.to_lowercase());
                }
                "SELECT" | "NOOP" | "UID SEARCH" | "UID FETCH" | "UID STORE" | "EXPUNGE" | "IDLE" if user.is_none() => {
                    write.write_all(format!("{tag} NO log in first\r\n").as_bytes()).await?;
                    continue;
                }
                "SELECT" => {
                    let count = self.mails(user.as_deref().unwrap()).len();
                    out.push_str(&format!("* FLAGS (\\Deleted \\Seen)\r\n* {count} EXISTS\r\n* 0 RECENT\r\n* OK [UIDVALIDITY 1] uids\r\n"));
                    write.write_all(format!("{out}{tag} OK [READ-WRITE] selected\r\n").as_bytes()).await?;
                    continue;
                }
                "UID SEARCH" => {
                    let uids: Vec<String> = self.listed(user.as_deref().unwrap()).iter().map(|(_, uid, _)| uid.to_string()).collect();
                    out.push_str(&format!("* SEARCH {}\r\n", uids.join(" ")).replace("SEARCH \r\n", "SEARCH\r\n"));
                }
                "UID FETCH" => {
                    let wanted = uids(words[2]);
                    let whole = rest.contains("BODY.PEEK[]");
                    let mut bytes = Vec::new();
                    for (seq, uid, mail) in self.listed(user.as_deref().unwrap()).into_iter().filter(|(_, uid, _)| wanted(*uid)) {
                        let (name, part) = if whole {
                            ("BODY[]", mail.clone())
                        } else {
                            let end = mail.windows(4).position(|w| w == b"\r\n\r\n").map_or(mail.len(), |p| p + 4);
                            ("BODY[HEADER]", mail[..end].to_vec())
                        };
                        bytes.extend_from_slice(
                            format!("* {seq} FETCH (UID {uid} RFC822.SIZE {} {name} {{{}}}\r\n", mail.len(), part.len()).as_bytes(),
                        );
                        bytes.extend_from_slice(&part);
                        bytes.extend_from_slice(b")\r\n");
                    }
                    bytes.extend_from_slice(format!("{tag} OK fetched\r\n").as_bytes());
                    write.write_all(&bytes).await?;
                    continue;
                }
                "UID STORE" => {
                    let wanted = uids(words[2]);
                    if let Some(mail) = self.boxes.lock().unwrap().mail.get_mut(user.as_deref().unwrap()) {
                        mail.iter_mut().filter(|(uid, _, _)| wanted(*uid)).for_each(|m| m.2 = true);
                    }
                }
                "EXPUNGE" => {
                    let mut boxes = self.boxes.lock().unwrap();
                    let mail = boxes.mail.entry(user.clone().unwrap()).or_default();
                    for seq in (1..=mail.len()).rev() {
                        if mail[seq - 1].2 {
                            mail.remove(seq - 1);
                            out.push_str(&format!("* {seq} EXPUNGE\r\n"));
                        }
                    }
                }
                "IDLE" => {
                    write.write_all(b"+ idling\r\n").await?;
                    self.idle(user.as_deref().unwrap(), &mut lines, &mut write).await?;
                }
                "LOGOUT" => {
                    write.write_all(format!("* BYE\r\n{tag} OK bye\r\n").as_bytes()).await?;
                    return Ok(());
                }
                "NOOP" => {}
                _ => {
                    write.write_all(format!("{tag} BAD unknown\r\n").as_bytes()).await?;
                    continue;
                }
            }
            write.write_all(format!("{out}{tag} OK done\r\n").as_bytes()).await?;
        }
        Ok(())
    }

    async fn idle(&self, user: &str, lines: &mut Lines<BufReader<OwnedReadHalf>>, write: &mut OwnedWriteHalf) -> std::io::Result<()> {
        let mut told = self.mails(user).len();
        loop {
            let arrived = self.arrived.notified();
            let count = self.mails(user).len();
            if count > told {
                write.write_all(format!("* {count} EXISTS\r\n").as_bytes()).await?;
                told = count;
            }
            tokio::select! {
                line = lines.next_line() => {
                    if line?.is_none_or(|l| l.eq_ignore_ascii_case("DONE")) {
                        return Ok(());
                    }
                }
                _ = arrived => {}
            }
        }
    }

    fn listed(&self, user: &str) -> Vec<(usize, u32, Vec<u8>)> {
        let boxes = self.boxes.lock().unwrap();
        boxes.mail.get(user).into_iter().flatten().enumerate().map(|(i, (uid, mail, _))| (i + 1, *uid, mail.clone())).collect()
    }
}

fn uids(set: &str) -> impl Fn(u32) -> bool {
    let ranges: Vec<(u32, u32)> = set
        .split(',')
        .filter_map(|part| match part.split_once(':') {
            Some((from, to)) => Some((from.parse().ok()?, if to == "*" { u32::MAX } else { to.parse().ok()? })),
            None => part.parse().ok().map(|uid| (uid, uid)),
        })
        .collect();
    move |uid| ranges.iter().any(|(from, to)| (*from..=*to).contains(&uid))
}
