#![cfg(unix)]
use noko_redact::Redactor;
use noko_registry::{
    catalog::{Catalog, WorkflowQuery, WorkflowScope},
    gqlprovider::{
        GraphqlRegistryProvider, WebRegistryProvider,
        retain::{RetainContext, verify},
    },
    mutable::MutableRegistry,
    service::RegistryService,
};
use serde_json::json;
use std::{fs, os::unix::fs::PermissionsExt};

#[test]
fn ask_public_update_retains_values_and_rejects_cross_context() {
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let root = base.join("temporary-workflows");
    let state = root.join(".registry-state");
    fs::create_dir_all(state.join("locks")).unwrap();
    fs::create_dir_all(state.join("transactions")).unwrap();
    fs::set_permissions(&state, fs::Permissions::from_mode(0o700)).unwrap();
    fs::set_permissions(
        state.join("transactions"),
        fs::Permissions::from_mode(0o700),
    )
    .unwrap();
    fs::create_dir(root.join("sample")).unwrap();
    fs::create_dir(base.join("project")).unwrap();
    fs::create_dir(base.join("home")).unwrap();
    let file = root.join("sample/workflow.json");
    const EDITOR_TEXT: &str = "  Review the notes\n  Keep this indentation\n";
    const RETAINED_PROMPT: &str = "secret prompt";
    let authored = json!({
        "id": "sample",
        "description": EDITOR_TEXT,
        "nodes": [
            {"id":"run","kind":"agent","prompt":RETAINED_PROMPT},
            {"id":"next","kind":"plugin","prompt":"second",
             "addon":{"name":"fixture-editor","config":{"promptTemplate":EDITOR_TEXT}}}
        ],
        "steps": [
            {"id":"first","nodeId":"run","retry":{"maxAttempts":2}},
            {"id":"second","nodeId":"next","retry":{"maxAttempts":3}}
        ]
    });
    fs::write(&file, serde_json::to_vec(&authored).unwrap()).unwrap();
    let store =
        || MutableRegistry::with_history_home(root.clone(), base.clone(), base.join("home"));
    let service = RegistryService::with_catalog(
        store(),
        Catalog::new(base.join("project"), base.clone(), store()),
    );
    let mut query = WorkflowQuery {
        scope: WorkflowScope::User,
        name: "sample".into(),
        origin_id: None,
        include_deactivated: true,
    };
    query.origin_id = Some(service.resolve(&query).unwrap().candidate.origin_id);
    let redactor = Redactor::new();
    let ask = WebRegistryProvider::ask(&service, b"test key", &redactor).unwrap();
    let other = WebRegistryProvider::new(&service, "other", b"test key", &redactor, true).unwrap();
    let projection = ask.workflow(&query).unwrap();
    assert!(
        projection.definition["nodes"][0]["prompt"]
            .get("$nokoRetain")
            .is_some()
    );
    assert_eq!(projection.definition["description"], EDITOR_TEXT);
    assert_eq!(
        projection.definition["nodes"][1]["addon"]["config"]["promptTemplate"],
        EDITOR_TEXT
    );
    let ordinary =
        WebRegistryProvider::new(&service, "web", b"test key", &redactor, false).unwrap();
    let ordinary = ordinary.workflow(&query).unwrap();
    assert_eq!(
        ordinary.definition["description"],
        "Review the notes Keep this indentation"
    );
    assert!(ordinary.definition["nodes"][1]["addon"]["$nokoRetain"].is_string());

    let original = fs::read(&file).unwrap();
    let revision = noko_registry::wfhistory::chunks::sha256(&original);
    let origin = query.origin_id.as_deref().unwrap();
    assert_eq!(projection.entry.candidate.origin_id, origin);
    assert_eq!(projection.revision, revision);
    let literal_ask_context = RetainContext {
        principal_id: "ask",
        origin_id: origin,
        revision: &revision,
    };
    verify(
        b"test key",
        &literal_ask_context,
        "/nodes/0/prompt",
        &json!(RETAINED_PROMPT),
        &projection.definition["nodes"][0]["prompt"],
    )
    .unwrap();
    let submitted = serde_json::to_vec(&projection.definition).unwrap();
    assert!(
        other
            .update(&query, &projection.revision, &submitted, &|_| true)
            .is_err()
    );
    let mut bad = projection.definition.clone();
    bad["nodes"][0]["prompt"]["$nokoRetain"] = "forged".into();
    assert!(
        ask.update(
            &query,
            &projection.revision,
            &serde_json::to_vec(&bad).unwrap(),
            &|_| true
        )
        .is_err()
    );
    let mut wrong = query.clone();
    wrong.origin_id = Some("wrong".into());
    assert!(
        ask.update(&wrong, &projection.revision, &submitted, &|_| true)
            .is_err()
    );
    assert!(ask.update(&query, "stale", &submitted, &|_| true).is_err());
    assert!(ask.consolidate().is_err());
    let mut project_scope = query.clone();
    project_scope.scope = WorkflowScope::Project;
    assert!(ask.workflow(&project_scope).is_err());
    assert!(ask.update(&query, "", &submitted, &|_| true).is_err());
    assert!(
        ask.update(
            &query,
            &projection.revision,
            &vec![b'x'; 512 * 1024 + 1],
            &|_| true
        )
        .is_err()
    );
    let mut changed_id = projection.definition.clone();
    changed_id["steps"][0]["id"] = "changed".into();
    assert!(
        ask.update(
            &query,
            &projection.revision,
            &serde_json::to_vec(&changed_id).unwrap(),
            &|_| true
        )
        .is_err()
    );
    let mut moved = projection.definition.clone();
    moved["nodes"][1]["prompt"] = moved["nodes"][0]["prompt"].clone();
    assert!(
        ask.update(
            &query,
            &projection.revision,
            &serde_json::to_vec(&moved).unwrap(),
            &|_| true
        )
        .is_err()
    );
    assert_eq!(fs::read(&file).unwrap(), original);
    let mut edit = projection.definition;
    edit["description"] = "edited".into();
    let handle = edit["nodes"][0]["prompt"]["$nokoRetain"].clone();
    edit["nodes"][0]["prompt"] = serde_json::json!({"$rielaRetain": handle});
    edit["nodes"].as_array_mut().unwrap().swap(0, 1);
    edit["steps"].as_array_mut().unwrap().swap(0, 1);
    ask.update(
        &query,
        &projection.revision,
        &serde_json::to_vec(&edit).unwrap(),
        &|_| true,
    )
    .unwrap();
    let stored: serde_json::Value = serde_json::from_slice(&fs::read(file).unwrap()).unwrap();
    assert_eq!(stored["nodes"][1]["prompt"], RETAINED_PROMPT);
    assert_eq!(stored["description"], "edited");
    assert_eq!(
        stored["nodes"][0]["addon"]["config"]["promptTemplate"],
        EDITOR_TEXT
    );
    assert_eq!(stored["steps"][1]["retry"]["maxAttempts"], 2);
    assert_eq!(stored["steps"][0]["retry"]["maxAttempts"], 3);
}

