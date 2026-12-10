use std::{fs, sync::Arc};

use crate::adapter::{AdapterEntry, AdapterError, AdapterKind};
use noko_plugin_s3_backend_posix::{
    CrashPoint, FaultInjector, PosixBackend, PosixCommitOps, RecoverPendingCommits,
};
use noko_plugin_s3_core::{Backend, BucketName, DurabilityMode, LayoutPolicy, ListRequest};
use serde_json::{Value, json};

pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: "Plugins.Storage.S3Backend",
        function: "writeConditionsStarExisting",
        kind: AdapterKind::Direct {
            call: write_conditions_star_existing,
        },
    },
    AdapterEntry {
        module: "Plugins.Storage.S3Backend",
        function: "sequenceReplay",
        kind: AdapterKind::Relational {
            call: sequence_replay,
            relation: equal,
            why: "store-projection",
        },
    },
    AdapterEntry {
        module: "Plugins.Storage.S3Backend",
        function: "symlinkRejected",
        kind: AdapterKind::Relational {
            call: symlink_rejected,
            relation: equal,
            why: "store-projection",
        },
    },
    AdapterEntry {
        module: "Plugins.Storage.S3Backend",
        function: "deepRecovery",
        kind: AdapterKind::Relational {
            call: deep_recovery,
            relation: equal,
            why: "store-projection",
        },
    },
    AdapterEntry {
        module: "Plugins.Storage.S3Backend",
        function: "smbPathAccepted",
        kind: AdapterKind::Direct {
            call: smb_path_accepted,
        },
    },
    AdapterEntry {
        module: "Plugins.Storage.S3Backend",
        function: "smbTransportAvailable",
        kind: AdapterKind::Direct {
            call: smb_transport_available,
        },
    },
    AdapterEntry {
        module: "Plugins.Storage.S3Backend",
        function: "validRawKey",
        kind: AdapterKind::Direct {
            call: valid_raw_key,
        },
    },
    AdapterEntry {
        module: "Plugins.Storage.S3Backend",
        function: "recoveryAdmitted",
        kind: AdapterKind::Relational {
            call: recovery_admitted,
            relation: equal,
            why: "store-projection",
        },
    },
    AdapterEntry {
        module: "Plugins.Storage.S3Backend",
        function: "commitReplay",
        kind: AdapterKind::Relational {
            call: crash,
            relation: equal,
            why: "store-projection",
        },
    },
    AdapterEntry {
        module: "Plugins.Storage.S3Backend",
        function: "listObjects",
        kind: AdapterKind::Relational {
            call: list,
            relation: equal,
            why: "store-projection",
        },
    },
];
fn equal(_: &Value, actual: &Value, expected: &Value) -> bool {
    actual == expected
}
fn err(e: impl std::fmt::Display) -> AdapterError {
    AdapterError::Rust(e.to_string())
}
fn string<'a>(v: &'a Value, k: &str) -> Result<&'a str, AdapterError> {
    v[k].as_str().ok_or_else(|| AdapterError::Decode(k.into()))
}
fn optional(v: &Value, k: &str) -> Result<Option<String>, AdapterError> {
    match &v[k] {
        Value::Null => Ok(None),
        Value::String(s) => Ok(Some(s.clone())),
        _ => Err(AdapterError::Decode(k.into())),
    }
}
fn write_conditions_star_existing(v: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_s3_core::{EntityTag, ObjectKey, WriteConditions};
    crate::canon::exact_keys(v, &[]).map_err(err)?;
    let dir = tempfile::tempdir().map_err(err)?;
    fs::create_dir(dir.path().join("bucket")).map_err(err)?;
    fs::write(dir.path().join("bucket/object"), b"existing").map_err(err)?;
    let backend = PosixBackend::open(
        &dir.path().canonicalize().map_err(err)?,
        LayoutPolicy::SharedLocalDirectory,
        DurabilityMode::Relaxed,
    )
    .map_err(err)?;
    let conditions = WriteConditions {
        if_match: None,
        if_none_match: Some(EntityTag::parse("*").map_err(err)?),
    };
    Ok(json!(
        noko_plugin_s3_backend_posix::formal_hooks::write_conditions(
            &backend,
            &BucketName::parse("bucket").map_err(err)?,
            &ObjectKey::parse("object").map_err(err)?,
            &conditions,
        )
        .is_ok()
    ))
}
fn crash(v: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(v, &["old", "new", "crash"]).map_err(err)?;
    let dir = tempfile::tempdir().map_err(err)?;
    let parent = fs::File::open(dir.path()).map_err(err)?;
    if let Some(old) = optional(v, "old")? {
        fs::write(dir.path().join("object"), old).map_err(err)?;
    }
    let point = match string(v, "crash")? {
        "none" => None,
        "afterStagingWrite" => Some(CrashPoint::AfterStagingWrite),
        "afterCommitRecord" => Some(CrashPoint::AfterCommitRecord),
        "afterPublishBeforeCleanup" => Some(CrashPoint::AfterPublishBeforeCleanup),
        _ => return Err(AdapterError::Domain("unknown crash point".into())),
    };
    let commit = PosixCommitOps::new(
        DurabilityMode::Strict,
        Arc::new(FaultInjector {
            event: None,
            crash_point: point,
        }),
    );
    let result = commit.commit(&parent, "object", string(v, "new")?.as_bytes());
    if point.is_none() {
        result.map_err(err)?;
    } else if result.is_ok() {
        return Err(AdapterError::Rust("crash was not injected".into()));
    }
    RecoverPendingCommits::default()
        .recover(&parent)
        .map_err(err)?;
    recover_idempotent(dir.path(), &parent)?;
    let published = match fs::read_to_string(dir.path().join("object")) {
        Ok(value) => Some(value),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => None,
        Err(e) => return Err(err(e)),
    };
    let staging = fs::read_dir(dir.path())
        .map_err(err)?
        .filter_map(Result::ok)
        .filter_map(|e| e.file_name().into_string().ok())
        .filter(|n| n.starts_with(".s3-gateway-"))
        .collect::<Vec<_>>();
    Ok(json!({"published":published,"staging":staging}))
}
// Compare the entire directory snapshot around a second recovery, not just the
// published object, so resurrected records or staging files are observable.
fn recover_idempotent(path: &std::path::Path, parent: &fs::File) -> Result<(), AdapterError> {
    fn snapshot(
        path: &std::path::Path,
    ) -> Result<std::collections::BTreeMap<std::ffi::OsString, Vec<u8>>, AdapterError> {
        fs::read_dir(path)
            .map_err(err)?
            .map(|entry| {
                let entry = entry.map_err(err)?;
                Ok((entry.file_name(), fs::read(entry.path()).map_err(err)?))
            })
            .collect()
    }
    let before = snapshot(path)?;
    let handled = RecoverPendingCommits::default()
        .recover(parent)
        .map_err(err)?;
    if handled != 0 {
        return Err(AdapterError::Rust(format!(
            "second recovery handled {handled} entries"
        )));
    }
    if snapshot(path)? != before {
        return Err(AdapterError::Rust(
            "second recovery changed directory state".into(),
        ));
    }
    Ok(())
}
fn list(v: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(
        v,
        &["keys", "prefix", "delimiter", "continuation", "maxKeys"],
    )
    .map_err(err)?;
    let dir = tempfile::tempdir().map_err(err)?;
    let bucket_dir = dir.path().join("bucket");
    fs::create_dir(&bucket_dir).map_err(err)?;
    let keys = v["keys"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("keys".into()))?;
    for key in keys {
        let key = key
            .as_str()
            .ok_or_else(|| AdapterError::Decode("key".into()))?;
        if key.is_empty()
            || key
                .split('/')
                .any(|p| p.is_empty() || p == "." || p == ".." || p.starts_with(".s3-gateway-"))
        {
            return Err(AdapterError::Domain("unsafe key".into()));
        }
        let path = bucket_dir.join(key);
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent).map_err(err)?;
        }
        fs::write(path, b"data").map_err(err)?;
    }
    let backend = PosixBackend::open(
        &dir.path().canonicalize().map_err(err)?,
        LayoutPolicy::SharedLocalDirectory,
        DurabilityMode::Relaxed,
    )
    .map_err(err)?;
    let req = ListRequest {
        bucket: BucketName::parse("bucket").map_err(err)?,
        prefix: string(v, "prefix")?.to_owned(),
        delimiter: optional(v, "delimiter")?,
        continuation_token: optional(v, "continuation")?,
        max_keys: string(v, "maxKeys")?.parse().map_err(err)?,
    };
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(err)?;
    let page = runtime
        .block_on(backend.list_objects_v2(&req))
        .map_err(err)?;
    Ok(
        json!({"objects":page.objects.iter().map(|o| o.key.as_str()).collect::<Vec<_>>(),"commonPrefixes":page.common_prefixes,"nextToken":page.next_token}),
    )
}

