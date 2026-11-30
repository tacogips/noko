use super::*;

const START: &str = "2026-11-09T00:00:00Z";
const END: &str = "2026-11-11T06:00:00Z";
const HISTORY_START: &str = "2026-11-09T12:00:00Z";
const HISTORY_END: &str = "2026-11-10T00:00:00Z";
const BILLING_DAY: &str = "2026-11-11T00:00:00Z";
const HIGH: &str = "2119852518405047272";
const SINCE: &str = "2119852518405046272";
const QUERY: &str = "from:bob";
const ACCOUNT: &str = "7";

fn opts() -> WindowOptions {
    WindowOptions {
        expected: "Owner".to_owned(),
        start: START.to_owned(),
        end: END.to_owned(),
        earliest: START.to_owned(),
        bounded: true,
        maximum: 100,
        page_size: 25,
        depth_identity: None,
        billing_day_start: Some(time(BILLING_DAY).unwrap()),
    }
}

fn obj(value: Value) -> Object {
    let Value::Object(value) = value else {
        panic!("expected fixture object")
    };
    value
}

fn page(rows: Vec<Value>, token: Option<&str>) -> Object {
    obj(json!({"posts":rows,"pageInfo":{"nextToken":token}}))
}

fn post(id: &str, created: &str) -> Value {
    json!({"id":id,"text":"invented collector post","createdAt":created,"unselected":"ignored"})
}

fn fixture(options: WindowOptions, previous: Object) -> CollectionWindow {
    CollectionWindow::new(options, QUERY.into(), ACCOUNT.into(), previous).unwrap()
}

fn restart(window: &CollectionWindow) -> CollectionWindow {
    let saved = serde_json::to_vec(&window.result(END).unwrap()).unwrap();
    fixture(opts(), serde_json::from_slice(&saved).unwrap())
}

fn identity() -> Object {
    obj(json!({"account_id":ACCOUNT,"author_query":QUERY,"since_id":SINCE}))
}

#[test]
fn historical_suffix_resumes_then_serialized_prefix_accepts_earlier_ids() {
    let mut prior = identity();
    prior.insert(
        "coverage".into(),
        json!({
            "account_id":ACCOUNT,"start":HISTORY_START,"end":HISTORY_END,"complete":true
        }),
    );
    let mut suffix = fixture(opts(), prior);
    assert_eq!(suffix.arguments().unwrap()["startTime"], HISTORY_END);
    assert!(!suffix.arguments().unwrap().contains_key("sinceId"));
    suffix
        .accept(
            &page(
                vec![
                    post("2", "2026-11-09T02:00:00Z"), // Adjacent prefix time is discarded.
                    post(HIGH, "2026-11-10T01:00:00Z"),
                ],
                Some("opaque+/="),
            ),
            END,
        )
        .unwrap();
    let initial = suffix.result(END).unwrap();
    assert_eq!(initial["since_id"], SINCE);
    assert_eq!(initial["pending_scan"]["segment"], "suffix");
    assert_eq!(initial["pending_scan"]["max_id"], HIGH);
    assert_eq!(suffix.posts.len(), 1);
    assert_eq!(suffix.posts[0]["id"], HIGH);

    let mut resumed = restart(&suffix);
    assert_eq!(resumed.arguments().unwrap()["nextToken"], "opaque+/=");
    resumed.accept(&page(vec![], None), END).unwrap();
    let prefix_checkpoint = resumed.result(END).unwrap();
    assert_eq!(prefix_checkpoint["pending_scan"]["segment"], "prefix");
    assert_eq!(prefix_checkpoint["pending_scan"]["page_count"], 0);
    assert_eq!(prefix_checkpoint["pending_scan"]["next_token"], Value::Null);
    assert_eq!(
        prefix_checkpoint["pending_scan"]["visited_tokens"],
        json!([])
    );
    assert_eq!(prefix_checkpoint["since_id"], SINCE);

    let mut prefix = restart(&resumed);
    let args = prefix.arguments().unwrap();
    assert_eq!(args["startTime"], START);
    assert_eq!(args["endTime"], HISTORY_START);
    assert!(!args.contains_key("nextToken"));
    assert!(!args.contains_key("sinceId"));
    prefix
        .accept(&page(vec![post("1", "2026-11-09T01:00:00Z")], None), END)
        .unwrap();
    assert_eq!(prefix.posts[0]["id"], "1");
    let done = prefix.result(END).unwrap();
    assert_eq!(done["since_id"], HIGH);
    assert_eq!(done["coverage"]["complete"], true);
    assert!(!done.contains_key("pending_scan"));
    assert!(!prefix.needs_request());
}