#[test]
fn ask_public_reorders_an_opaque_node_id() {
    opaque_id_roundtrip("nodes", "refresh-token", "first");
}

#[test]
fn ask_public_reorders_an_opaque_step_id() {
    opaque_id_roundtrip("steps", "run", "refresh-token");
}

fn opaque_id_roundtrip(items: &str, node_id: &str, step_id: &str) {
    use noko_registry::gqlprovider::{ProviderError, projection};
    use serde_json::Value;

    let directory = tempfile::tempdir().unwrap();
    let base = directory.path().canonicalize().unwrap();
    let root = base.join("temporary-workflows");
    let state = root.join(".registry-state");
    let history = base.join("history");
    let project = base.join("project");
    let authored_dir = root.join("sample");
    for dir in [
        state.join("locks"),
        state.join("transactions"),
        history.clone(),
        project.clone(),
        authored_dir.clone(),
    ] {
        fs::create_dir_all(dir).unwrap();
    }
    for path in [state.clone(), state.join("transactions")] {
        fs::set_permissions(path, fs::Permissions::from_mode(0o700)).unwrap();
    }
    let original = json!({
        "id": "sample",
        "description": "original description",
        "nodes": [
            {"id":node_id, "kind":"agent", "prompt":"first retained prompt"},
            {"id":"next", "kind":"agent", "prompt":"second retained prompt"}
        ],
        "steps": [
            {"id":step_id,"nodeId":node_id,"retry":{"maxAttempts":2}},
            {"id":"second","nodeId":"next","retry":{"maxAttempts":3}}
        ]
    });
    let path = authored_dir.join("workflow.json");
    let before = serde_json::to_vec(&original).unwrap();
    fs::write(&path, &before).unwrap();
    let store = || MutableRegistry::with_history_home(root.clone(), base.clone(), history.clone());
    let service =
        RegistryService::with_catalog(store(), Catalog::new(project, base.clone(), store()));
    let mut query = WorkflowQuery {
        scope: WorkflowScope::User,
        name: "sample".into(),
        origin_id: None,
        include_deactivated: false,
    };
    query.origin_id = Some(service.resolve(&query).unwrap().candidate.origin_id);
    let redactor = Redactor::new();
    let key = b"test key";
    let ask = WebRegistryProvider::ask(&service, key, &redactor).unwrap();
    let other = WebRegistryProvider::new(&service, "other", key, &redactor, true).unwrap();
    let projected = ask.workflow(&query).unwrap();
    let retained_id = &projected.definition[items][0]["id"];
    assert!(retained_id["$nokoRetain"].is_string());
    assert!(
        !serde_json::to_string(&projected.definition)
            .unwrap()
            .contains("refresh-token")
    );
    let context = RetainContext {
        principal_id: "ask",
        origin_id: query.origin_id.as_deref().unwrap(),
        revision: &projected.revision,
    };
    verify(
        key,
        &context,
        &format!("/{items}/0/id"),
        &original[items][0]["id"],
        retained_id,
    )
    .unwrap();

    let mut reordered = projected.definition.clone();
    reordered["description"] = json!("unrelated edit");
    reordered["nodes"].as_array_mut().unwrap().swap(0, 1);
    reordered["steps"].as_array_mut().unwrap().swap(0, 1);
    let submit = |provider: &WebRegistryProvider<'_>, value: &Value| {
        provider.update(
            &query,
            &projected.revision,
            &serde_json::to_vec(value).unwrap(),
            &|_| true,
        )
    };
    let unchanged = || {
        assert_eq!(fs::read(&path).unwrap(), before);
        assert_eq!(fs::read_dir(&history).unwrap().count(), 0);
        assert_eq!(fs::read_dir(state.join("transactions")).unwrap().count(), 0);
    };
    let mut tampered = reordered.clone();
    let mut invalid_tag = retained_id["$nokoRetain"].as_str().unwrap().to_owned();
    let replacement = if invalid_tag.starts_with('A') {
        "B"
    } else {
        "A"
    };
    invalid_tag.replace_range(..1, replacement);
    tampered[items][1]["id"]["$nokoRetain"] = json!(invalid_tag);
    assert!(matches!(
        submit(&ask, &tampered),
        Err(ProviderError::Invalid)
    ));
    unchanged();

    let mut duplicate = reordered.clone();
    duplicate[items][0] = duplicate[items][1].clone();
    duplicate[items][0]["id"] = json!({"$rielaRetain":retained_id["$nokoRetain"]});
    assert!(projection::expand(key, &context, &original, &duplicate).is_err());
    assert!(matches!(
        submit(&ask, &duplicate),
        Err(ProviderError::Invalid)
    ));
    unchanged();

    let mut mixed = reordered.clone();
    mixed[items][0] = original[items][0].clone();
    assert!(projection::expand(key, &context, &original, &mixed).is_err());
    assert!(matches!(submit(&ask, &mixed), Err(ProviderError::Invalid)));
    unchanged();

    let mut wrong_pointer = reordered.clone();
    wrong_pointer[items][1]["id"] = if items == "nodes" {
        projected.definition["steps"][0]["nodeId"].clone()
    } else {
        projected.definition["steps"][0]["retry"].clone()
    };
    assert!(matches!(
        submit(&ask, &wrong_pointer),
        Err(ProviderError::Invalid)
    ));
    unchanged();
    assert!(matches!(
        submit(&other, &reordered),
        Err(ProviderError::Invalid)
    ));
    unchanged();

    if items == "steps" {
        reordered[items][1]["id"] = json!({"$rielaRetain":retained_id["$nokoRetain"]});
    }
    let restored_revision = submit(&ask, &reordered).unwrap();
    let stored = fs::read(&path).unwrap();
    assert_eq!(
        restored_revision,
        noko_registry::wfhistory::chunks::sha256(&stored)
    );
    let mut expected = original;
    expected["description"] = json!("unrelated edit");
    expected["nodes"].as_array_mut().unwrap().swap(0, 1);
    expected["steps"].as_array_mut().unwrap().swap(0, 1);
    assert_eq!(serde_json::from_slice::<Value>(&stored).unwrap(), expected);
    assert!(
        !serde_json::to_string(&ask.workflow(&query).unwrap().definition)
            .unwrap()
            .contains("refresh-token")
    );
}

