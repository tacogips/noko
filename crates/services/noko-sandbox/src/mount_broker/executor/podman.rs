pub(in crate::mount_broker) mod candidate;

use super::*;
use crate::mount_broker::{
    podman_authority::{PodmanCleanupPaths, PodmanPathWitness},
    podman_oci::{TrustedPodmanPaths, verify_constraints},
};
use sha2::{Digest, Sha256};

const IMAGE_PATH: &str = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin";

pub(super) struct Witness {
    paths: PodmanPathWitness,
    spec: CreateSpec,
}

fn json_get(engine: &DockerEngine<'_>, path: &str) -> io::Result<Value> {
    let (status, body) = engine.request("GET", path, None)?;
    if status != 200 {
        return Err(invalid());
    }
    serde_json::from_slice(&body).map_err(|_| invalid())
}

pub(super) fn image(engine: &DockerEngine<'_>, image: &str) -> io::Result<()> {
    let id = image.strip_prefix("sha256:").ok_or_else(invalid)?;
    FullContainerId::new(id)?;
    let value = json_get(engine, &format!("{}{id}/json", codec::PODMAN_IMAGE_PREFIX))?;
    verify_image(id, &value)
}

fn verify_image(id: &str, value: &Value) -> io::Result<()> {
    if value.get("Id").and_then(Value::as_str) != Some(id) {
        return Err(invalid());
    }
    let config = value
        .get("Config")
        .and_then(Value::as_object)
        .ok_or_else(invalid)?;
    // Podman omits Env from the image config when no entries are set.
    match config.get("Env") {
        None | Some(Value::Null) => Ok(()),
        Some(Value::Array(env))
            if env.as_slice() == [Value::String(format!("PATH={IMAGE_PATH}"))] =>
        {
            Ok(())
        }
        _ => Err(invalid()),
    }
}

fn native_inspect(engine: &DockerEngine<'_>, id: &FullContainerId) -> io::Result<Value> {
    json_get(
        engine,
        &format!("{}{}/json", codec::PODMAN_CONTAINER_PREFIX, id.as_str()),
    )
}

fn mounted(engine: &DockerEngine<'_>) -> io::Result<Value> {
    json_get(engine, codec::PODMAN_MOUNTED_PATH)
}

pub(super) fn created_cleanup_paths(
    engine: &DockerEngine<'_>,
    id: &FullContainerId,
    compatibility: &Value,
) -> io::Result<PodmanCleanupPaths> {
    engine.preflight_podman()?;
    let storage = engine.config.podman_storage().ok_or_else(invalid)?;
    let info = json_get(engine, codec::PODMAN_INFO_PATH)?;
    let native = native_inspect(engine, id)?;
    let mounts = mounted(engine)?;
    storage.acquire_created_cleanup_paths(id, &info, &native, compatibility, &mounts)
}

fn remove_exact(engine: &DockerEngine<'_>, id: &FullContainerId) -> io::Result<()> {
    let (status, _) = engine.request(
        "DELETE",
        &format!(
            "{}{}?force=1&timeout=0",
            codec::PODMAN_CONTAINER_PREFIX,
            id.as_str()
        ),
        None,
    )?;
    if !matches!(status, 200 | 404) {
        return Err(invalid());
    }
    Ok(())
}

