//! Cheap, race-free header admission for writable opens of existing files.
//!
//! A writable Turso open mutates out-of-contract files before any caller can
//! inspect them: it rewrites header bytes 18/19 of a rollback-journal file to
//! WAL and creates `-wal`/`-tshm` sidecars. [`SqliteOptions::header_admission`]
//! lets a caller refuse such files first. The hook runs inside the per-inode
//! open gate (see `gate.rs`), after the gate identity is taken and before Turso
//! opens the file, so a file swapped in between cannot skip it:
//!
//! - Absent, newly created, and zero-length files are not inspected.
//! - When the inode is live in this process it was already admitted (and is
//!   WAL-format, because Turso holds it open writable), so the hook is skipped
//!   and no descriptor is opened or closed on the inode.
//! - Otherwise one no-follow, non-blocking read-only descriptor is opened, its
//!   `fstat` identity is matched against the gated inode (a mismatch is
//!   [`SqlitexError::FileReplaced`]), exactly the first [`HEADER_LEN`] bytes are
//!   read, and the descriptor is closed. Closing is safe: no live in-process
//!   database holds the inode and the gate blocks a concurrent in-process open.
//!
//! [`SqliteOptions::header_admission`]: super::SqliteOptions::header_admission
use super::SqlitexError;
use super::gate::{self, InodeGuard};
use ::turso::core::io::FileId;
use noko_fsafe::shared_wal;
use std::io::Read;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::sync::Arc;

/// Bytes read from the main file: the 100-byte database header plus the
/// 8-byte b-tree page header of page 1 (`sqlite_schema`).
pub const HEADER_LEN: usize = 108;

const MAGIC: &[u8; 16] = b"SQLite format 3\0";
/// WAL files hold a 32-byte header before the first frame.
const WAL_HEADER_LEN: u64 = 32;

/// Writable-open header admission hook; see [`StoreHeader`].
///
/// Return `Err` to refuse the open; the error is returned unchanged by
/// `Database::open` and the file is left byte-identical with no new sidecars.
pub type HeaderAdmission = Arc<dyn Fn(&StoreHeader) -> Result<(), SqlitexError> + Send + Sync>;

/// Main-file header of an existing, non-empty database file, read before any
/// writable open.
///
/// Fields decoded from the main file reflect only checkpointed state. When
/// [`Self::wal_has_frames`] is true, `user_version` and `schema_empty` may be
/// stale; callers then defer range checks to `PRAGMA user_version` after the
/// writable open (see [`Self::main_file_is_authoritative`]).
#[derive(Clone, Debug, PartialEq, Eq)]
#[non_exhaustive]
pub struct StoreHeader {
    /// Bytes 0..16 equal `"SQLite format 3\0"`.
    pub magic_ok: bool,
    /// Decoded page size from bytes 16..18 (`1` decodes to 65536); not validated.
    pub page_size: u32,
    /// File-format write version (byte 18): `1` rollback journal, `2` WAL.
    pub write_version: u8,
    /// File-format read version (byte 19): `1` rollback journal, `2` WAL.
    pub read_version: u8,
    /// `user_version` from header bytes 60..64 (big-endian, signed).
    pub user_version: i32,
    /// Page 1 is a table leaf with zero cells: no schema objects.
    pub schema_empty: bool,
    /// A `-journal` sidecar exists and is non-empty or not a regular file.
    pub hot_journal: bool,
    /// A `-wal` sidecar exists and holds bytes past its header (or is not a
    /// regular file), so committed frames may supersede the main-file header.
    pub wal_has_frames: bool,
}

impl StoreHeader {
    /// Decodes the fixed header; `raw` must hold at least [`HEADER_LEN`] bytes.
    fn decode(raw: &[u8; HEADER_LEN], hot_journal: bool, wal_has_frames: bool) -> Self {
        let page_size = match u16::from_be_bytes([raw[16], raw[17]]) {
            1 => 65_536,
            size => u32::from(size),
        };
        let cells = u16::from_be_bytes([raw[103], raw[104]]);
        Self {
            magic_ok: &raw[..16] == MAGIC,
            page_size,
            write_version: raw[18],
            read_version: raw[19],
            user_version: i32::from_be_bytes([raw[60], raw[61], raw[62], raw[63]]),
            schema_empty: raw[100] == 0x0D && cells == 0,
            hot_journal,
            wal_has_frames,
        }
    }

    /// True when the main-file `user_version` and `schema_empty` are current,
    /// i.e. no WAL frames can supersede them.
    pub fn main_file_is_authoritative(&self) -> bool {
        !self.wal_has_frames
    }

    /// Refuses files a writable Turso open would mutate or misread: bad magic,
    /// invalid page size, a non-WAL header (bytes 18/19 not both `2`), or a hot
    /// rollback journal.
    pub fn check_wal_format(&self) -> Result<(), SqlitexError> {
        if !self.magic_ok {
            return Err(refused("invalid header magic"));
        }
        if !(512..=65_536).contains(&self.page_size) || !self.page_size.is_power_of_two() {
            return Err(refused(format_args!(
                "invalid page size {}",
                self.page_size
            )));
        }
        if (self.write_version, self.read_version) != (2, 2) {
            return Err(refused(format_args!(
                "header read/write versions {}/{} are not WAL",
                self.read_version, self.write_version
            )));
        }
        if self.hot_journal {
            return Err(refused("rollback journal present"));
        }
        Ok(())
    }
}

