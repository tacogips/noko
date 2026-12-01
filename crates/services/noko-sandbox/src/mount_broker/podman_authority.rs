//! Trusted local Podman store pin. This does not authorize container execution.
use super::{EngineGeneration, FullContainerId};
use rustix::fs::{CWD, FileType, Mode, OFlags, ResolveFlags, fstat, openat2};
use std::{
    fs::File,
    io::{self, Read},
    os::fd::{AsFd, OwnedFd},
    path::{Component, Path, PathBuf},
};

fn denied() -> io::Error {
    io::Error::new(
        io::ErrorKind::PermissionDenied,
        "invalid Podman storage authority",
    )
}
fn open_dir(path: &Path) -> io::Result<OwnedFd> {
    Ok(openat2(
        CWD,
        path,
        OFlags::RDONLY | OFlags::DIRECTORY | OFlags::CLOEXEC,
        Mode::empty(),
        ResolveFlags::NO_SYMLINKS | ResolveFlags::NO_MAGICLINKS,
    )?)
}
fn checked_dir(fd: impl AsFd) -> io::Result<(u64, u64)> {
    let s = fstat(fd)?;
    if s.st_uid != 0
        || s.st_mode & 0o022 != 0
        || FileType::from_raw_mode(s.st_mode) != FileType::Directory
    {
        return Err(denied());
    }
    Ok((s.st_dev, s.st_ino))
}
fn pin(path: &Path) -> io::Result<(OwnedFd, (u64, u64))> {
    if !path.is_absolute()
        || path == Path::new("/")
        || path
            .components()
            .any(|c| !matches!(c, Component::RootDir | Component::Normal(_)))
    {
        return Err(denied());
    }
    for ancestor in path.ancestors() {
        checked_dir(open_dir(ancestor)?)?;
    }
    let fd = open_dir(path)?;
    let identity = checked_dir(&fd)?;
    Ok((fd, identity))
}
/// Exact engine properties supplied by trusted host configuration.
pub struct PodmanEngineIdentity {
    pub version: String,
    pub api_version: String,
    pub runtime_name: String,
    pub runtime_path: String,
    pub runtime_version: String,
    pub oci_spec_version: String,
    pub cgroup_manager: String,
}
impl PodmanEngineIdentity {
    fn valid(&self) -> bool {
        let fields = [
            &self.version,
            &self.api_version,
            &self.runtime_name,
            &self.runtime_version,
            &self.oci_spec_version,
            &self.cgroup_manager,
        ];
        fields.iter().all(|s| {
            !s.is_empty()
                && s.len() <= 128
                && s.bytes()
                    .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'-' | b'_' | b'+'))
        }) && Path::new(&self.runtime_path).is_absolute()
            && Path::new(&self.runtime_path)
                .components()
                .all(|c| matches!(c, Component::RootDir | Component::Normal(_)))
    }
}
/// Explicit host-provisioned, root-owned Podman storage roots and store identity.
/// The authority is inert until a durable init/start protocol consumes its witness.
pub struct PodmanStorageAuthority {
    graph_path: PathBuf,
    run_path: PathBuf,
    graph: OwnedFd,
    run: OwnedFd,
    graph_identity: (u64, u64),
    run_identity: (u64, u64),
    driver: String,
    identity: PodmanEngineIdentity,
    generation: EngineGeneration,
}
impl PodmanStorageAuthority {
    pub fn open(
        graph_path: PathBuf,
        run_path: PathBuf,
        driver: String,
        identity: PodmanEngineIdentity,
        generation: EngineGeneration,
    ) -> io::Result<Self> {
        if !identity.valid()
            || driver.is_empty()
            || driver.len() > 32
            || !driver
                .bytes()
                .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
            || graph_path == run_path
        {
            return Err(denied());
        }
        let (graph, graph_identity) = pin(&graph_path)?;
        let (run, run_identity) = pin(&run_path)?;
        Ok(Self {
            graph_path,
            run_path,
            graph,
            run,
            graph_identity,
            run_identity,
            driver,
            identity,
            generation,
        })
    }
    pub(super) fn generation(&self) -> &EngineGeneration {
        &self.generation
    }
    fn revalidate(&self) -> io::Result<()> {
        if checked_dir(&self.graph)? != self.graph_identity
            || checked_dir(&self.run)? != self.run_identity
            || pin(&self.graph_path)?.1 != self.graph_identity
            || pin(&self.run_path)?.1 != self.run_identity
        {
            return Err(denied());
        }
        Ok(())
    }
    /// Compare a native libpod info response with the pinned host configuration.
    pub fn verify_engine_info(&self, info: &serde_json::Value) -> io::Result<()> {
        self.revalidate()?;
        let string = |pointer: &str| info.pointer(pointer).and_then(serde_json::Value::as_str);
        if info
            .pointer("/host/security/rootless")
            .and_then(serde_json::Value::as_bool)
            != Some(false)
            || string("/store/graphRoot") != self.graph_path.to_str()
            || string("/store/runRoot") != self.run_path.to_str()
            || string("/store/graphDriverName") != Some(self.driver.as_str())
            || string("/version/Version") != Some(self.identity.version.as_str())
            || string("/version/APIVersion") != Some(self.identity.api_version.as_str())
            || string("/host/ociRuntime/name") != Some(self.identity.runtime_name.as_str())
            || string("/host/ociRuntime/path") != Some(self.identity.runtime_path.as_str())
            || !string("/host/ociRuntime/version")
                .is_some_and(|report| self.runtime_report_matches(report))
            || string("/host/cgroupManager") != Some(self.identity.cgroup_manager.as_str())
        {
            return Err(denied());
        }
        self.revalidate()
    }