#[test]
fn ask_public_updates_and_reorders_opaque_transition_targets() {
    use noko_registry::{gqlprovider::ProviderError, wfhistory::chunks::sha256};
    use serde_json::Value;

    let directory = tempfile::tempdir().unwrap();
    let base = directory.path().canonicalize().unwrap();
    let root = base.join("temporary-workflows");
    let state = root.join(".registry-state");
    let history = base.join("history");
    let project = base.join("project");
    for dir in [
        state.join("locks"),
        state.join("transactions"),
        root.join("sample"),
        history.clone(),
        project.clone(),
    ] {
        fs::create_dir_all(dir).unwrap();
    }
    for path in [state.clone(), state.join("transactions")] {
        fs::set_permissions(path, fs::Permissions::from_mode(0o700)).unwrap();
    }
    let mut expected = json!({
        "id":"sample",
        "description":"original description",
        "entryStepId":"start",
        "nodes":[{"id":"run","kind":"agent"}],
        "steps":[
            {"id":"start","nodeId":"run","transitions":[
                {"toStepId":"refresh-token","label":"continue","condition":"payload.ok == true"},
                {"toStepId":"done","label":"finish","condition":"payload.ok == false"}
            ]},
            {"id":"refresh-token","nodeId":"run"},
            {"id":"done","nodeId":"run"}
        ]
    });
    let path = root.join("sample/workflow.json");
    let before = serde_json::to_vec(&expected).unwrap();
    fs::write(&path, &before).unwrap();
    let store = || MutableRegistry::with_history_home(root.clone(), base.clone(), history.clone());
    let service =
        RegistryService::with_catalog(store(), Catalog::new(project, base.clone(), store()));
    let mut query = WorkflowQuery {
        scope: WorkflowScope::User,
        name: "sample".into(),
        origin_id: None,
        include_deactivated: false,
    };
    query.origin_id = Some(service.resolve(&query).unwrap().candidate.origin_id);
    let key = b"test key";
    let redactor = Redactor::new();
    let ask = WebRegistryProvider::ask(&service, key, &redactor).unwrap();
    let projected = ask.workflow(&query).unwrap();
    let route = "/steps/0/transitions/0";
    let target = "/steps/0/transitions/0/toStepId";
    let ctx = RetainContext {
        principal_id: "ask",
        origin_id: query.origin_id.as_deref().unwrap(),
        revision: &projected.revision,
    };
    assert!(!projected.definition.to_string().contains("refresh-token"));
    verify(
        key,
        &ctx,
        target,
        expected.pointer(target).unwrap(),
        projected.definition.pointer(target).unwrap(),
    )
    .unwrap();
    assert!(projected.definition.pointer(route).unwrap()["condition"]["$nokoRetain"].is_string());

    let submit = |revision: &str, definition: &Value| {
        ask.update(
            &query,
            revision,
            &serde_json::to_vec(definition).unwrap(),
            &|_| true,
        )
    };
    let mut tampered = projected.definition.clone();
    tampered.pointer_mut(target).unwrap()["$nokoRetain"] = json!("forged");
    let mut wrong_pointer = projected.definition.clone();
    *wrong_pointer.pointer_mut(target).unwrap() = projected.definition["steps"][1]["id"].clone();
    let mut changed_destination = projected.definition.clone();
    *changed_destination.pointer_mut(target).unwrap() = json!("done");
    let mut added_routing_field = projected.definition.clone();
    added_routing_field.pointer_mut(route).unwrap()["resumeStepId"] = Value::Null;
    for invalid in [
        tampered,
        wrong_pointer,
        changed_destination,
        added_routing_field,
    ] {
        assert!(matches!(
            submit(&projected.revision, &invalid),
            Err(ProviderError::Invalid)
        ));
        assert_eq!(fs::read(&path).unwrap(), before);
        assert_eq!(fs::read_dir(&history).unwrap().count(), 0);
        assert_eq!(fs::read_dir(state.join("transactions")).unwrap().count(), 0);
    }

    let assert_saved = |revision: &str, expected: &Value| {
        let stored = fs::read(&path).unwrap();
        assert_eq!(revision, sha256(&stored));
        assert_eq!(&serde_json::from_slice::<Value>(&stored).unwrap(), expected);
    };
    let mut edited = projected.definition;
    edited["description"] = json!("edited description");
    expected["description"] = json!("edited description");
    let revision = submit(&projected.revision, &edited).unwrap();
    assert_saved(&revision, &expected);

    let projected = ask.workflow(&query).unwrap();
    assert_eq!(projected.revision, revision);
    let reorder = |definition: &mut Value| {
        definition["steps"][0]["transitions"]
            .as_array_mut()
            .unwrap()
            .swap(0, 1);
        definition["steps"].as_array_mut().unwrap().swap(0, 2);
    };
    let mut reordered = projected.definition;
    reorder(&mut reordered);
    reorder(&mut expected);
    let revision = submit(&revision, &reordered).unwrap();
    assert_saved(&revision, &expected);
}

