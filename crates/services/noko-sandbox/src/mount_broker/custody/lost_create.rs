//! Recovery discovers authenticated attempts solely to remove them.
use super::*;
use crate::mount_broker::{DockerEngine, FullContainerId, HostEngineConfig};
use serde_json::Value;

#[derive(Debug, PartialEq, Eq)]
pub enum LostCreateOutcome {
    Adopted(FullContainerId),
    NotLost,
    Retained(&'static str),
}

trait LostCreateEngine {
    fn profile(&self) -> EngineProfile;
    fn by_name(&self, name: &str) -> io::Result<Option<Value>>;
    fn by_label(&self, attempt: &str) -> io::Result<Vec<String>>;
    fn by_id(&self, id: &FullContainerId) -> io::Result<Option<Value>>;
    fn remove(&self, id: &FullContainerId) -> io::Result<()>;
}
impl LostCreateEngine for DockerEngine<'_> {
    fn profile(&self) -> EngineProfile {
        self.profile()
    }
    fn by_name(&self, name: &str) -> io::Result<Option<Value>> {
        let (status, bytes) =
            self.request("GET", &format!("/v1.41/containers/{name}/json"), None)?;
        match status {
            404 => Ok(None),
            200 => Ok(Some(serde_json::from_slice(&bytes).map_err(|_| denied())?)),
            _ => Err(denied()),
        }
    }
    fn by_label(&self, attempt: &str) -> io::Result<Vec<String>> {
        // The validated attempt alphabet is URL-safe. All JSON punctuation is encoded.
        let path = format!(
            "/v1.41/containers/json?all=1&filters=%7B%22label%22%3A%5B%22io.noko.d22.attempt%3D{attempt}%22%5D%7D"
        );
        let (status, bytes) = self.request("GET", &path, None)?;
        if status != 200 {
            return Err(denied());
        }
        let values: Vec<Value> = serde_json::from_slice(&bytes).map_err(|_| denied())?;
        values
            .iter()
            .map(|v| {
                v.get("Id")
                    .and_then(Value::as_str)
                    .map(str::to_owned)
                    .ok_or_else(denied)
            })
            .collect()
    }
    fn by_id(&self, id: &FullContainerId) -> io::Result<Option<Value>> {
        self.inspect_exact(id)
    }
    fn remove(&self, id: &FullContainerId) -> io::Result<()> {
        let (status, _) = self.request(
            "DELETE",
            &format!("/v1.41/containers/{}?force=1", id.as_str()),
            None,
        )?;
        if !matches!(status, 204 | 404) || self.inspect_exact(id)?.is_some() {
            return Err(denied());
        }
        Ok(())
    }
}
impl Custody {
    /// Recover a lost create only for exact-ID removal; uncertain observations stay charged.
    pub fn reconcile_lost_create(
        &mut self,
        attempt: &str,
        config: &HostEngineConfig,
    ) -> io::Result<LostCreateOutcome> {
        if !valid_name(attempt) {
            return Err(denied());
        }
        self.journal.verify_binding()?;
        self.journal.validate_records_inner(false)?;
        self.journal.verify_no_pending(attempt)?;
        match engine::read_create_request(&self.journal, &format!("request-{attempt}")) {
            Ok(request) if request.profile == Some(EngineProfile::PodmanCompat) => {
                return self.reconcile_lost_podman(attempt, config, request);
            }
            Ok(_) => {}
            Err(e) if e.kind() == io::ErrorKind::NotFound => {}
            Err(e) => return Err(e),
        }
        let engine = DockerEngine::connect(config)?;
        self.reconcile_lost_create_with(attempt, config.generation().as_str(), &engine)
    }
    fn reconcile_lost_create_with(
        &mut self,
        attempt: &str,
        generation: &str,
        engine: &impl LostCreateEngine,
    ) -> io::Result<LostCreateOutcome> {
        if !valid_name(attempt) {
            return Err(denied());
        }
        let journal = &self.journal;
        journal.verify_binding()?;
        journal.validate_records_inner(false)?;
        journal.verify_no_pending(attempt)?;
        match engine::read_marker(journal, &format!("container-{attempt}")) {
            Ok(_) => return Ok(LostCreateOutcome::NotLost),
            Err(e) if e.kind() == io::ErrorKind::NotFound => (),
            Err(e) => return Err(e),
        }
        for kind in ["start", "remove"] {
            match engine::read_marker(journal, &format!("{kind}-{attempt}")) {
                Err(e) if e.kind() == io::ErrorKind::NotFound => (),
                _ => return Err(denied()),
            }
        }
        let intent = engine::read_marker(journal, &format!("intent-{attempt}"))?;
        let create = engine::read_marker(journal, &format!("create-{attempt}"))?;
        let request = match engine::read_create_request(journal, &format!("request-{attempt}")) {
            Err(e) if e.kind() == io::ErrorKind::NotFound => {
                return Ok(LostCreateOutcome::Retained("unidentified"));
            }
            other => other?,
        };
        if intent.engine != generation
            || create.engine != generation
            || request.engine != generation
        {
            return Err(denied());
        }
        let (Some(profile), Some(name), Some(nonce), Some(spec)) =
            (request.profile, request.name, request.nonce, request.spec)
        else {
            return Ok(LostCreateOutcome::Retained("legacy unidentified"));
        };
        // This recovery path can prove only Docker-compatible absence. Podman
        // also requires native absence and retirement of its storage witness.
        if profile == EngineProfile::PodmanCompat {
            return Ok(LostCreateOutcome::Retained("podman recovery unavailable"));
        }
        if profile != engine.profile() {
            return Ok(LostCreateOutcome::Retained("profile changed"));
        }
        let Some(found) = engine.by_name(&name)? else {
            return Ok(LostCreateOutcome::Retained("not found unsettled"));
        };
        let id = FullContainerId::new(found.get("Id").and_then(Value::as_str).ok_or_else(denied)?)?;
        let matches = engine.by_label(attempt)?;
        if matches.len() != 1 || matches[0] != id.as_str() {
            return Ok(LostCreateOutcome::Retained("ambiguous"));
        }
        let Some(observed) = engine.by_id(&id)? else {
            return Ok(LostCreateOutcome::Retained("missing exact id"));
        };
        if !verify_effective(&spec, attempt, &nonce, &name, id.as_str(), &observed) {
            return Ok(LostCreateOutcome::Retained(
                "unsupported effective configuration",
            ));
        }
        journal.verify_binding()?;
        journal.verify_no_pending(attempt)?;
        let marker = engine::Marker {
            version: 1,
            attempt: attempt.to_owned(),
            engine: generation.to_owned(),
            container: None,
        };
        match engine::read_marker(journal, &format!("cancel-{attempt}")) {
            Ok(existing) if existing.engine == generation => (),
            Err(e) if e.kind() == io::ErrorKind::NotFound => {
                engine::write_marker(journal, "cancel", &marker)?
            }
            _ => return Err(denied()),
        }
        let marker = engine::Marker {
            container: Some(id.as_str().to_owned()),
            ..marker
        };
        engine::write_marker(journal, "container", &marker)?;
        engine::write_marker(journal, "remove", &marker)?;
        self.reconcile_engine_removal_with(attempt, generation, |id| engine.remove(id))?;
        Ok(LostCreateOutcome::Adopted(id))
    }
}

