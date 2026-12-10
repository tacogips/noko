//! Loopback-only HTTP proxy with a durable attempt log.

use std::fs::{File, OpenOptions};
use std::io::{self, BufRead, BufReader, Read, Write};
use std::net::{IpAddr, Shutdown, SocketAddr, TcpListener, TcpStream};
use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

const HEADER_READ_DEADLINE: Duration = Duration::from_secs(2);

use serde::Serialize;

#[derive(Serialize)]
struct Attempt<'a> {
    method: &'a str,
    destination: &'a str,
    allowed: bool,
}

/// An HTTP proxy that never resolves hostnames or connects outside loopback.
pub struct EgressRecorder {
    address: SocketAddr,
    stop: Arc<AtomicBool>,
    thread: Option<JoinHandle<()>>,
}

impl EgressRecorder {
    /// Bind an ephemeral loopback port and append attempts to `log_path`.
    pub fn start(log_path: impl AsRef<Path>) -> io::Result<Self> {
        Self::start_inner(log_path, None)
    }

    /// Start a recorder which signals when a handler is ready to read a request.
    pub fn start_with_read_ready(
        log_path: impl AsRef<Path>,
        on_read_ready: std::sync::mpsc::SyncSender<()>,
    ) -> io::Result<Self> {
        Self::start_inner(log_path, Some(on_read_ready))
    }

    fn start_inner(
        log_path: impl AsRef<Path>,
        on_read_ready: Option<std::sync::mpsc::SyncSender<()>>,
    ) -> io::Result<Self> {
        let log = OpenOptions::new()
            .create(true)
            .append(true)
            .open(log_path)?;
        let listener = TcpListener::bind((std::net::Ipv4Addr::LOCALHOST, 0))?;
        listener.set_nonblocking(true)?;
        let address = listener.local_addr()?;
        let stop = Arc::new(AtomicBool::new(false));
        let stopping = Arc::clone(&stop);
        let log = Arc::new(Mutex::new(log));
        let thread = thread::spawn(move || {
            let mut workers = Vec::new();
            while !stopping.load(Ordering::Acquire) {
                match listener.accept() {
                    Ok((stream, _)) => {
                        // An accepted stream inherits O_NONBLOCK from the
                        // non-blocking listener on macOS/BSD; handlers do
                        // blocking reads and writes.
                        if stream.set_nonblocking(false).is_err() {
                            continue;
                        }
                        let log = Arc::clone(&log);
                        let stopping = Arc::clone(&stopping);
                        let on_read_ready = on_read_ready.clone();
                        workers.push(thread::spawn(move || {
                            let _ = handle_with_deadline(
                                stream,
                                &log,
                                &stopping,
                                HEADER_READ_DEADLINE,
                                on_read_ready,
                            );
                        }));
                    }
                    Err(error) if error.kind() == io::ErrorKind::WouldBlock => {
                        thread::sleep(Duration::from_millis(10));
                    }
                    Err(_) => break,
                }
            }
            for worker in workers {
                let _ = worker.join();
            }
        });
        Ok(Self {
            address,
            stop,
            thread: Some(thread),
        })
    }

    /// The proxy's ephemeral address.
    #[must_use]
    pub fn address(&self) -> SocketAddr {
        self.address
    }
}

impl Drop for EgressRecorder {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Release);
        if let Some(thread) = self.thread.take() {
            let _ = thread.join();
        }
    }
}