    fn runtime_report_matches(&self, report: &str) -> bool {
        if report.len() > 4096 {
            return false;
        }
        let mut lines = report.lines();
        let expected = format!(
            "{} version {}",
            self.identity.runtime_name, self.identity.runtime_version
        );
        if lines.next() != Some(expected.as_str()) {
            return false;
        }
        let mut spec = lines.filter_map(|line| line.strip_prefix("spec: "));
        spec.next() == Some(self.identity.oci_spec_version.as_str()) && spec.next().is_none()
    }

    /// Read only the exact initialized container's root-owned OCI configuration.
    /// This is a witness acquisition primitive, not an OCI policy verifier.
    pub fn read_initialized_spec(
        &self,
        id: &FullContainerId,
        inspect: &serde_json::Value,
    ) -> io::Result<Vec<u8>> {
        self.read_spec_in_state(id, inspect, "initialized")
    }

    fn read_spec_in_state(
        &self,
        id: &FullContainerId,
        inspect: &serde_json::Value,
        state: &str,
    ) -> io::Result<Vec<u8>> {
        self.revalidate()?;
        let relative = format!("{}-containers/{}/userdata", self.driver, id.as_str());
        let static_dir = self.graph_path.join(&relative);
        if inspect.pointer("/Id").and_then(|v| v.as_str()) != Some(id.as_str())
            || inspect.pointer("/State/Status").and_then(|v| v.as_str()) != Some(state)
            || inspect.pointer("/State/Running").and_then(|v| v.as_bool()) != Some(false)
            || inspect.pointer("/StaticDir").and_then(|v| v.as_str()) != static_dir.to_str()
            || inspect.pointer("/OCIConfigPath").and_then(|v| v.as_str())
                != static_dir.join("config.json").to_str()
        {
            return Err(denied());
        }
        let mut parent = rustix::io::fcntl_dupfd_cloexec(&self.graph, 0)?;
        for part in relative.split('/') {
            let fd = openat2(
                &parent,
                part,
                OFlags::RDONLY | OFlags::DIRECTORY | OFlags::CLOEXEC,
                Mode::empty(),
                ResolveFlags::BENEATH | ResolveFlags::NO_SYMLINKS | ResolveFlags::NO_MAGICLINKS,
            )?;
            checked_dir(&fd)?;
            parent = fd;
        }
        let fd = openat2(
            &parent,
            "config.json",
            OFlags::RDONLY | OFlags::CLOEXEC | OFlags::NONBLOCK,
            Mode::empty(),
            ResolveFlags::BENEATH | ResolveFlags::NO_SYMLINKS | ResolveFlags::NO_MAGICLINKS,
        )?;
        let st = fstat(&fd)?;
        if st.st_uid != 0
            || st.st_mode & 0o022 != 0
            || FileType::from_raw_mode(st.st_mode) != FileType::RegularFile
            || st.st_size > 1_048_576
        {
            return Err(denied());
        }
        let mut bytes = Vec::new();
        let mut file = File::from(fd);
        (&mut file).take(1_048_577).read_to_end(&mut bytes)?;
        let after = fstat(&file)?;
        if st.st_dev != after.st_dev
            || st.st_ino != after.st_ino
            || st.st_size != after.st_size
            || st.st_mtime != after.st_mtime
            || st.st_mtime_nsec != after.st_mtime_nsec
            || st.st_ctime != after.st_ctime
            || st.st_ctime_nsec != after.st_ctime_nsec
            || bytes.len() > 1_048_576
        {
            return Err(denied());
        }
        let rebound_parent = openat2(
            &self.graph,
            relative.as_str(),
            OFlags::RDONLY | OFlags::DIRECTORY | OFlags::CLOEXEC,
            Mode::empty(),
            ResolveFlags::BENEATH | ResolveFlags::NO_SYMLINKS | ResolveFlags::NO_MAGICLINKS,
        )?;
        if checked_dir(&rebound_parent)? != checked_dir(&parent)? {
            return Err(denied());
        }
        let rebound_file = openat2(
            &rebound_parent,
            "config.json",
            OFlags::RDONLY | OFlags::CLOEXEC | OFlags::NONBLOCK,
            Mode::empty(),
            ResolveFlags::BENEATH | ResolveFlags::NO_SYMLINKS | ResolveFlags::NO_MAGICLINKS,
        )?;
        let rebound = fstat(rebound_file)?;
        if rebound.st_dev != after.st_dev || rebound.st_ino != after.st_ino {
            return Err(denied());
        }
        self.revalidate()?;
        Ok(bytes)
    }
}

