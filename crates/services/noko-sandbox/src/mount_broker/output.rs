//! Incremental Docker multiplexed output with bounded capture.
use super::engine_io::ControlledStream;
use std::io;

/// One ordered fragment from the live engine stream, or its current state.
#[derive(Debug, PartialEq, Eq)]
pub enum OutputPoll {
    Pending,
    Progress { stderr: bool, bytes: Vec<u8> },
    Finished,
}

/// Default largest number of bytes read from the engine stream per poll.
pub(super) const READ_CHUNK_BYTES: usize = 16 * 1024;

pub(super) struct OutputStream {
    stream: Option<ControlledStream>,
    header: [u8; 8],
    header_len: usize,
    remaining: usize,
    stderr_frame: bool,
    stdout: Vec<u8>,
    stderr: Vec<u8>,
    limits: (usize, usize, usize),
    /// Every byte seen on either stream, including dropped ones.
    observed: usize,
    truncated: bool,
    eof: bool,
    /// Largest number of payload bytes read, and reported, per poll.
    chunk: usize,
    /// Reused read buffer, allocated on the first payload read.
    scratch: Vec<u8>,
}
impl OutputStream {
    /// `chunk` bounds every `OutputPoll::Progress` fragment (at least one byte).
    pub(super) fn new(stdout: usize, stderr: usize, total: usize, chunk: usize) -> Self {
        Self {
            stream: None,
            header: [0; 8],
            header_len: 0,
            remaining: 0,
            stderr_frame: false,
            stdout: Vec::new(),
            stderr: Vec::new(),
            limits: (stdout, stderr, total),
            observed: 0,
            truncated: false,
            eof: false,
            chunk: chunk.max(1),
            scratch: Vec::new(),
        }
    }
    pub(super) fn attach(&mut self, stream: ControlledStream) {
        self.stream = Some(stream);
    }
    /// Close the live stream, keeping what was captured. An engine blocked on
    /// writing unread output cannot complete the container's removal.
    pub(super) fn detach(&mut self) {
        self.stream = None;
    }
    pub(super) fn finished(&self) -> bool {
        self.eof
    }
    pub(super) fn stdout(&self) -> &[u8] {
        &self.stdout
    }
    pub(super) fn stderr(&self) -> &[u8] {
        &self.stderr
    }
    pub(super) fn truncated(&self) -> bool {
        self.truncated
    }
    /// Read at most one fragment. Retention follows the unbrokered process
    /// runner: the total allowance counts observed bytes, not retained ones,
    /// and once output exceeds it every later call fails so that the caller
    /// stops the container.
    pub(super) fn poll(&mut self) -> io::Result<OutputPoll> {
        if self.observed > self.limits.2 {
            return Err(io::Error::new(
                io::ErrorKind::FileTooLarge,
                "container output exceeds the total limit",
            ));
        }
        if self.eof {
            return Ok(OutputPoll::Finished);
        }
        let stream = self
            .stream
            .as_mut()
            .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidData, "output not attached"))?;
        if self.remaining == 0 {
            match stream.read_poll(&mut self.header[self.header_len..]) {
                Ok(0) if self.header_len == 0 => {
                    self.eof = true;
                    return Ok(OutputPoll::Finished);
                }
                Ok(0) => return Err(io::ErrorKind::UnexpectedEof.into()),
                Ok(n) => self.header_len += n,
                Err(e) if e.kind() == io::ErrorKind::WouldBlock => return Ok(OutputPoll::Pending),
                Err(e) => return Err(e),
            }
            if self.header_len != 8 {
                return Ok(OutputPoll::Pending);
            }
            if !matches!(self.header[0], 1 | 2) || self.header[1..4] != [0; 3] {
                return Err(io::ErrorKind::InvalidData.into());
            }
            self.stderr_frame = self.header[0] == 2;
            self.remaining = u32::from_be_bytes(
                self.header[4..8]
                    .try_into()
                    .map_err(|_| io::ErrorKind::InvalidData)?,
            ) as usize;
            self.header_len = 0;
            // Empty frames do not constitute progress.
            if self.remaining == 0 {
                return Ok(OutputPoll::Pending);
            }
        }
        if self.scratch.is_empty() {
            self.scratch.resize(self.chunk, 0);
        }
        let buf = &mut self.scratch;
        let amount = self.remaining.min(buf.len());
        let n = match stream.read_poll(&mut buf[..amount]) {
            Ok(0) => return Err(io::ErrorKind::UnexpectedEof.into()),
            Ok(n) => n,
            Err(e) if e.kind() == io::ErrorKind::WouldBlock => return Ok(OutputPoll::Pending),
            Err(e) => return Err(e),
        };
        self.remaining -= n;
        let total_left = self.limits.2.saturating_sub(self.observed);
        self.observed = self.observed.saturating_add(n);
        let (target, limit) = if self.stderr_frame {
            (&mut self.stderr, self.limits.1)
        } else {
            (&mut self.stdout, self.limits.0)
        };
        let retain = n.min(limit.saturating_sub(target.len())).min(total_left);
        target.extend_from_slice(&buf[..retain]);
        self.truncated |= retain < n;
        Ok(OutputPoll::Progress {
            stderr: self.stderr_frame,
            bytes: buf[..n].to_vec(),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::mount_broker::EngineIoControl;
    use std::{
        io::Write,
        os::unix::net::UnixStream,
        time::{Duration, Instant},
    };

    fn setup() -> (OutputStream, UnixStream, EngineIoControl) {
        setup_with(OutputStream::new(2, 2, 3, READ_CHUNK_BYTES))
    }
    fn setup_with(mut output: OutputStream) -> (OutputStream, UnixStream, EngineIoControl) {
        let (client, server) = UnixStream::pair().unwrap();
        let control = EngineIoControl::new(Instant::now() + Duration::from_secs(30));
        output.attach(ControlledStream::new(client, control.clone()));
        (output, server, control)
    }
    fn frame(stream: u8, data: &[u8]) -> Vec<u8> {
        let mut result = vec![stream, 0, 0, 0];
        result.extend_from_slice(&(data.len() as u32).to_be_bytes());
        result.extend_from_slice(data);
        result
    }
    #[test]
    fn ordered_progress_and_capture_truncation() {
        let (mut output, mut server, _) = setup();
        server.write_all(&frame(1, b"abc")).unwrap();
        server.write_all(&frame(2, b"de")).unwrap();
        server.shutdown(std::net::Shutdown::Write).unwrap();
        assert_eq!(
            output.poll().unwrap(),
            OutputPoll::Progress {
                stderr: false,
                bytes: b"abc".to_vec()
            }
        );
        assert_eq!(
            output.poll().unwrap(),
            OutputPoll::Progress {
                stderr: true,
                bytes: b"de".to_vec()
            }
        );
        // Five observed bytes exceed the total of three.
        assert_eq!(
            output.poll().unwrap_err().kind(),
            io::ErrorKind::FileTooLarge
        );
        assert_eq!(output.stdout(), b"ab");
        assert_eq!(output.stderr(), b"");
        assert!(output.truncated());
    }
    #[test]
    fn exact_capture_limits_are_not_truncated_until_an_extra_byte_arrives() {
        let (mut output, mut server, _) = setup();
        server.write_all(&frame(1, b"ab")).unwrap();
        server.write_all(&frame(2, b"c")).unwrap();
        assert_eq!(
            output.poll().unwrap(),
            OutputPoll::Progress {
                stderr: false,
                bytes: b"ab".to_vec()
            }
        );
        assert_eq!(
            output.poll().unwrap(),
            OutputPoll::Progress {
                stderr: true,
                bytes: b"c".to_vec()
            }
        );
        assert_eq!(output.stdout(), b"ab");
        assert_eq!(output.stderr(), b"c");
        assert!(!output.truncated());

        server.write_all(&frame(2, b"d")).unwrap();
        server.shutdown(std::net::Shutdown::Write).unwrap();
        assert_eq!(
            output.poll().unwrap(),
            OutputPoll::Progress {
                stderr: true,
                bytes: b"d".to_vec()
            }
        );
        assert_eq!(
            output.poll().unwrap_err().kind(),
            io::ErrorKind::FileTooLarge
        );
        assert_eq!(output.stdout(), b"ab");
        assert_eq!(output.stderr(), b"c");
        assert!(output.truncated());
    }
    #[test]
    fn large_frames_are_read_in_bounded_fragments_in_order() {
        let (mut output, mut server, _) = setup_with(OutputStream::new(
            1 << 20,
            1 << 20,
            1 << 20,
            READ_CHUNK_BYTES,
        ));
        let payload: Vec<u8> = (0..40_000u32).map(|i| (i % 251) as u8).collect();
        let wire = frame(1, &payload);
        // The frame exceeds the socket buffer, so write it from another thread.
        let writer = std::thread::spawn(move || {
            server.write_all(&wire).unwrap();
            // Keep the peer open until the reader has everything.
            server
        });
        let mut seen = Vec::new();
        while seen.len() < payload.len() {
            match output.poll().unwrap() {
                OutputPoll::Progress { stderr, bytes } => {
                    assert!(!stderr);
                    assert!(!bytes.is_empty() && bytes.len() <= READ_CHUNK_BYTES);
                    seen.extend_from_slice(&bytes);
                }
                OutputPoll::Pending => {}
                OutputPoll::Finished => panic!("stream ended early"),
            }
        }
        drop(writer.join().unwrap());
        assert_eq!(seen, payload);
        assert_eq!(output.stdout(), payload.as_slice());
        assert!(!output.truncated());
    }
    #[test]
    fn small_chunk_bounds_every_fragment() {
        let (mut output, mut server, _) =
            setup_with(OutputStream::new(1 << 20, 1 << 20, 1 << 20, 256));
        let payload = vec![b'y'; 1000];
        let wire = frame(2, &payload);
        let writer = std::thread::spawn(move || {
            server.write_all(&wire).unwrap();
            // Keep the peer open until the reader has everything.
            server
        });
        let mut seen = Vec::new();
        while seen.len() < payload.len() {
            match output.poll().unwrap() {
                OutputPoll::Progress { bytes, .. } => {
                    assert!(!bytes.is_empty() && bytes.len() <= 256);
                    seen.extend_from_slice(&bytes);
                }
                OutputPoll::Pending => {}
                OutputPoll::Finished => panic!("stream ended early"),
            }
        }
        drop(writer.join().unwrap());
        assert_eq!(seen, payload);
    }
    /// Feed frames from a writer thread and poll until the end or a failure.
    fn drain(frames: Vec<(u8, usize)>) -> (OutputStream, Option<io::ErrorKind>) {
        let most = crate::StdioLimits::NODE;
        let (mut output, mut server, _control) = setup_with(OutputStream::new(
            most.stdout as usize,
            most.stderr as usize,
            most.total as usize,
            READ_CHUNK_BYTES,
        ));
        let writer = std::thread::spawn(move || {
            for (kind, length) in frames {
                // The reader may stop early once the total limit is exceeded.
                if server.write_all(&frame(kind, &vec![b'x'; length])).is_err() {
                    return;
                }
            }
        });
        let failure = loop {
            match output.poll() {
                Ok(OutputPoll::Finished) => break None,
                Ok(_) => {}
                Err(error) => break Some(error.kind()),
            }
        };
        // Close the reader so that a blocked writer returns.
        output.detach();
        writer.join().unwrap();
        (output, failure)
    }
    #[test]
    fn node_limits_retain_output_around_64_kib_whole() {
        for length in [63 * 1024, 65 * 1024] {
            let (output, failure) = drain(vec![(1, length)]);
            assert_eq!(failure, None);
            assert_eq!(output.stdout().len(), length);
            assert!(!output.truncated());
        }
    }
    #[test]
    fn stdout_over_its_limit_is_truncated_and_finishes() {
        let length = crate::MAX_STDIO_STDOUT as usize + 100;
        let (output, failure) = drain(vec![(1, length)]);
        assert_eq!(failure, None);
        assert_eq!(
            output.stdout().len() as u64,
            crate::StdioLimits::NODE.stdout
        );
        assert!(output.truncated());
    }
    #[test]
    fn stderr_over_its_limit_is_truncated_without_affecting_stdout() {
        let stderr = crate::MAX_STDIO_STDERR as usize + 100;
        let (output, failure) = drain(vec![(2, stderr), (1, 65 * 1024)]);
        assert_eq!(failure, None);
        assert_eq!(output.stderr().len() as u64, crate::MAX_STDIO_STDERR);
        assert_eq!(output.stdout().len(), 65 * 1024);
        assert!(output.truncated());
    }
    #[test]
    fn output_over_the_total_limit_fails() {
        let length = crate::MAX_STDIO_TOTAL as usize + 1;
        let (output, failure) = drain(vec![(1, length)]);
        assert_eq!(failure, Some(io::ErrorKind::FileTooLarge));
        assert!(output.truncated());
        assert!(!output.finished());
    }
    #[test]
    fn detaching_closes_the_stream_and_keeps_the_capture() {
        let (mut output, mut server, _control) = setup();
        server.write_all(&frame(1, b"ab")).unwrap();
        assert!(matches!(
            output.poll().unwrap(),
            OutputPoll::Progress { .. }
        ));
        output.detach();
        assert_eq!(output.stdout(), b"ab");
        // The engine's pending writes fail instead of blocking.
        assert!(server.write_all(&frame(1, b"c")).is_err());
        assert!(output.poll().is_err());
    }
    #[test]
    fn malformed_and_partial_frames_fail_closed() {
        for bytes in [
            vec![3, 0, 0, 0, 0, 0, 0, 1, 65],
            vec![1, 1, 0, 0, 0, 0, 0, 1, 65],
            vec![1, 0, 0],
        ] {
            let (mut output, mut server, _) = setup();
            server.write_all(&bytes).unwrap();
            server.shutdown(std::net::Shutdown::Write).unwrap();
            while matches!(output.poll(), Ok(OutputPoll::Pending)) {}
            assert!(!output.finished());
        }
    }
    #[test]
    fn withheld_output_observes_cancellation() {
        let (mut output, _server, control) = setup();
        control.cancel();
        assert_eq!(
            output.poll().unwrap_err().kind(),
            io::ErrorKind::ConnectionAborted
        );
    }
}
