//! Non-mutating admission for existing cache databases.
#[cfg(unix)]
#[path = "admission/seed.rs"]
mod seed;
#[cfg(unix)]
mod unix {
    use super::super::{
        APPLICATION_ID, CacheError,
        bound_vfs::{BoundConnection, CacheVfsRuntime, Reservation, checked_open, lock_main},
    };
    use noko_flock::{LockFile, LockMode};
    use ring::digest::{Context, SHA256};
    use ring::rand::{SecureRandom, SystemRandom};
    use rusqlite::{Connection, OpenFlags};
    use rustix::fs::{self, AtFlags, FileType, Mode, OFlags};
    use std::io::{Read, Write};
    use std::os::fd::OwnedFd;
    use std::os::unix::fs::FileExt;
    use std::path::{Path, PathBuf};

    const COPY_LIMIT: u64 = 256 * 1024 * 1024;
    /// Position of the `-shm` wal-index in [`Inspection::names`].
    const SHM_INDEX: usize = 2;
    #[cfg(test)]
    thread_local! {
        static AFTER_LOCKED_REVALIDATION: std::cell::RefCell<Option<Box<dyn FnOnce()>>> =
            std::cell::RefCell::new(None);
    }
    fn invalid() -> CacheError {
        CacheError::ForeignDatabase
    }
    fn io_error(e: rustix::io::Errno) -> CacheError {
        CacheError::Io(e.into())
    }

