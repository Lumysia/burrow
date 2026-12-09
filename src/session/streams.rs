use super::*;

pub(super) async fn write_frame(stream: &mut SendStream, bytes: &[u8]) -> Result<(), Error> {
    stream.write_all(&(bytes.len() as u32).to_be_bytes()).await.map_err(|e| Error::Network(e.to_string()))?;
    stream.write_all(bytes).await.map_err(|e| Error::Network(e.to_string()))
}

pub(super) async fn read_frame(stream: &mut RecvStream, max: usize) -> Result<Option<Vec<u8>>, Error> {
    let mut length = [0u8; 4];
    match stream.read_exact(&mut length).await {
        Ok(()) => {}
        Err(iroh::endpoint::ReadExactError::FinishedEarly(0)) => return Ok(None),
        Err(e) => return Err(Error::Network(e.to_string())),
    }
    let length = u32::from_be_bytes(length) as usize;
    if length > max {
        return Err(Error::Stream("a frame is too large".into()));
    }
    let mut bytes = vec![0; length];
    stream.read_exact(&mut bytes).await.map_err(|e| Error::Network(e.to_string()))?;
    Ok(Some(bytes))
}

pub struct Sender {
    pub(super) stream: SendStream,
    pub(super) key: [u8; 32],
    pub(super) counter: u64,
}

pub(super) const MORE: u8 = 0;

pub(super) const END: u8 = 1;

impl Sender {
    pub(super) async fn frame(&mut self, flag: u8, data: &[u8]) -> Result<(), Error> {
        if data.len() > MAX_FRAME {
            return Err(Error::Stream("a frame is too large".into()));
        }
        let sealed = aead_seal(&self.key, self.counter, &[flag], data);
        self.counter += 1;
        write_frame(&mut self.stream, &[[flag].as_slice(), &sealed].concat()).await
    }

    pub async fn send(&mut self, data: &[u8]) -> Result<(), Error> {
        self.frame(MORE, data).await
    }

    pub async fn finish(mut self) -> Result<(), Error> {
        self.frame(END, &[]).await?;
        self.stream.finish().map_err(|e| Error::Network(e.to_string()))?;
        match tokio::time::timeout(DELIVERY_TIME, self.stream.stopped()).await {
            Ok(Ok(None)) => Ok(()),
            Ok(Ok(Some(_))) => Err(Error::Stream("the other side stopped reading".into())),
            Ok(Err(e)) => Err(Error::Network(e.to_string())),
            Err(_) => Err(Error::Stream("not delivered in time".into())),
        }
    }
}

pub struct Receiver {
    pub(super) stream: RecvStream,
    pub(super) key: [u8; 32],
    pub(super) counter: u64,
    pub(super) ended: bool,
}

impl Receiver {
    pub async fn recv(&mut self) -> Result<Option<Vec<u8>>, Error> {
        if self.ended {
            return Ok(None);
        }
        let key = self.key;
        let frame = read_frame(&mut self.stream, MAX_FRAME + 64).await?.ok_or_else(|| Error::Stream("the stream was cut".into()))?;
        let (flag, sealed) = frame.split_first().ok_or_else(|| Error::Stream("an empty frame".into()))?;
        let data = aead_open(&key, self.counter, &[*flag], sealed).map_err(|_| Error::Stream("a frame does not open".into()))?;
        self.counter += 1;
        if *flag == END {
            self.ended = true;
            self.stream.read_to_end(0).await.map_err(|e| Error::Network(e.to_string()))?;
            return Ok(None);
        }
        Ok(Some(data))
    }

    pub async fn read_all(&mut self, max: usize) -> Result<Vec<u8>, Error> {
        let mut out = Vec::new();
        while let Some(frame) = self.recv().await? {
            if out.len() + frame.len() > max {
                return Err(Error::Stream("too much data".into()));
            }
            out.extend_from_slice(&frame);
        }
        Ok(out)
    }
}