/// Volatile, independently acquired storage witness for an initialized container.
/// The paths are derived from authenticated inventory and the pinned store, never
/// from the OCI configuration. Losing this value leaves custody charged.
pub(super) struct PodmanPathWitness {
    rootfs: PathBuf,
    bundle: PathBuf,
    run_state: PathBuf,
    identities: [(u64, u64); 3],
    handles: [OwnedFd; 3],
}

impl PodmanPathWitness {
    pub(super) fn rootfs(&self) -> &Path {
        &self.rootfs
    }

    pub(super) fn revalidate(&self, storage: &PodmanStorageAuthority) -> io::Result<()> {
        storage.revalidate()?;
        for ((path, fd), identity) in [&self.rootfs, &self.bundle, &self.run_state]
            .into_iter()
            .zip(&self.handles)
            .zip(self.identities)
        {
            if checked_dir(fd)? != identity || pin(path)?.1 != identity {
                return Err(denied());
            }
        }
        storage.revalidate()
    }

    pub(super) fn verify_absent(&self, storage: &PodmanStorageAuthority) -> io::Result<()> {
        storage.revalidate()?;
        for (base, path) in [
            (&storage.graph, &self.rootfs),
            (&storage.graph, &self.bundle),
            (&storage.run, &self.run_state),
        ] {
            let root = if std::ptr::eq(base, &storage.graph) {
                &storage.graph_path
            } else {
                &storage.run_path
            };
            let relative = path.strip_prefix(root).map_err(|_| denied())?;
            match openat2(
                base,
                relative,
                OFlags::PATH | OFlags::CLOEXEC,
                Mode::empty(),
                ResolveFlags::BENEATH | ResolveFlags::NO_SYMLINKS | ResolveFlags::NO_MAGICLINKS,
            ) {
                Err(rustix::io::Errno::NOENT) => {}
                _ => return Err(denied()),
            }
        }
        storage.revalidate()
    }
}

/// Durable identities for the three canonical cleanup entries. Serialized input
/// is untrusted and is validated again before it can be used.
#[derive(Debug, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(deny_unknown_fields)]
#[allow(dead_code)]
pub(super) struct PodmanCleanupPaths {
    container_id: String,
    vfs_layer: String,
    graph_identity: (u64, u64),
    run_identity: (u64, u64),
    identities: [(u64, u64); 3],
}