/// The standard out-of-contract refusal: `CantOpen("refused out-of-contract store file: ...")`.
pub fn refused(reason: impl std::fmt::Display) -> SqlitexError {
    SqlitexError::CantOpen(format!("refused out-of-contract store file: {reason}"))
}

#[cfg(test)]
thread_local! {
    /// Test-only hook run after the gate identity is taken and before the header read.
    pub(crate) static BEFORE_HEADER_READ_HOOK: std::cell::RefCell<Option<Box<dyn FnOnce()>>> =
        const { std::cell::RefCell::new(None) };
}

fn run_before_header_read_hook() {
    #[cfg(test)]
    {
        let hook = BEFORE_HEADER_READ_HOOK.with(|hook| hook.borrow_mut().take());
        if let Some(hook) = hook {
            hook();
        }
    }
}

/// Runs `admission` for the existing gated inode at `path` (see module docs).
pub(super) fn admit_header(
    guard: &InodeGuard,
    path: &Path,
    admission: &HeaderAdmission,
) -> Result<(), SqlitexError> {
    if gate::live_database(guard.id()).is_some() {
        return Ok(());
    }
    run_before_header_read_hook();
    let Some(raw) = read_gated_header(guard.id(), path)? else {
        return Ok(());
    };
    let header = StoreHeader::decode(
        &raw,
        sidecar_flag(path, "-journal", 0)?,
        sidecar_flag(path, "-wal", WAL_HEADER_LEN)?,
    );
    admission(&header)
}

/// Reads the first [`HEADER_LEN`] bytes of the gated inode; `None` when empty.
fn read_gated_header(gated: FileId, path: &Path) -> Result<Option<[u8; HEADER_LEN]>, SqlitexError> {
    let replaced = || SqlitexError::FileReplaced(path.to_path_buf());
    let mut file = match shared_wal::open_nofollow(path, false, false) {
        Ok(file) => file,
        Err(error) if shared_wal::is_symlink_error(&error) => {
            return Err(SqlitexError::SymlinkRejected(path.to_path_buf()));
        }
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Err(replaced()),
        // `open_nofollow` already closed a non-regular descriptor; a non-regular
        // inode is never a live database, so that close released no lock.
        Err(error) if error.kind() == std::io::ErrorKind::InvalidInput => {
            return Err(refused("not a regular file"));
        }
        Err(error) => return Err(error.into()),
    };
    let meta = match file.metadata() {
        Ok(meta) => meta,
        Err(error) => {
            gate::dispose_unexpected_fd(file);
            return Err(error.into());
        }
    };
    if (meta.dev(), meta.ino()) != (gated.dev, gated.ino) {
        // The path now names another inode, possibly one a live database holds.
        gate::dispose_unexpected_fd(file);
        return Err(replaced());
    }
    if meta.len() == 0 {
        return Ok(None);
    }
    let mut raw = [0u8; HEADER_LEN];
    let mut filled = 0;
    while filled < HEADER_LEN {
        match file.read(&mut raw[filled..]) {
            Ok(0) => break,
            Ok(n) => filled += n,
            Err(error) if error.kind() == std::io::ErrorKind::Interrupted => {}
            Err(error) => return Err(error.into()),
        }
    }
    drop(file);
    if filled < HEADER_LEN {
        return Err(refused(format_args!("truncated header ({filled} bytes)")));
    }
    Ok(Some(raw))
}

fn sidecar_path(path: &Path, suffix: &str) -> PathBuf {
    let mut name = path.as_os_str().to_owned();
    name.push(suffix);
    PathBuf::from(name)
}

/// Path-only `lstat` of a sidecar: true when it exists and is either not a
/// regular file or longer than `empty_len` bytes.
fn sidecar_flag(path: &Path, suffix: &str, empty_len: u64) -> Result<bool, SqlitexError> {
    match std::fs::symlink_metadata(sidecar_path(path, suffix)) {
        Ok(meta) => Ok(!meta.is_file() || meta.len() > empty_len),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(false),
        Err(error) => Err(error.into()),
    }
}

#[cfg(test)]
mod tests {
    use super::{BEFORE_HEADER_READ_HOOK, HEADER_LEN, HeaderAdmission, StoreHeader};
    use crate::turso::{Database, OpenMode, SqliteOptions, SqlitexError};
    use std::sync::Arc;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use tokio_util::sync::CancellationToken;

    fn opts(admission: Option<HeaderAdmission>) -> SqliteOptions {
        SqliteOptions {
            require_jsonb: false,
            header_admission: admission,
            ..SqliteOptions::default()
        }
    }

    fn open(path: &std::path::Path, opts: &SqliteOptions) -> Result<Database, SqlitexError> {
        Database::open(
            path,
            OpenMode::ReadWriteCreate,
            opts,
            CancellationToken::new(),
        )
    }

