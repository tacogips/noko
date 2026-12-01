//! Observation only: a created Podman candidate is suitable for exact removal.
use super::*;

pub(in crate::mount_broker) struct Candidate {
    pub(in crate::mount_broker) id: FullContainerId,
    pub(in crate::mount_broker) paths: PodmanCleanupPaths,
}

pub(in crate::mount_broker) fn verify_candidate(
    engine: &DockerEngine<'_>,
    spec: &CreateSpec,
    attempt: &str,
    nonce: &str,
    name: &str,
) -> io::Result<Option<Candidate>> {
    let hex = |s: &str| {
        s.len() == 32
            && s.bytes()
                .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
    };
    if !attempt.strip_prefix("noko-oci-").is_some_and(hex)
        || !hex(nonce)
        || name != format!("noko-d22-{nonce}")
    {
        return Err(invalid());
    }
    engine.preflight_podman()?;
    let (status, bytes) = engine.request("GET", &format!("/v1.41/containers/{name}/json"), None)?;
    let named: Value = match status {
        404 => return Ok(None),
        200 => serde_json::from_slice(&bytes).map_err(|_| invalid())?,
        _ => return Err(invalid()),
    };
    let id = FullContainerId::new(
        named
            .get("Id")
            .and_then(Value::as_str)
            .ok_or_else(invalid)?,
    )?;
    let path = format!(
        "/v1.41/containers/json?all=1&filters=%7B%22label%22%3A%5B%22io.noko.d22.attempt%3D{attempt}%22%5D%7D"
    );
    let matches = json_get(engine, &path)?;
    let matches = matches.as_array().ok_or_else(invalid)?;
    if matches.len() != 1 || matches[0].get("Id").and_then(Value::as_str) != Some(id.as_str()) {
        return Ok(None);
    }
    let Some(compatibility) = engine.inspect_exact(&id)? else {
        return Ok(None);
    };
    let native = native_inspect(engine, &id)?;
    if !view_matches(spec, attempt, nonce, name, &id, &named, false)
        || !view_matches(spec, attempt, nonce, name, &id, &compatibility, false)
        || !view_matches(spec, attempt, nonce, name, &id, &native, true)
    {
        return Ok(None);
    }
    let paths = created_cleanup_paths(engine, &id, &compatibility)?;
    // Recheck the native constraints around acquisition of the protected paths.
    if !view_matches(
        spec,
        attempt,
        nonce,
        name,
        &id,
        &native_inspect(engine, &id)?,
        true,
    ) {
        return Ok(None);
    }
    Ok(Some(Candidate { id, paths }))
}

fn view_matches(
    spec: &CreateSpec,
    attempt: &str,
    nonce: &str,
    name: &str,
    id: &FullContainerId,
    value: &Value,
    native: bool,
) -> bool {
    let Some(digest) = spec.image.strip_prefix("sha256:") else {
        return false;
    };
    if FullContainerId::new(digest).is_err() {
        return false;
    }
    let expected_name = if native {
        name.to_owned()
    } else {
        format!("/{name}")
    };
    let expected_image = if native { digest } else { &spec.image };
    if value.get("Id").and_then(Value::as_str) != Some(id.as_str())
        || value.get("Name").and_then(Value::as_str) != Some(&expected_name)
        || value.get("Image").and_then(Value::as_str) != Some(expected_image)
        || value.pointer("/Config/User").and_then(Value::as_str) != Some(&spec.user)
        || value
            .pointer("/Config/Labels/io.noko.d22.attempt")
            .and_then(Value::as_str)
            != Some(attempt)
        || value
            .pointer("/Config/Labels/io.noko.d22.nonce")
            .and_then(Value::as_str)
            != Some(nonce)
        || value.pointer("/State/Status").and_then(Value::as_str) != Some("created")
        || value.pointer("/State/Running").and_then(Value::as_bool) != Some(false)
    {
        return false;
    }
    let Some(mounts) = value.get("Mounts").and_then(Value::as_array) else {
        return false;
    };
    mounts.len() == spec.mounts.len()
        && spec.mounts.iter().enumerate().all(|(i, mount)| {
            !spec.mounts[..i].iter().any(|previous| {
                previous.source == mount.source
                    && previous.target == mount.target
                    && previous.read_only == mount.read_only
            })
        })
        && spec.mounts.iter().all(|expected| {
            mounts
                .iter()
                .filter(|m| {
                    m.get("Type").and_then(Value::as_str) == Some("bind")
                        && m.get("Source").and_then(Value::as_str) == Some(&expected.source)
                        && m.get("Destination").and_then(Value::as_str) == Some(&expected.target)
                        && m.get("RW").and_then(Value::as_bool) == Some(!expected.read_only)
                })
                .count()
                == 1
        })
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn created_views_require_exact_identity_labels_state_and_mounts() {
        let id = FullContainerId::new("a".repeat(64)).unwrap();
        let spec = CreateSpec {
            image: format!("sha256:{}", "b".repeat(64)),
            user: "1:1".into(),
            mounts: vec![CreateMount {
                source: "/stage".into(),
                target: "/work".into(),
                read_only: false,
            }],
            workload: None,
        };
        let attempt = format!("noko-oci-{}", "c".repeat(32));
        let nonce = "d".repeat(32);
        let name = format!("noko-d22-{nonce}");
        for native in [false, true] {
            let mut view = json!({"Id":id.as_str(),"Name":if native { name.clone() } else { format!("/{name}") },"Image":if native { "b".repeat(64) } else { spec.image.clone() },"Config":{"Image":"local:tag","User":"1:1","Labels":{"io.noko.d22.attempt":attempt,"io.noko.d22.nonce":nonce}},"State":{"Status":"created","Running":false},"Mounts":[{"Type":"bind","Source":"/stage","Destination":"/work","RW":true}]});
            assert!(view_matches(
                &spec, &attempt, &nonce, &name, &id, &view, native
            ));
            for (path, bad) in [
                ("/Id", json!("short")),
                ("/Name", json!("wrong")),
                ("/Image", json!("sha256:wrong")),
                ("/Config/User", json!("2:2")),
                ("/Config/Labels/io.noko.d22.attempt", json!("wrong")),
                ("/Config/Labels/io.noko.d22.nonce", json!("wrong")),
                ("/State/Status", json!("initialized")),
                ("/State/Running", json!(true)),
                ("/Mounts/0/Source", json!("/other")),
                ("/Mounts/0/Destination", json!("/other")),
                ("/Mounts/0/RW", json!(false)),
            ] {
                let old = view.pointer(path).unwrap().clone();
                *view.pointer_mut(path).unwrap() = bad;
                assert!(
                    !view_matches(&spec, &attempt, &nonce, &name, &id, &view, native),
                    "{path}"
                );
                *view.pointer_mut(path).unwrap() = old;
            }
            view["Mounts"]
                .as_array_mut()
                .unwrap()
                .push(json!({"Type":"bind","Source":"/extra","Destination":"/extra","RW":true}));
            assert!(!view_matches(
                &spec, &attempt, &nonce, &name, &id, &view, native
            ));
            let mut duplicate_spec = spec.clone();
            duplicate_spec.mounts.push(spec.mounts[0].clone());
            assert!(!view_matches(
                &duplicate_spec,
                &attempt,
                &nonce,
                &name,
                &id,
                &view,
                native
            ));
        }
    }
}
