use crate::{Mapper, NoopTraceHook, PosixCommitOps, SyncTraceHook};
use noko_plugin_s3_core::{
    Backend, BackendError, BackendFuture, BackendKind, BucketName, ByteRange, Capability,
    DurabilityMode, EntityTag, GetObjectResult, LayoutPolicy, ListPage, ListRequest, ObjectKey,
    ObjectMetadata, PutObjectRequest, ReadConditions, WriteConditions,
};
use rustix::fs::{self, AtFlags, Mode, OFlags};
use std::{
    collections::HashMap,
    io::Read,
    sync::{
        Arc, Mutex, Weak,
        atomic::{AtomicBool, Ordering},
    },
};

/// Identity and modification stamp of an opened regular file.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct FileIdentity {
    pub dev: u64,
    pub ino: u64,
    pub size: u64,
    pub sec: i64,
    pub nsec: i64,
}
impl FileIdentity {
    fn from_metadata(metadata: &std::fs::Metadata) -> Self {
        use std::os::unix::fs::MetadataExt;
        Self {
            dev: metadata.dev(),
            ino: metadata.ino(),
            size: metadata.size(),
            sec: metadata.mtime(),
            nsec: metadata.mtime_nsec(),
        }
    }
}
/// A POSIX backend rooted at a pinned directory.
pub struct PosixBackend {
    pub(crate) mapper: Mapper,
    commit: PosixCommitOps,
    locks: Mutex<HashMap<String, Weak<tokio::sync::Mutex<()>>>>,
    closed: AtomicBool,
    max_object_bytes: u64,
}
impl PosixBackend {
    pub fn open(
        path: &std::path::Path,
        layout: LayoutPolicy,
        mode: DurabilityMode,
    ) -> Result<Self, BackendError> {
        Self::with_hook(path, layout, mode, Arc::new(NoopTraceHook))
    }
    pub fn with_hook(
        path: &std::path::Path,
        layout: LayoutPolicy,
        mode: DurabilityMode,
        hook: Arc<dyn SyncTraceHook>,
    ) -> Result<Self, BackendError> {
        let mapper = Mapper::open(path, layout)?;
        fs::flock(&mapper.root, fs::FlockOperation::NonBlockingLockExclusive)
            .map_err(|_| BackendError::Unavailable)?;
        crate::recovery::recover_tree(&mapper.root)?;
        Ok(Self {
            mapper,
            commit: PosixCommitOps::new(mode, hook),
            locks: Mutex::new(HashMap::new()),
            closed: AtomicBool::new(false),
            max_object_bytes: 1024 * 1024 * 1024,
        })
    }
    /// Set the maximum size of object bodies returned by this backend.
    pub fn with_max_object_bytes(mut self, limit: u64) -> Self {
        self.max_object_bytes = limit;
        self
    }
    fn check_open(&self) -> Result<(), BackendError> {
        if self.closed.load(Ordering::Acquire) {
            Err(BackendError::Unavailable)
        } else {
            Ok(())
        }
    }
    fn lock(
        &self,
        bucket: &BucketName,
        key: &ObjectKey,
    ) -> Result<Arc<tokio::sync::Mutex<()>>, BackendError> {
        let mut locks = self.locks.lock().map_err(|_| BackendError::Internal)?;
        locks.retain(|_, lock| lock.strong_count() > 0);
        let entry = locks
            .entry(format!("{}/{}", bucket.as_str(), key.as_str()))
            .or_default();
        if let Some(lock) = entry.upgrade() {
            return Ok(lock);
        }
        let lock = Arc::new(tokio::sync::Mutex::new(()));
        *entry = Arc::downgrade(&lock);
        Ok(lock)
    }
    fn open_regular(
        &self,
        bucket: &BucketName,
        key: &ObjectKey,
    ) -> Result<(std::fs::File, FileIdentity), BackendError> {
        let (parent, leaf) = self.mapper.parent(bucket, key, false)?;
        let fd = fs::openat(
            &parent,
            leaf.as_str(),
            OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::NONBLOCK | OFlags::CLOEXEC,
            Mode::empty(),
        )
        .map_err(|e| {
            if e == rustix::io::Errno::NOENT {
                BackendError::NoSuchKey
            } else {
                BackendError::AccessDenied
            }
        })?;
        let stat = fs::fstat(&fd).map_err(|_| BackendError::Internal)?;
        if fs::FileType::from_raw_mode(stat.st_mode) != fs::FileType::RegularFile {
            return Err(BackendError::AccessDenied);
        }
        let file = std::fs::File::from(fd);
        let before =
            FileIdentity::from_metadata(&file.metadata().map_err(|_| BackendError::Internal)?);
        Ok((file, before))
    }
    pub(crate) fn read(
        &self,
        bucket: &BucketName,
        key: &ObjectKey,
    ) -> Result<GetObjectResult, BackendError> {
        let (mut file, before) = self.open_regular(bucket, key)?;
        if before.size > self.max_object_bytes {
            return Err(BackendError::EntityTooLarge);
        }
        let mut body = Vec::new();
        (&mut file)
            .take(self.max_object_bytes.saturating_add(1))
            .read_to_end(&mut body)
            .map_err(|_| BackendError::Internal)?;
        if body.len() as u64 > self.max_object_bytes {
            return Err(BackendError::EntityTooLarge);
        }
        let after =
            FileIdentity::from_metadata(&file.metadata().map_err(|_| BackendError::Internal)?);
        if before != after || body.len() as u64 != after.size {
            return Err(BackendError::Unavailable);
        }
        let digest = ring::digest::digest(&ring::digest::SHA256, &body);
        let etag = digest
            .as_ref()
            .iter()
            .map(|b| format!("{b:02x}"))
            .collect::<String>();
        Ok(GetObjectResult {
            metadata: ObjectMetadata {
                key: key.clone(),
                size: body.len() as u64,
                etag: Some(EntityTag::parse(&etag)?),
                version: None,
            },
            body,
        })
    }
    fn head(&self, bucket: &BucketName, key: &ObjectKey) -> Result<ObjectMetadata, BackendError> {
        self.metadata(bucket, key, false)
    }