#[test]
fn ask_public_reorders_transitions_with_the_same_destination() {
    shared_transition_destination("refresh-token", true);
    shared_transition_destination("done", false);
}

fn shared_transition_destination(destination: &str, opaque: bool) {
    use noko_registry::{gqlprovider::ProviderError, wfhistory::chunks::sha256};
    use serde_json::Value;

    let directory = tempfile::tempdir().unwrap();
    let base = directory.path().canonicalize().unwrap();
    let root = base.join("temporary-workflows");
    let state = root.join(".registry-state");
    let transactions = state.join("transactions");
    let history = base.join("history");
    let project = base.join("project");
    for dir in [
        state.join("locks"),
        transactions.clone(),
        root.join("sample"),
        history.clone(),
        project.clone(),
    ] {
        fs::create_dir_all(dir).unwrap();
    }
    for path in [&state, &transactions] {
        fs::set_permissions(path, fs::Permissions::from_mode(0o700)).unwrap();
    }
    let mut expected = json!({
        "id":"sample",
        "entryStepId":"start",
        "nodes":[{"id":"run","kind":"agent"}],
        "steps":[
            {"id":"start","nodeId":"run","transitions":[
                {"toStepId":destination,"label":"continue","condition":"payload.ok == true"},
                {"toStepId":destination,"label":"finish","condition":"payload.ok == false"}
            ]},
            {"id":destination,"nodeId":"run"}
        ]
    });
    let path = root.join("sample/workflow.json");
    let before = serde_json::to_vec(&expected).unwrap();
    fs::write(&path, &before).unwrap();
    let store = || MutableRegistry::with_history_home(root.clone(), base.clone(), history.clone());
    let service =
        RegistryService::with_catalog(store(), Catalog::new(project, base.clone(), store()));
    let mut query = WorkflowQuery {
        scope: WorkflowScope::User,
        name: "sample".into(),
        origin_id: None,
        include_deactivated: false,
    };
    query.origin_id = Some(service.resolve(&query).unwrap().candidate.origin_id);
    let key = b"test key";
    let redactor = Redactor::new();
    let ask = WebRegistryProvider::ask(&service, key, &redactor).unwrap();
    let projected = ask.workflow(&query).unwrap();
    let ctx = RetainContext {
        principal_id: "ask",
        origin_id: query.origin_id.as_deref().unwrap(),
        revision: &projected.revision,
    };
    let routes = "/steps/0/transitions";
    for (index, label) in ["continue", "finish"].iter().enumerate() {
        let pointer = format!("{routes}/{index}");
        let route = projected.definition.pointer(&pointer).unwrap();
        let original = expected.pointer(&pointer).unwrap();
        assert_eq!(route["label"], *label);
        verify(
            key,
            &ctx,
            &format!("{pointer}/condition"),
            &original["condition"],
            &route["condition"],
        )
        .unwrap();
        if opaque {
            verify(
                key,
                &ctx,
                &format!("{pointer}/toStepId"),
                &original["toStepId"],
                &route["toStepId"],
            )
            .unwrap();
        } else {
            assert_eq!(route["toStepId"], destination);
        }
    }
    let submit = |definition: &Value| {
        ask.update(
            &query,
            &projected.revision,
            &serde_json::to_vec(definition).unwrap(),
            &|_| true,
        )
    };
    let reverse_routes = |definition: &mut Value| {
        definition
            .pointer_mut(routes)
            .unwrap()
            .as_array_mut()
            .unwrap()
            .reverse();
    };
    let mut reordered = projected.definition.clone();
    reverse_routes(&mut reordered);

    if opaque {
        assert!(!projected.definition.to_string().contains(destination));
        let mut tampered = reordered.clone();
        tampered["steps"][0]["transitions"][0]["condition"] =
            reordered["steps"][0]["transitions"][1]["condition"].clone();
        assert!(matches!(submit(&tampered), Err(ProviderError::Invalid)));
        assert_eq!(fs::read(&path).unwrap(), before);
        assert_eq!(fs::read_dir(&history).unwrap().count(), 0);
        assert_eq!(fs::read_dir(&transactions).unwrap().count(), 0);
    }

    let revision = submit(&reordered).unwrap();
    let stored = fs::read(&path).unwrap();
    reverse_routes(&mut expected);
    assert_eq!(serde_json::from_slice::<Value>(&stored).unwrap(), expected);
    assert_eq!(revision, sha256(&stored));
}

