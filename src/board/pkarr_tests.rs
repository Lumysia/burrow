use std::sync::Arc;

use super::*;

fn key(seed: u8) -> SigningKey {
    SigningKey::from_bytes(&[seed; 32])
}

#[test]
fn relay_addresses_use_the_z_base_32_that_iroh_and_pkarr_use() {
    let public = key(7).verifying_key().to_bytes();
    let endpoint = iroh::EndpointId::from_bytes(&public).unwrap();
    let url = address(&Url::parse("https://relay.example.org").unwrap(), &public).unwrap();
    assert_eq!(url.as_str(), format!("https://relay.example.org/{}", endpoint.to_z32()));
}

#[test]
fn the_largest_sealed_record_fits_one_signed_packet_and_reads_back() {
    let signer = key(1);
    let slot = Slot { signer: signer.verifying_key().to_bytes(), seal: &[0; 32], salt: None, shared: Some(&signer) };
    let relay = relay_key(&slot).unwrap();
    let value = vec![0xA5; 970];
    let body = payload(&relay, 1_700_000_000_000_000, &value).unwrap();
    assert!(body.len() <= SIGNATURE + STAMP + MAX_PACKET);
    let found = read(&relay, &body).unwrap();
    assert_eq!((found.seq, found.value), (1_700_000_000_000_000, value));
    assert!(payload(&relay, 1, &[0; MAX_PACKET]).is_none());
}

#[test]
fn a_packet_signed_by_another_key_or_changed_is_refused() {
    let (relay, other) = (key(2), key(3));
    let body = payload(&relay, 5, b"listing").unwrap();
    assert!(read(&other, &body).is_none());
    let mut changed = body.clone();
    *changed.last_mut().unwrap() ^= 1;
    assert!(read(&relay, &changed).is_none());
    let mut later = body;
    later[SIGNATURE..SIGNATURE + STAMP].copy_from_slice(&6i64.to_be_bytes());
    assert!(read(&relay, &later).is_none());
}

#[test]
fn the_relay_key_depends_on_the_salt_and_needs_a_signer_readers_share() {
    let signer = key(4);
    let public = signer.verifying_key().to_bytes();
    let plain = Slot { signer: public, seal: &[0; 32], salt: None, shared: Some(&signer) };
    let salted = Slot { salt: Some(b"day"), ..plain };
    let private = Slot { shared: None, ..plain };
    let (a, b) = (relay_key(&plain).unwrap(), relay_key(&salted).unwrap());
    assert_ne!(a.verifying_key(), b.verifying_key());
    assert_ne!(a.verifying_key().to_bytes(), public);
    assert!(relay_key(&private).is_none());
}

pub(crate) struct LocalRelay {
    pub(crate) url: String,
    task: tokio::task::JoinHandle<()>,
}

impl Drop for LocalRelay {
    fn drop(&mut self) {
        self.task.abort();
    }
}

pub(crate) async fn local_relay() -> LocalRelay {
    use std::{collections::HashMap, sync::Mutex};

    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}/", listener.local_addr().unwrap());
    let held: Arc<Mutex<HashMap<String, Vec<u8>>>> = Arc::default();
    let task = tokio::spawn(async move {
        while let Ok((mut stream, _)) = listener.accept().await {
            let held = held.clone();
            tokio::spawn(async move {
                let mut request = Vec::new();
                let mut chunk = [0u8; 4096];
                let (head, body) = loop {
                    let Ok(read) = stream.read(&mut chunk).await else { return };
                    if read == 0 {
                        return;
                    }
                    request.extend_from_slice(&chunk[..read]);
                    if let Some(end) = request.windows(4).position(|w| w == b"\r\n\r\n") {
                        let head = String::from_utf8_lossy(&request[..end]).to_lowercase();
                        let length = head
                            .lines()
                            .find_map(|line| line.strip_prefix("content-length:"))
                            .and_then(|value| value.trim().parse::<usize>().ok())
                            .unwrap_or(0);
                        if request.len() >= end + 4 + length {
                            break (head, request[end + 4..end + 4 + length].to_vec());
                        }
                    }
                };
                let mut line = head.lines().next().unwrap_or_default().split(' ');
                let (method, path) = (line.next().unwrap_or_default().to_owned(), line.next().unwrap_or_default().to_owned());
                let key = path.trim_start_matches('/').to_owned();
                let (status, answer) = match method.as_str() {
                    "put" => {
                        let newer = |old: &Vec<u8>| old.get(SIGNATURE..SIGNATURE + STAMP) < body.get(SIGNATURE..SIGNATURE + STAMP);
                        let mut held = held.lock().unwrap();
                        if held.get(&key).is_none_or(newer) {
                            held.insert(key, body);
                            ("204 No Content", Vec::new())
                        } else {
                            ("409 Conflict", Vec::new())
                        }
                    }
                    "get" => match held.lock().unwrap().get(&key) {
                        Some(found) => ("200 OK", found.clone()),
                        None => ("404 Not Found", Vec::new()),
                    },
                    _ => ("405 Method Not Allowed", Vec::new()),
                };
                let head = format!("HTTP/1.1 {status}\r\ncontent-length: {}\r\nconnection: close\r\n\r\n", answer.len());
                let _ = stream.write_all(&[head.as_bytes(), &answer].concat()).await;
            });
        }
    });
    LocalRelay { url, task }
}
