//! Bounded file reading for the journal-controlled upload path.
use std::io::{self, Read};
use std::path::Path;

/// Maximum upload chunk size.
pub const CHUNK_BYTES: usize = 64 * 1024;

/// Standalone upload bypasses the mutation pipeline and is denied.
pub fn public_transport_upload() -> Result<(), &'static str> {
    Err("policyDenied")
}

/// Enforce paused status in a newly built object.
pub fn paused_object(mut object: serde_json::Map<String, serde_json::Value>) -> serde_json::Value {
    object.insert("status".to_owned(), "PAUSED".into());
    serde_json::Value::Object(object)
}

#[cfg(unix)]
fn file_identity(file: &std::fs::File) -> io::Result<(u64, u64, u64, i64, i64)> {
    use std::os::unix::fs::MetadataExt;
    let m = file.metadata()?;
    if !m.is_file() {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "not a regular file",
        ));
    }
    Ok((m.dev(), m.ino(), m.len(), m.mtime(), m.mtime_nsec()))
}

/// Source that checks the open file's identity and metadata before and after reads.
#[cfg(unix)]
pub struct CheckedUpload {
    file: std::fs::File,
    identity: (u64, u64, u64, i64, i64),
}
#[cfg(unix)]
impl CheckedUpload {
    /// Open a regular file without following the final symlink.
    pub fn open(path: &Path) -> io::Result<Self> {
        use rustix::fs::{Mode, OFlags, open};
        let fd = open(
            path,
            OFlags::RDONLY | OFlags::CLOEXEC | OFlags::NOFOLLOW | OFlags::NONBLOCK,
            Mode::empty(),
        )
        .map_err(io::Error::from)?;
        let file = std::fs::File::from(fd);
        let identity = file_identity(&file)?;
        Ok(Self { file, identity })
    }
    /// Read at most 64 KiB, rejecting file changes around each chunk.
    pub fn read_chunk(&mut self) -> io::Result<Vec<u8>> {
        if file_identity(&self.file)? != self.identity {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "upload file changed",
            ));
        }
        let mut result = vec![0; CHUNK_BYTES];
        let n = self.file.read(&mut result)?;
        if file_identity(&self.file)? != self.identity {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "upload file changed",
            ));
        }
        result.truncate(n);
        Ok(result)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn paused_and_public_upload_denied() {
        let mut m = serde_json::Map::new();
        m.insert("status".into(), "ACTIVE".into());
        assert_eq!(paused_object(m)["status"], "PAUSED");
        assert!(public_transport_upload().is_err());
    }
    #[cfg(unix)]
    #[test]
    fn chunks_are_bounded_and_file_growth_is_rejected() {
        use std::io::Write;
        let mut f = tempfile::NamedTempFile::new().unwrap();
        f.write_all(&vec![1; CHUNK_BYTES + 1]).unwrap();
        let mut reader = CheckedUpload::open(f.path()).unwrap();
        assert_eq!(reader.read_chunk().unwrap().len(), CHUNK_BYTES);
        f.write_all(b"more").unwrap();
        assert!(reader.read_chunk().is_err());
    }
}