    #[derive(Clone, PartialEq, Eq)]
    struct Fingerprint {
        device: u64,
        inode: u64,
        size: u64,
        digest: Vec<u8>,
    }
    struct Inspection {
        dir: OwnedFd,
        names: [String; 4],
        entries: [Option<Fingerprint>; 4],
        owner: Option<(u64, u64)>,
    }
    impl Inspection {
        fn inspect(
            dir: &OwnedFd,
            names: &[String; 4],
            owner: Option<(u64, u64)>,
        ) -> Result<[Option<Fingerprint>; 4], CacheError> {
            let mut entries = [None, None, None, None];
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
                    || (i != SHM_INDEX && opened.st_size != stat.st_size)
                {
                    return Err(invalid());
                }
                if i == SHM_INDEX {
                    // The wal-index is shared memory rewritten in place by every
                    // live connection and rebuilt from the WAL on open. Pin its
                    // identity (device, inode, regular-file mode), not its bytes.
                    entries[i] = Some(Fingerprint {
                        device: stat.st_dev as u64,
                        inode: stat.st_ino as u64,
                        size: 0,
                        digest: Vec::new(),
                    });
                    continue;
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
        fn verify(&self) -> Result<(), CacheError> {
            if self.entries == Self::inspect(&self.dir, &self.names, self.owner)? {
                Ok(())
            } else {
                Err(invalid())
            }
        }
        // Call only before SQLite acquires POSIX locks on the target.
        fn pin_sidecars(&self) -> Result<Vec<Option<std::fs::File>>, CacheError> {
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
        fn bind_wal_sidecar(
            &mut self,
            index: usize,
            sidecars: &mut [Option<std::fs::File>],
        ) -> Result<std::fs::File, CacheError> {
            let mut flags = OFlags::RDWR | OFlags::NOFOLLOW | OFlags::NONBLOCK | OFlags::CLOEXEC;
            let create = self.entries[index].is_none();
            if create {
                flags |= OFlags::CREATE | OFlags::EXCL;
            }
            let file = std::fs::File::from(checked_open(
                &self.dir,
                self.names[index].as_str(),
                flags,
                Mode::RUSR | Mode::WUSR,
                None,
            )?);
            let stat = fs::fstat(&file).map_err(io_error)?;
            if let Some(expected) = &self.entries[index] {
                if stat.st_dev as u64 != expected.device || stat.st_ino as u64 != expected.inode {
                    return Err(invalid());
                }
            } else {
                self.entries[index] = Some(Fingerprint {
                    device: stat.st_dev as u64,
                    inode: stat.st_ino as u64,
                    size: 0,
                    digest: if index == SHM_INDEX {
                        Vec::new()
                    } else {
                        ring::digest::digest(&SHA256, b"").as_ref().to_vec()
                    },
                });
                file.sync_all()?;
                fs::fsync(&self.dir).map_err(io_error)?;
                sidecars[index - 1] = Some(file.try_clone()?);
            }
            Ok(file)
        }
        // Never open or close a target descriptor while SQLite holds POSIX locks.
        fn verify_pinned(
            &self,
            main: &std::fs::File,
            sidecars: &[Option<std::fs::File>],
            journal_may_change: bool,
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
                    || (!(i == SHM_INDEX || (journal_may_change && i == 3))
                        && stat.st_size as u64 != expected.size)
                    || opened.st_dev != stat.st_dev
                    || opened.st_ino != stat.st_ino
                    || (i != SHM_INDEX && opened.st_size != stat.st_size)
                {
                    return Err(invalid());
                }
                if i == SHM_INDEX || (journal_may_change && i == 3) {
                    continue;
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
    }
    struct Stage {
        dir: PathBuf,
        main: PathBuf,
    }
    impl Drop for Stage {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.dir);
        }
    }
    impl Stage {
        fn new(inspection: &Inspection) -> Result<Self, CacheError> {
            let total = inspection
                .entries
                .iter()
                .flatten()
                .try_fold(0u64, |sum, e| sum.checked_add(e.size))
                .ok_or_else(invalid)?;
            if total > COPY_LIMIT {
                return Err(invalid());
            }
            let mut random = [0u8; 16];
            SystemRandom::new()
                .fill(&mut random)
                .map_err(|_| invalid())?;
            let name = random
                .iter()
                .map(|b| format!("{b:02x}"))
                .collect::<String>();
            let dir = Path::new("/tmp")
                .canonicalize()?
                .join(format!("noko-cache-probe-{name}"));
            fs::mkdir(&dir, Mode::from_raw_mode(0o700)).map_err(io_error)?;
            let stage = Self {
                main: dir.join(&inspection.names[0]),
                dir,
            };
            for (i, name) in inspection.names.iter().enumerate() {
                if i == SHM_INDEX {
                    continue;
                }
                let Some(expected) = &inspection.entries[i] else {
                    continue;
                };
                let fd = checked_open(
                    &inspection.dir,
                    name.as_str(),
                    OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::CLOEXEC,
                    Mode::empty(),
                    if i == 0 { inspection.owner } else { None },
                )?;
                let stat = fs::fstat(&fd).map_err(io_error)?;
                if stat.st_dev as u64 != expected.device
                    || stat.st_ino as u64 != expected.inode
                    || stat.st_size as u64 != expected.size
                {
                    return Err(invalid());
                }
                let output = fs::open(
                    stage.dir.join(name),
                    OFlags::WRONLY
                        | OFlags::CREATE
                        | OFlags::EXCL
                        | OFlags::NOFOLLOW
                        | OFlags::CLOEXEC,
                    Mode::from_raw_mode(0o600),
                )
                .map_err(io_error)?;
                let mut input = std::fs::File::from(fd);
                let mut output = std::fs::File::from(output);
                let mut hash = Context::new(&SHA256);
                let mut buffer = [0u8; 16384];
                let mut size = 0u64;
                loop {
                    let n = input.read(&mut buffer)?;
                    if n == 0 {
                        break;
                    }
                    output.write_all(&buffer[..n])?;
                    hash.update(&buffer[..n]);
                    size += n as u64;
                    if size > COPY_LIMIT {
                        return Err(invalid());
                    }
                }
                if size != expected.size || hash.finish().as_ref() != expected.digest {
                    return Err(invalid());
                }
            }
            inspection.verify()?;
            Ok(stage)
        }
    }
    pub(in crate::cache) struct Admitted {
        db: BoundConnection,
        pub(super) generation: i64,
        _coordination: LockFile,
        _main_lock: LockFile,
        _main_file: std::fs::File,
        _sidecars: Vec<Option<std::fs::File>>,
        _inspection: Inspection,
        _reservation: Reservation,
    }
    impl Admitted {
        pub(super) fn connection_mut(&mut self) -> &mut Connection {
            &mut self.db.db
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
    fn app_version(db: &Connection) -> Result<(i64, i64), CacheError> {
        Ok((
            db.pragma_query_value(None, "application_id", |r| r.get(0))?,
            db.pragma_query_value(None, "user_version", |r| r.get(0))?,
        ))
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
        let names = [
            leaf.to_owned(),
            format!("{leaf}-wal"),
            format!("{leaf}-shm"),
            format!("{leaf}-journal"),
        ];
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
        }) {
            return Err(invalid());
        }
        let mut inspection = Inspection {
            dir,
            names,
            entries,
            owner: Some(reservation.identity()),
        };
        let needs_copy = [1, 3]
            .iter()
            .any(|i| inspection.entries[*i].as_ref().is_some_and(|e| e.size > 0));
        let stage = if needs_copy {
            Some(Stage::new(&inspection)?)
        } else {
            None
        };
        let (app, generation) = if let Some(stage) = &stage {
            let staged_journal = stage.dir.join(&inspection.names[3]);
            let journal_before = std::fs::read(&staged_journal).ok();
            let probe = Connection::open_with_flags(
                &stage.main,
                OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NOFOLLOW,
            )
            .map_err(|_| invalid())?;
            let identity = app_version(&probe).map_err(|_| invalid())?;
            drop(probe);
            if journal_before != std::fs::read(&staged_journal).ok() {
                return Err(invalid());
            }
            identity
        } else {
            let mut header = [0u8; 100];
            main_file.read_exact_at(&mut header, 0)?;
            if &header[..16] != b"SQLite format 3\0" {
                return Err(invalid());
            }
            (
                i64::from(u32::from_be_bytes(
                    header[68..72].try_into().map_err(|_| invalid())?,
                )),
                i64::from(u32::from_be_bytes(
                    header[60..64].try_into().map_err(|_| invalid())?,
                )),
            )
        };
        drop(stage);
        if app != APPLICATION_ID || !(0..=2).contains(&generation) {
            return Err(invalid());
        }
        inspection.verify()?;
        #[cfg(target_os = "macos")]
        main_lock.unlock().map_err(|_| invalid())?;
        // The root lock and original leaf descriptor remain held across the handoff.
        inspection.verify()?;
        let mut sidecars = inspection.pin_sidecars()?;
        inspection.verify_pinned(&main_file, &sidecars, false)?;
        verify_root(root, &inspection.dir)?;
        let main = std::fs::File::from(checked_open(
            &inspection.dir,
            leaf,
            OFlags::RDWR | OFlags::NOFOLLOW | OFlags::NONBLOCK | OFlags::CLOEXEC,
            Mode::empty(),
            inspection.owner,
        )?);
        lock_main(&main)?;
        let journal = inspection.bind_wal_sidecar(3, &mut sidecars)?;
        let mut header_mode = [0u8; 2];
        main_file.read_exact_at(&mut header_mode, 18)?;
        let wal = if header_mode == [2, 2] || inspection.entries[1].is_some() {
            Some(inspection.bind_wal_sidecar(1, &mut sidecars)?)
        } else {
            None
        };
        inspection.verify_pinned(&main_file, &sidecars, false)?;
        let mut db = CacheVfsRuntime::get()?.open(
            root.to_owned(),
            inspection.dir.try_clone()?,
            [
                inspection.names[0].clone(),
                inspection.names[3].clone(),
                inspection.names[1].clone(),
            ],
            [Some(main), Some(journal), wal],
            &reservation,
        )?;
        let conn = &mut db.db;
        conn.execute_batch("BEGIN IMMEDIATE")?;
        let check = app_version(conn);
        let verified = inspection
            .verify_pinned(&main_file, &sidecars, true)
            .and_then(|()| verify_root(root, &inspection.dir));
        if check? != (app, generation) || verified.is_err() {
            return Err(invalid());
        }
        #[cfg(test)]
        AFTER_LOCKED_REVALIDATION.with(|hook| {
            if let Some(callback) = hook.borrow_mut().take() {
                callback();
            }
        });
        inspection.verify_pinned(&main_file, &sidecars, true)?;
        verify_root(root, &inspection.dir)?;
        if stat.st_mode & 0o777 != 0o600 {
            use std::os::unix::fs::PermissionsExt;
            main_file.set_permissions(std::fs::Permissions::from_mode(0o600))?;
        }
        conn.execute_batch("ROLLBACK")?;
        let mode: String = conn.query_row("PRAGMA journal_mode = DELETE", [], |r| r.get(0))?;
        if !mode.eq_ignore_ascii_case("delete") {
            return Err(invalid());
        }
        conn.pragma_update(None, "secure_delete", "ON")?;
        conn.pragma_update(None, "auto_vacuum", "FULL")?;
        Ok(Admitted {
            db,
            generation,
            _coordination: coordination,
            _main_lock: main_lock,
            _main_file: main_file,
            _sidecars: sidecars,
            _inspection: inspection,
            _reservation: reservation,
        })
    }
    #[cfg(test)]
    mod tests {
        use super::*;

        #[test]
        fn locked_contender_child() {
            check_contender(false);
        }

        #[test]
        fn unlocked_contender_child() {
            check_contender(true);
        }

        fn check_contender(expect_available: bool) {
            let root = std::env::current_dir().unwrap();
            let path = root.join("locked.cache.sqlite");
            if !path.is_file() {
                return;
            }
            let lock = LockFile::open(&root.join(".cache-open.lock")).unwrap();
            let acquired = lock.try_lock(LockMode::Exclusive).unwrap();
            assert_eq!(acquired, expect_available, "coordination lock");
            if acquired {
                lock.unlock().unwrap();
            }
            let db = Connection::open(path).unwrap();
            db.busy_timeout(std::time::Duration::ZERO).unwrap();
            let result = db.execute_batch("BEGIN IMMEDIATE");
            if expect_available {
                result.unwrap();
                db.execute_batch("ROLLBACK").unwrap();
            } else {
                assert!(
                    matches!(
                        result,
                        Err(rusqlite::Error::SqliteFailure(
                            rusqlite::ffi::Error {
                                code: rusqlite::ErrorCode::DatabaseBusy
                                    | rusqlite::ErrorCode::DatabaseLocked,
                                ..
                            },
                            _
                        ))
                    ),
                    "writer result: {result:?}"
                );
            }
            println!("checked cache lock state");
        }

        fn run_contender(root: &Path, available: bool) {
            let fixture = if available {
                "cache::admission::unix::tests::unlocked_contender_child"
            } else {
                "cache::admission::unix::tests::locked_contender_child"
            };
            let output = std::process::Command::new(std::env::current_exe().unwrap())
                .args(["--exact", fixture, "--nocapture"])
                .current_dir(root)
                .output()
                .unwrap();
            assert!(
                output.status.success(),
                "child: {} {}",
                String::from_utf8_lossy(&output.stdout),
                String::from_utf8_lossy(&output.stderr)
            );
            assert!(String::from_utf8_lossy(&output.stdout).contains("checked cache lock state"));
        }

        #[test]
        fn production_locked_revalidation_excludes_both_contenders() {
            use std::os::unix::fs::PermissionsExt;
            let tmp = tempfile::tempdir().unwrap();
            std::fs::set_permissions(tmp.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
            let store = crate::cache::CacheStore::new(tmp.path());
            let entry = crate::cache::CachePut {
                key: "a".into(),
                fetched_at: "2023-11-14T22:13:20.000Z".into(),
                payload: serde_json::json!({"v": 1}),
                protect_from_eviction: false,
            };
            store
                .put(
                    "locked",
                    "scope",
                    std::slice::from_ref(&entry),
                    1_700_000_000_000,
                )
                .unwrap();
            let called = std::rc::Rc::new(std::cell::Cell::new(false));
            AFTER_LOCKED_REVALIDATION.with(|hook| {
                let root = tmp.path().to_owned();
                let called = called.clone();
                *hook.borrow_mut() = Some(Box::new(move || {
                    called.set(true);
                    run_contender(&root, false);
                }));
            });
            store
                .put("locked", "scope", &[entry], 1_700_000_000_000)
                .unwrap();
            assert!(called.get(), "locked revalidation hook must run");
            run_contender(tmp.path(), true);
        }

        #[test]
        fn wal_transition_refuses_a_sidecar_replaced_after_locked_revalidation() {
            use crate::cache::{CachePut, CacheStore};
            use std::os::unix::fs::PermissionsExt;
            let temp = tempfile::tempdir().unwrap();
            let root = temp.path().canonicalize().unwrap();
            std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700)).unwrap();
            let store = CacheStore::new(&root);
            let entry = CachePut {
                key: "before".into(),
                fetched_at: "2023-11-14T22:13:20.000Z".into(),
                payload: serde_json::json!({"value": 1}),
                protect_from_eviction: false,
            };
            store
                .put("bound", "scope", &[entry], 1_700_000_000_000)
                .unwrap();
            let main = root.join("bound.cache.sqlite");
            let db = Connection::open(&main).unwrap();
            let mode: String = db
                .query_row("PRAGMA journal_mode=WAL", [], |r| r.get(0))
                .unwrap();
            assert_eq!(mode, "wal");
            drop(db);

            let wal = root.join("bound.cache.sqlite-wal");
            let saved = root.join("original-wal");
            std::fs::set_permissions(&main, std::fs::Permissions::from_mode(0o644)).unwrap();
            let before = std::fs::read(&main).unwrap();
            let marker = b"synthetic replacement";
            AFTER_LOCKED_REVALIDATION.with(|hook| {
                let wal = wal.clone();
                let saved = saved.clone();
                *hook.borrow_mut() = Some(Box::new(move || {
                    std::fs::rename(&wal, &saved).unwrap();
                    std::fs::write(wal, marker).unwrap();
                }));
            });
            let replacement = CachePut {
                key: "after".into(),
                fetched_at: "2023-11-14T22:13:20.000Z".into(),
                payload: serde_json::json!({"value": 2}),
                protect_from_eviction: false,
            };
            let result = store.put("bound", "scope", &[replacement], 1_700_000_000_000);
            assert!(result.is_err());
            AFTER_LOCKED_REVALIDATION.with(|hook| assert!(hook.borrow_mut().take().is_none()));
            assert_eq!(std::fs::read(&wal).unwrap(), marker);
            assert_eq!(std::fs::read(&main).unwrap(), before);
            assert_eq!(
                std::fs::metadata(&main).unwrap().permissions().mode() & 0o777,
                0o644
            );
        }

        #[test]
        fn locked_revalidation_rejects_path_and_sidecar_drift() {
            for replace_main in [true, false] {
                let tmp = tempfile::tempdir().unwrap();
                let path = tmp.path().join("cache.sqlite");
                let replacement = tmp.path().join("replacement");
                let saved = tmp.path().join("saved");
                let conn = Connection::open(&path).unwrap();
                conn.execute_batch("CREATE TABLE entries (id INTEGER)")
                    .unwrap();
                drop(conn);
                std::fs::write(&replacement, b"foreign replacement").unwrap();
                let original = std::fs::read(&path).unwrap();
                let dir = fs::open(
                    tmp.path(),
                    OFlags::RDONLY | OFlags::DIRECTORY | OFlags::CLOEXEC,
                    Mode::empty(),
                )
                .unwrap();
                let names = [
                    "cache.sqlite".into(),
                    "cache.sqlite-wal".into(),
                    "cache.sqlite-shm".into(),
                    "cache.sqlite-journal".into(),
                ];
                let entries = Inspection::inspect(&dir, &names, None).unwrap();
                let inspection = Inspection {
                    dir,
                    names,
                    entries,
                    owner: None,
                };
                let main = std::fs::File::open(&path).unwrap();
                let sidecars = inspection.pin_sidecars().unwrap();
                let conn = Connection::open(&path).unwrap();
                conn.execute_batch("BEGIN IMMEDIATE").unwrap();
                inspection.verify_pinned(&main, &sidecars, false).unwrap();
                if replace_main {
                    std::fs::rename(&path, &saved).unwrap();
                    std::fs::rename(&replacement, &path).unwrap();
                } else {
                    std::fs::rename(&replacement, tmp.path().join("cache.sqlite-journal")).unwrap();
                }
                assert!(inspection.verify_pinned(&main, &sidecars, false).is_err());
                conn.execute_batch("ROLLBACK").unwrap();
                drop(conn);
                drop(sidecars);
                drop(main);
                assert_eq!(
                    std::fs::read(if replace_main { &saved } else { &path }).unwrap(),
                    original
                );
                assert_eq!(
                    std::fs::read(if replace_main {
                        path
                    } else {
                        tmp.path().join("cache.sqlite-journal")
                    })
                    .unwrap(),
                    b"foreign replacement"
                );
            }
        }
    }
    #[cfg(test)]
    mod shm_tests;
}
#[cfg(unix)]
use unix::open;

#[cfg(unix)]
pub(super) fn execute<T>(
    root: &std::path::Path,
    path: &std::path::Path,
    expected: Option<(u64, u64)>,
    existing_only: bool,
    expected_root: Option<noko_fsafe::Identity>,
    operation: impl FnOnce(&rusqlite::Transaction<'_>) -> Result<T, super::CacheError>,
) -> Result<T, super::CacheError> {
    use rusqlite::{TransactionBehavior, functions::FunctionFlags};
    let root = if path.is_absolute() {
        path.parent().ok_or(super::CacheError::ForeignDatabase)?
    } else {
        root
    };
    let mut admitted = open(root, path, expected, existing_only, expected_root)?;
    let generation = admitted.generation;
    let conn = admitted.connection_mut();
    conn.busy_timeout(std::time::Duration::from_secs(5))?;
    conn.create_scalar_function("cache_nfc", 1, FunctionFlags::SQLITE_DETERMINISTIC, |ctx| {
        Ok(super::nfc(ctx.get::<String>(0)?.as_str()))
    })?;
    let tx = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
    let app: i64 = tx.pragma_query_value(None, "application_id", |r| r.get(0))?;
    let version: i64 = tx.pragma_query_value(None, "user_version", |r| r.get(0))?;
    if !((app == super::APPLICATION_ID) || (app == 0 && generation == 0 && !existing_only))
        || version != generation
    {
        return Err(super::CacheError::ForeignDatabase);
    }
    tx.execute_batch("PRAGMA application_id=1380533064; PRAGMA user_version=2; CREATE TABLE IF NOT EXISTS cache_policy(id INTEGER PRIMARY KEY CHECK(id=1), ttl_seconds INTEGER NOT NULL, max_bytes INTEGER NOT NULL, sequence INTEGER NOT NULL); INSERT OR IGNORE INTO cache_policy VALUES(1,86400,268435456,0); CREATE TABLE IF NOT EXISTS cache_entries(scope TEXT NOT NULL,key TEXT NOT NULL,payload_json TEXT NOT NULL,fetched_ms INTEGER NOT NULL,revision TEXT NOT NULL,byte_count INTEGER NOT NULL,access_seq INTEGER NOT NULL,protected INTEGER NOT NULL DEFAULT 0,PRIMARY KEY(scope,key));")?;
    let has_protected = {
        let mut stmt = tx.prepare("PRAGMA table_info(cache_entries)")?;
        let cols = stmt
            .query_map([], |r| r.get::<_, String>(1))?
            .collect::<Result<Vec<_>, _>>()?;
        cols.iter().any(|c| c == "protected")
    };
    if !has_protected {
        tx.execute_batch(
            "ALTER TABLE cache_entries ADD COLUMN protected INTEGER NOT NULL DEFAULT 0",
        )?;
    }
    tx.execute_batch("CREATE INDEX IF NOT EXISTS cache_lru ON cache_entries(access_seq,scope,key); CREATE INDEX IF NOT EXISTS cache_expiry ON cache_entries(fetched_ms);")?;
    let ambiguous: bool = tx.query_row("SELECT EXISTS(SELECT 1 FROM cache_entries GROUP BY cache_nfc(scope),cache_nfc(key) HAVING count(*) > 1)", [], |row| row.get(0))?;
    if ambiguous {
        return Err(super::CacheError::Invalid("ambiguous canonical cache keys"));
    }
    let result = operation(&tx)?;
    tx.commit()?;
    Ok(result)
}

#[cfg(not(unix))]
pub(super) fn execute<T>(
    _root: &std::path::Path,
    _path: &std::path::Path,
    _expected: Option<(u64, u64)>,
    _existing_only: bool,
    _expected_root: Option<noko_fsafe::Identity>,
    _operation: impl FnOnce(&rusqlite::Transaction<'_>) -> Result<T, super::CacheError>,
) -> Result<T, super::CacheError> {
    Err(super::CacheError::Invalid("cache admission unsupported"))
}
