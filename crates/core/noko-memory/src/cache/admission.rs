//! Non-mutating admission for existing cache databases.
#[cfg(unix)]
#[path = "admission/nfc.rs"]
mod nfc;
#[cfg(unix)]
#[path = "admission/seed.rs"]
mod seed;
#[cfg(unix)]
mod unix {
    use super::super::{
        APPLICATION_ID, CacheError,
        bound_vfs::{BoundIo, Reservation, checked_open, lock_main},
        scrub,
    };
    use noko_flock::{LockFile, LockMode};
    use noko_sqlitex::turso::{Connection, Database, OpenMode, SqliteOptions, SqlitexError};
    use ring::digest::{Context, SHA256};
    use rustix::fs::{self, AtFlags, FileType, Mode, OFlags};
    use std::io::Read;
    use std::os::fd::OwnedFd;
    use std::os::unix::fs::FileExt;
    use std::path::Path;
    use std::sync::Arc;
    use std::time::Duration;
    use tokio_util::sync::CancellationToken;

    /// Largest main-plus-WAL image read into memory to probe an unadmitted cache.
    const COPY_LIMIT: u64 = 256 * 1024 * 1024;
    /// Index of the WAL in [`Inspection::names`].
    const WAL: usize = 1;
    /// Sidecars Turso never creates for an exclusive cache; any of them is foreign.
    const FORBIDDEN: [usize; 3] = [2, 3, 4];
    #[cfg(test)]
    thread_local! {
        pub(super) static AFTER_LOCKED_REVALIDATION: std::cell::RefCell<Option<Box<dyn FnOnce()>>> =
            std::cell::RefCell::new(None);
    }
    pub(super) fn invalid() -> CacheError {
        CacheError::ForeignDatabase
    }
    fn io_error(e: rustix::io::Errno) -> CacheError {
        CacheError::Io(e.into())
    }
    /// Schema or format failures mean a foreign database; contention stays busy.
    fn foreign(error: SqlitexError) -> CacheError {
        if error.is_busy() {
            CacheError::Busy
        } else {
            invalid()
        }
    }

