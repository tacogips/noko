//! Size-limited input for media upload requests.

use std::io::{self, Read};

/// Default upload limit: 512 MiB.
pub const DEFAULT_UPLOAD_LIMIT: u64 = 512 * 1024 * 1024;

/// Reads an upload after rejecting an advertised size over the configured limit.
/// A bounded read also rejects a source that grows beyond its advertised size.
pub fn read_bounded<R: Read>(reader: R, advertised_size: u64, limit: u64) -> io::Result<Vec<u8>> {
    if advertised_size > limit {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "upload exceeds size limit",
        ));
    }
    let mut bytes = Vec::new();
    reader
        .take(limit.saturating_add(1))
        .read_to_end(&mut bytes)?;
    if u64::try_from(bytes.len()).unwrap_or(u64::MAX) > limit {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "upload exceeds size limit",
        ));
    }
    Ok(bytes)
}

#[cfg(test)]
mod tests {
    use super::{DEFAULT_UPLOAD_LIMIT, read_bounded};
    use std::io::{self, Read};

    struct MustNotRead;
    impl Read for MustNotRead {
        fn read(&mut self, _: &mut [u8]) -> io::Result<usize> {
            panic!("oversized source was read")
        }
    }

    #[test]
    fn rejects_oversize_before_reading() {
        assert!(read_bounded(MustNotRead, DEFAULT_UPLOAD_LIMIT + 1, DEFAULT_UPLOAD_LIMIT).is_err());
    }

    #[test]
    fn caps_growth_and_accepts_boundary() {
        assert!(read_bounded(&b"12345"[..], 3, 4).is_err());
        assert_eq!(read_bounded(&b"1234"[..], 4, 4).unwrap(), b"1234");
    }
}

/// Provider operations required for a chunked media upload.
/// Implementations must not retry mutating requests automatically.
pub trait UploadTransport {
    /// Start an upload of a known size and return its provider media identifier.
    fn init(&mut self, total_bytes: u64, media_type: &str) -> io::Result<String>;
    /// Append a numbered segment.
    fn append(&mut self, media_id: &str, segment: u32, bytes: &[u8]) -> io::Result<()>;
    /// Finalize all appended segments.
    fn finalize(&mut self, media_id: &str) -> io::Result<ProcessingStatus>;
    /// Query the processing state after finalization.
    fn status(&mut self, media_id: &str) -> io::Result<ProcessingStatus>;
}

/// Provider processing state returned by FINALIZE or STATUS.
#[derive(Clone, Debug, Eq, PartialEq)]
pub enum ProcessingStatus {
    /// Upload is still processing; caller controls when to check again.
    Pending { check_after_secs: u64 },
    /// The media is ready to use.
    Succeeded,
    /// The provider could not process the media.
    Failed,
}

/// Largest in-memory upload segment, independent of the total upload limit.
pub const MAX_SEGMENT_BYTES: usize = 5 * 1024 * 1024;

/// Upload a known-length source in bounded segments, without automatic retries.
///
/// The advertised size is checked before INIT or reading. If the source is
/// shorter or longer than advertised, FINALIZE is not called.
pub fn upload_chunked<R: Read, T: UploadTransport>(
    mut reader: R,
    transport: &mut T,
    total_bytes: u64,
    media_type: &str,
    limit: u64,
    segment_bytes: usize,
) -> io::Result<(String, ProcessingStatus)> {
    if total_bytes == 0 || total_bytes > limit || media_type.trim().is_empty() {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "invalid upload metadata",
        ));
    }
    if segment_bytes == 0 || segment_bytes > MAX_SEGMENT_BYTES {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "invalid segment size",
        ));
    }
    let media_id = transport.init(total_bytes, media_type)?;
    if media_id.is_empty() {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "empty media identifier",
        ));
    }
    let mut remaining = total_bytes;
    let mut segment = 0_u32;
    let mut buffer = vec![0_u8; segment_bytes];
    while remaining > 0 {
        let take = usize::try_from(remaining.min(segment_bytes as u64))
            .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "invalid segment size"))?;
        reader.read_exact(&mut buffer[..take])?;
        transport.append(&media_id, segment, &buffer[..take])?;
        remaining -= take as u64;
        if remaining > 0 {
            segment = segment.checked_add(1).ok_or_else(|| {
                io::Error::new(io::ErrorKind::InvalidInput, "too many upload segments")
            })?;
        }
    }
    let mut extra = [0_u8; 1];
    if reader.read(&mut extra)? != 0 {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "upload source grew",
        ));
    }
    let status = transport.finalize(&media_id)?;
    Ok((media_id, status))
}

#[cfg(test)]
mod chunked_tests {
    use super::{ProcessingStatus, UploadTransport, upload_chunked};
    use std::io;

    #[derive(Default)]
    struct Mock {
        calls: Vec<String>,
        fail_append: bool,
    }
    impl UploadTransport for Mock {
        fn init(&mut self, size: u64, kind: &str) -> io::Result<String> {
            self.calls.push(format!("INIT:{size}:{kind}"));
            Ok("media-1".into())
        }
        fn append(&mut self, _: &str, segment: u32, bytes: &[u8]) -> io::Result<()> {
            self.calls.push(format!(
                "APPEND:{segment}:{}",
                String::from_utf8_lossy(bytes)
            ));
            if self.fail_append {
                return Err(io::Error::other("append failed"));
            }
            Ok(())
        }
        fn finalize(&mut self, _: &str) -> io::Result<ProcessingStatus> {
            self.calls.push("FINALIZE".into());
            Ok(ProcessingStatus::Pending {
                check_after_secs: 1,
            })
        }
        fn status(&mut self, _: &str) -> io::Result<ProcessingStatus> {
            self.calls.push("STATUS".into());
            Ok(ProcessingStatus::Succeeded)
        }
    }

    #[test]
    fn streams_segments_and_exposes_status() {
        let mut transport = Mock::default();
        let (id, state) =
            upload_chunked(&b"abcde"[..], &mut transport, 5, "video/mp4", 5, 2).unwrap();
        assert_eq!(id, "media-1");
        assert_eq!(
            state,
            ProcessingStatus::Pending {
                check_after_secs: 1
            }
        );
        assert_eq!(transport.status(&id).unwrap(), ProcessingStatus::Succeeded);
        assert_eq!(
            transport.calls,
            [
                "INIT:5:video/mp4",
                "APPEND:0:ab",
                "APPEND:1:cd",
                "APPEND:2:e",
                "FINALIZE",
                "STATUS"
            ]
        );
    }

    #[test]
    fn rejects_oversize_before_transport_or_read() {
        struct NoRead;
        impl io::Read for NoRead {
            fn read(&mut self, _: &mut [u8]) -> io::Result<usize> {
                panic!("must not read")
            }
        }
        let mut transport = Mock::default();
        assert!(upload_chunked(NoRead, &mut transport, 6, "image/png", 5, 2).is_err());
        assert!(transport.calls.is_empty());
    }

    #[test]
    fn refuses_to_finalize_on_short_growth_or_append_failure() {
        for (bytes, size, fail) in [
            (&b"abc"[..], 4, false),
            (&b"abcde"[..], 4, false),
            (&b"abcd"[..], 4, true),
        ] {
            let mut transport = Mock {
                fail_append: fail,
                ..Mock::default()
            };
            assert!(upload_chunked(bytes, &mut transport, size, "image/png", 4, 2).is_err());
            assert!(!transport.calls.iter().any(|call| call == "FINALIZE"));
        }
    }
}
