//! Bounded catalog transport for plugin package acquisition.
use bytes::Bytes;
use http::Request;
use noko_httpx::{ClientOptions, HttpDoer, HttpxClient, PublicIpGuard, read_body};
use std::{path::Path, sync::Arc, time::Duration};
use tokio_util::sync::CancellationToken;
use url::{Host, Url};

/// A trusted operator-selected catalog endpoint. Plain HTTP is limited to loopback.
pub struct PluginCatalog {
    endpoint: Url,
    http: HttpxClient,
    loopback: bool,
    timeout: Duration,
}
impl PluginCatalog {
    pub fn new(endpoint: &str) -> Result<Self, String> {
        let endpoint = Url::parse(endpoint).map_err(|e| e.to_string())?;
        let loopback = match endpoint.host() {
            Some(Host::Ipv4(ip)) => ip.is_loopback(),
            Some(Host::Ipv6(ip)) => ip.is_loopback(),
            _ => false,
        };
        if !(endpoint.scheme() == "https" || endpoint.scheme() == "http" && loopback)
            || endpoint.host_str().is_none()
            || !endpoint.username().is_empty()
            || endpoint.password().is_some()
            || endpoint.fragment().is_some()
        {
            return Err("invalid plugin catalog endpoint".into());
        }
        let timeout = Duration::from_secs(30);
        let options = ClientOptions {
            timeout: Some(timeout),
            header_timeout: Some(Duration::from_secs(30)),
            ip_guard: (!loopback).then(|| Arc::new(PublicIpGuard) as _),
            ..ClientOptions::default()
        };
        Ok(Self {
            endpoint,
            http: HttpxClient::new(options),
            loopback,
            timeout,
        })
    }
    /// Fetch and validate one bounded index without mutating registry caches.
    pub async fn index(&self, cancel: &CancellationToken) -> Result<Vec<u8>, String> {
        let deadline = tokio::time::Instant::now() + self.timeout;
        let request = Request::get(self.endpoint.as_str())
            .body(Bytes::new())
            .map_err(|e| e.to_string())?;
        let response = self
            .http
            .execute(request, cancel)
            .await
            .map_err(|e| e.to_string())?;
        if !response.status().is_success() {
            return Err(format!("plugin catalog HTTP {}", response.status()));
        }
        let bytes = tokio::select! {
            _ = cancel.cancelled() => return Err("plugin catalog request cancelled".into()),
            result = tokio::time::timeout_at(deadline, read_body(response, crate::index::INDEX_LIMIT)) => {
                result.map_err(|_| "plugin catalog request timed out".to_string())?
                    .map_err(|e| e.to_string())?
            }
        };
        crate::index::read_subset(&bytes).map_err(|e| e.to_string())?;
        Ok(bytes.to_vec())
    }
    /// Download and independently verify a catalog archive into a private stage.
    pub async fn materialize(
        &self,
        index: &[u8],
        name: &str,
        parent: &Path,
        cancel: &CancellationToken,
    ) -> Result<crate::materialize::Materialized, String> {
        let mut downloader = crate::materialize::registry::HttpArchiveDownloader::new(&self.http);
        if self.loopback {
            let mut origin = self.endpoint.clone();
            origin.set_path("/");
            origin.set_query(None);
            downloader = downloader
                .with_loopback_origin(origin)
                .map_err(|e| e.to_string())?;
        }
        crate::materialize::registry(index, name, parent, &downloader, cancel, None)
            .await
            .map_err(|e| e.to_string())
    }

    /// Materialize an authenticated release and bind its inspected manifest to the pin.
    pub async fn materialize_release(
        &self,
        index: &[u8],
        release: &crate::plugin_release::VerifiedPluginRelease,
        parent: &Path,
        cancel: &CancellationToken,
    ) -> Result<crate::materialize::Materialized, String> {
        let selected = crate::index::read_subset(index)
            .and_then(|index| index.archive_entry(release.plugin_id()))
            .map_err(|e| e.to_string())?;
        if selected.as_ref() != Some(release.archive()) {
            return Err("release archive does not match index".into());
        }
        let materialized = self
            .materialize(index, release.plugin_id(), parent, cancel)
            .await?;
        let root =
            noko_fsafe::Root::open(materialized.root(), false, None).map_err(|e| e.to_string())?;
        let stat = root
            .stat_at("noko-plugin.toml")
            .map_err(|e| e.to_string())?;
        if stat.info.kind != noko_fsafe::FileKind::Regular
            || stat.info.nlink != 1
            || stat.info.mode & 0o022 != 0
        {
            return Err("unsafe plugin manifest".into());
        }
        let bytes = root
            .read_file_at_identity("noko-plugin.toml", 64 * 1024, stat.info.identity)
            .map_err(|e| e.to_string())?;
        if root
            .stat_at("noko-plugin.toml")
            .map_err(|e| e.to_string())?
            != stat
            || bytes.len() as u64 != stat.info.size
            || ring::digest::digest(&ring::digest::SHA256, &bytes).as_ref()
                != release.manifest_sha256()
        {
            return Err("plugin manifest digest mismatch".into());
        }
        let plugin = materialized.inspection().manifests().plugin.as_ref();
        if !plugin.is_some_and(|plugin| {
            plugin.id == release.plugin_id() && plugin.version == release.version()
        }) {
            return Err("plugin manifest identity mismatch".into());
        }
        Ok(materialized)
    }
}
