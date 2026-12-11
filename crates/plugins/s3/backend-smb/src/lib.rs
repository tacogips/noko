#![forbid(unsafe_code)]

use noko_plugin_s3_core::{
    Backend, BackendError, BackendFuture, BackendKind, BucketName, ByteRange, Capability,
    GetObjectResult, ListPage, ListRequest, ObjectKey, ObjectMetadata, PutObjectRequest,
    ReadConditions,
};
use std::{
    collections::{BTreeMap, BTreeSet},
    sync::{Arc, Mutex},
};

/// Object-safe storage interface for an SMB share.
pub trait Share: Send + Sync {
    fn capabilities(&self) -> Vec<Capability>;
    fn probe(&self) -> BackendFuture<'_, ()>;
    fn stat<'a>(
        &'a self,
        bucket: &'a BucketName,
        key: &'a ObjectKey,
    ) -> BackendFuture<'a, ObjectMetadata>;
    fn list<'a>(&'a self, request: &'a ListRequest) -> BackendFuture<'a, ListPage>;
    fn read_range<'a>(
        &'a self,
        bucket: &'a BucketName,
        key: &'a ObjectKey,
        range: Option<ByteRange>,
    ) -> BackendFuture<'a, GetObjectResult>;
    fn write_all(&self, request: PutObjectRequest) -> BackendFuture<'_, ObjectMetadata>;
    fn delete<'a>(&'a self, bucket: &'a BucketName, key: &'a ObjectKey) -> BackendFuture<'a, ()>;
    fn close(&self) -> BackendFuture<'_, ()>;
}

/// Backend backed by an injected SMB share.
pub struct SmbBackend {
    share: Arc<dyn Share>,
}
impl SmbBackend {
    pub fn new(share: Arc<dyn Share>) -> Self {
        Self { share }
    }

    /// Construct the configured production transport once an SMB2/3 client is approved.
    /// No transport is currently available, so construction fails closed.
    pub fn production(
        _config: &noko_plugin_s3_config::SmbBackendConfig,
    ) -> Result<Self, ProductionTransportUnavailable> {
        Err(ProductionTransportUnavailable)
    }
}
impl Backend for SmbBackend {
    fn kind(&self) -> BackendKind {
        BackendKind::Samba
    }
    fn capabilities(&self) -> Vec<Capability> {
        self.share.capabilities()
    }
    fn probe_ready(&self) -> BackendFuture<'_, ()> {
        self.share.probe()
    }
    fn head_bucket<'a>(&'a self, _bucket: &'a BucketName) -> BackendFuture<'a, ()> {
        self.share.probe()
    }
    fn list_objects_v2<'a>(&'a self, request: &'a ListRequest) -> BackendFuture<'a, ListPage> {
        self.share.list(request)
    }
    fn head_object<'a>(
        &'a self,
        bucket: &'a BucketName,
        key: &'a ObjectKey,
    ) -> BackendFuture<'a, ObjectMetadata> {
        self.share.stat(bucket, key)
    }
    fn get_object<'a>(
        &'a self,
        bucket: &'a BucketName,
        key: &'a ObjectKey,
        range: Option<ByteRange>,
        conditions: &'a ReadConditions,
    ) -> BackendFuture<'a, GetObjectResult> {
        if conditions.if_match.is_some() || conditions.if_none_match.is_some() {
            return Box::pin(async { Err(BackendError::InvalidArgument) });
        }
        self.share.read_range(bucket, key, range)
    }
    fn put_object(&self, request: PutObjectRequest) -> BackendFuture<'_, ObjectMetadata> {
        self.share.write_all(request)
    }
    fn delete_object<'a>(
        &'a self,
        bucket: &'a BucketName,
        key: &'a ObjectKey,
    ) -> BackendFuture<'a, ()> {
        self.share.delete(bucket, key)
    }
    fn close(&self) -> BackendFuture<'_, ()> {
        self.share.close()
    }
}

/// An SMB2/3 client dependency has not yet been approved for this workspace.
#[derive(Debug, thiserror::Error)]
#[error("SMB backend unavailable: no approved SMB2/3 client transport")]
pub struct ProductionTransportUnavailable;