    pub(crate) fn listing_metadata(
        &self,
        bucket: &BucketName,
        key: &ObjectKey,
    ) -> Result<ObjectMetadata, BackendError> {
        self.metadata(bucket, key, true)
    }

    fn metadata(
        &self,
        bucket: &BucketName,
        key: &ObjectKey,
        bounded: bool,
    ) -> Result<ObjectMetadata, BackendError> {
        let (mut file, before) = self.open_regular(bucket, key)?;
        if bounded && before.size > self.max_object_bytes {
            return Err(BackendError::EntityTooLarge);
        }
        let mut digest = ring::digest::Context::new(&ring::digest::SHA256);
        let mut buffer = [0u8; 65536];
        let mut size = 0u64;
        loop {
            let allowed = if bounded {
                self.max_object_bytes
                    .saturating_add(1)
                    .saturating_sub(size)
                    .min(buffer.len() as u64) as usize
            } else {
                buffer.len()
            };
            if allowed == 0 {
                break;
            }
            let count = match file.read(&mut buffer[..allowed]) {
                Ok(count) => count,
                Err(error) if bounded && error.kind() == std::io::ErrorKind::Interrupted => {
                    continue;
                }
                Err(_) => return Err(BackendError::Internal),
            };
            if count == 0 {
                break;
            }
            size = size
                .checked_add(count as u64)
                .ok_or(BackendError::Unavailable)?;
            digest.update(&buffer[..count]);
        }
        if bounded && size > self.max_object_bytes {
            return Err(BackendError::EntityTooLarge);
        }
        let after =
            FileIdentity::from_metadata(&file.metadata().map_err(|_| BackendError::Internal)?);
        if before != after || size != after.size {
            return Err(BackendError::Unavailable);
        }
        let etag = digest
            .finish()
            .as_ref()
            .iter()
            .map(|b| format!("{b:02x}"))
            .collect::<String>();
        Ok(ObjectMetadata {
            key: key.clone(),
            size,
            etag: Some(EntityTag::parse(&etag)?),
            version: None,
        })
    }
    pub(crate) fn conditions(
        etag: Option<&EntityTag>,
        m: Option<&EntityTag>,
        n: Option<&EntityTag>,
    ) -> Result<(), BackendError> {
        if m.is_some_and(|tag| {
            if tag.as_str() == "*" {
                etag.is_none()
            } else {
                Some(tag) != etag
            }
        }) {
            return Err(BackendError::PreconditionFailed);
        }
        if n.is_some_and(|tag| {
            if tag.as_str() == "*" {
                etag.is_some()
            } else {
                Some(tag) == etag
            }
        }) {
            return Err(BackendError::PreconditionFailed);
        }
        Ok(())
    }
    pub(crate) fn write_conditions(
        &self,
        bucket: &BucketName,
        key: &ObjectKey,
        conditions: &WriteConditions,
    ) -> Result<(), BackendError> {
        let existing = match self.head(bucket, key) {
            Ok(value) => Some(value),
            Err(BackendError::NoSuchKey) => None,
            Err(e) => return Err(e),
        };
        Self::conditions(
            existing.as_ref().and_then(|v| v.etag.as_ref()),
            conditions.if_match.as_ref(),
            conditions.if_none_match.as_ref(),
        )
    }
}
impl Backend for PosixBackend {
    fn kind(&self) -> BackendKind {
        BackendKind::Posix
    }
    fn capabilities(&self) -> Vec<Capability> {
        vec![
            Capability::ConditionalReads,
            Capability::ConditionalWrites,
            Capability::RangeReads,
            Capability::DurabilityModes,
        ]
    }
    fn probe_ready(&self) -> BackendFuture<'_, ()> {
        Box::pin(async move { self.check_open() })
    }
    fn head_bucket<'a>(&'a self, bucket: &'a BucketName) -> BackendFuture<'a, ()> {
        Box::pin(async move {
            self.check_open()?;
            self.mapper.bucket(bucket).map(|_| ())
        })
    }
    fn list_objects_v2<'a>(&'a self, request: &'a ListRequest) -> BackendFuture<'a, ListPage> {
        Box::pin(async move {
            self.check_open()?;
            crate::listing::list(self, request)
        })
    }
    fn head_object<'a>(
        &'a self,
        bucket: &'a BucketName,
        key: &'a ObjectKey,
    ) -> BackendFuture<'a, ObjectMetadata> {
        Box::pin(async move {
            self.check_open()?;
            self.head(bucket, key)
        })
    }
    fn get_object<'a>(
        &'a self,
        bucket: &'a BucketName,
        key: &'a ObjectKey,
        range: Option<ByteRange>,
        conditions: &'a ReadConditions,
    ) -> BackendFuture<'a, GetObjectResult> {
        Box::pin(async move {
            self.check_open()?;
            let mut result = match self.read(bucket, key) {
                Err(BackendError::NoSuchKey) if conditions.if_match.is_some() => {
                    return Err(BackendError::PreconditionFailed);
                }
                other => other?,
            };
            if conditions.if_match.as_ref().is_some_and(|tag| {
                tag.as_str() != "*" && Some(tag) != result.metadata.etag.as_ref()
            }) {
                return Err(BackendError::PreconditionFailed);
            }
            if conditions.if_none_match.as_ref().is_some_and(|tag| {
                tag.as_str() == "*" || Some(tag) == result.metadata.etag.as_ref()
            }) {
                return Err(BackendError::NotModified);
            }
            if let Some(range) = range {
                let start = usize::try_from(range.start).map_err(|_| BackendError::InvalidRange)?;
                let end =
                    usize::try_from(range.end_inclusive).map_err(|_| BackendError::InvalidRange)?;
                if start > end || start >= result.body.len() {
                    return Err(BackendError::InvalidRange);
                }
                result.body = result.body[start..=end.min(result.body.len() - 1)].to_vec();
            }
            Ok(result)
        })
    }
    fn put_object(&self, request: PutObjectRequest) -> BackendFuture<'_, ObjectMetadata> {
        Box::pin(async move {
            self.check_open()?;
            let lock = self.lock(&request.bucket, &request.key)?;
            let _guard = lock.lock().await;
            self.check_open()?;
            self.write_conditions(&request.bucket, &request.key, &request.conditions)?;
            let (parent, leaf) = self.mapper.parent(&request.bucket, &request.key, true)?;
            if request
                .conditions
                .if_none_match
                .as_ref()
                .is_some_and(|tag| tag.as_str() == "*")
            {
                self.commit.commit_new(&parent, &leaf, &request.body)?;
            } else {
                self.commit.commit(&parent, &leaf, &request.body)?;
            }
            self.head(&request.bucket, &request.key)
        })
    }
    fn delete_object<'a>(
        &'a self,
        bucket: &'a BucketName,
        key: &'a ObjectKey,
    ) -> BackendFuture<'a, ()> {
        Box::pin(async move {
            self.check_open()?;
            let lock = self.lock(bucket, key)?;
            let _guard = lock.lock().await;
            self.check_open()?;
            let (parent, leaf) = self.mapper.parent(bucket, key, false)?;
            let stat =
                fs::statat(&parent, leaf.as_str(), AtFlags::SYMLINK_NOFOLLOW).map_err(|e| {
                    if e == rustix::io::Errno::NOENT {
                        BackendError::NoSuchKey
                    } else {
                        BackendError::AccessDenied
                    }
                })?;
            if fs::FileType::from_raw_mode(stat.st_mode) != fs::FileType::RegularFile {
                return Err(BackendError::AccessDenied);
            }
            fs::unlinkat(&parent, leaf.as_str(), AtFlags::empty())
                .map_err(|_| BackendError::Internal)
        })
    }
    fn close(&self) -> BackendFuture<'_, ()> {
        Box::pin(async move {
            self.closed.store(true, Ordering::Release);
            Ok(())
        })
    }
}