mod podman;

#[cfg(test)]
mod tests {
    use super::*;
    use crate::mount_broker::custody::tests::{fixture, record, save};
    use serde_json::json;
    use std::cell::Cell;

    struct Fake {
        observed: Value,
        removes: Cell<usize>,
        profile: EngineProfile,
        found: bool,
        labels: Vec<String>,
    }
    impl LostCreateEngine for Fake {
        fn profile(&self) -> EngineProfile {
            self.profile
        }
        fn by_name(&self, _: &str) -> io::Result<Option<Value>> {
            Ok(self.found.then(|| self.observed.clone()))
        }
        fn by_label(&self, _: &str) -> io::Result<Vec<String>> {
            Ok(self.labels.clone())
        }
        fn by_id(&self, _: &FullContainerId) -> io::Result<Option<Value>> {
            Ok(Some(self.observed.clone()))
        }
        fn remove(&self, _: &FullContainerId) -> io::Result<()> {
            self.removes.set(self.removes.get() + 1);
            Ok(())
        }
    }
    fn test_workload() -> super::super::Workload {
        super::super::Workload {
            argv: vec!["/bin/tool".into(), "arg".into()],
            env: vec!["A=B".into()],
            working_dir: "/target".into(),
            memory_mib: 512,
            cpus: 1,
            pids: 128,
            stdin_len: None,
            stdin: None,
        }
    }
    fn fixture_observed(attempt: &str, name: &str, nonce: &str, spec: &CreateSpec) -> Value {
        let mut body = spec.body(attempt, nonce);
        body["Id"] = json!("a".repeat(64));
        body["Name"] = json!(format!("/{name}"));
        body["Image"] = json!(spec.image);
        body["Config"] = json!({"Image":spec.image,"User":spec.user,"NetworkDisabled":true,"Labels":{"io.noko.d22.attempt":attempt,"io.noko.d22.nonce":nonce,"image.label":"value"}});
        if spec.workload.is_some() {
            for key in [
                "Tty",
                "OpenStdin",
                "StdinOnce",
                "Entrypoint",
                "Cmd",
                "Env",
                "WorkingDir",
            ] {
                body["Config"][key] = body[key].clone();
            }
        }
        body["State"] = json!({"Status":"created"});
        for field in [
            "CapAdd",
            "Binds",
            "VolumesFrom",
            "Devices",
            "DeviceRequests",
        ] {
            body["HostConfig"][field] = Value::Null;
        }
        for field in ["PidMode", "UTSMode", "UsernsMode", "CgroupParent"] {
            body["HostConfig"][field] = json!("");
        }
        body["HostConfig"]["IpcMode"] = json!("shareable");
        for field in ["CpuPeriod", "CpuQuota", "CpuShares"] {
            body["HostConfig"][field] = json!(0);
        }
        body["HostConfig"]["CpusetCpus"] = json!("");
        body["Mounts"] = json!(
            spec.mounts
                .iter()
                .map(|mount| json!({
                    "Type": "bind", "Source": mount.source, "Destination": mount.target,
                    "RW": !mount.read_only, "Propagation": "rprivate"
                }))
                .collect::<Vec<_>>()
        );
        body
    }
    #[test]
    fn reopen_adopts_only_matching_configuration_and_removes_exact_id() {
        for mismatch in [
            "none",
            "mount",
            "working_dir",
            "memory",
            "swap",
            "cpu",
            "pids",
            "unknown",
        ] {
            let dir = tempfile::tempdir().unwrap();
            let lease = record();
            let custody = fixture(dir.path(), 1);
            save(dir.path(), &lease);
            let marker = engine::Marker {
                version: 1,
                attempt: lease.attempt.clone(),
                engine: "generation-1".into(),
                container: None,
            };
            engine::write_marker(&custody.journal, "intent", &marker).unwrap();
            engine::write_marker(&custody.journal, "create", &marker).unwrap();
            let nonce = "1".repeat(32);
            let name = format!("noko-d22-{nonce}");
            let spec = CreateSpec {
                image: format!("sha256:{}", "b".repeat(64)),
                user: "1000:1000".into(),
                workload: Some(test_workload()),
                mounts: vec![CreateMount {
                    source: "/stage".into(),
                    target: "/target".into(),
                    read_only: true,
                }],
            };
            let request = engine::CreateRequest {
                version: 2,
                attempt: lease.attempt.clone(),
                engine: marker.engine,
                body: Value::Null,
                profile: Some(EngineProfile::Docker),
                name: Some(name.clone()),
                nonce: Some(nonce.clone()),
                spec: Some(spec.clone()),
            };
            custody
                .journal
                .publish_record(
                    &format!("request-{}", lease.attempt),
                    &serde_json::to_vec(&request).unwrap(),
                )
                .unwrap();
            let mut observed = fixture_observed(&lease.attempt, &name, &nonce, &spec);
            match mismatch {
                "mount" => observed["Mounts"][0]["Source"] = json!("/other"),
                "working_dir" => observed["Config"]["WorkingDir"] = json!("/other"),
                "memory" => observed["HostConfig"]["Memory"] = json!(0),
                "swap" => observed["HostConfig"]["MemorySwap"] = json!(-1),
                "cpu" => observed["HostConfig"]["NanoCpus"] = json!(0),
                "pids" => observed["HostConfig"]["PidsLimit"] = json!(0),
                "unknown" => observed["HostConfig"]["Memory"] = json!("536870912"),
                _ => (),
            }
            drop(custody);
            let mut custody = fixture(dir.path(), 1);
            let engine = Fake {
                observed,
                removes: Cell::new(0),
                profile: EngineProfile::Docker,
                found: true,
                labels: vec!["a".repeat(64)],
            };
            let outcome = custody
                .reconcile_lost_create_with(&lease.attempt, "generation-1", &engine)
                .unwrap();
            if mismatch != "none" {
                assert!(matches!(outcome, LostCreateOutcome::Retained(_)));
                assert_eq!(engine.removes.get(), 0);
                assert!(
                    engine::read_marker(&custody.journal, &format!("container-{}", lease.attempt))
                        .is_err()
                );
            } else {
                assert!(matches!(outcome, LostCreateOutcome::Adopted(_)));
                assert_eq!(engine.removes.get(), 1);
                assert!(
                    engine::read_marker(&custody.journal, &format!("absent-{}", lease.attempt))
                        .is_ok()
                );
            }
        }
    }
    #[test]
    fn reopen_retains_unidentified_or_ambiguous_attempts() {
        for case in [
            "not_found",
            "no_labels",
            "two_labels",
            "wrong_label",
            "profile",
            "podman",
            "legacy",
            "missing_limits",
        ] {
            let dir = tempfile::tempdir().unwrap();
            let lease = record();
            let custody = fixture(dir.path(), 1);
            save(dir.path(), &lease);
            let marker = engine::Marker {
                version: 1,
                attempt: lease.attempt.clone(),
                engine: "generation-1".into(),
                container: None,
            };
            engine::write_marker(&custody.journal, "intent", &marker).unwrap();
            engine::write_marker(&custody.journal, "create", &marker).unwrap();
            let nonce = "1".repeat(32);
            let name = format!("noko-d22-{nonce}");
            let spec = CreateSpec {
                image: format!("sha256:{}", "b".repeat(64)),
                user: "1000:1000".into(),
                workload: Some(test_workload()),
                mounts: vec![CreateMount {
                    source: "/stage".into(),
                    target: "/target".into(),
                    read_only: true,
                }],
            };
            let request = if case == "legacy" {
                json!({"version":1,"attempt":lease.attempt,"engine":"generation-1","body":{}})
            } else {
                let mut request = json!({"version":2,"attempt":lease.attempt,"engine":"generation-1","profile":"Docker","name":name,"nonce":nonce,"spec":spec});
                if case == "podman" {
                    request["profile"] = json!("PodmanCompat");
                }
                if case == "missing_limits" {
                    request["spec"].as_object_mut().unwrap().remove("workload");
                }
                request
            };
            custody
                .journal
                .publish_record(
                    &format!("request-{}", lease.attempt),
                    &serde_json::to_vec(&request).unwrap(),
                )
                .unwrap();
            let observed = fixture_observed(&lease.attempt, &name, &nonce, &spec);
            drop(custody);
            let mut custody = fixture(dir.path(), 1);
            let engine = Fake {
                observed,
                removes: Cell::new(0),
                profile: if matches!(case, "profile" | "podman") {
                    EngineProfile::PodmanCompat
                } else {
                    EngineProfile::Docker
                },
                found: case != "not_found",
                labels: match case {
                    "no_labels" => vec![],
                    "two_labels" => vec!["a".repeat(64), "b".repeat(64)],
                    "wrong_label" => vec!["b".repeat(64)],
                    _ => vec!["a".repeat(64)],
                },
            };
            let outcome = custody
                .reconcile_lost_create_with(&lease.attempt, "generation-1", &engine)
                .unwrap();
            assert!(matches!(outcome, LostCreateOutcome::Retained(_)), "{case}");
            if case == "podman" {
                assert_eq!(
                    outcome,
                    LostCreateOutcome::Retained("podman recovery unavailable")
                );
            }
            assert_eq!(engine.removes.get(), 0);
            assert!(
                engine::read_marker(&custody.journal, &format!("container-{}", lease.attempt))
                    .is_err()
            );
            assert!(
                engine::read_marker(&custody.journal, &format!("cancel-{}", lease.attempt))
                    .is_err()
            );
            assert!(
                engine::read_marker(&custody.journal, &format!("remove-{}", lease.attempt))
                    .is_err()
            );
            drop(custody);
            let custody = fixture(dir.path(), 1);
            assert!(
                engine::read_marker(&custody.journal, &format!("absent-{}", lease.attempt))
                    .is_err()
            );
            assert!(
                custody
                    .journal
                    .validate_records_inner(false)
                    .unwrap()
                    .contains(&lease.attempt)
            );
        }
    }
    #[test]
    fn workload_must_match_effective_command_and_environment() {
        let attempt = "noko-oci-11111111111111111111111111111111";
        let nonce = "2".repeat(32);
        let name = format!("noko-d22-{nonce}");
        let id = "a".repeat(64);
        let spec = CreateSpec {
            image: format!("sha256:{}", "b".repeat(64)),
            user: "1000:1000".into(),
            mounts: vec![CreateMount {
                source: "/stage".into(),
                target: "/target".into(),
                read_only: true,
            }],
            workload: Some(test_workload()),
        };
        let body = spec.body(attempt, &nonce);
        assert_eq!(body["WorkingDir"], json!("/target"));
        assert_eq!(body["HostConfig"]["Memory"], json!(536870912));
        assert_eq!(body["HostConfig"]["MemorySwap"], json!(536870912));
        assert_eq!(body["HostConfig"]["NanoCpus"], json!(1000000000));
        assert_eq!(body["HostConfig"]["PidsLimit"], json!(128));
        let mut observed = fixture_observed(attempt, &name, &nonce, &spec);
        assert!(verify_effective(
            &spec, attempt, &nonce, &name, &id, &observed
        ));
        observed["Config"]["Env"] = json!(["A=B", "INHERITED=1"]);
        assert!(!verify_effective(
            &spec, attempt, &nonce, &name, &id, &observed
        ));
        let mut invalid = spec.clone();
        invalid.workload.as_mut().unwrap().argv.clear();
        assert!(!verify_effective(
            &invalid, attempt, &nonce, &name, &id, &observed
        ));
    }