/// In-memory share used to exercise the backend without a network service.
#[derive(Default)]
pub struct FakeShare {
    objects: Mutex<BTreeMap<(BucketName, ObjectKey), Vec<u8>>>,
    closed: Mutex<bool>,
    deny_access: bool,
}
impl FakeShare {
    fn ready(&self) -> Result<(), BackendError> {
        if self.deny_access {
            return Err(BackendError::AccessDenied);
        }
        if *self.closed.lock().map_err(|_| BackendError::Internal)? {
            Err(BackendError::Unavailable)
        } else {
            Ok(())
        }
    }
}
fn metadata(key: &ObjectKey, body: &[u8]) -> ObjectMetadata {
    ObjectMetadata {
        key: key.clone(),
        size: body.len() as u64,
        etag: None,
        version: None,
    }
}
impl Share for FakeShare {
    fn capabilities(&self) -> Vec<Capability> {
        vec![Capability::RangeReads]
    }
    fn probe(&self) -> BackendFuture<'_, ()> {
        Box::pin(async move { self.ready() })
    }
    fn stat<'a>(
        &'a self,
        bucket: &'a BucketName,
        key: &'a ObjectKey,
    ) -> BackendFuture<'a, ObjectMetadata> {
        Box::pin(async move {
            self.ready()?;
            let objects = self.objects.lock().map_err(|_| BackendError::Internal)?;
            let body = objects
                .get(&(bucket.clone(), key.clone()))
                .ok_or(BackendError::NoSuchKey)?;
            Ok(metadata(key, body))
        })
    }
    fn list<'a>(&'a self, request: &'a ListRequest) -> BackendFuture<'a, ListPage> {
        Box::pin(async move {
            self.ready()?;
            if request.continuation_token.is_some() {
                return Err(BackendError::InvalidArgument);
            }
            let objects = self.objects.lock().map_err(|_| BackendError::Internal)?;
            let mut page = ListPage::default();
            let mut prefixes = BTreeSet::new();
            for ((bucket, key), body) in objects.iter() {
                if bucket != &request.bucket || !key.as_str().starts_with(&request.prefix) {
                    continue;
                }
                let suffix = &key.as_str()[request.prefix.len()..];
                if let Some(delimiter) = request.delimiter.as_deref().filter(|d| !d.is_empty())
                    && let Some(pos) = suffix.find(delimiter)
                {
                    prefixes.insert(format!("{}{}{}", request.prefix, &suffix[..pos], delimiter));
                    continue;
                }
                page.objects.push(metadata(key, body));
            }
            page.common_prefixes = prefixes.into_iter().collect();
            if page.objects.len() + page.common_prefixes.len() > request.max_keys {
                return Err(BackendError::InvalidArgument);
            }
            Ok(page)
        })
    }
    fn read_range<'a>(
        &'a self,
        bucket: &'a BucketName,
        key: &'a ObjectKey,
        range: Option<ByteRange>,
    ) -> BackendFuture<'a, GetObjectResult> {
        Box::pin(async move {
            self.ready()?;
            let objects = self.objects.lock().map_err(|_| BackendError::Internal)?;
            let body = objects
                .get(&(bucket.clone(), key.clone()))
                .ok_or(BackendError::NoSuchKey)?;
            let data = if let Some(range) = range {
                let start = usize::try_from(range.start).map_err(|_| BackendError::InvalidRange)?;
                let end =
                    usize::try_from(range.end_inclusive).map_err(|_| BackendError::InvalidRange)?;
                if start > end || start >= body.len() {
                    return Err(BackendError::InvalidRange);
                }
                body[start..=end.min(body.len() - 1)].to_vec()
            } else {
                body.clone()
            };
            Ok(GetObjectResult {
                metadata: metadata(key, body),
                body: data,
            })
        })
    }
    fn write_all(&self, request: PutObjectRequest) -> BackendFuture<'_, ObjectMetadata> {
        Box::pin(async move {
            self.ready()?;
            if request.conditions.if_match.is_some() || request.conditions.if_none_match.is_some() {
                return Err(BackendError::InvalidArgument);
            }
            let meta = metadata(&request.key, &request.body);
            self.objects
                .lock()
                .map_err(|_| BackendError::Internal)?
                .insert((request.bucket, request.key), request.body);
            Ok(meta)
        })
    }
    fn delete<'a>(&'a self, bucket: &'a BucketName, key: &'a ObjectKey) -> BackendFuture<'a, ()> {
        Box::pin(async move {
            self.ready()?;
            self.objects
                .lock()
                .map_err(|_| BackendError::Internal)?
                .remove(&(bucket.clone(), key.clone()));
            Ok(())
        })
    }
    fn close(&self) -> BackendFuture<'_, ()> {
        Box::pin(async move {
            *self.closed.lock().map_err(|_| BackendError::Internal)? = true;
            Ok(())
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use noko_plugin_s3_core::WriteConditions;

    #[tokio::test]
    async fn authentication_failure_is_propagated() {
        let share = FakeShare {
            deny_access: true,
            ..FakeShare::default()
        };
        let backend = SmbBackend::new(Arc::new(share));
        assert_eq!(
            backend.probe_ready().await.unwrap_err(),
            BackendError::AccessDenied
        );
        let bucket = BucketName::parse("bucket").unwrap();
        let key = ObjectKey::parse("file").unwrap();
        assert_eq!(
            backend.head_object(&bucket, &key).await.unwrap_err(),
            BackendError::AccessDenied
        );
    }

    #[test]
    fn rejects_path_escape_before_transport() {
        for key in ["../escape", "dir/../../escape", "/absolute", "dir/../file"] {
            assert_eq!(
                ObjectKey::parse(key).unwrap_err(),
                BackendError::InvalidObjectKey
            );
        }
    }

    #[test]
    fn production_transport_fails_closed_with_specific_reason() {
        let config = noko_plugin_s3_config::SmbBackendConfig {
            server: "server".into(),
            share: "share".into(),
            domain: None,
            root_prefix: "root".into(),
        };
        let error = match SmbBackend::production(&config) {
            Ok(_) => panic!("SMB transport must not be available without a client"),
            Err(error) => error,
        };
        assert_eq!(
            error.to_string(),
            "SMB backend unavailable: no approved SMB2/3 client transport"
        );
    }

    #[tokio::test]
    async fn fake_share_crud_range_list_and_close() {
        let backend = SmbBackend::new(Arc::new(FakeShare::default()));
        let bucket = BucketName::parse("bucket").unwrap();
        let key = ObjectKey::parse("dir/file").unwrap();
        backend.head_bucket(&bucket).await.unwrap();
        backend
            .put_object(PutObjectRequest {
                bucket: bucket.clone(),
                key: key.clone(),
                body: b"hello".to_vec(),
                conditions: WriteConditions::default(),
            })
            .await
            .unwrap();
        assert_eq!(backend.head_object(&bucket, &key).await.unwrap().size, 5);
        assert_eq!(
            backend
                .get_object(&bucket, &key, None, &ReadConditions::default())
                .await
                .unwrap()
                .body,
            b"hello"
        );
        let result = backend
            .get_object(
                &bucket,
                &key,
                Some(ByteRange {
                    start: 1,
                    end_inclusive: 3,
                }),
                &ReadConditions::default(),
            )
            .await
            .unwrap();
        assert_eq!(result.body, b"ell");
        let page = backend
            .list_objects_v2(&ListRequest {
                bucket: bucket.clone(),
                prefix: String::new(),
                delimiter: Some("/".into()),
                continuation_token: None,
                max_keys: 10,
            })
            .await
            .unwrap();
        assert_eq!(page.common_prefixes, ["dir/"]);
        backend.delete_object(&bucket, &key).await.unwrap();
        assert_eq!(
            backend.head_object(&bucket, &key).await.unwrap_err(),
            BackendError::NoSuchKey
        );
        backend.close().await.unwrap();
        assert_eq!(
            backend.probe_ready().await.unwrap_err(),
            BackendError::Unavailable
        );
    }
}
