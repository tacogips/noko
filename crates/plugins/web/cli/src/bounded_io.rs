//! Bounded input for files supplied on the command line.
use std::io::{self, Read};

pub(crate) fn read_file(path: &str, limit: usize) -> io::Result<Vec<u8>> {
    let mut bytes = Vec::new();
    std::fs::File::open(path)?
        .take(limit as u64 + 1)
        .read_to_end(&mut bytes)?;
    if bytes.len() > limit {
        return Err(io::Error::new(io::ErrorKind::InvalidData, "file too large"));
    }
    Ok(bytes)
}

#[cfg(test)]
mod tests {
    #[test]
    fn rejects_file_over_limit() {
        let file = tempfile::NamedTempFile::new().unwrap();
        std::fs::write(file.path(), b"12345").unwrap();
        assert!(super::read_file(file.path().to_str().unwrap(), 4).is_err());
        assert_eq!(
            super::read_file(file.path().to_str().unwrap(), 5).unwrap(),
            b"12345"
        );
    }
}
