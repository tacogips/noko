use super::*;

#[tokio::test]
async fn record_manifest_catalog_partition() {
    let mut f = CatalogFixture::new().allowed_plugins(&["noko/record-manifest"]);
    let value = json!({"entries":[{"key":"a","version":"1","value":{"z":2}},{"key":"b","version":"1","value":null}],"availableKeys":["a"]});
    let out = run(
        &mut f,
        "fixture",
        "noko/record-manifest",
        json!({"action":"partition","value":"{{input.value}}"}),
        json!({"value":value}),
    )
    .await;
    assert_eq!(
        out,
        json!({"available":[{"key":"a","version":"1","value":{"z":2}}],"pending":[{"key":"b","version":"1","value":null}],"acknowledgedMissing":[],"oversized":[],"needsRecovery":true})
    );
    f = f.reopen();
    assert_eq!(f.outputs("n")[0], out);
}

#[tokio::test]
async fn write_intent_store_catalog_survives_reopen() {
    let mut f = CatalogFixture::new().allowed_plugins(&["noko/write-intent-store"]);
    let storage = json!({"rootDirectory":f.root,"storeId":"intent","scope":"workflow"});
    let out = run(&mut f,"fixture","noko/write-intent-store",json!({"action":"stage","storage":storage,"key":"a","serializedJSON":"{\"x\":1}","selectedReference":null}),json!({})).await;
    let reference = out["reference"].clone();
    let owner = reference["ownerSHA256"].as_str().unwrap();
    assert_eq!(owner.len(), 64);
    assert!(
        owner
            .bytes()
            .all(|c| c.is_ascii_digit() || (b'a'..=b'f').contains(&c))
    );
    assert_eq!(
        reference,
        json!({
            "version": 1,
            "ownerSHA256": owner,
            "slot": 0,
            "key": "a",
            "sha256": "5041bf1f713df204784353e82f6a4a535931cb64f1f4b4a5aeaffcb720918b22"
        })
    );
    f = f.reopen();
    let out = run(
        &mut f,
        "fixture",
        "noko/write-intent-store",
        json!({"action":"load","storage":storage,"reference":reference}),
        json!({}),
    )
    .await;
    assert_eq!(out, json!({"found":true,"serializedJSON":"{\"x\":1}"}));
}

#[tokio::test]
async fn manifest_and_intent_denied_by_catalog() {
    for id in ["noko/record-manifest", "noko/write-intent-store"] {
        let mut f = CatalogFixture::new().allowed_plugins(&["noko/kv-get"]);
        workflow(&f, "fixture", id, json!({}));
        let error = match f.launch("fixture", Default::default()).await {
            Ok(_) => panic!("unexpected success"),
            Err(error) => error,
        };
        assert_eq!(error.code, "INVALID_EXECUTION");
        assert_eq!(error.message, "Workflow failed validation");
    }
}

#[tokio::test]
async fn write_intent_store_stale_reference_and_forged_scope_rejected() {
    let mut f = CatalogFixture::new().allowed_plugins(&["noko/write-intent-store"]);
    let storage = json!({"rootDirectory":f.root,"storeId":"intent","scope":"workflow"});
    let original = run(&mut f,"fixture","noko/write-intent-store",json!({"action":"stage","storage":storage,"key":"a","serializedJSON":"1","selectedReference":null}),json!({})).await["reference"].clone();
    let current = run(&mut f,"fixture","noko/write-intent-store",json!({"action":"stage","storage":storage,"key":"a","serializedJSON":"2","selectedReference":null}),json!({})).await["reference"].clone();
    for config in [
        json!({"action":"stage","storage":storage,"key":"a","serializedJSON":"3","selectedReference":original}),
        json!({"action":"load","storage":{"rootDirectory":f.root,"storeId":"intent","scope":"other"},"reference":original}),
    ] {
        workflow(&f, "fixture", "noko/write-intent-store", config);
        let expected = "write intent storage failed; retain the journal-selected target";
        let before = failure_count(&f, expected);
        let error = match f.launch("fixture", Default::default()).await {
            Ok(_) => panic!("unexpected success"),
            Err(error) => error,
        };
        assert_eq!(error.code, "EXECUTION_FAILED");
        assert_eq!(error.message, "Workflow execution failed");
        assert!(failure_count(&f, expected) > before);
    }
    f = f.reopen();
    let out = run(
        &mut f,
        "fixture",
        "noko/write-intent-store",
        json!({"action":"load","storage":storage,"reference":current}),
        json!({}),
    )
    .await;
    assert_eq!(out, json!({"found":true,"serializedJSON":"2"}));
}

#[tokio::test]
async fn write_intent_store_cross_workflow_isolation() {
    let mut f = CatalogFixture::new().allowed_plugins(&["noko/write-intent-store"]);
    let storage = json!({"rootDirectory":f.root,"storeId":"intent","scope":"workflow"});
    let reference = run(&mut f,"fixture","noko/write-intent-store",json!({"action":"stage","storage":storage,"key":"a","serializedJSON":"1","selectedReference":null}),json!({})).await["reference"].clone();
    f = f.reopen();
    workflow(
        &f,
        "other",
        "noko/write-intent-store",
        json!({"action":"load","storage":storage,"reference":reference}),
    );
    let expected = "write intent storage failed; retain the journal-selected target";
    let before = failure_count(&f, expected);
    let error = match f.launch("other", Default::default()).await {
        Ok(_) => panic!("cross-workflow read was admitted"),
        Err(error) => error,
    };
    assert_eq!(error.code, "EXECUTION_FAILED");
    assert_eq!(error.message, "Workflow execution failed");
    assert!(failure_count(&f, expected) > before);
    let other_reference = run(&mut f,"other","noko/write-intent-store",json!({"action":"stage","storage":storage,"key":"a","serializedJSON":"2","selectedReference":null}),json!({})).await["reference"].clone();
    let other = run(
        &mut f,
        "other",
        "noko/write-intent-store",
        json!({"action":"load","storage":storage,"reference":other_reference}),
        json!({}),
    )
    .await;
    assert_eq!(other, json!({"found":true,"serializedJSON":"2"}));
}

#[tokio::test]
async fn write_intent_store_excluded_stage_preserves_persisted_state() {
    let mut f = CatalogFixture::new().allowed_plugins(&["noko/write-intent-store"]);
    let storage = json!({"rootDirectory":f.root,"storeId":"intent","scope":"workflow"});
    let reference = run(&mut f,"fixture","noko/write-intent-store",json!({"action":"stage","storage":storage,"key":"a","serializedJSON":"1","selectedReference":null}),json!({})).await["reference"].clone();
    f = f.allowed_plugins(&["noko/kv-get"]);
    workflow(
        &f,
        "fixture",
        "noko/write-intent-store",
        json!({"action":"stage","storage":storage,"key":"a","serializedJSON":"2","selectedReference":null}),
    );
    let error = match f.launch("fixture", Default::default()).await {
        Ok(_) => panic!("unexpected admission"),
        Err(error) => error,
    };
    assert_eq!(error.code, "INVALID_EXECUTION");
    assert_eq!(error.message, "Workflow failed validation");
    f = f.reopen().allowed_plugins(&["noko/write-intent-store"]);
    let out = run(
        &mut f,
        "fixture",
        "noko/write-intent-store",
        json!({"action":"load","storage":storage,"reference":reference}),
        json!({}),
    )
    .await;
    assert_eq!(out, json!({"found":true,"serializedJSON":"1"}));
}
