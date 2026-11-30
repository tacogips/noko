use super::*;

fn input() -> Value {
    json!({
        "expectedHandle":"Fictional",
        "authorHandles":["fixture_amber","fixture_cobalt"],
        "start":"2026-10-22T00:00:00Z",
        "end":"2026-10-23T00:00:00Z",
        "earliest":"2026-10-21T00:00:00Z"
    })
}

#[test]
fn validates_admission_and_signed_selection_defaults() {
    let options = AuthorOptions::parse(&input()).unwrap();
    assert_eq!(options.expected, "Fictional");
    assert_eq!(options.maximum, 100);
    assert_eq!(options.max_pages, 1);
    assert_eq!(options.page_size, 25);
    assert_eq!(options.requested_start, options.start);
    assert!(options.bounded);
    assert!(options.depth_identity().is_none());
    assert!(options.selection["posts"]["quote"]["quote"].is_object());
    assert!(
        options.selection["posts"]["quote"]["quote"]
            .get("references")
            .is_none()
    );
    assert!(options.selection["posts"].get("urlEntities").is_none());

    let mut custom = input();
    custom["select"] = json!({"posts":{"id":true}});
    let options = AuthorOptions::parse(&custom).unwrap();
    assert!(options.depth_identity().is_none());
    assert_eq!(options.selection["posts"], json!({"id":true}));
    custom["referenceDepth"] = json!(2);
    assert!(matches!(
        AuthorOptions::parse(&custom),
        Err(CollectError::Invalid)
    ));

    let mut shallow = input();
    shallow["referenceDepth"] = json!(0);
    shallow["includeStatusLinks"] = json!(true);
    shallow["includeCoverageMetadata"] = json!(true);
    let options = AuthorOptions::parse(&shallow).unwrap();
    assert_eq!(options.depth_identity(), Some(0));
    assert!(options.selection["posts"].get("quote").is_none());
    assert!(options.selection["posts"]["references"].is_object());
    assert!(options.selection["posts"]["urlEntities"].is_object());
    assert_eq!(options.selection["posts"]["mediaCoverageComplete"], true);
}

#[test]
fn rejects_invalid_owners_windows_shard_sizes_and_probability() {
    for (key, value) in [
        ("expectedHandle", json!("@invalid")),
        ("authorHandles", json!(["fixture_amber", "FIXTURE_AMBER"])),
        ("authorHandles", json!([])),
        ("requestedStart", json!("2026-10-22T00:00:01Z")),
        ("earliest", json!("2026-10-22T00:00:01Z")),
        ("end", json!("2026-10-22T00:00:00Z")),
        ("pageSize", json!(9)),
        ("maxPosts", json!(5001)),
        ("maxPages", json!(0)),
        ("timezone", json!("UTC+19")),
        ("signatureContext", json!([])),
        (
            "authorSampling",
            json!({"fixture_amber":0.4,"FIXTURE_AMBER":0.6}),
        ),
        ("authorSampling", json!({"other_author":0.5})),
        ("authorSampling", json!({"fixture_amber":1.01})),
        ("authorDailyPostThreshold", json!(0)),
        ("referenceDepth", json!(3)),
    ] {
        let mut config = input();
        config[key] = value;
        assert!(
            matches!(AuthorOptions::parse(&config), Err(CollectError::Invalid)),
            "{key}"
        );
    }
    let mut fresh = input();
    fresh["freshPage"] = json!(true);
    fresh["maxPosts"] = json!(49);
    assert!(AuthorOptions::parse(&fresh).is_err());
    fresh["maxPosts"] = json!(50);
    assert!(AuthorOptions::parse(&fresh).is_ok());
    fresh["maxPages"] = json!(2);
    assert!(AuthorOptions::parse(&fresh).is_err());
}

#[test]
fn shards_contiguously_and_keeps_legacy_scope_order() {
    let mut config = input();
    let handles: Vec<_> = (0..60).map(|id| format!("fixture_name{id:03}")).collect();
    config["authorHandles"] = json!(handles);
    let options = AuthorOptions::parse(&config).unwrap();
    let groups = options.groups();
    assert_eq!(
        groups.iter().map(Vec::len).collect::<Vec<_>>(),
        [21, 21, 18]
    );
    assert_eq!(groups.concat(), handles);
    assert!(
        groups
            .iter()
            .all(|group| query(group).len() <= MAX_QUERY_BYTES)
    );

    let mut options = AuthorOptions::parse(&input()).unwrap();
    let original = options.scope();
    options.handles[0] = options.handles[0].to_ascii_uppercase();
    assert_eq!(options.scope(), original);
    options.handles.swap(0, 1);
    assert_ne!(options.scope(), original);
}

#[test]
fn signature_matches_swift_jsonencoder_bytes() {
    let mut config = input();
    config["signatureContext"] = serde_json::from_str(
        r#"{
        "settings":{"a11":false, "a2":1.0, "A":1e-6, "max_posts":20,
            "large":1.1045419098831014e+66, "midpoint":-847472097840887.25,
            "small":-5.1836364059066974e-05, "url":"https://status.example.test/path"},
        "fields":{"posts":{"id":true,"text":true}},
        "ignored":"outside the signature pair"
    }"#,
    )
    .unwrap();
    let options = AuthorOptions::parse(&config).unwrap();
    let checkpoint = Map::from_iter([("since_id".into(), json!("902"))]);
    assert_eq!(
        options
            .head_signature("601", &checkpoint, "2026-10-22T00:18:00Z")
            .unwrap(),
        "962efb0eaa566f9830e1d368502fddaaa42330561a33b8f8e3ca5495082b3684"
    );
}

#[test]
fn closes_windows_at_named_and_fixed_local_day_boundaries() {
    let mut config = input();
    for (zone, boundary, before) in [
        (
            "America/New_York",
            "2026-10-23T04:00:00Z",
            "2026-10-23T03:59:59Z",
        ),
        ("GMT-04:00", "2026-10-23T04:00:00Z", "2026-10-23T03:59:59Z"),
        ("PST", "2026-10-23T07:00:00Z", "2026-10-23T06:59:59Z"),
    ] {
        config["timezone"] = json!(zone);
        let options = AuthorOptions::parse(&config).unwrap();
        assert!(!options.closed(parse_instant(before).unwrap()));
        assert!(options.closed(parse_instant(boundary).unwrap()));
    }
}

#[test]
fn author_clock_uses_swift_millisecond_precision_without_rewriting_raw_options() {
    let mut config = input();
    config["start"] = json!("2026-10-22T00:00:00.123456Z");
    config["requestedStart"] = json!("2026-10-22T00:00:00.123999Z");
    let options = AuthorOptions::parse(&config).unwrap();
    assert_eq!(options.start, "2026-10-22T00:00:00.123456Z");
    assert_eq!(options.requested_start, "2026-10-22T00:00:00.123999Z");
    assert_eq!(
        parse_instant(&options.start).unwrap(),
        parse_instant(&options.requested_start).unwrap()
    );
    for invalid in [
        "2016-12-31T23:59:60Z",
        "2026-10-22 00:00:00Z",
        "2026-10-22t00:00:00z",
    ] {
        assert!(parse_instant(invalid).is_err());
    }
}
