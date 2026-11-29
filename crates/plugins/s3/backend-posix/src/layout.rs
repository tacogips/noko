use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
use noko_plugin_s3_core::{BackendError, BucketName, LayoutPolicy, ObjectKey};
use rustix::fs::{self, Mode, OFlags};
use std::{
    os::fd::{AsFd, OwnedFd},
    path::{Component, Path},
};

const OBJECTS: &str = ".s3-gateway-objects";
fn dir_flags() -> OFlags {
    OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC
}
pub(crate) fn open_dir(parent: impl AsFd, name: &str) -> Result<OwnedFd, BackendError> {
    fs::openat(parent, name, dir_flags(), Mode::empty()).map_err(|err| match err {
        rustix::io::Errno::NOENT => BackendError::NoSuchKey,
        _ => BackendError::AccessDenied,
    })
}
fn create_dir(parent: impl AsFd, name: &str) -> Result<(), BackendError> {
    match fs::mkdirat(parent, name, Mode::from_raw_mode(0o750)) {
        Ok(()) | Err(rustix::io::Errno::EXIST) => Ok(()),
        Err(_) => Err(BackendError::AccessDenied),
    }
}
/// A root pinned by descriptor, with no-follow traversal of all components.
pub struct Mapper {
    pub(crate) root: OwnedFd,
    pub(crate) layout: LayoutPolicy,
}
impl Mapper {
    pub fn open(path: &Path, layout: LayoutPolicy) -> Result<Self, BackendError> {
        if path.as_os_str().is_empty() {
            return Err(BackendError::InvalidArgument);
        }
        let mut fd = fs::open(
            if path.is_absolute() { "/" } else { "." },
            dir_flags(),
            Mode::empty(),
        )
        .map_err(|_| BackendError::AccessDenied)?;
        for component in path.components() {
            match component {
                Component::RootDir | Component::CurDir => (),
                Component::Normal(part) => {
                    fd = fs::openat(&fd, part, dir_flags(), Mode::empty())
                        .map_err(|_| BackendError::AccessDenied)?;
                }
                _ => return Err(BackendError::InvalidArgument),
            }
        }
        if layout == LayoutPolicy::ManagedPrivateLayout {
            create_dir(&fd, OBJECTS)?;
            fd = open_dir(&fd, OBJECTS)?;
        }
        Ok(Self { root: fd, layout })
    }
    pub(crate) fn bucket(&self, bucket: &BucketName) -> Result<OwnedFd, BackendError> {
        open_dir(&self.root, bucket.as_str()).map_err(|err| {
            if err == BackendError::NoSuchKey {
                BackendError::NoSuchBucket
            } else {
                err
            }
        })
    }
    pub(crate) fn parent(
        &self,
        bucket: &BucketName,
        key: &ObjectKey,
        create: bool,
    ) -> Result<(OwnedFd, String), BackendError> {
        if self.layout == LayoutPolicy::ManagedPrivateLayout {
            let encoded = URL_SAFE_NO_PAD.encode(key.as_str().as_bytes());
            let mut fd = self.bucket(bucket)?;
            for chunk in encoded.as_bytes().chunks(200) {
                let part =
                    std::str::from_utf8(chunk).map_err(|_| BackendError::InvalidObjectKey)?;
                if create {
                    create_dir(&fd, part)?;
                }
                fd = open_dir(&fd, part)?;
            }
            return Ok((fd, "object".to_owned()));
        }
        let parts =
            noko_fsafe::split_rel(key.as_str()).map_err(|_| BackendError::InvalidObjectKey)?;
        if parts.iter().any(|p| p.starts_with(".s3-gateway-")) {
            return Err(BackendError::InvalidObjectKey);
        }
        let (leaf, parents) = parts.split_last().ok_or(BackendError::InvalidObjectKey)?;
        let mut fd = self.bucket(bucket)?;
        for part in parents {
            if create {
                create_dir(&fd, part)?;
            }
            fd = open_dir(&fd, part)?;
        }
        Ok((fd, leaf.clone()))
    }
}
