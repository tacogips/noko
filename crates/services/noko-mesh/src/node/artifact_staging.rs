//! Bounded result-artifact staging with cancellation-safe reservations.
use crate::framing::{ArtifactHeader, MeshLimits};
use std::{
    collections::HashMap,
    io,
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};
use tokio::io::{AsyncRead, AsyncReadExt};

pub type ArtifactKey = (String, u64, String, u64, u8);
struct Entry {
    id: u64,
    header: ArtifactHeader,
    bytes: Arc<Vec<u8>>,
    inserted: Instant,
}
struct Consumer {
    bytes: u64,
    count: usize,
    detached: bool,
}
/// Bounded storage for authenticated result artifacts.
pub struct ArtifactStaging {
    staged: HashMap<ArtifactKey, Entry>,
    in_flight: HashMap<ArtifactKey, u64>,
    consumers: HashMap<u64, Consumer>,
    detached_bytes: u64,
    next_id: u64,
    max_bytes: u64,
}
impl Default for ArtifactStaging {
    fn default() -> Self {
        Self::new(MeshLimits::default().max_artifact_bytes)
    }
}
impl ArtifactStaging {
    /// Construct staging with a specified aggregate byte limit.
    pub fn new(max_bytes: u64) -> Self {
        Self {
            staged: HashMap::new(),
            in_flight: HashMap::new(),
            consumers: HashMap::new(),
            detached_bytes: 0,
            next_id: 0,
            max_bytes,
        }
    }
    fn detach(&mut self, entry: Entry) {
        if let Some(c) = self.consumers.get_mut(&entry.id)
            && !c.detached
        {
            c.detached = true;
            self.detached_bytes += c.bytes;
        }
    }
    fn pin(&mut self, id: u64, bytes: u64) {
        let c = self.consumers.entry(id).or_insert(Consumer {
            bytes,
            count: 0,
            detached: false,
        });
        c.count += 1;
    }
    fn unpin(&mut self, id: u64) {
        if let Some(c) = self.consumers.get_mut(&id) {
            c.count -= 1;
            if c.count == 0 {
                if c.detached {
                    self.detached_bytes -= c.bytes;
                }
                self.consumers.remove(&id);
            }
        }
    }
    fn expire(&mut self) {
        let expired: Vec<_> = self
            .staged
            .iter()
            .filter(|(_, e)| e.inserted.elapsed() >= Duration::from_secs(300))
            .map(|(k, _)| k.clone())
            .collect();
        for key in expired {
            if let Some(e) = self.staged.remove(&key) {
                self.detach(e);
            }
        }
    }
    /// Returns whether any verified entries remain.
    pub fn is_empty(&self) -> bool {
        self.staged.is_empty()
    }
    /// Return the lengths of verified staged payloads.
    pub fn staged_lengths(&self) -> Vec<u64> {
        self.staged
            .values()
            .map(|entry| entry.bytes.len() as u64)
            .collect()
    }
    /// Set the aggregate byte limit if all retained and reserved bytes fit.
    pub fn set_max_artifact_bytes(&mut self, max_bytes: u64) -> io::Result<()> {
        let total = self
            .staged
            .values()
            .map(|e| e.bytes.len() as u64)
            .sum::<u64>()
            .saturating_add(self.in_flight.values().sum::<u64>())
            .saturating_add(self.detached_bytes);
        if max_bytes < total {
            return Err(invalid());
        }
        self.max_bytes = max_bytes;
        Ok(())
    }
    /// Insert already received bytes after validating their identity and digest.
    pub fn insert_verified(
        &mut self,
        key: ArtifactKey,
        header: ArtifactHeader,
        bytes: Vec<u8>,
    ) -> io::Result<()> {
        let mut output_header = header.clone();
        output_header.purpose = crate::framing::ArtifactPurpose::Output;
        crate::delegate_main::verify_result_artifact(&output_header, &key.2, key.3, &bytes)?;
        if !self.staged.is_empty()
            || !self.in_flight.is_empty()
            || !self.consumers.is_empty()
            || bytes.len() as u64 > self.max_bytes
        {
            return Err(invalid());
        }
        self.next_id = self.next_id.checked_add(1).ok_or_else(invalid)?;
        self.staged.insert(
            key,
            Entry {
                id: self.next_id,
                header,
                bytes: Arc::new(bytes),
                inserted: Instant::now(),
            },
        );
        Ok(())
    }
}
fn invalid() -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, "invalid staged artifact")
}
struct UploadGuard {
    staging: Arc<Mutex<ArtifactStaging>>,
    key: ArtifactKey,
    pin: Option<u64>,
    active: bool,
}
impl Drop for UploadGuard {
    fn drop(&mut self) {
        if let Ok(mut s) = self.staging.lock() {
            if self.active {
                s.in_flight.remove(&self.key);
            }
            if let Some(id) = self.pin {
                s.unpin(id);
            }
        }
    }
}
/// A pinned verified artifact, released when the result handler finishes.
pub(super) struct Pinned {
    pub id: u64,
    pub header: ArtifactHeader,
    pub bytes: Arc<Vec<u8>>,
    staging: Arc<Mutex<ArtifactStaging>>,
}
impl Drop for Pinned {
    fn drop(&mut self) {
        if let Ok(mut s) = self.staging.lock() {
            s.unpin(self.id);
        }
    }
}
/// Pin both artifacts atomically, validating their advertised headers.
pub(super) fn checkout(
    staging: &Arc<Mutex<ArtifactStaging>>,
    key: &ArtifactKey,
    expected: &ArtifactHeader,
    patch: Option<(&ArtifactKey, &ArtifactHeader)>,
) -> io::Result<Option<(Pinned, Option<Pinned>)>> {
    let mut s = staging.lock().map_err(|_| invalid())?;
    let Some(e) = s.staged.get(key) else {
        return Ok(None);
    };
    if &e.header != expected {
        return Err(invalid());
    }
    let output = (e.id, e.header.clone(), Arc::clone(&e.bytes));
    let patch_data = if let Some((k, h)) = patch {
        let Some(e) = s.staged.get(k) else {
            return Ok(None);
        };
        if &e.header != h {
            return Err(invalid());
        }
        Some((e.id, e.header.clone(), Arc::clone(&e.bytes)))
    } else {
        None
    };
    s.pin(output.0, output.2.len() as u64);
    if let Some(p) = &patch_data {
        s.pin(p.0, p.2.len() as u64);
    }
    let make = |(id, header, bytes)| Pinned {
        id,
        header,
        bytes,
        staging: Arc::clone(staging),
    };
    Ok(Some((make(output), patch_data.map(make))))
}
pub(super) fn cleanup(staging: &Arc<Mutex<ArtifactStaging>>, pairs: &[(&ArtifactKey, u64)]) {
    if let Ok(mut s) = staging.lock() {
        for (key, id) in pairs {
            if s.staged.get(*key).is_some_and(|e| e.id == *id)
                && let Some(e) = s.staged.remove(*key)
            {
                s.detach(e);
            }
        }
    }
}
/// Receive and verify an artifact while holding no staging lock during I/O.
pub async fn receive<R: AsyncRead + Unpin>(
    staging: &Arc<Mutex<ArtifactStaging>>,
    key: ArtifactKey,
    header: ArtifactHeader,
    mut input: R,
) -> io::Result<()> {
    if key.2 != header.task_id
        || key.3 != header.attempt_id
        || key.4 != u8::from(header.purpose == crate::framing::ArtifactPurpose::Patch)
        || !matches!(
            header.purpose,
            crate::framing::ArtifactPurpose::Output | crate::framing::ArtifactPurpose::Patch
        )
    {
        return Err(invalid());
    }
    let replay = {
        let mut s = staging.lock().map_err(|_| invalid())?;
        s.expire();
        if s.in_flight.contains_key(&key) {
            return Err(invalid());
        }
        let replay = s
            .staged
            .get(&key)
            .filter(|e| e.header == header)
            .map(|e| (e.id, Arc::clone(&e.bytes)));
        if let Some((id, bytes)) = &replay {
            s.pin(*id, bytes.len() as u64);
        } else {
            let key_count = s.staged.len()
                + s.in_flight
                    .keys()
                    .filter(|k| !s.staged.contains_key(*k))
                    .count();
            let staged_bytes: u64 = s.staged.values().map(|e| e.bytes.len() as u64).sum();
            let reserved: u64 = s.in_flight.values().sum();
            if (!s.staged.contains_key(&key) && key_count >= 64)
                || staged_bytes
                    .saturating_add(reserved)
                    .saturating_add(s.detached_bytes)
                    .saturating_add(header.byte_len)
                    > s.max_bytes
            {
                return Err(invalid());
            }
        }
        s.in_flight.insert(
            key.clone(),
            if replay.is_some() { 0 } else { header.byte_len },
        );
        replay
    };
    let mut guard = UploadGuard {
        staging: Arc::clone(staging),
        key: key.clone(),
        pin: replay.as_ref().map(|x| x.0),
        active: true,
    };
    let bytes = tokio::time::timeout(MeshLimits::default().handler_timeout, async {
        let mut data = Vec::new();
        let mut hash = ring::digest::Context::new(&ring::digest::SHA256);
        let mut remaining = header.byte_len;
        let mut buf = [0u8; 65536];
        while remaining > 0 {
            let size = remaining.min(buf.len() as u64) as usize;
            let n = input.read(&mut buf[..size]).await?;
            if n == 0 {
                return Err(invalid());
            }
            hash.update(&buf[..n]);
            if replay.is_none() {
                data.extend_from_slice(&buf[..n]);
            }
            remaining -= n as u64;
        }
        if input.read(&mut buf[..1]).await? != 0 {
            return Err(invalid());
        }
        crate::framing::check_digest(hash, &header.sha256)?;
        Ok::<_, io::Error>(data)
    })
    .await
    .map_err(|_| io::Error::new(io::ErrorKind::TimedOut, "artifact receive timed out"))??;
    if replay.is_none() {
        let mut output_header = header.clone();
        output_header.purpose = crate::framing::ArtifactPurpose::Output;
        crate::delegate_main::verify_result_artifact(&output_header, &key.2, key.3, &bytes)?;
    }
    let mut s = staging.lock().map_err(|_| invalid())?;
    s.in_flight.remove(&key);
    if let Some((id, bytes)) = replay {
        if let Some(e) = s.staged.get_mut(&key).filter(|e| e.id == id) {
            e.inserted = Instant::now();
        } else {
            if let Some(old) = s.staged.remove(&key) {
                s.detach(old);
            }
            if let Some(c) = s.consumers.get_mut(&id)
                && c.detached
            {
                c.detached = false;
                s.detached_bytes -= bytes.len() as u64;
            }
            s.staged.insert(
                key,
                Entry {
                    id,
                    header,
                    bytes,
                    inserted: Instant::now(),
                },
            );
        }
    } else {
        s.next_id = s.next_id.checked_add(1).ok_or_else(invalid)?;
        let id = s.next_id;
        if let Some(old) = s.staged.insert(
            key,
            Entry {
                id,
                header,
                bytes: Arc::new(bytes),
                inserted: Instant::now(),
            },
        ) {
            s.detach(old);
        }
    }
    guard.active = false;
    drop(s);
    drop(guard);
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicUsize, Ordering};

    struct CountingReader<'a> {
        bytes: &'a [u8],
        polls: &'a AtomicUsize,
    }
    impl AsyncRead for CountingReader<'_> {
        fn poll_read(
            mut self: std::pin::Pin<&mut Self>,
            cx: &mut std::task::Context<'_>,
            buf: &mut tokio::io::ReadBuf<'_>,
        ) -> std::task::Poll<io::Result<()>> {
            self.polls.fetch_add(1, Ordering::SeqCst);
            std::pin::Pin::new(&mut self.bytes).poll_read(cx, buf)
        }
    }
    fn key(name: &str) -> ArtifactKey {
        ("peer".into(), 1, name.into(), 1, 0)
    }
    fn header(name: &str, bytes: &[u8]) -> ArtifactHeader {
        let hash = ring::digest::digest(&ring::digest::SHA256, bytes);
        ArtifactHeader {
            purpose: crate::framing::ArtifactPurpose::Output,
            task_id: name.into(),
            attempt_id: 1,
            sha256: hash.as_ref().iter().map(|b| format!("{b:02x}")).collect(),
            byte_len: bytes.len() as u64,
            media_type: "text/plain".into(),
        }
    }
    #[tokio::test]
    async fn reservations_are_bounded_and_cancel_safely() {
        let staging = Arc::new(Mutex::new(ArtifactStaging::new(5)));
        let (_writer, reader) = tokio::io::duplex(1);
        let first_staging = Arc::clone(&staging);
        let first = tokio::spawn(async move {
            receive(&first_staging, key("a"), header("a", b"abc"), reader).await
        });
        tokio::time::timeout(Duration::from_secs(1), async {
            while !staging.lock().unwrap().in_flight.contains_key(&key("a")) {
                tokio::task::yield_now().await;
            }
        })
        .await
        .unwrap();
        let polls = AtomicUsize::new(0);
        assert!(
            receive(
                &staging,
                key("b"),
                header("b", b"xyz"),
                CountingReader {
                    bytes: b"xyz",
                    polls: &polls
                }
            )
            .await
            .is_err()
        );
        assert_eq!(polls.load(Ordering::SeqCst), 0);
        first.abort();
        let _ = first.await;
        assert!(
            receive(&staging, key("b"), header("b", b"xyz"), &b"xyz"[..])
                .await
                .is_ok()
        );
    }
    #[tokio::test]
    async fn replay_and_failed_replacement_preserve_verified_entry() {
        let staging = Arc::new(Mutex::new(ArtifactStaging::new(3)));
        let k = key("a");
        let h = header("a", b"abc");
        receive(&staging, k.clone(), h.clone(), &b"abc"[..])
            .await
            .unwrap();
        assert!(
            receive(&staging, k.clone(), h.clone(), &b"bad"[..])
                .await
                .is_err()
        );
        let polls = AtomicUsize::new(0);
        assert!(
            receive(
                &staging,
                k.clone(),
                header("a", b"xyz"),
                CountingReader {
                    bytes: b"xyz",
                    polls: &polls
                }
            )
            .await
            .is_err()
        );
        assert_eq!(polls.load(Ordering::SeqCst), 0);
        for bytes in [&b"ab"[..], &b"abcd"[..]] {
            assert!(
                receive(&staging, k.clone(), h.clone(), bytes)
                    .await
                    .is_err()
            );
            let (entry, _) = checkout(&staging, &k, &h, None).unwrap().unwrap();
            assert_eq!(&**entry.bytes, b"abc");
        }
        receive(&staging, k.clone(), h.clone(), &b"abc"[..])
            .await
            .unwrap();
        let (entry, _) = checkout(&staging, &k, &h, None).unwrap().unwrap();
        assert_eq!(&**entry.bytes, b"abc");
        staging.lock().unwrap().set_max_artifact_bytes(6).unwrap();
        let replacement = header("a", b"xyz");
        receive(&staging, k.clone(), replacement.clone(), &b"xyz"[..])
            .await
            .unwrap();
        assert_eq!(staging.lock().unwrap().detached_bytes, 3);
        cleanup(&staging, &[(&k, entry.id)]);
        let (new_entry, _) = checkout(&staging, &k, &replacement, None).unwrap().unwrap();
        assert_ne!(new_entry.id, entry.id);
        assert_eq!(&**new_entry.bytes, b"xyz");
        drop(entry);
        assert_eq!(staging.lock().unwrap().detached_bytes, 0);
        cleanup(&staging, &[(&k, new_entry.id)]);
        drop(new_entry);
        assert!(staging.lock().unwrap().consumers.is_empty());
    }
    #[tokio::test]
    async fn stalled_upload_does_not_block_independent_upload_or_checkout() {
        let staging = Arc::new(Mutex::new(ArtifactStaging::new(6)));
        let (_writer, reader) = tokio::io::duplex(1);
        let first_staging = Arc::clone(&staging);
        let first = tokio::spawn(async move {
            receive(&first_staging, key("a"), header("a", b"abc"), reader).await
        });
        tokio::time::timeout(Duration::from_secs(1), async {
            while !staging.lock().unwrap().in_flight.contains_key(&key("a")) {
                tokio::task::yield_now().await;
            }
        })
        .await
        .unwrap();
        let b = key("b");
        let bh = header("b", b"xyz");
        tokio::time::timeout(
            Duration::from_secs(1),
            receive(&staging, b.clone(), bh.clone(), &b"xyz"[..]),
        )
        .await
        .unwrap()
        .unwrap();
        let (entry, _) = checkout(&staging, &b, &bh, None).unwrap().unwrap();
        assert_eq!(&**entry.bytes, b"xyz");
        assert!(!first.is_finished());
        first.abort();
        let _ = first.await;
    }
    #[tokio::test]
    async fn incomplete_replacement_preserves_old_entry_and_releases_reservation() {
        let staging = Arc::new(Mutex::new(ArtifactStaging::new(6)));
        let k = key("a");
        let old = header("a", b"abc");
        let replacement = header("a", b"xyz");
        receive(&staging, k.clone(), old.clone(), &b"abc"[..])
            .await
            .unwrap();
        assert!(
            receive(&staging, k.clone(), replacement.clone(), &b"x"[..])
                .await
                .is_err()
        );
        let (entry, _) = checkout(&staging, &k, &old, None).unwrap().unwrap();
        assert_eq!(&**entry.bytes, b"abc");
        drop(entry);
        receive(&staging, k.clone(), replacement.clone(), &b"xyz"[..])
            .await
            .unwrap();
        let (entry, _) = checkout(&staging, &k, &replacement, None).unwrap().unwrap();
        assert_eq!(&**entry.bytes, b"xyz");
    }
    #[tokio::test]
    async fn pinned_consumer_does_not_block_other_upload_finalization() {
        let staging = Arc::new(Mutex::new(ArtifactStaging::new(6)));
        let a = key("a");
        let ah = header("a", b"abc");
        receive(&staging, a.clone(), ah.clone(), &b"abc"[..])
            .await
            .unwrap();
        let (pinned, _) = checkout(&staging, &a, &ah, None).unwrap().unwrap();
        let b = key("b");
        let bh = header("b", b"xyz");
        tokio::time::timeout(
            Duration::from_secs(1),
            receive(&staging, b.clone(), bh.clone(), &b"xyz"[..]),
        )
        .await
        .unwrap()
        .unwrap();
        assert!(checkout(&staging, &b, &bh, None).unwrap().is_some());
        assert_eq!(&**pinned.bytes, b"abc");
    }
}
