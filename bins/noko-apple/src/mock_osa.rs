//! Loopback-only test adapter for the native automation boundary.
use crate::cli::{
    core::AppleError,
    read::notes::{OsaError, OsaRunner},
};
use std::{
    future::Future,
    io::{Read, Write},
    net::{SocketAddr, TcpStream},
    pin::Pin,
    time::Duration,
};

pub struct MockOsa(SocketAddr);
impl MockOsa {
    pub fn new(origin: &str) -> Result<Self, AppleError> {
        let authority = origin
            .strip_prefix("http://")
            .ok_or(AppleError::NativeFailure)?;
        let authority = authority.strip_suffix('/').unwrap_or(authority);
        let address: SocketAddr = authority.parse().map_err(|_| AppleError::NativeFailure)?;
        if !address.ip().is_loopback() {
            return Err(AppleError::NativeFailure);
        }
        Ok(Self(address))
    }
}
impl OsaRunner for MockOsa {
    fn run<'a>(
        &'a self,
        script: &'a str,
    ) -> Pin<Box<dyn Future<Output = Result<String, OsaError>> + Send + 'a>> {
        Box::pin(async move {
            let fail = |_| OsaError::Platform(AppleError::NativeFailure);
            let mut stream =
                TcpStream::connect_timeout(&self.0, Duration::from_secs(5)).map_err(fail)?;
            stream
                .set_read_timeout(Some(Duration::from_secs(5)))
                .map_err(fail)?;
            write!(stream, "POST /osa HTTP/1.1\r\nHost: {}\r\nContent-Type: text/plain\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}", self.0, script.len(), script).map_err(fail)?;
            let mut response = String::new();
            stream
                .take(1024 * 1024)
                .read_to_string(&mut response)
                .map_err(fail)?;
            let (headers, body) = response
                .split_once("\r\n\r\n")
                .ok_or(OsaError::Platform(AppleError::NativeFailure))?;
            if !headers.starts_with("HTTP/1.1 200 ") {
                return Err(OsaError::Platform(AppleError::NativeFailure));
            }
            Ok(body.to_owned())
        })
    }
}