fn valid_raw_key(v: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_s3_core::{ObjectKey, PutObjectRequest, WriteConditions};
    crate::canon::exact_keys(v, &["key"]).map_err(err)?;
    let bytes = v["key"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("key".into()))?
        .iter()
        .map(|b| {
            let n = crate::canon::decode_u64(b).map_err(err)?;
            u8::try_from(n).map_err(err)
        })
        .collect::<Result<Vec<_>, _>>()?;
    let raw_key = std::str::from_utf8(&bytes).ok();
    let collision = matches!(raw_key, Some("a//b" | "a/./b"));
    let dir = tempfile::tempdir().map_err(err)?;
    fs::create_dir(dir.path().join("bucket")).map_err(err)?;
    let canonical = dir.path().join("bucket/a/b");
    if collision {
        fs::create_dir_all(canonical.parent().ok_or_else(|| err("missing parent"))?)
            .map_err(err)?;
        fs::write(&canonical, b"original").map_err(err)?;
    }
    let accepted = if let Some(key) = raw_key.and_then(|s| ObjectKey::parse(s).ok()) {
        let backend = PosixBackend::open(
            &dir.path().canonicalize().map_err(err)?,
            LayoutPolicy::SharedLocalDirectory,
            DurabilityMode::Relaxed,
        )
        .map_err(err)?;
        let req = PutObjectRequest {
            bucket: BucketName::parse("bucket").map_err(err)?,
            key,
            body: b"replacement".to_vec(),
            conditions: WriteConditions::default(),
        };
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .map_err(err)?;
        runtime.block_on(backend.put_object(req)).is_ok()
    } else {
        false
    };
    if collision && (accepted || fs::read(&canonical).map_err(err)? != b"original") {
        return Err(err(
            "normalized key collision modified the canonical object",
        ));
    }
    Ok(json!(accepted))
}
fn recovery_admitted(v: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(v, &["pending", "remaining"]).map_err(err)?;
    let pending: usize = string(v, "pending")?.parse().map_err(err)?;
    let remaining: usize = string(v, "remaining")?.parse().map_err(err)?;
    if pending > 1000 {
        return Err(AdapterError::Domain("at most 1000 pending entries".into()));
    }
    let dir = tempfile::tempdir().map_err(err)?;
    for n in 0..pending {
        fs::write(dir.path().join(format!(".s3-gateway-{n}.tmp")), b"partial").map_err(err)?;
    }
    let parent = fs::File::open(dir.path()).map_err(err)?;
    Ok(json!(
        RecoverPendingCommits::new(remaining)
            .recover(parent)
            .is_ok()
    ))
}