    #[test]
    fn stdin_qualification_is_persistent_without_payload() {
        let mut workload = test_workload();
        workload.stdin_len = Some(6);
        workload.stdin = Some(b"secret".to_vec());
        let spec = CreateSpec {
            image: format!("sha256:{}", "b".repeat(64)),
            user: "1000:1000".into(),
            mounts: vec![],
            workload: Some(workload),
        };
        let serialized = serde_json::to_string(&spec).unwrap();
        assert!(!serialized.contains("secret"));
        let recovered: CreateSpec = serde_json::from_str(&serialized).unwrap();
        let attempt = "noko-oci-11111111111111111111111111111111";
        let nonce = "2".repeat(32);
        let name = format!("noko-d22-{nonce}");
        let id = "a".repeat(64);
        let body = recovered.body(attempt, &nonce);
        assert_eq!(body["OpenStdin"], json!(true));
        assert_eq!(body["StdinOnce"], json!(true));
        let mut observed = fixture_observed(attempt, &name, &nonce, &recovered);
        assert!(verify_effective(
            &recovered, attempt, &nonce, &name, &id, &observed
        ));
        observed["Config"]["StdinOnce"] = json!(false);
        assert!(!verify_effective(
            &recovered, attempt, &nonce, &name, &id, &observed
        ));
    }