impl PodmanCleanupPaths {
    pub(super) fn validate_for_container(&self, container: &str) -> io::Result<()> {
        FullContainerId::new(&self.container_id)?;
        FullContainerId::new(&self.vfs_layer)?;
        if self.container_id != container {
            return Err(denied());
        }
        Ok(())
    }
}

#[allow(dead_code)]
impl PodmanStorageAuthority {
    pub(super) fn cleanup_paths(
        &self,
        id: &FullContainerId,
        witness: &PodmanPathWitness,
    ) -> io::Result<PodmanCleanupPaths> {
        if self.driver != "vfs" {
            return Err(denied());
        }
        witness.revalidate(self)?;
        let layer = witness
            .rootfs
            .strip_prefix(self.graph_path.join("vfs/dir"))
            .map_err(|_| denied())?;
        let layer = match (layer.components().next(), layer.components().nth(1)) {
            (Some(Component::Normal(name)), None) => name.to_str().ok_or_else(denied)?,
            _ => return Err(denied()),
        };
        FullContainerId::new(layer)?;
        if witness.bundle != self.graph_path.join("vfs-containers").join(id.as_str())
            || witness.run_state != self.run_path.join("vfs-containers").join(id.as_str())
        {
            return Err(denied());
        }
        Ok(PodmanCleanupPaths {
            container_id: id.as_str().to_owned(),
            vfs_layer: layer.to_owned(),
            graph_identity: self.graph_identity,
            run_identity: self.run_identity,
            identities: witness.identities,
        })
    }

    /// Acquire a cleanup record only for an independently inspected created container.
    /// Inputs must come from the authenticated engine session; no storage is created.
    pub(super) fn acquire_created_cleanup_paths(
        &self,
        id: &FullContainerId,
        info: &serde_json::Value,
        native: &serde_json::Value,
        compatibility: &serde_json::Value,
        mounted: &serde_json::Value,
    ) -> io::Result<PodmanCleanupPaths> {
        self.verify_engine_info(info)?;
        if self.driver != "vfs"
            || std::fs::canonicalize(&self.graph_path)?.as_os_str() != self.graph_path.as_os_str()
            || std::fs::canonicalize(&self.run_path)?.as_os_str() != self.run_path.as_os_str()
        {
            return Err(denied());
        }
        for inspect in [native, compatibility] {
            if inspect.pointer("/Id").and_then(|v| v.as_str()) != Some(id.as_str())
                || inspect.pointer("/State/Status").and_then(|v| v.as_str()) != Some("created")
                || inspect.pointer("/State/Running").and_then(|v| v.as_bool()) != Some(false)
            {
                return Err(denied());
            }
        }
        let bundle = self.graph_path.join("vfs-containers").join(id.as_str());
        let static_dir = bundle.join("userdata");
        // Podman omits OCIConfigPath before it writes the initialized bundle.
        if native.pointer("/StaticDir").and_then(|v| v.as_str()) != static_dir.to_str()
            || native
                .get("OCIConfigPath")
                .is_some_and(|value| value.as_str() != Some(""))
        {
            return Err(denied());
        }
        let index = self.read_created_index()?;
        let layer = created_index_layer(&index, id)?;
        let rootfs = self.graph_path.join("vfs/dir").join(&layer);
        let run_state = self.run_path.join("vfs-containers").join(id.as_str());
        let (root_fd, root_id) = pin(&rootfs)?;
        let (bundle_fd, bundle_id) = pin(&bundle)?;
        let (run_fd, run_id) = pin(&run_state)?;
        let (static_fd, static_id) = pin(&static_dir)?;
        match openat2(
            &static_fd,
            "config.json",
            OFlags::PATH | OFlags::CLOEXEC,
            Mode::empty(),
            ResolveFlags::BENEATH | ResolveFlags::NO_SYMLINKS | ResolveFlags::NO_MAGICLINKS,
        ) {
            Err(rustix::io::Errno::NOENT) => {}
            _ => return Err(denied()),
        }
        let mounts = mounted.as_object().ok_or_else(denied)?;
        for key in mounts.keys() {
            FullContainerId::new(key)?;
        }
        ensure_unmounted_without_conflict(mounts, id, &rootfs)?;
        let witness = PodmanPathWitness {
            rootfs,
            bundle,
            run_state,
            identities: [root_id, bundle_id, run_id],
            handles: [root_fd, bundle_fd, run_fd],
        };
        let record = self.cleanup_paths(id, &witness)?;
        if checked_dir(&static_fd)? != static_id
            || pin(&static_dir)?.1 != static_id
            || self.read_created_index()? != index
        {
            return Err(denied());
        }
        match openat2(
            &static_fd,
            "config.json",
            OFlags::PATH | OFlags::CLOEXEC,
            Mode::empty(),
            ResolveFlags::BENEATH | ResolveFlags::NO_SYMLINKS | ResolveFlags::NO_MAGICLINKS,
        ) {
            Err(rustix::io::Errno::NOENT) => {}
            _ => return Err(denied()),
        }
        self.verify_engine_info(info)?;
        Ok(record)
    }