    #[derive(Clone, PartialEq, Eq)]
    pub(super) struct Fingerprint {
        device: u64,
        inode: u64,
        size: u64,
        digest: Vec<u8>,
    }
    pub(super) struct Inspection {
        pub(super) dir: OwnedFd,
        pub(super) names: [String; 5],
        pub(super) entries: [Option<Fingerprint>; 5],
        pub(super) owner: Option<(u64, u64)>,
    }
    impl Inspection {
        /// Names in inspection order: main, WAL, and the forbidden sidecars.
        pub(super) fn names(leaf: &str) -> [String; 5] {
            [
                leaf.to_owned(),
                format!("{leaf}-wal"),
                format!("{leaf}-shm"),
                format!("{leaf}-journal"),
                format!("{leaf}-tshm"),
            ]
        }
        pub(super) fn inspect(
            dir: &OwnedFd,
            names: &[String; 5],
            owner: Option<(u64, u64)>,
        ) -> Result<[Option<Fingerprint>; 5], CacheError> {
            let mut entries = [None, None, None, None, None];
            for (i, name) in names.iter().enumerate() {
                let stat = match fs::statat(dir, name.as_str(), AtFlags::SYMLINK_NOFOLLOW) {
                    Ok(s) => s,
                    Err(rustix::io::Errno::NOENT) => continue,
                    Err(e) => return Err(io_error(e)),
                };
                if FileType::from_raw_mode(stat.st_mode) != FileType::RegularFile
                    || stat.st_uid != rustix::process::geteuid().as_raw()
                    || stat.st_nlink != 1
                    || (i != 0 && stat.st_mode & 0o777 != 0o600)
                    || stat.st_size < 0
                {
                    return Err(invalid());
                }
                let fd = checked_open(
                    dir,
                    name.as_str(),
                    OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::NONBLOCK | OFlags::CLOEXEC,
                    Mode::empty(),
                    if i == 0 { owner } else { None },
                )?;
                let opened = fs::fstat(&fd).map_err(io_error)?;
                if opened.st_dev != stat.st_dev
                    || opened.st_ino != stat.st_ino
                    || opened.st_size != stat.st_size
                {
                    return Err(invalid());
                }
                let mut file = std::fs::File::from(fd);
                let mut hash = Context::new(&SHA256);
                let mut buffer = [0u8; 16384];
                loop {
                    let n = file.read(&mut buffer)?;
                    if n == 0 {
                        break;
                    }
                    hash.update(&buffer[..n]);
                }
                let after =
                    fs::statat(dir, name.as_str(), AtFlags::SYMLINK_NOFOLLOW).map_err(io_error)?;
                if after.st_dev != stat.st_dev
                    || after.st_ino != stat.st_ino
                    || after.st_size != stat.st_size
                {
                    return Err(invalid());
                }
                entries[i] = Some(Fingerprint {
                    device: stat.st_dev as u64,
                    inode: stat.st_ino as u64,
                    size: stat.st_size as u64,
                    digest: hash.finish().as_ref().to_vec(),
                });
            }
            Ok(entries)
        }
        pub(super) fn verify(&self) -> Result<(), CacheError> {
            if self.entries == Self::inspect(&self.dir, &self.names, self.owner)? {
                Ok(())
            } else {
                Err(invalid())
            }
        }
        // Call only before the main inode's process-scoped lock is taken.
        pub(super) fn pin_sidecars(&self) -> Result<Vec<Option<std::fs::File>>, CacheError> {
            self.names
                .iter()
                .skip(1)
                .zip(self.entries.iter().skip(1))
                .map(|(name, entry)| {
                    if entry.is_none() {
                        return Ok(None);
                    }
                    let fd = checked_open(
                        &self.dir,
                        name.as_str(),
                        OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::CLOEXEC,
                        Mode::empty(),
                        None,
                    )?;
                    Ok(Some(std::fs::File::from(fd)))
                })
                .collect()
        }
        fn bind_wal(
            &mut self,
            sidecars: &mut [Option<std::fs::File>],
        ) -> Result<std::fs::File, CacheError> {
            let mut flags = OFlags::RDWR | OFlags::NOFOLLOW | OFlags::NONBLOCK | OFlags::CLOEXEC;
            let create = self.entries[WAL].is_none();
            if create {
                flags |= OFlags::CREATE | OFlags::EXCL;
            }
            let file = std::fs::File::from(checked_open(
                &self.dir,
                self.names[WAL].as_str(),
                flags,
                Mode::RUSR | Mode::WUSR,
                None,
            )?);
            let stat = fs::fstat(&file).map_err(io_error)?;
            if let Some(expected) = &self.entries[WAL] {
                if stat.st_dev as u64 != expected.device || stat.st_ino as u64 != expected.inode {
                    return Err(invalid());
                }
            } else {
                self.entries[WAL] = Some(Fingerprint {
                    device: stat.st_dev as u64,
                    inode: stat.st_ino as u64,
                    size: 0,
                    digest: ring::digest::digest(&SHA256, b"").as_ref().to_vec(),
                });
                file.sync_all()?;
                fs::fsync(&self.dir).map_err(io_error)?;
                sidecars[WAL - 1] = Some(file.try_clone()?);
            }
            Ok(file)
        }
        // Never open or close a target descriptor after the main inode is locked.
        pub(super) fn verify_pinned(
            &self,
            main: &std::fs::File,
            sidecars: &[Option<std::fs::File>],
        ) -> Result<(), CacheError> {
            for (i, (name, expected)) in self.names.iter().zip(&self.entries).enumerate() {
                let stat = match fs::statat(&self.dir, name.as_str(), AtFlags::SYMLINK_NOFOLLOW) {
                    Ok(stat) => Some(stat),
                    Err(rustix::io::Errno::NOENT) => None,
                    Err(e) => return Err(io_error(e)),
                };
                let Some(expected) = expected else {
                    if stat.is_some() {
                        return Err(invalid());
                    }
                    continue;
                };
                let stat = stat.ok_or_else(invalid)?;
                let file = if i == 0 {
                    main
                } else {
                    sidecars[i - 1].as_ref().ok_or_else(invalid)?
                };
                let opened = fs::fstat(file).map_err(io_error)?;
                if FileType::from_raw_mode(stat.st_mode) != FileType::RegularFile
                    || stat.st_uid != rustix::process::geteuid().as_raw()
                    || stat.st_nlink != 1
                    || (i != 0 && stat.st_mode & 0o777 != 0o600)
                    || stat.st_dev as u64 != expected.device
                    || stat.st_ino as u64 != expected.inode
                    || stat.st_size < 0
                    || stat.st_size as u64 != expected.size
                    || opened.st_dev != stat.st_dev
                    || opened.st_ino != stat.st_ino
                    || opened.st_size != stat.st_size
                {
                    return Err(invalid());
                }
                let mut hash = Context::new(&SHA256);
                let mut buffer = [0u8; 16384];
                let mut offset = 0u64;
                loop {
                    let n = file.read_at(&mut buffer, offset)?;
                    if n == 0 {
                        break;
                    }
                    hash.update(&buffer[..n]);
                    offset += n as u64;
                }
                let after = fs::statat(&self.dir, name.as_str(), AtFlags::SYMLINK_NOFOLLOW)
                    .map_err(io_error)?;
                let held_after = fs::fstat(file).map_err(io_error)?;
                if offset != expected.size
                    || hash.finish().as_ref() != expected.digest
                    || after.st_dev != stat.st_dev
                    || after.st_ino != stat.st_ino
                    || after.st_size != stat.st_size
                    || held_after.st_dev != stat.st_dev
                    || held_after.st_ino != stat.st_ino
                    || held_after.st_size != stat.st_size
                {
                    return Err(invalid());
                }
            }
            Ok(())
        }
        /// Read a fingerprinted entry into memory, verifying its bytes.
        fn read_verified(&self, index: usize) -> Result<Vec<u8>, CacheError> {
            let expected = self.entries[index].as_ref().ok_or_else(invalid)?;
            if expected.size > COPY_LIMIT {
                return Err(invalid());
            }
            let fd = checked_open(
                &self.dir,
                self.names[index].as_str(),
                OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::CLOEXEC,
                Mode::empty(),
                if index == 0 { self.owner } else { None },
            )?;
            let mut bytes = Vec::new();
            std::fs::File::from(fd)
                .take(COPY_LIMIT + 1)
                .read_to_end(&mut bytes)?;
            if bytes.len() as u64 != expected.size
                || ring::digest::digest(&SHA256, &bytes).as_ref() != expected.digest
            {
                return Err(invalid());
            }
            Ok(bytes)
        }
        /// Read `(application_id, user_version)` without mutating any file.
        ///
        /// A non-empty WAL is replayed from an in-memory snapshot, never from disk
        /// staging, so plaintext cache pages never leave the owner root.
        fn probe_identity(&self) -> Result<(i64, i64), CacheError> {
            let main = self.read_verified(0)?;
            if main.len() < 100 || &main[..16] != b"SQLite format 3\0" || main[18..20] != [2, 2] {
                return Err(invalid());
            }
            if self.entries[WAL].as_ref().is_none_or(|wal| wal.size == 0) {
                let field = |at: usize| -> Result<i64, CacheError> {
                    Ok(i64::from(u32::from_be_bytes(
                        main[at..at + 4].try_into().map_err(|_| invalid())?,
                    )))
                };
                return Ok((field(68)?, field(60)?));
            }
            let wal = self.read_verified(WAL)?;
            let opts = SqliteOptions {
                require_jsonb: false,
                enable_foreign_keys: false,
                ..SqliteOptions::read_only_default()
            };
            let snapshot = Database::open_memory_readonly_snapshot(
                main,
                Some(wal),
                &opts,
                CancellationToken::new(),
            )
            .map_err(foreign)?;
            app_version(snapshot.connection()).map_err(|_| invalid())
        }
    }