    #[test]
    fn docker_omitted_writable_mount_default_requires_exact_effective_mount() {
        let attempt = "noko-oci-11111111111111111111111111111111";
        let nonce = "2".repeat(32);
        let name = format!("noko-d22-{nonce}");
        let id = "a".repeat(64);
        let spec = CreateSpec {
            image: format!("sha256:{}", "b".repeat(64)),
            user: "1000:1000".into(),
            workload: Some(test_workload()),
            mounts: vec![CreateMount {
                source: "/stage".into(),
                target: "/target".into(),
                read_only: false,
            }],
        };
        let mut valid = fixture_observed(attempt, &name, &nonce, &spec);
        valid["HostConfig"]["Mounts"][0]
            .as_object_mut()
            .unwrap()
            .remove("ReadOnly");
        assert!(verify_effective(&spec, attempt, &nonce, &name, &id, &valid));
        for (path, replacement) in [
            ("/Mounts/0/RW", json!(false)),
            ("/Mounts/0/Source", json!("/other")),
            ("/Mounts/0/Destination", json!("/other")),
            ("/HostConfig/Mounts/0/Source", json!("/other")),
            ("/HostConfig/Mounts/0/Type", json!("volume")),
        ] {
            let mut modified = valid.clone();
            *modified.pointer_mut(path).unwrap() = replacement;
            assert!(
                !verify_effective(&spec, attempt, &nonce, &name, &id, &modified),
                "{path}"
            );
        }
        let mut extra_flag = valid.clone();
        extra_flag["HostConfig"]["Mounts"][0]["BindOptions"] = json!({"Propagation":"shared"});
        assert!(!verify_effective(
            &spec,
            attempt,
            &nonce,
            &name,
            &id,
            &extra_flag
        ));
        let mut extra_mount = valid.clone();
        extra_mount["HostConfig"]["Mounts"]
            .as_array_mut()
            .unwrap()
            .push(json!({"Type":"volume"}));
        assert!(!verify_effective(
            &spec,
            attempt,
            &nonce,
            &name,
            &id,
            &extra_mount
        ));
        let mut readonly = spec.clone();
        readonly.mounts[0].read_only = true;
        valid["Mounts"][0]["RW"] = json!(false);
        assert!(!verify_effective(
            &readonly, attempt, &nonce, &name, &id, &valid
        ));
    }