    fn read_created_index(&self) -> io::Result<Vec<u8>> {
        self.revalidate()?;
        let parent = openat2(
            &self.graph,
            "vfs-containers",
            OFlags::RDONLY | OFlags::DIRECTORY | OFlags::CLOEXEC,
            Mode::empty(),
            ResolveFlags::BENEATH | ResolveFlags::NO_SYMLINKS | ResolveFlags::NO_MAGICLINKS,
        )?;
        let parent_id = checked_dir(&parent)?;
        let open_index = |parent: &OwnedFd| {
            openat2(
                parent,
                "containers.json",
                OFlags::RDONLY | OFlags::CLOEXEC | OFlags::NONBLOCK,
                Mode::empty(),
                ResolveFlags::BENEATH | ResolveFlags::NO_SYMLINKS | ResolveFlags::NO_MAGICLINKS,
            )
        };
        let file = File::from(open_index(&parent)?);
        let before = fstat(&file)?;
        if before.st_uid != 0
            || before.st_mode & 0o077 != 0
            || FileType::from_raw_mode(before.st_mode) != FileType::RegularFile
            || before.st_size < 0
            || before.st_size > 1_048_576
        {
            return Err(denied());
        }
        let mut bytes = Vec::new();
        (&file).take(1_048_577).read_to_end(&mut bytes)?;
        let after = fstat(&file)?;
        if bytes.len() > 1_048_576
            || before.st_dev != after.st_dev
            || before.st_ino != after.st_ino
            || before.st_size != after.st_size
            || before.st_mtime != after.st_mtime
            || before.st_mtime_nsec != after.st_mtime_nsec
            || before.st_ctime != after.st_ctime
            || before.st_ctime_nsec != after.st_ctime_nsec
        {
            return Err(denied());
        }
        let rebound = openat2(
            &self.graph,
            "vfs-containers",
            OFlags::RDONLY | OFlags::DIRECTORY | OFlags::CLOEXEC,
            Mode::empty(),
            ResolveFlags::BENEATH | ResolveFlags::NO_SYMLINKS | ResolveFlags::NO_MAGICLINKS,
        )?;
        let rebound_file = fstat(open_index(&rebound)?)?;
        if checked_dir(&rebound)? != parent_id
            || rebound_file.st_dev != after.st_dev
            || rebound_file.st_ino != after.st_ino
        {
            return Err(denied());
        }
        self.revalidate()?;
        Ok(bytes)
    }

    fn cleanup_relatives(
        &self,
        id: &FullContainerId,
        record: &PodmanCleanupPaths,
    ) -> io::Result<[String; 3]> {
        self.revalidate()?;
        FullContainerId::new(&record.vfs_layer)?;
        if self.driver != "vfs"
            || record.container_id != id.as_str()
            || record.graph_identity != self.graph_identity
            || record.run_identity != self.run_identity
        {
            return Err(denied());
        }
        Ok([
            format!("vfs/dir/{}", record.vfs_layer),
            format!("vfs-containers/{}", id.as_str()),
            format!("vfs-containers/{}", id.as_str()),
        ])
    }