impl DockerEngine<'_> {
    pub(in crate::mount_broker) fn reconcile_cold_podman_removal(
        &self,
        id: &FullContainerId,
        paths: &PodmanCleanupPaths,
        init_submitted: bool,
    ) -> io::Result<()> {
        self.preflight_podman()?;
        let storage = self.config.podman_storage().ok_or_else(invalid)?;
        let info = json_get(self, codec::PODMAN_INFO_PATH)?;
        let (status, body) = self.request(
            "GET",
            &format!("{}{}/json", codec::PODMAN_CONTAINER_PREFIX, id.as_str()),
            None,
        )?;
        match status {
            200 => {
                let native: Value = serde_json::from_slice(&body).map_err(|_| invalid())?;
                let compatibility = self.inspect_exact(id)?.ok_or_else(invalid)?;
                let mounts = mounted(self)?;
                match native.pointer("/State/Status").and_then(Value::as_str) {
                    Some("created") => {
                        if storage.acquire_created_cleanup_paths(
                            id,
                            &info,
                            &native,
                            &compatibility,
                            &mounts,
                        )? != *paths
                        {
                            return Err(invalid());
                        }
                    }
                    Some("initialized") if init_submitted => {
                        if native.get("Id").and_then(Value::as_str) != Some(id.as_str())
                            || native.pointer("/State/Running").and_then(Value::as_bool)
                                != Some(false)
                            || compatibility.get("Id").and_then(Value::as_str) != Some(id.as_str())
                            || compatibility
                                .pointer("/State/Status")
                                .and_then(Value::as_str)
                                != Some("created")
                            || compatibility
                                .pointer("/State/Running")
                                .and_then(Value::as_bool)
                                != Some(false)
                        {
                            return Err(invalid());
                        }
                        storage.revalidate_cold_initialized(id, paths, &info, &mounts, &native)?;
                    }
                    _ => return Err(invalid()),
                }
                remove_exact(self, id)?;
            }
            404 => {}
            _ => return Err(invalid()),
        }
        self.prove_podman_cleanup_absent(id, paths)
    }

    pub(in crate::mount_broker) fn reconcile_podman_removal(
        &self,
        id: &FullContainerId,
        paths: &PodmanCleanupPaths,
        digest: &str,
    ) -> io::Result<()> {
        self.preflight_podman()?;
        let storage = self.config.podman_storage().ok_or_else(invalid)?;
        let info = json_get(self, codec::PODMAN_INFO_PATH)?;
        let (status, body) = self.request(
            "GET",
            &format!("{}{}/json", codec::PODMAN_CONTAINER_PREFIX, id.as_str()),
            None,
        )?;
        match status {
            200 => {
                let native: Value = serde_json::from_slice(&body).map_err(|_| invalid())?;
                let compatibility = self.inspect_exact(id)?.ok_or_else(invalid)?;
                if native.get("Id").and_then(Value::as_str) != Some(id.as_str()) {
                    return Err(invalid());
                }
                let mounts = mounted(self)?;
                if mounts
                    .as_object()
                    .ok_or_else(invalid)?
                    .contains_key(id.as_str())
                {
                    storage.revalidate_cleanup_paths(id, paths, &info, &mounts)?;
                } else {
                    if compatibility
                        .pointer("/State/Status")
                        .and_then(Value::as_str)
                        != Some("exited")
                        || compatibility
                            .pointer("/State/Running")
                            .and_then(Value::as_bool)
                            != Some(false)
                    {
                        return Err(invalid());
                    }
                    storage
                        .revalidate_exited_cleanup(id, paths, &info, &mounts, &native, digest)?;
                }
                remove_exact(self, id)?;
            }
            404 => {}
            _ => return Err(invalid()),
        }
        self.prove_podman_cleanup_absent(id, paths)
    }

    fn prove_podman_cleanup_absent(
        &self,
        id: &FullContainerId,
        paths: &PodmanCleanupPaths,
    ) -> io::Result<()> {
        let storage = self.config.podman_storage().ok_or_else(invalid)?;
        self.preflight_podman()?;
        let (status, _) = self.request(
            "GET",
            &format!("{}{}/json", codec::PODMAN_CONTAINER_PREFIX, id.as_str()),
            None,
        )?;
        if status != 404
            || self.inspect_exact(id)?.is_some()
            || mounted(self)?
                .as_object()
                .ok_or_else(invalid)?
                .contains_key(id.as_str())
        {
            return Err(invalid());
        }
        let info = json_get(self, codec::PODMAN_INFO_PATH)?;
        storage.verify_cleanup_paths_absent(id, paths, &info)
    }
}

impl Witness {
    pub(super) fn acquire(
        engine: &DockerEngine<'_>,
        id: &FullContainerId,
        spec: CreateSpec,
    ) -> io::Result<Self> {
        let storage = engine.config.podman_storage().ok_or_else(invalid)?;
        engine.preflight_podman()?;
        let paths = storage.acquire_paths(id, &mounted(engine)?)?;
        let witness = Self { paths, spec };
        witness.digest(engine, id)?;
        Ok(witness)
    }

    pub(super) fn digest(
        &self,
        engine: &DockerEngine<'_>,
        id: &FullContainerId,
    ) -> io::Result<String> {
        let storage = engine.config.podman_storage().ok_or_else(invalid)?;
        engine.preflight_podman()?;
        self.paths.revalidate(storage)?;
        let current = storage.acquire_paths(id, &mounted(engine)?)?;
        if current.rootfs() != self.paths.rootfs() {
            return Err(invalid());
        }
        let inspect = native_inspect(engine, id)?;
        let bytes = storage.read_initialized_spec(id, &inspect)?;
        let oci: Value = serde_json::from_slice(&bytes).map_err(|_| invalid())?;
        let (graph_root, run_root, identity) = storage.policy_paths();
        let paths = TrustedPodmanPaths {
            graph_root,
            run_root,
            rootfs: self.paths.rootfs(),
            image_path: IMAGE_PATH,
        };
        if !verify_constraints(&self.spec, id.as_str(), &paths, identity, &oci) {
            return Err(invalid());
        }
        self.paths.revalidate(storage)?;
        Ok(Sha256::digest(&bytes)
            .iter()
            .map(|b| format!("{b:02x}"))
            .collect())
    }

