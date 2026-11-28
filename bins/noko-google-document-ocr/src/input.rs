//! Bounded, descriptor-relative request input.

use std::{io::Read, path::Path};

const MAX_INPUT_BYTES: usize = 20_000_000;

pub(super) fn validate_sources(
    body: Option<&str>,
    document: Option<&str>,
) -> Result<(), &'static str> {
    if body == Some("-") && document == Some("-") {
        return Err("body and document cannot both read stdin");
    }
    Ok(())
}

pub(super) fn read_input(source: &str) -> Result<Vec<u8>, &'static str> {
    if source == "-" {
        let mut data = Vec::new();
        std::io::stdin()
            .lock()
            .take((MAX_INPUT_BYTES + 1) as u64)
            .read_to_end(&mut data)
            .map_err(|_| "cannot read input")?;
        if data.len() > MAX_INPUT_BYTES {
            return Err("input exceeds size limit");
        }
        return Ok(data);
    }
    let path = Path::new(source);
    let leaf = path
        .file_name()
        .and_then(|name| name.to_str())
        .ok_or("invalid input path")?;
    let parent = path
        .parent()
        .filter(|value| !value.as_os_str().is_empty())
        .unwrap_or(Path::new("."));
    let root = noko_fsafe::Root::open(parent, true, None).map_err(|_| "cannot read input")?;
    root.read_file(leaf, MAX_INPUT_BYTES as u64)
        .map_err(|_| "cannot read input")
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn input_sources_reject_shared_stdin() {
        assert!(validate_sources(Some("-"), Some("-")).is_err());
        assert!(validate_sources(Some("-"), Some("file")).is_ok());
    }
    #[test]
    fn file_input_reads_data_and_rejects_symlinks() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let file = root.join("data.json");
        std::fs::write(&file, b"{\"ok\":true}").unwrap();
        assert_eq!(
            read_input(file.to_str().unwrap()).unwrap(),
            b"{\"ok\":true}"
        );
        #[cfg(unix)]
        {
            let link = root.join("link.json");
            std::os::unix::fs::symlink(&file, &link).unwrap();
            assert!(read_input(link.to_str().unwrap()).is_err());
        }
    }
}