#[test]
fn ask_public_enforces_the_expanded_definition_byte_limit() {
    use noko_registry::{gqlprovider::ProviderError, wfhistory::chunks::sha256};
    use serde_json::Value;
    use std::{collections::BTreeSet, ffi::OsString, io::ErrorKind, path::Path};

    fn directory_entries(path: &Path) -> Option<BTreeSet<OsString>> {
        match fs::symlink_metadata(path) {
            Ok(metadata) => assert!(metadata.is_dir(), "expected a directory at {path:?}"),
            Err(error) if error.kind() == ErrorKind::NotFound => return None,
            Err(error) => panic!("could not inspect {path:?}: {error}"),
        }
        Some(
            fs::read_dir(path)
                .unwrap()
                .map(|entry| entry.unwrap().file_name())
                .collect(),
        )
    }

    const LIMIT: usize = 512 * 1024;
    let directory = tempfile::tempdir().unwrap();
    let base = directory.path().canonicalize().unwrap();
    let root = base.join("temporary-workflows");
    let state = root.join(".registry-state");
    let transactions = state.join("transactions");
    let history = base.join("history");
    let project = base.join("project");
    let temporary = base.join("detached-workspaces");
    for dir in [
        state.join("locks"),
        transactions.clone(),
        root.join("sample"),
        history.clone(),
        project.clone(),
        temporary.clone(),
    ] {
        fs::create_dir_all(dir).unwrap();
    }
    for path in [&state, &transactions] {
        fs::set_permissions(path, fs::Permissions::from_mode(0o700)).unwrap();
    }

    let mut authored = json!({
        "id":"sample",
        "description":"short",
        "nodes":[{"id":"run","kind":"agent","prompt":""}],
        "steps":[{"id":"start","nodeId":"run"}]
    });
    let fixed_bytes = serde_json::to_vec(&authored).unwrap().len();
    let escaped = "test \n\t\"\\界";
    let escaped_bytes = serde_json::to_vec(escaped).unwrap().len() - 2;
    let prompt_bytes = LIMIT - fixed_bytes - 1;
    let prompt =
        escaped.repeat(prompt_bytes / escaped_bytes) + &"x".repeat(prompt_bytes % escaped_bytes);
    authored["nodes"][0]["prompt"] = json!(prompt);
    let path = root.join("sample/workflow.json");
    let before = serde_json::to_vec(&authored).unwrap();
    assert_eq!(before.len(), LIMIT - 1);
    fs::write(&path, &before).unwrap();
    let store =
        || MutableRegistry::with_history_home(root.clone(), temporary.clone(), history.clone());
    let service =
        RegistryService::with_catalog(store(), Catalog::new(project, base.clone(), store()));
    let mut query = WorkflowQuery {
        scope: WorkflowScope::User,
        name: "sample".into(),
        origin_id: None,
        include_deactivated: false,
    };
    query.origin_id = Some(service.resolve(&query).unwrap().candidate.origin_id);
    let redactor = Redactor::new();
    let ask = WebRegistryProvider::ask(&service, b"test key", &redactor).unwrap();
    let projected = ask.workflow(&query).unwrap();
    assert!(projected.definition["nodes"][0]["prompt"]["$nokoRetain"].is_string());
    let submit = |definition: &Value| {
        let inline = serde_json::to_vec(definition).unwrap();
        assert!(inline.len() < LIMIT);
        ask.update(&query, &projected.revision, &inline, &|_| true)
    };
    let mut edited = projected.definition;
    edited["description"] = json!("changed");
    authored["description"] = edited["description"].clone();
    assert_eq!(serde_json::to_vec(&authored).unwrap().len(), LIMIT + 1);
    let staging_paths = [
        temporary,
        state.join("staging"),
        state.join("record-staging"),
    ];
    let staging_before = staging_paths.each_ref().map(|path| directory_entries(path));
    assert!(matches!(submit(&edited), Err(ProviderError::Invalid)));
    assert_eq!(
        staging_paths.each_ref().map(|path| directory_entries(path)),
        staging_before,
    );
    assert_eq!(fs::read(&path).unwrap(), before);
    assert_eq!(fs::read_dir(&history).unwrap().count(), 0);
    assert_eq!(fs::read_dir(&transactions).unwrap().count(), 0);

    edited["description"] = json!("edited");
    authored["description"] = edited["description"].clone();
    let revision = submit(&edited).unwrap();
    let stored = fs::read(&path).unwrap();
    assert_eq!(stored.len(), LIMIT);
    assert_eq!(serde_json::from_slice::<Value>(&stored).unwrap(), authored);
    assert_eq!(revision, sha256(&stored));
}
