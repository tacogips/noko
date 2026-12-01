use super::*;
use crate::mount_broker::{EngineGeneration, FullContainerId};

/// Recreate the protected records left behind by a lost native create reply.
pub(in crate::mount_broker) fn write_native_lost_create_request(
    custody: &Custody,
    generation: &EngineGeneration,
    attempt: &str,
    nonce: &str,
    spec: CreateSpec,
    recorded_id: Option<&FullContainerId>,
) {
    let mut lease = record();
    lease.attempt = attempt.to_owned();
    save(&custody.journal.root, &lease);
    let marker = engine::Marker {
        version: 1,
        attempt: attempt.to_owned(),
        engine: generation.as_str().to_owned(),
        container: None,
    };
    for kind in ["intent", "create"] {
        engine::write_marker(&custody.journal, kind, &marker).unwrap();
    }
    let request = engine::CreateRequest {
        version: 2,
        attempt: marker.attempt.clone(),
        engine: marker.engine.clone(),
        body: serde_json::Value::Null,
        profile: Some(EngineProfile::PodmanCompat),
        name: Some(format!("noko-d22-{nonce}")),
        nonce: Some(nonce.to_owned()),
        spec: Some(spec),
    };
    custody
        .journal
        .publish_record(
            &format!("request-{attempt}"),
            &serde_json::to_vec(&request).unwrap(),
        )
        .unwrap();
    if let Some(id) = recorded_id {
        engine::write_marker(&custody.journal, "cancel", &marker).unwrap();
        let container = engine::Marker {
            container: Some(id.as_str().to_owned()),
            ..marker
        };
        engine::write_marker(&custody.journal, "container", &container).unwrap();
    }
}
