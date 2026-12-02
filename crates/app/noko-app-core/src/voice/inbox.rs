use noko_fsafe::{FileKind, FsafeError, Root};
use std::{
    path::{Path, PathBuf},
    time::{Duration, SystemTime, UNIX_EPOCH},
};

/// Retention policy for WAV files written by this inbox.
#[derive(Debug, Clone, Copy)]
pub struct Retention {
    pub max_count: usize,
    pub max_age: Duration,
}
/// Encode mono 16 kHz PCM as a canonical little-endian WAV.
pub fn wav_bytes(pcm: &[i16]) -> Result<Vec<u8>, FsafeError> {
    let len = u32::try_from(pcm.len())
        .ok()
        .and_then(|n| n.checked_mul(2))
        .and_then(|n| n.checked_add(36).map(|_| n))
        .ok_or(FsafeError::TooLarge)?;
    let mut out = Vec::with_capacity(len as usize + 44);
    out.extend_from_slice(b"RIFF");
    out.extend_from_slice(&(len + 36).to_le_bytes());
    out.extend_from_slice(b"WAVEfmt ");
    out.extend_from_slice(&16_u32.to_le_bytes());
    out.extend_from_slice(&1_u16.to_le_bytes());
    out.extend_from_slice(&1_u16.to_le_bytes());
    out.extend_from_slice(&16000_u32.to_le_bytes());
    out.extend_from_slice(&32000_u32.to_le_bytes());
    out.extend_from_slice(&2_u16.to_le_bytes());
    out.extend_from_slice(&16_u16.to_le_bytes());
    out.extend_from_slice(b"data");
    out.extend_from_slice(&len.to_le_bytes());
    for sample in pcm {
        out.extend_from_slice(&sample.to_le_bytes());
    }
    Ok(out)
}
/// Private directory holding atomically published WAV segments.
pub struct Inbox {
    path: PathBuf,
    retention: Retention,
}
impl Inbox {
    pub fn new(path: impl AsRef<Path>, retention: Retention) -> Self {
        Self {
            path: path.as_ref().to_owned(),
            retention,
        }
    }
    fn root(&self) -> Result<Root, FsafeError> {
        noko_fsafe::ensure_private_dir(&self.path, &Default::default())?;
        Root::open(&self.path, true, None)
    }
    /// Publish a segment using a unique caller-provided component and prune old files.
    pub fn write(&self, name: &str, pcm: &[i16], now: SystemTime) -> Result<(), FsafeError> {
        self.validate_retention()?;
        if !name.starts_with("voice-")
            || !name.ends_with(".wav")
            || !noko_fsafe::valid_component(name.as_bytes())
        {
            return Err(FsafeError::InvalidPath);
        }
        let root = self.root()?;
        root.write_atomic(name, &wav_bytes(pcm)?, 0o600)?;
        self.prune_root(&root, now)
    }
    pub fn prune(&self, now: SystemTime) -> Result<(), FsafeError> {
        self.validate_retention()?;
        self.prune_root(&self.root()?, now)
    }
    fn validate_retention(&self) -> Result<(), FsafeError> {
        if self.retention.max_count == 0 {
            return Err(FsafeError::Io {
                op: "validate retention",
                path: self.path.display().to_string(),
                source: std::io::Error::new(
                    std::io::ErrorKind::InvalidInput,
                    "max_count must be positive",
                ),
            });
        }
        Ok(())
    }
    fn prune_root(&self, root: &Root, now: SystemTime) -> Result<(), FsafeError> {
        let now_ns = now
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default()
            .as_nanos() as i128;
        let max_age = self.retention.max_age.as_nanos().min(i128::MAX as u128) as i128;
        let mut files = Vec::new();
        for name in root.names_at("")? {
            if !name.starts_with("voice-") || !name.ends_with(".wav") {
                continue;
            }
            let stat = match root.stat_at(&name) {
                Ok(stat) => stat,
                Err(error) if is_missing(&error) => continue,
                Err(error) => return Err(error),
            };
            if stat.info.kind != FileKind::Regular {
                continue;
            }
            if now_ns.saturating_sub(stat.mtime_ns) > max_age {
                remove_if_present(root, &name)?;
            } else {
                files.push((stat.mtime_ns, name));
            }
        }
        files.sort();
        let excess = files.len().saturating_sub(self.retention.max_count);
        for (_, name) in files.into_iter().take(excess) {
            remove_if_present(root, &name)?;
        }
        Ok(())
    }
}

fn is_missing(error: &FsafeError) -> bool {
    matches!(error, FsafeError::Io { source, .. } if source.kind() == std::io::ErrorKind::NotFound)
}

fn remove_if_present(root: &Root, name: &str) -> Result<(), FsafeError> {
    match root.remove_file(name) {
        Err(error) if is_missing(&error) => Ok(()),
        result => result,
    }
}