fn smb_path_accepted(v: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_s3_backend_smb::{FakeShare, SmbBackend};
    use noko_plugin_s3_core::{ObjectKey, PutObjectRequest, WriteConditions};
    crate::canon::exact_keys(v, &["key"]).map_err(err)?;
    let bytes = v["key"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("key".into()))?
        .iter()
        .map(|b| {
            let n = crate::canon::decode_u64(b).map_err(err)?;
            u8::try_from(n).map_err(err)
        })
        .collect::<Result<Vec<_>, _>>()?;
    let key = match std::str::from_utf8(&bytes)
        .ok()
        .and_then(|s| ObjectKey::parse(s).ok())
    {
        Some(k) => k,
        None => return Ok(json!(false)),
    };
    let backend = SmbBackend::new(Arc::new(FakeShare::default()));
    let req = PutObjectRequest {
        bucket: BucketName::parse("bucket").map_err(err)?,
        key,
        body: vec![],
        conditions: WriteConditions::default(),
    };
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(err)?;
    Ok(json!(runtime.block_on(backend.put_object(req)).is_ok()))
}
fn smb_transport_available(v: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(v, &[]).map_err(err)?;
    let config = noko_plugin_s3_config::SmbBackendConfig {
        server: "server".into(),
        share: "share".into(),
        domain: None,
        root_prefix: "root".into(),
    };
    Ok(json!(
        noko_plugin_s3_backend_smb::SmbBackend::production(&config).is_ok()
    ))
}