    /// Rebind the stored identities to the authenticated engine inventory and store.
    pub(super) fn revalidate_cleanup_paths(
        &self,
        id: &FullContainerId,
        record: &PodmanCleanupPaths,
        info: &serde_json::Value,
        mounted: &serde_json::Value,
    ) -> io::Result<()> {
        self.verify_engine_info(info)?;
        let paths = self.cleanup_relatives(id, record)?;
        if mounted_rootfs(&self.graph_path, id, mounted)? != self.graph_path.join(&paths[0]) {
            return Err(denied());
        }
        self.revalidate_cleanup_identities(&paths, record)?;
        self.verify_engine_info(info)
    }

    pub(super) fn revalidate_cold_initialized(
        &self,
        id: &FullContainerId,
        record: &PodmanCleanupPaths,
        info: &serde_json::Value,
        mounted: &serde_json::Value,
        native: &serde_json::Value,
    ) -> io::Result<()> {
        self.revalidate_cleanup_paths(id, record, info, mounted)?;
        let paths = self.cleanup_relatives(id, record)?;
        let rootfs = self.graph_path.join(&paths[0]);
        let bytes = self.read_initialized_spec(id, native)?;
        let spec: serde_json::Value = serde_json::from_slice(&bytes).map_err(|_| denied())?;
        if spec.pointer("/root/path").and_then(|v| v.as_str()) != rootfs.to_str() {
            return Err(denied());
        }
        self.revalidate_cleanup_paths(id, record, info, mounted)
    }

    fn revalidate_cleanup_identities(
        &self,
        paths: &[String; 3],
        record: &PodmanCleanupPaths,
    ) -> io::Result<()> {
        for ((base, path), expected) in [&self.graph, &self.graph, &self.run]
            .into_iter()
            .zip(paths)
            .zip(record.identities)
        {
            let mut parent = rustix::io::fcntl_dupfd_cloexec(base, 0)?;
            for part in path.split('/') {
                parent = openat2(
                    &parent,
                    part,
                    OFlags::RDONLY | OFlags::DIRECTORY | OFlags::CLOEXEC,
                    Mode::empty(),
                    ResolveFlags::BENEATH | ResolveFlags::NO_SYMLINKS | ResolveFlags::NO_MAGICLINKS,
                )?;
                checked_dir(&parent)?;
            }
            if checked_dir(&parent)? != expected {
                return Err(denied());
            }
        }
        Ok(())
    }

    /// Prove a stopped container still owns its protected paths and OCI witness.
    pub(super) fn revalidate_exited_cleanup(
        &self,
        id: &FullContainerId,
        record: &PodmanCleanupPaths,
        info: &serde_json::Value,
        mounted: &serde_json::Value,
        native: &serde_json::Value,
        digest: &str,
    ) -> io::Result<()> {
        use sha2::{Digest, Sha256};
        self.verify_engine_info(info)?;
        let paths = self.cleanup_relatives(id, record)?;
        let rootfs = self.graph_path.join(&paths[0]);
        let entries = mounted.as_object().ok_or_else(denied)?;
        ensure_unmounted_without_conflict(entries, id, &rootfs)?;
        self.revalidate_cleanup_identities(&paths, record)?;
        let bytes = self.read_spec_in_state(id, native, "exited")?;
        let actual: String = Sha256::digest(&bytes)
            .iter()
            .map(|b| format!("{b:02x}"))
            .collect();
        let spec: serde_json::Value = serde_json::from_slice(&bytes).map_err(|_| denied())?;
        if actual != digest
            || spec.pointer("/root/path").and_then(|v| v.as_str()) != rootfs.to_str()
        {
            return Err(denied());
        }
        self.revalidate_cleanup_identities(&paths, record)?;
        self.verify_engine_info(info)
    }

    /// Confirm that every exact canonical entry is absent under the same roots.
    pub(super) fn verify_cleanup_paths_absent(
        &self,
        id: &FullContainerId,
        record: &PodmanCleanupPaths,
        info: &serde_json::Value,
    ) -> io::Result<()> {
        self.verify_engine_info(info)?;
        let paths = self.cleanup_relatives(id, record)?;
        for (base, path) in [&self.graph, &self.graph, &self.run]
            .into_iter()
            .zip(&paths)
        {
            match openat2(
                base,
                path.as_str(),
                OFlags::PATH | OFlags::CLOEXEC,
                Mode::empty(),
                ResolveFlags::BENEATH | ResolveFlags::NO_SYMLINKS | ResolveFlags::NO_MAGICLINKS,
            ) {
                Err(rustix::io::Errno::NOENT) => {}
                _ => return Err(denied()),
            }
        }
        self.verify_engine_info(info)
    }
}

