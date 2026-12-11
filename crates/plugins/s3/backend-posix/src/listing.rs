use crate::{PosixBackend, layout::open_dir};
use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
use noko_plugin_s3_core::{
    BackendError, LayoutPolicy, ListPage, ListRequest, ObjectKey, ObjectMetadata,
};
use rustix::fs::{self, AtFlags, Dir};
use std::{collections::BTreeMap, os::fd::AsFd};

enum Item {
    Object(ObjectMetadata),
    Prefix(String),
}
fn walk(
    backend: &PosixBackend,
    request: &ListRequest,
    fd: impl AsFd,
    parent: &str,
    items: &mut BTreeMap<String, Item>,
) -> Result<(), BackendError> {
    let mut dir = Dir::read_from(&fd).map_err(|_| BackendError::Internal)?;
    while let Some(entry) = dir.read() {
        let entry = entry.map_err(|_| BackendError::Internal)?;
        let name = entry
            .file_name()
            .to_str()
            .map_err(|_| BackendError::InvalidObjectKey)?;
        if name == "." || name == ".." || name.starts_with(".s3-gateway-") {
            continue;
        }
        let path = if parent.is_empty() {
            name.to_owned()
        } else {
            format!("{parent}/{name}")
        };
        let stat =
            fs::statat(&fd, name, AtFlags::SYMLINK_NOFOLLOW).map_err(|_| BackendError::Internal)?;
        match fs::FileType::from_raw_mode(stat.st_mode) {
            fs::FileType::Directory => walk(backend, request, open_dir(&fd, name)?, &path, items)?,
            fs::FileType::RegularFile => {
                let path = if backend.mapper.layout == LayoutPolicy::ManagedPrivateLayout {
                    if name != "object" || parent.is_empty() {
                        return Err(BackendError::InvalidObjectKey);
                    }
                    let encoded = parent.replace('/', "");
                    let bytes = URL_SAFE_NO_PAD
                        .decode(encoded)
                        .map_err(|_| BackendError::InvalidObjectKey)?;
                    String::from_utf8(bytes).map_err(|_| BackendError::InvalidObjectKey)?
                } else {
                    path
                };
                if !path.starts_with(&request.prefix) {
                    continue;
                }
                if let Some(delimiter) = request.delimiter.as_deref().filter(|v| !v.is_empty())
                    && let Some(pos) = path[request.prefix.len()..].find(delimiter)
                {
                    let prefix = path[..request.prefix.len() + pos + delimiter.len()].to_owned();
                    items.insert(prefix.clone(), Item::Prefix(prefix));
                    continue;
                }
                let key = ObjectKey::parse(&path)?;
                let metadata = backend.listing_metadata(&request.bucket, &key)?;
                items.insert(path, Item::Object(metadata));
            }
            _ => return Err(BackendError::AccessDenied),
        }
    }
    Ok(())
}
pub(crate) fn list(
    backend: &PosixBackend,
    request: &ListRequest,
) -> Result<ListPage, BackendError> {
    let fd = backend.mapper.bucket(&request.bucket)?;
    let mut items = BTreeMap::new();
    walk(backend, request, fd, "", &mut items)?;
    let mut page = ListPage::default();
    let mut last = None;
    for (name, item) in items {
        if request
            .continuation_token
            .as_ref()
            .is_some_and(|marker| name <= *marker)
        {
            continue;
        }
        if page.objects.len() + page.common_prefixes.len() == request.max_keys {
            page.next_token = last;
            break;
        }
        last = Some(name);
        match item {
            Item::Object(value) => page.objects.push(value),
            Item::Prefix(value) => page.common_prefixes.push(value),
        }
    }
    Ok(page)
}