    pub(super) fn durable_record(
        &self,
        engine: &DockerEngine<'_>,
        id: &FullContainerId,
    ) -> io::Result<(String, PodmanCleanupPaths)> {
        let digest = self.digest(engine, id)?;
        let storage = engine.config.podman_storage().ok_or_else(invalid)?;
        let paths = storage.cleanup_paths(id, &self.paths)?;
        Ok((digest, paths))
    }

    pub(super) fn remove(&self, engine: &DockerEngine<'_>, id: &FullContainerId) -> io::Result<()> {
        engine.preflight_podman()?;
        // Compatibility removal ignores the timeout. Use native force removal
        // with no grace period so a resistant process cannot consume the
        // broker's teardown budget before exact absence can be observed.
        remove_exact(engine, id)?;
        self.absent(engine, id)
    }

    fn absent(&self, engine: &DockerEngine<'_>, id: &FullContainerId) -> io::Result<()> {
        let storage = engine.config.podman_storage().ok_or_else(invalid)?;
        engine.preflight_podman()?;
        let (status, _) = engine.request(
            "GET",
            &format!("{}{}/json", codec::PODMAN_CONTAINER_PREFIX, id.as_str()),
            None,
        )?;
        if status != 404 || engine.inspect_exact(id)?.is_some() {
            return Err(invalid());
        }
        if mounted(engine)?
            .as_object()
            .ok_or_else(invalid)?
            .contains_key(id.as_str())
        {
            return Err(invalid());
        }
        self.paths.verify_absent(storage)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn removal_uses_native_exact_id_and_zero_grace() {
        use std::{
            os::unix::{fs::PermissionsExt, net::UnixListener},
            thread,
        };

        let dir = tempfile::Builder::new()
            .prefix("d22-remove-")
            .tempdir_in(".")
            .unwrap();
        std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        let socket = std::fs::canonicalize(dir.path())
            .unwrap()
            .join("engine.sock");
        let listener = UnixListener::bind(&socket).unwrap();
        std::fs::set_permissions(&socket, std::fs::Permissions::from_mode(0o600)).unwrap();
        let server = thread::spawn(move || {
            let (mut stream, _) = listener.accept().unwrap();
            let mut request = Vec::new();
            while !request.ends_with(b"\r\n\r\n") {
                let mut byte = [0];
                stream.read_exact(&mut byte).unwrap();
                request.push(byte[0]);
            }
            assert!(String::from_utf8(request).unwrap().starts_with(&format!(
                "DELETE /v4.0.0/libpod/containers/{}?force=1&timeout=0 ",
                "a".repeat(64)
            )));
            stream
                .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")
                .unwrap();
        });
        let uid = rustix::process::getuid().as_raw();
        let config = HostEngineConfig::new(
            socket,
            uid,
            uid,
            crate::mount_broker::EngineGeneration::new("fixture").unwrap(),
        )
        .unwrap();
        let engine = DockerEngine {
            config: &config,
            profile: EngineProfile::PodmanCompat,
            control: EngineIoControl::new(Instant::now() + Duration::from_secs(10)),
        };
        remove_exact(&engine, &FullContainerId::new("a".repeat(64)).unwrap()).unwrap();
        server.join().unwrap();
    }

    #[test]
    fn image_identity_and_environment_are_exact() {
        let id = "a".repeat(64);
        assert!(verify_image(&id, &json!({"Id":id,"Config":{"Env":null}})).is_ok());
        assert!(
            verify_image(
                &id,
                &json!({"Id":id,"Config":{"Env":[format!("PATH={IMAGE_PATH}")]}})
            )
            .is_ok()
        );
        for env in [
            json!([]),
            json!(["PATH=/tmp"]),
            json!([format!("PATH={IMAGE_PATH}"), "EVIL=1"]),
            json!([format!("PATH={IMAGE_PATH}"), format!("PATH={IMAGE_PATH}")]),
        ] {
            assert!(verify_image(&id, &json!({"Id":id,"Config":{"Env":env}})).is_err());
        }
        assert!(verify_image(&id, &json!({"Id":"b".repeat(64),"Config":{"Env":null}})).is_err());
        assert!(verify_image(&id, &json!({"Id":id,"Config":{}})).is_ok());
        assert!(verify_image(&id, &json!({"Id":id})).is_err());
        assert!(verify_image(&id, &json!({"Id":id,"Config":null})).is_err());
    }
}