fn symlink_rejected(v: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(v, &[]).map_err(err)?;
    let root = tempfile::tempdir().map_err(err)?;
    let outside = tempfile::tempdir().map_err(err)?;
    fs::create_dir(root.path().join("bucket")).map_err(err)?;
    std::os::unix::fs::symlink(outside.path(), root.path().join("bucket/link")).map_err(err)?;
    let result = PosixBackend::open(
        &root.path().canonicalize().map_err(err)?,
        LayoutPolicy::SharedLocalDirectory,
        DurabilityMode::Relaxed,
    );
    Ok(json!(matches!(
        result,
        Err(noko_plugin_s3_core::BackendError::AccessDenied)
    )))
}
fn deep_recovery(v: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(v, &["depth"]).map_err(err)?;
    let depth: usize = string(v, "depth")?.parse().map_err(err)?;
    if depth > 32 {
        return Err(AdapterError::Domain("depth at most 32".into()));
    }
    let dir = tempfile::tempdir().map_err(err)?;
    let mut leaf = dir.path().to_path_buf();
    for _ in 0..depth {
        leaf.push("d");
    }
    fs::create_dir_all(&leaf).map_err(err)?;
    fs::write(leaf.join("object"), b"published").map_err(err)?;
    fs::write(leaf.join(".s3-gateway-partial.tmp"), b"partial").map_err(err)?;
    let root = fs::File::open(dir.path()).map_err(err)?;
    noko_plugin_s3_backend_posix::formal_hooks::recover_tree(root).map_err(err)?;
    Ok(json!(
        !leaf.join(".s3-gateway-partial.tmp").exists()
            && fs::read(leaf.join("object")).map_err(err)? == b"published"
    ))
}

fn sequence_replay(v: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(v, &["operations"]).map_err(err)?;
    let operations = v["operations"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("operations".into()))?;
    if operations.len() > 32 {
        return Err(AdapterError::Domain("at most 32 operations".into()));
    }
    let dir = tempfile::tempdir().map_err(err)?;
    let bucket_dir = dir.path().join("bucket");
    fs::create_dir(&bucket_dir).map_err(err)?;
    let parent = fs::File::open(&bucket_dir).map_err(err)?;
    for op in operations {
        crate::canon::exact_keys(op, &["key", "data", "crash"]).map_err(err)?;
        let key = string(op, "key")?;
        if key.is_empty() || !key.bytes().all(|b| b.is_ascii_lowercase()) {
            return Err(AdapterError::Domain("lowercase leaf keys only".into()));
        }
        let point = match string(op, "crash")? {
            "none" => None,
            "afterStagingWrite" => Some(CrashPoint::AfterStagingWrite),
            "afterCommitRecord" => Some(CrashPoint::AfterCommitRecord),
            "afterPublishBeforeCleanup" => Some(CrashPoint::AfterPublishBeforeCleanup),
            _ => return Err(AdapterError::Domain("unknown crash point".into())),
        };
        let commit = PosixCommitOps::new(
            DurabilityMode::Strict,
            Arc::new(FaultInjector {
                event: None,
                crash_point: point,
            }),
        );
        let result = commit.commit(&parent, key, string(op, "data")?.as_bytes());
        if point.is_none() {
            result.map_err(err)?;
        } else if result.is_ok() {
            return Err(AdapterError::Rust("crash was not injected".into()));
        }
        RecoverPendingCommits::default()
            .recover(&parent)
            .map_err(err)?;
    }
    let backend = PosixBackend::open(
        &dir.path().canonicalize().map_err(err)?,
        LayoutPolicy::SharedLocalDirectory,
        DurabilityMode::Relaxed,
    )
    .map_err(err)?;
    let req = ListRequest {
        bucket: BucketName::parse("bucket").map_err(err)?,
        prefix: String::new(),
        delimiter: None,
        continuation_token: None,
        max_keys: 1000,
    };
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(err)?;
    let page = runtime
        .block_on(backend.list_objects_v2(&req))
        .map_err(err)?;
    let objects = page
        .objects
        .iter()
        .map(|o| {
            let key = o.key.as_str();
            let data = fs::read_to_string(bucket_dir.join(key)).map_err(err)?;
            Ok(json!({"key":key,"data":data}))
        })
        .collect::<Result<Vec<_>, AdapterError>>()?;
    let staging = fs::read_dir(&bucket_dir)
        .map_err(err)?
        .filter_map(Result::ok)
        .filter_map(|entry| entry.file_name().into_string().ok())
        .filter(|name| name.starts_with(".s3-gateway-"))
        .collect::<Vec<_>>();
    Ok(json!({"objects":objects,"staging":staging}))
}