    /// An exclusively admitted cache database bound to validated descriptors.
    pub(in crate::cache) struct Admitted {
        // Declaration order is drop order: close the engine before its descriptors,
        // and release the reservation last.
        db: Database,
        io: Arc<BoundIo>,
        _coordination: LockFile,
        _main_lock: LockFile,
        _main_file: std::fs::File,
        _sidecars: Vec<Option<std::fs::File>>,
        _inspection: Inspection,
        _reservation: Reservation,
    }
    impl Admitted {
        pub(in crate::cache) fn connection_mut(&mut self) -> &mut Connection {
            self.db.connection_mut()
        }
        /// Finish an interrupted scrub or WAL finalization before serving callers.
        pub(in crate::cache) fn recover(&mut self) -> Result<(), CacheError> {
            scrub::recover(self.db.connection_mut(), &self.io)
        }
    }
    fn verify_root(root: &Path, dir: &OwnedFd) -> Result<(), CacheError> {
        let held = fs::fstat(dir).map_err(io_error)?;
        let current =
            fs::statat(rustix::fs::CWD, root, AtFlags::SYMLINK_NOFOLLOW).map_err(io_error)?;
        if FileType::from_raw_mode(current.st_mode) != FileType::Directory
            || current.st_dev != held.st_dev
            || current.st_ino != held.st_ino
            || current.st_uid != rustix::process::geteuid().as_raw()
            || current.st_mode & 0o777 != 0o700
        {
            return Err(invalid());
        }
        Ok(())
    }
    pub(in crate::cache) fn app_version(db: &Connection) -> Result<(i64, i64), SqlitexError> {
        Ok((
            db.pragma_query_value(None, "application_id", |r| r.get(0))?,
            db.pragma_query_value(None, "user_version", |r| r.get(0))?,
        ))
    }
    /// Verify identity, canonical keys, and the scrub and policy tables.
    fn validate_locked(conn: &Connection, expected: (i64, i64)) -> Result<(), CacheError> {
        if app_version(conn).map_err(foreign)? != expected {
            return Err(invalid());
        }
        scrub::pending(conn).map_err(|error| match error {
            CacheError::Sqlite(error) => foreign(error),
            other => other,
        })?;
        conn.query_row(
            "SELECT ttl_seconds,max_bytes,sequence FROM cache_policy WHERE id=1",
            (),
            |r| {
                Ok((
                    r.get::<_, i64>(0)?,
                    r.get::<_, i64>(1)?,
                    r.get::<_, i64>(2)?,
                ))
            },
        )
        .map_err(foreign)?;
        super::nfc::validate(conn).map_err(|error| match error {
            CacheError::Sqlite(error) => foreign(error),
            other => other,
        })
    }
    fn engine_options() -> SqliteOptions {
        SqliteOptions {
            enable_wal: true,
            enable_foreign_keys: false,
            busy_timeout: Duration::from_secs(5),
            wait_for_locks: true,
            require_jsonb: false,
            nofollow: true,
            max_supported_version: None,
            after_open: None,
            multiprocess_wal: false,
            enable_vacuum: true,
            enable_attach: false,
            ..SqliteOptions::default()
        }
    }
    pub(in crate::cache) fn open(
        root: &Path,
        path: &Path,
        expected: Option<(u64, u64)>,
        existing_only: bool,
        expected_root: Option<noko_fsafe::Identity>,
    ) -> Result<Admitted, CacheError> {
        let pinned = noko_fsafe::Root::open(root, true, None).map_err(|_| invalid())?;
        if expected_root.is_some_and(|identity| identity != pinned.identity()) {
            return Err(invalid());
        }
        let dir = fs::open(
            root,
            OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC,
            Mode::empty(),
        )
        .map_err(io_error)?;
        let root_stat = fs::fstat(&dir).map_err(io_error)?;
        if root_stat.st_uid != rustix::process::geteuid().as_raw()
            || root_stat.st_mode & 0o777 != 0o700
            || root_stat.st_dev as u64 != pinned.identity().dev
            || root_stat.st_ino as u64 != pinned.identity().ino
        {
            return Err(invalid());
        }
        // Never seed a new authority beside an unmerged legacy binding store.
        // An operator must explicitly migrate or archive it first.
        if expected_root.is_some() {
            for name in [
                "media-bindings.sqlite",
                "media-bindings.sqlite-journal",
                "media-bindings.sqlite-wal",
                "media-bindings.sqlite-shm",
            ] {
                match fs::statat(&dir, name, AtFlags::SYMLINK_NOFOLLOW) {
                    Err(rustix::io::Errno::NOENT) => {}
                    _ => return Err(invalid()),
                }
            }
        }
        let coordination_fd = checked_open(
            &dir,
            ".cache-open.lock",
            OFlags::CREATE | OFlags::RDWR | OFlags::NOFOLLOW | OFlags::CLOEXEC,
            Mode::RUSR | Mode::WUSR,
            None,
        )?;
        let held_lock_stat = fs::fstat(&coordination_fd).map_err(io_error)?;
        let coordination = LockFile::from_file(std::fs::File::from(coordination_fd));
        let lock_stat =
            fs::statat(&dir, ".cache-open.lock", AtFlags::SYMLINK_NOFOLLOW).map_err(io_error)?;
        if held_lock_stat.st_dev != lock_stat.st_dev
            || held_lock_stat.st_ino != lock_stat.st_ino
            || FileType::from_raw_mode(lock_stat.st_mode) != FileType::RegularFile
            || lock_stat.st_uid != rustix::process::geteuid().as_raw()
            || lock_stat.st_nlink != 1
            || lock_stat.st_mode & 0o777 != 0o600
        {
            return Err(invalid());
        }
        if !coordination
            .try_lock(LockMode::Exclusive)
            .map_err(|_| invalid())?
        {
            return Err(CacheError::Busy);
        }
        let leaf = path
            .file_name()
            .and_then(|s| s.to_str())
            .ok_or_else(invalid)?;
        let names = Inspection::names(leaf);
        let seed = if !existing_only {
            match fs::statat(&dir, leaf, AtFlags::SYMLINK_NOFOLLOW) {
                Ok(_) => None,
                Err(rustix::io::Errno::NOENT) => {
                    for sidecar in &names[1..] {
                        match fs::statat(&dir, sidecar, AtFlags::SYMLINK_NOFOLLOW) {
                            Ok(_) => return Err(invalid()),
                            Err(rustix::io::Errno::NOENT) => {}
                            Err(e) => return Err(io_error(e)),
                        }
                    }
                    super::seed::publish(root, &pinned, &dir, leaf)?
                }
                Err(e) => return Err(io_error(e)),
            }
        } else {
            None
        };
        let (reservation, seed_file) = match seed {
            Some(seed) => (seed.reservation, Some(seed.file)),
            None => (Reservation::acquire(&dir, leaf)?, None),
        };
        let fd = checked_open(
            &dir,
            leaf,
            OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::CLOEXEC,
            Mode::empty(),
            Some(reservation.identity()),
        )?;
        let stat = fs::fstat(&fd).map_err(io_error)?;
        if (stat.st_dev as u64, stat.st_ino as u64) != reservation.identity()
            || expected
                .is_some_and(|(dev, ino)| stat.st_dev as u64 != dev || stat.st_ino as u64 != ino)
        {
            return Err(invalid());
        }
        drop(seed_file);
        let main_file = std::fs::File::from(fd);
        let main_lock = LockFile::from_file(main_file.try_clone()?);
        if !main_lock
            .try_lock(LockMode::Exclusive)
            .map_err(|_| invalid())?
        {
            return Err(CacheError::Busy);
        }
        let entries = Inspection::inspect(&dir, &names, Some(reservation.identity()))?;
        if entries[0].as_ref().is_none_or(|e| {
            e.device != stat.st_dev as u64 || e.inode != stat.st_ino as u64 || e.size < 100
        }) || FORBIDDEN.iter().any(|i| entries[*i].is_some())
        {
            return Err(invalid());
        }
        let mut inspection = Inspection {
            dir,
            names,
            entries,
            owner: Some(reservation.identity()),
        };
        let (app, generation) = inspection.probe_identity()?;
        if app != APPLICATION_ID || generation != 2 {
            return Err(invalid());
        }
        inspection.verify()?;
        #[cfg(target_os = "macos")]
        main_lock.unlock().map_err(|_| invalid())?;
        // The root lock and original leaf descriptor remain held across the handoff.
        inspection.verify()?;
        let mut sidecars = inspection.pin_sidecars()?;
        inspection.verify_pinned(&main_file, &sidecars)?;
        verify_root(root, &inspection.dir)?;
        let main = std::fs::File::from(checked_open(
            &inspection.dir,
            leaf,
            OFlags::RDWR | OFlags::NOFOLLOW | OFlags::NONBLOCK | OFlags::CLOEXEC,
            Mode::empty(),
            inspection.owner,
        )?);
        lock_main(&main)?;
        let wal = inspection.bind_wal(&mut sidecars)?;
        inspection.verify_pinned(&main_file, &sidecars)?;
        let io = BoundIo::new(
            root.to_owned(),
            inspection.dir.try_clone()?,
            (inspection.names[0].clone(), main),
            (inspection.names[WAL].clone(), wal),
            &reservation,
        )?;
        let mut db = Database::open_with_io(
            io.clone(),
            io.logical_path(),
            OpenMode::ReadWriteExisting,
            &engine_options(),
            CancellationToken::new(),
        )
        .map_err(foreign)?;
        if !io.main_opened() {
            // The engine reused another live instance instead of these descriptors.
            return Err(CacheError::Busy);
        }
        let conn = db.connection_mut();
        conn.execute_batch("PRAGMA temp_store = MEMORY")?;
        conn.execute_batch("BEGIN IMMEDIATE").map_err(foreign)?;
        let validated = validate_locked(conn, (app, generation));
        let verified = inspection
            .verify_pinned(&main_file, &sidecars)
            .and_then(|()| verify_root(root, &inspection.dir));
        validated?;
        verified?;
        #[cfg(test)]
        AFTER_LOCKED_REVALIDATION.with(|hook| {
            if let Some(callback) = hook.borrow_mut().take() {
                callback();
            }
        });
        inspection.verify_pinned(&main_file, &sidecars)?;
        verify_root(root, &inspection.dir)?;
        if stat.st_mode & 0o777 != 0o600 {
            use std::os::unix::fs::PermissionsExt;
            main_file.set_permissions(std::fs::Permissions::from_mode(0o600))?;
        }
        conn.execute_batch("ROLLBACK")?;
        Ok(Admitted {
            db,
            io,
            _coordination: coordination,
            _main_lock: main_lock,
            _main_file: main_file,
            _sidecars: sidecars,
            _inspection: inspection,
            _reservation: reservation,
        })
    }
}
#[cfg(all(test, unix))]
#[path = "admission/tests.rs"]
mod tests;

