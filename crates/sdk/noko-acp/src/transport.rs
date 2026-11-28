//! Concurrent line transports for ACP connections.

use std::{collections::VecDeque, future::Future, io, pin::Pin, sync::Arc};
use tokio::{
    io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt},
    sync::{Mutex, mpsc},
};
use tokio_util::sync::CancellationToken;

use crate::wire::LineBuffer;

/// A transport operation borrowing its transport.
pub type TransportFuture<'a, T> = Pin<Box<dyn Future<Output = io::Result<T>> + Send + 'a>>;

/// Line-oriented transport with independently synchronized reads and writes.
pub trait Transport: Send + Sync {
    fn read_line(&self) -> TransportFuture<'_, Option<Vec<u8>>>;
    fn write_line<'a>(&'a self, line: &'a [u8]) -> TransportFuture<'a, ()>;
    fn close(&self) -> TransportFuture<'_, ()>;
}

struct StreamReader<R> {
    reader: R,
    buffer: LineBuffer,
    ready: VecDeque<Vec<u8>>,
    eof: bool,
}

/// A reader and writer with separate locks, so waiting for input never blocks output.
pub struct StreamTransport<R, W> {
    reader: Mutex<StreamReader<R>>,
    writer: Mutex<W>,
    closed: CancellationToken,
}

impl<R, W> StreamTransport<R, W> {
    #[must_use]
    pub fn new(reader: R, writer: W, max_frame_bytes: usize) -> Self {
        Self {
            reader: Mutex::new(StreamReader {
                reader,
                buffer: LineBuffer::new(max_frame_bytes),
                ready: VecDeque::new(),
                eof: false,
            }),
            writer: Mutex::new(writer),
            closed: CancellationToken::new(),
        }
    }
}

fn oversized(error: crate::wire::FrameTooLarge) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, error)
}

impl<R, W> Transport for StreamTransport<R, W>
where
    R: AsyncRead + Send + Unpin,
    W: AsyncWrite + Send + Unpin,
{
    fn read_line(&self) -> TransportFuture<'_, Option<Vec<u8>>> {
        Box::pin(async move {
            let mut state = tokio::select! {
                biased;
                () = self.closed.cancelled() => return Ok(None),
                state = self.reader.lock() => state,
            };
            loop {
                if self.closed.is_cancelled() {
                    return Ok(None);
                }
                if let Some(line) = state.ready.pop_front() {
                    return Ok(Some(line));
                }
                if state.eof {
                    return Ok(None);
                }
                let mut bytes = [0; 8192];
                let count = tokio::select! {
                    biased;
                    () = self.closed.cancelled() => return Ok(None),
                    result = state.reader.read(&mut bytes) => result?,
                };
                let frames = if count == 0 {
                    state.eof = true;
                    state.buffer.flush().map_err(oversized)?
                } else {
                    state.buffer.feed(&bytes[..count]).map_err(oversized)?
                };
                state.ready.extend(frames);
            }
        })
    }

    fn write_line<'a>(&'a self, line: &'a [u8]) -> TransportFuture<'a, ()> {
        Box::pin(async move {
            let mut writer = tokio::select! {
                biased;
                () = self.closed.cancelled() => return Err(io::ErrorKind::BrokenPipe.into()),
                writer = self.writer.lock() => writer,
            };
            tokio::select! {
                biased;
                () = self.closed.cancelled() => Err(io::ErrorKind::BrokenPipe.into()),
                result = async { writer.write_all(line).await?; writer.write_all(b"\n").await?; writer.flush().await } => result,
            }
        })
    }

    fn close(&self) -> TransportFuture<'_, ()> {
        Box::pin(async move {
            self.closed.cancel();
            Ok(())
        })
    }
}

/// One endpoint of an in-memory bounded line transport.
pub struct MemoryPipe {
    inbound: Mutex<mpsc::Receiver<Vec<u8>>>,
    outbound: Mutex<Option<mpsc::Sender<Vec<u8>>>>,
    closed: CancellationToken,
}

/// Create paired endpoints. A closed endpoint's queued outbound lines remain readable.
#[must_use]
pub fn new_memory_pipe(capacity: usize) -> (MemoryPipe, MemoryPipe) {
    let (a_tx, a_rx) = mpsc::channel(capacity);
    let (b_tx, b_rx) = mpsc::channel(capacity);
    (
        MemoryPipe {
            inbound: Mutex::new(a_rx),
            outbound: Mutex::new(Some(b_tx)),
            closed: CancellationToken::new(),
        },
        MemoryPipe {
            inbound: Mutex::new(b_rx),
            outbound: Mutex::new(Some(a_tx)),
            closed: CancellationToken::new(),
        },
    )
}

impl Transport for MemoryPipe {
    fn read_line(&self) -> TransportFuture<'_, Option<Vec<u8>>> {
        Box::pin(async move {
            let mut inbound = tokio::select! {
                biased;
                () = self.closed.cancelled() => return Ok(None),
                inbound = self.inbound.lock() => inbound,
            };
            tokio::select! {
                biased;
                () = self.closed.cancelled() => Ok(None),
                line = inbound.recv() => Ok(line),
            }
        })
    }

    fn write_line<'a>(&'a self, line: &'a [u8]) -> TransportFuture<'a, ()> {
        Box::pin(async move {
            let outbound = tokio::select! {
                biased;
                () = self.closed.cancelled() => return Err(io::ErrorKind::BrokenPipe.into()),
                outbound = self.outbound.lock() => outbound,
            };
            let Some(sender) = outbound.as_ref() else {
                return Err(io::ErrorKind::BrokenPipe.into());
            };
            tokio::select! {
                biased;
                () = self.closed.cancelled() => Err(io::ErrorKind::BrokenPipe.into()),
                result = sender.send(line.to_vec()) => result.map_err(|_| io::ErrorKind::BrokenPipe.into()),
            }
        })
    }

    fn close(&self) -> TransportFuture<'_, ()> {
        Box::pin(async move {
            self.closed.cancel();
            self.inbound.lock().await.close();
            self.outbound.lock().await.take();
            Ok(())
        })
    }
}

/// Adapts the client endpoint before it is attached to a connection.
pub trait TransportDecorator: Send + Sync {
    fn wrap_client_transport(&self, transport: Arc<dyn Transport>) -> Arc<dyn Transport>;
}

#[cfg(test)]
mod tests {
    use super::{StreamTransport, Transport, new_memory_pipe};
    use tokio::io::AsyncWriteExt;

    #[tokio::test]
    async fn memory_close_drains_peer_and_terminates_local_reader() {
        let (a, b) = new_memory_pipe(2);
        a.write_line(b"one").await.unwrap();
        a.write_line(b"two").await.unwrap();
        a.close().await.unwrap();
        a.close().await.unwrap();
        assert_eq!(a.read_line().await.unwrap(), None);
        assert_eq!(b.read_line().await.unwrap(), Some(b"one".to_vec()));
        assert_eq!(b.read_line().await.unwrap(), Some(b"two".to_vec()));
        assert_eq!(b.read_line().await.unwrap(), None);
    }

    #[tokio::test]
    async fn stream_flushes_unterminated_last_frame() {
        let (mut writer, reader) = tokio::io::duplex(128);
        writer.write_all(b"one\ntwo").await.unwrap();
        drop(writer);
        let transport = StreamTransport::new(reader, tokio::io::sink(), 16);
        assert_eq!(transport.read_line().await.unwrap(), Some(b"one".to_vec()));
        assert_eq!(transport.read_line().await.unwrap(), Some(b"two".to_vec()));
        assert_eq!(transport.read_line().await.unwrap(), None);
    }
}