#[test]
fn token_cycle_and_malformed_late_row_keep_already_accepted_state() {
    let mut window = fixture(opts(), Object::new());
    window
        .accept(&page(vec![post("0007", START)], Some("first")), END)
        .unwrap();
    let saved = window.result(END).unwrap();
    let retained = window.posts.clone();
    assert_eq!(retained[0]["id"], "7");
    assert_eq!(retained[0]["_account_id"], ACCOUNT);
    assert!(retained[0].get("unselected").is_none());
    assert_eq!(
        window.accept(&page(vec![post("9", START)], Some("first")), END),
        Err(CollectError::Invalid)
    );
    assert_eq!(window.result(END).unwrap(), saved);
    assert_eq!(window.posts, retained);

    let mut malformed = post("10", START);
    malformed["createdAt"] = json!("invalid timestamp");
    assert_eq!(
        window.accept(&page(vec![post("9", START), malformed], Some("next")), END),
        Err(CollectError::Invalid)
    );
    assert_eq!(window.result(END).unwrap(), saved);
    assert_eq!(window.posts, retained);
    assert_eq!(window.pages, 1);
    assert_eq!(window.fetched, 1);

    window.failed = true;
    let failed = window.result(END).unwrap();
    assert_eq!(failed["pending_scan"]["next_token"], "first");
    assert_eq!(failed["scan_stop_reason"], "gateway-failure");
}

#[test]
fn legacy_pending_scan_retains_plain_since_id_and_rejects_invalid_imports() {
    let mut previous = identity();
    previous.insert(
        "pending_scan".into(),
        json!({
            "start":"2026-11-09T00:00:00+00:00", "end":END,
            "since_id":SINCE, "max_id":SINCE, "next_token":"legacyOpaque",
            "page_size":25, "page_count":1, "visited_tokens":[sha256("")], "recent_ids":["101"]
        }),
    );
    let actual = fixture(opts(), previous.clone());
    let args = actual.arguments().unwrap();
    assert_eq!(args["sinceId"], SINCE);
    assert_eq!(args["nextToken"], "legacyOpaque");
    assert!(!args.contains_key("startTime"));
    for invalid in [
        json!({"visited_tokens":[sha256("legacyOpaque")]}),
        json!({"page_count":2}),
        json!({"recent_ids":["-1"]}),
        json!({"wire_start":START}),
        json!({"unexpected":true}),
        json!({"since_id":"1"}),
        json!({"segment":"done"}),
        json!({"next_token":null}),
    ] {
        let mut candidate = previous.clone();
        candidate
            .get_mut("pending_scan")
            .unwrap()
            .as_object_mut()
            .unwrap()
            .extend(obj(invalid));
        assert!(CollectionWindow::new(opts(), QUERY.into(), ACCOUNT.into(), candidate).is_err());
    }
}

#[test]
fn quantized_wire_does_not_acknowledge_posts_outside_the_exact_interval() {
    let mut options = opts();
    options.start = "2026-11-09T00:00:00.333Z".to_owned();
    options.end = "2026-11-09T00:00:21.444+00:00".to_owned();
    let mut previous = identity();
    let suffix_minimum = "18446744073709551616000000000000";
    previous["since_id"] = json!(suffix_minimum);
    let mut window = fixture(options, previous);
    let args = window.arguments().unwrap();
    assert_eq!(args["startTime"], "2026-11-09T00:00:00Z");
    assert_eq!(args["endTime"], "2026-11-09T00:00:22Z");
    window
        .accept(
            &page(
                vec![
                    post(
                        "18446744073709551616000000000100",
                        "2026-11-09T00:00:00.332Z",
                    ),
                    post(suffix_minimum, "2026-11-09T00:00:00.333Z"),
                    post(
                        "18446744073709551616000000000002",
                        "2026-11-09T00:00:00.333Z",
                    ),
                    post(
                        "18446744073709551616000000000004",
                        "2026-11-09T00:00:21.444Z",
                    ),
                ],
                None,
            ),
            END,
        )
        .unwrap();
    assert_eq!(window.fetched, 4);
    assert_eq!(window.posts.len(), 1);
    assert_eq!(window.posts[0]["id"], "18446744073709551616000000000002");
    assert_eq!(
        window.result(END).unwrap()["since_id"],
        "18446744073709551616000000000002"
    );
}

#[test]
fn a_checkpoint_for_different_account_query_or_depth_resets_except_the_config_key() {
    let mut previous = identity();
    previous.insert("config_key".into(), json!("untouched"));
    previous.insert(
        "pending_scan".into(),
        json!("intentionally malformed and unbound"),
    );
    previous.insert("reference_depth".into(), json!(1));
    let window = fixture(opts(), previous);
    assert_eq!(window.checkpoint["config_key"], "untouched");
    assert!(!window.checkpoint.contains_key("pending_scan"));
    assert!(!window.checkpoint.contains_key("since_id"));
    assert_eq!(window.arguments().unwrap()["startTime"], START);
}