/// Admit the cache, finish interrupted scrubbing, run one immediate transaction,
/// then physically erase any payloads it deleted and leave the WAL empty.
#[cfg(unix)]
pub(super) fn execute<T>(
    root: &std::path::Path,
    path: &std::path::Path,
    expected: Option<(u64, u64)>,
    existing_only: bool,
    expected_root: Option<noko_fsafe::Identity>,
    operation: impl FnOnce(&noko_sqlitex::turso::Txn<'_>) -> Result<T, super::CacheError>,
) -> Result<T, super::CacheError> {
    use noko_sqlitex::turso::TransactionBehavior;
    let root = if path.is_absolute() {
        path.parent().ok_or(super::CacheError::ForeignDatabase)?
    } else {
        root
    };
    let mut admitted = unix::open(root, path, expected, existing_only, expected_root)?;
    admitted.recover()?;
    let result = {
        let tx = admitted
            .connection_mut()
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        if unix::app_version(tx.connection())? != (super::APPLICATION_ID, 2) {
            return Err(super::CacheError::ForeignDatabase);
        }
        let result = operation(&tx)?;
        tx.commit()?;
        result
    };
    super::scrub::reach(super::scrub::Point::AfterCommit);
    // Scrub deleted payloads, or fold the committed frames into the main file so
    // every successful operation leaves an empty WAL behind.
    admitted.recover()?;
    Ok(result)
}

#[cfg(not(unix))]
pub(super) fn execute<T>(
    _root: &std::path::Path,
    _path: &std::path::Path,
    _expected: Option<(u64, u64)>,
    _existing_only: bool,
    _expected_root: Option<noko_fsafe::Identity>,
    _operation: impl FnOnce(&noko_sqlitex::turso::Txn<'_>) -> Result<T, super::CacheError>,
) -> Result<T, super::CacheError> {
    Err(super::CacheError::Invalid("cache admission unsupported"))
}