// Only the fields that define the storage mapping are consumed. Serde rejects
// missing, null, wrong-typed, and duplicate occurrences of these fields.
#[derive(serde::Deserialize)]
struct CreatedIndexEntry {
    id: String,
    layer: String,
}

fn created_index_layer(bytes: &[u8], id: &FullContainerId) -> io::Result<String> {
    let entries: Vec<CreatedIndexEntry> = serde_json::from_slice(bytes).map_err(|_| denied())?;
    let mut ids = std::collections::HashSet::new();
    let mut layers = std::collections::HashSet::new();
    let mut found = None;
    for entry in &entries {
        FullContainerId::new(&entry.id)?;
        FullContainerId::new(&entry.layer)?;
        if !ids.insert(&entry.id) || !layers.insert(&entry.layer) {
            return Err(denied());
        }
        if entry.id == id.as_str() {
            found = Some(entry.layer.clone());
        }
    }
    found.ok_or_else(denied)
}

fn ensure_unmounted_without_conflict(
    entries: &serde_json::Map<String, serde_json::Value>,
    id: &FullContainerId,
    rootfs: &Path,
) -> io::Result<()> {
    if entries.contains_key(id.as_str()) {
        return Err(denied());
    }
    let canonical = rootfs.canonicalize()?;
    for value in entries.values() {
        let path = value.as_str().ok_or_else(denied)?;
        if Path::new(path).canonicalize()? == canonical {
            return Err(denied());
        }
    }
    Ok(())
}

fn mounted_rootfs(
    graph: &Path,
    id: &FullContainerId,
    mounted: &serde_json::Value,
) -> io::Result<PathBuf> {
    let entries = mounted.as_object().ok_or_else(denied)?;
    let value = entries
        .get(id.as_str())
        .and_then(serde_json::Value::as_str)
        .ok_or_else(denied)?;
    if entries
        .values()
        .filter(|v| v.as_str() == Some(value))
        .count()
        != 1
    {
        return Err(denied());
    }
    let rootfs = PathBuf::from(value);
    let parent = graph.join("vfs/dir");
    let leaf = rootfs.strip_prefix(&parent).map_err(|_| denied())?;
    let mut components = leaf.components();
    let name = match (components.next(), components.next()) {
        (Some(Component::Normal(name)), None) => name.to_str().ok_or_else(denied)?,
        _ => return Err(denied()),
    };
    FullContainerId::new(name)?;
    Ok(rootfs)
}

impl PodmanStorageAuthority {
    /// Bind exactly one mounted ID to an owner-controlled VFS rootfs and pin
    /// the independently derived per-container storage paths.
    pub(super) fn acquire_paths(
        &self,
        id: &FullContainerId,
        mounted: &serde_json::Value,
    ) -> io::Result<PodmanPathWitness> {
        self.revalidate()?;
        if self.driver != "vfs" {
            return Err(denied());
        }
        let rootfs = mounted_rootfs(&self.graph_path, id, mounted)?;
        let bundle = self.graph_path.join("vfs-containers").join(id.as_str());
        let run_state = self.run_path.join("vfs-containers").join(id.as_str());
        let (root_fd, root_id) = pin(&rootfs)?;
        let (bundle_fd, bundle_id) = pin(&bundle)?;
        let (run_fd, run_id) = pin(&run_state)?;
        self.revalidate()?;
        Ok(PodmanPathWitness {
            rootfs,
            bundle,
            run_state,
            identities: [root_id, bundle_id, run_id],
            handles: [root_fd, bundle_fd, run_fd],
        })
    }

    pub(super) fn policy_paths(&self) -> (&Path, &Path, &PodmanEngineIdentity) {
        (&self.graph_path, &self.run_path, &self.identity)
    }
}

#[cfg(test)]
mod tests;