fn handle_with_deadline(
    mut client: TcpStream,
    log: &Mutex<File>,
    stopping: &AtomicBool,
    header_deadline: Duration,
    on_read_ready: Option<std::sync::mpsc::SyncSender<()>>,
) -> io::Result<()> {
    client.set_read_timeout(Some(Duration::from_millis(200)))?;
    client.set_write_timeout(Some(Duration::from_secs(2)))?;
    let mut reader = BufReader::new(client.try_clone()?);
    if let Some(tx) = on_read_ready {
        let _ = tx.try_send(());
    }
    let mut line = String::new();
    let deadline = Instant::now() + header_deadline;
    loop {
        match reader.read_line(&mut line) {
            Ok(0) => return Ok(()),
            Ok(_) => break,
            Err(error)
                if matches!(
                    error.kind(),
                    io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut
                ) && !stopping.load(Ordering::Acquire)
                    && Instant::now() < deadline =>
            {
                continue;
            }
            Err(error) => return Err(error),
        }
    }
    let mut parts = line.split_whitespace();
    let method = parts.next().unwrap_or("").to_owned();
    let destination = parts.next().unwrap_or("").to_owned();
    let version = parts.next().unwrap_or("");
    let valid_request = parts.next().is_none()
        && matches!(version, "HTTP/1.0" | "HTTP/1.1")
        && !method.is_empty()
        && method.bytes().all(|byte| byte.is_ascii_uppercase());
    let (authority, path) = if method == "CONNECT" {
        (Some(destination.as_str()), None)
    } else if let Some(url) = destination.strip_prefix("http://") {
        let split = url.find(['/', '?', '#']).unwrap_or(url.len());
        let (authority, rest) = url.split_at(split);
        let path = if rest.is_empty() {
            "/".to_owned()
        } else if rest.starts_with('?') {
            format!("/{rest}")
        } else {
            rest.to_owned()
        };
        (Some(authority), Some(path))
    } else {
        (None, None)
    };
    let addr = authority.and_then(loopback_address);
    let allowed = valid_request
        && addr.is_some()
        && (method == "CONNECT" || path.as_ref().is_some_and(|p| !p.contains('#')));
    let mut record = serde_json::to_vec(&Attempt {
        method: &method,
        destination: &destination,
        allowed,
    })?;
    record.push(b'\n');
    log.lock()
        .map_err(|_| io::Error::other("egress log lock poisoned"))?
        .write_all(&record)?;
    if !allowed {
        // Consume the request headers before closing so the response is not lost
        // to a TCP reset caused by unread input.
        let mut total = 0;
        loop {
            let mut header = String::new();
            match reader.read_line(&mut header) {
                Ok(0) | Err(_) => break,
                Ok(size) => {
                    total += size;
                    if total > 16 * 1024 || header == "\r\n" || header == "\n" {
                        break;
                    }
                }
            }
        }
        client.write_all(
            b"HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
        )?;
        return Ok(());
    }
    // Bound header input so a partial request cannot hold the proxy forever.
    let mut total = line.len();
    let mut headers = Vec::new();
    loop {
        line.clear();
        if reader.read_line(&mut line)? == 0 {
            return Ok(());
        }
        total += line.len();
        if total > 16 * 1024 {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "CONNECT headers too large",
            ));
        }
        if line == "\r\n" || line == "\n" {
            break;
        }
        if method != "CONNECT" {
            let name = line.split(':').next().unwrap_or("").trim();
            if !name.eq_ignore_ascii_case("proxy-authorization")
                && !name.eq_ignore_ascii_case("proxy-connection")
                && !name.eq_ignore_ascii_case("connection")
            {
                headers.push(line.clone());
            }
        }
    }
    let Some(addr) = addr else {
        return Ok(());
    };
    let mut upstream = TcpStream::connect_timeout(&addr, Duration::from_secs(2))?;
    upstream.set_read_timeout(Some(Duration::from_millis(200)))?;
    upstream.set_write_timeout(Some(Duration::from_secs(2)))?;
    if method == "CONNECT" {
        client.write_all(b"HTTP/1.1 200 Connection Established\r\n\r\n")?;
    } else if let Some(path) = path {
        write!(upstream, "{method} {path} HTTP/1.1\r\n")?;
        for header in headers {
            upstream.write_all(header.as_bytes())?;
        }
        upstream.write_all(b"Connection: close\r\n\r\n")?;
    }
    // Preserve bytes that BufReader may have read beyond the headers.
    let buffered = reader.buffer();
    if !buffered.is_empty() {
        upstream.write_all(buffered)?;
    }
    let mut incoming = client.try_clone()?;
    let mut outgoing = upstream.try_clone()?;
    thread::scope(|scope| {
        scope.spawn(|| pump(&mut incoming, &mut outgoing, stopping));
        pump(&mut upstream, &mut client, stopping);
        let _ = client.shutdown(Shutdown::Both);
    });
    Ok(())
}

fn loopback_address(authority: &str) -> Option<SocketAddr> {
    let parsed = authority
        .parse::<SocketAddr>()
        .ok()
        .or_else(|| {
            authority
                .strip_prefix("localhost:")
                .and_then(|port| port.parse::<u16>().ok())
                .map(|port| SocketAddr::new(IpAddr::V4(std::net::Ipv4Addr::LOCALHOST), port))
        })
        .or_else(|| {
            (authority == "localhost" || authority == "127.0.0.1")
                .then(|| SocketAddr::new(IpAddr::V4(std::net::Ipv4Addr::LOCALHOST), 80))
        });
    parsed.filter(|address| address.ip().is_loopback())
}

fn pump(source: &mut TcpStream, destination: &mut TcpStream, stopping: &AtomicBool) {
    let mut buf = [0; 8192];
    while !stopping.load(Ordering::Acquire) {
        match source.read(&mut buf) {
            Ok(0) => break,
            Ok(n) => {
                if destination.write_all(&buf[..n]).is_err() {
                    break;
                }
            }
            Err(error)
                if matches!(
                    error.kind(),
                    io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut
                ) =>
            {
                continue;
            }
            Err(_) => break,
        }
    }
    let _ = destination.shutdown(Shutdown::Write);
}

#[cfg(test)]
mod deadline_tests {
    use super::*;

    fn late_request(deadline: Duration) -> bool {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let address = listener.local_addr().unwrap();
        let path = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../target/parity-mock-tests");
        std::fs::create_dir_all(&path).unwrap();
        let path = path.join(format!(
            "deadline-{}-{}.log",
            std::process::id(),
            deadline.as_millis()
        ));
        let log = Mutex::new(File::create(&path).unwrap());
        let (tx, rx) = std::sync::mpsc::sync_channel(1);
        let worker = thread::spawn(move || {
            let (stream, _) = listener.accept().unwrap();
            let stop = AtomicBool::new(false);
            handle_with_deadline(stream, &log, &stop, deadline, Some(tx)).is_ok()
        });
        let mut client = TcpStream::connect(address).unwrap();
        client
            .set_read_timeout(Some(Duration::from_secs(3)))
            .unwrap();
        rx.recv_timeout(Duration::from_secs(2)).unwrap();
        thread::sleep(Duration::from_millis(400));
        let _ = client.write_all(b"CONNECT example.invalid:443 HTTP/1.1\r\n\r\n");
        let mut response = String::new();
        let _ = client.read_to_string(&mut response);
        let handled = worker.join().unwrap();
        let _ = std::fs::remove_file(path);
        handled && response.starts_with("HTTP/1.1 403")
    }

    #[test]
    fn late_request_requires_a_longer_initial_deadline() {
        assert!(!late_request(Duration::from_millis(200)));
        assert!(late_request(Duration::from_secs(2)));
    }
}