    fn seeded(path: &std::path::Path, version: i32) {
        let db = Database::open(
            path,
            OpenMode::ReadWriteCreate,
            &opts(None),
            CancellationToken::new(),
        )
        .unwrap();
        db.connection()
            .execute_batch(&format!(
                "CREATE TABLE t(v INTEGER); PRAGMA user_version = {version}"
            ))
            .unwrap();
        db.connection()
            .query_row("PRAGMA wal_checkpoint(TRUNCATE)", (), |_| Ok(()))
            .unwrap();
        db.close().unwrap();
        for suffix in ["-wal", "-tshm"] {
            let _ = std::fs::remove_file(super::sidecar_path(path, suffix));
        }
    }

    #[test]
    fn decodes_checkpointed_header_fields() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("h.db");
        seeded(&path, 7);
        let seen = Arc::new(std::sync::Mutex::new(None));
        let sink = Arc::clone(&seen);
        let admission: HeaderAdmission = Arc::new(move |header: &StoreHeader| {
            *sink.lock().unwrap() = Some(header.clone());
            Ok(())
        });
        drop(open(&path, &opts(Some(admission))).unwrap());
        let header = seen.lock().unwrap().clone().expect("hook ran");
        assert!(header.magic_ok);
        assert_eq!((header.write_version, header.read_version), (2, 2));
        assert_eq!(header.user_version, 7);
        assert!(!header.schema_empty);
        assert!(!header.hot_journal);
        assert!(header.main_file_is_authoritative());
        assert!(header.check_wal_format().is_ok());
        assert!(header.page_size >= 512);
    }

    #[test]
    fn decode_reports_empty_schema_and_rollback_versions() {
        let mut raw = [0u8; HEADER_LEN];
        raw[..16].copy_from_slice(super::MAGIC);
        raw[16..18].copy_from_slice(&1u16.to_be_bytes());
        raw[18] = 1;
        raw[19] = 1;
        raw[60..64].copy_from_slice(&(-3i32).to_be_bytes());
        raw[100] = 0x0D;
        let header = StoreHeader::decode(&raw, false, true);
        assert_eq!(header.page_size, 65_536);
        assert_eq!(header.user_version, -3);
        assert!(header.schema_empty);
        assert!(!header.main_file_is_authoritative());
        assert!(matches!(
            header.check_wal_format(),
            Err(SqlitexError::CantOpen(message)) if message.contains("not WAL")
        ));
    }

    /// A file swapped in after the gate took the path's identity is caught by
    /// the header read's `fstat` check before the admission hook or Turso runs.
    #[test]
    fn swap_between_gate_identity_and_header_read_is_file_replaced() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("victim.db");
        let replacement = dir.path().join("replacement.db");
        seeded(&path, 1);
        seeded(&replacement, 1);
        let before = std::fs::read(&replacement).unwrap();
        let calls = Arc::new(AtomicUsize::new(0));
        let counter = Arc::clone(&calls);
        let admission: HeaderAdmission = Arc::new(move |_: &StoreHeader| {
            counter.fetch_add(1, Ordering::SeqCst);
            Ok(())
        });
        let (from, to) = (replacement.clone(), path.clone());
        BEFORE_HEADER_READ_HOOK.with(|hook| {
            *hook.borrow_mut() = Some(Box::new(move || std::fs::rename(from, to).unwrap()));
        });
        let result = open(&path, &opts(Some(admission)));
        assert!(
            matches!(&result, Err(SqlitexError::FileReplaced(p)) if *p == path),
            "{:?}",
            result.err()
        );
        assert_eq!(calls.load(Ordering::SeqCst), 0);
        assert_eq!(std::fs::read(&path).unwrap(), before);
        for suffix in ["-wal", "-tshm"] {
            assert!(!super::sidecar_path(&path, suffix).exists());
        }
    }

    /// A legacy rollback-journal file swapped in after the gate identity is
    /// refused unchanged either way: replaced identity, never a Turso rewrite.
    #[test]
    fn legacy_swap_before_header_read_leaves_replacement_unchanged() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("victim.db");
        let legacy = dir.path().join("legacy.db");
        seeded(&path, 1);
        seeded(&legacy, 1);
        let mut bytes = std::fs::read(&legacy).unwrap();
        bytes[18] = 1;
        bytes[19] = 1;
        std::fs::write(&legacy, &bytes).unwrap();
        let admission: HeaderAdmission = Arc::new(StoreHeader::check_wal_format);
        let (from, to) = (legacy.clone(), path.clone());
        BEFORE_HEADER_READ_HOOK.with(|hook| {
            *hook.borrow_mut() = Some(Box::new(move || std::fs::rename(from, to).unwrap()));
        });
        let result = open(&path, &opts(Some(admission)));
        assert!(
            matches!(
                &result,
                Err(SqlitexError::FileReplaced(_) | SqlitexError::CantOpen(_))
            ),
            "{:?}",
            result.err()
        );
        assert_eq!(std::fs::read(&path).unwrap(), bytes);
        for suffix in ["-wal", "-tshm"] {
            assert!(!super::sidecar_path(&path, suffix).exists());
        }
    }
}