    #[test]
    fn unsupported_effective_fields_are_rejected() {
        let attempt = "noko-oci-11111111111111111111111111111111";
        let nonce = "2".repeat(32);
        let name = format!("noko-d22-{nonce}");
        let id = "a".repeat(64);
        let spec = CreateSpec {
            image: format!("sha256:{}", "b".repeat(64)),
            user: "1000:1000".into(),
            workload: Some(test_workload()),
            mounts: vec![CreateMount {
                source: "/stage".into(),
                target: "/target".into(),
                read_only: true,
            }],
        };
        let valid = fixture_observed(attempt, &name, &nonce, &spec);
        assert!(verify_effective(&spec, attempt, &nonce, &name, &id, &valid));
        for (path, replacement) in [
            ("/Name", json!("/other")),
            ("/State/Status", json!("running")),
            ("/Config/Labels/io.noko.d22.nonce", json!("wrong")),
            ("/Config/WorkingDir", json!("/other")),
            ("/HostConfig/Memory", json!(0)),
            ("/HostConfig/MemorySwap", json!(-1)),
            ("/HostConfig/NanoCpus", json!("1000000000")),
            ("/HostConfig/PidsLimit", json!(null)),
            ("/HostConfig/CpuQuota", json!(100)),
            ("/HostConfig/Privileged", json!(true)),
            ("/HostConfig/CapAdd", json!(["SYS_ADMIN"])),
            (
                "/HostConfig/SecurityOpt",
                json!(["no-new-privileges", "seccomp=unconfined"]),
            ),
            ("/HostConfig/Binds", json!(["/other:/target"])),
            ("/HostConfig/IpcMode", json!("host")),
            ("/Mounts/0/RW", json!(true)),
            ("/Mounts/0/Propagation", json!("rshared")),
        ] {
            let mut modified = valid.clone();
            *modified.pointer_mut(path).unwrap() = replacement;
            assert!(
                !verify_effective(&spec, attempt, &nonce, &name, &id, &modified),
                "{path}"
            );
        }
        for field in ["Memory", "MemorySwap", "NanoCpus", "PidsLimit"] {
            let mut missing = valid.clone();
            missing["HostConfig"].as_object_mut().unwrap().remove(field);
            assert!(!verify_effective(
                &spec, attempt, &nonce, &name, &id, &missing
            ));
        }
        let mut legacy = spec.clone();
        legacy.workload = None;
        assert!(!verify_effective(
            &legacy, attempt, &nonce, &name, &id, &valid
        ));
        let mut extra = valid.clone();
        extra["Mounts"]
            .as_array_mut()
            .unwrap()
            .push(json!({"Type":"volume"}));
        assert!(!verify_effective(
            &spec, attempt, &nonce, &name, &id, &extra
        ));
    }
}
