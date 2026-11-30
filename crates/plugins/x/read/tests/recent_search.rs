use std::time::Duration;

use noko_plugin_x_read::{
    recent_search::{RECENT_SEARCH_PATH, RecentSearchPage},
    sdk_reader::{ProviderFailure, RecentSearchPlan, plan_recent_search},
};
use serde_json::{Value, json};

fn plan(config: &Value) -> Result<Option<RecentSearchPlan>, &'static str> {
    plan_recent_search(config, Duration::from_secs(30), Duration::from_secs(2))
}

#[test]
fn explicit_null_and_missing_cursors_plan_the_same_reader_request() {
    let explicit = plan(&json!({"operation":"searchPosts", "arguments":{
        "query":"from:example", "maxResults":25, "nextToken":null, "sinceId":null,
    }, "providerFailure":"output"}))
    .unwrap()
    .unwrap();
    let missing = plan(&json!({"operation":"searchPosts", "arguments":{
        "query":"from:example", "maxResults":25,
    }, "providerFailure":"output"}))
    .unwrap()
    .unwrap();
    assert_eq!(explicit, missing);
    assert_eq!(explicit.policy.retries, 0);
    assert_eq!(explicit.policy.timeout, Duration::from_secs(2));
    assert_eq!(explicit.policy.provider_failure, ProviderFailure::Output);
    assert_eq!(
        explicit.request.request_target(),
        format!("{RECENT_SEARCH_PATH}?query=from%3Aexample&max_results=25")
    );
}

#[test]
fn opaque_and_literal_null_cursors_encode_as_present() {
    let config = json!({"operation":"searchPosts", "arguments":{
        "query":"from:example", "nextToken":"opaque+/=%2B", "sinceId":"null",
        "startTime":"2026-10-23T15:00:00Z", "endTime":"2026-10-24T01:00:00Z",
    }});
    let request = plan(&config).unwrap().unwrap().request;
    let decoded = request.query_parameters();
    assert!(
        decoded
            .iter()
            .any(|(key, value)| { *key == "next_token" && value == "opaque+/=%2B" })
    );
    assert_eq!(
        request.request_target(),
        format!(
            "{RECENT_SEARCH_PATH}?query=from%3Aexample&max_results=10&since_id=null&end_time=2026-10-24T01%3A00%3A00Z&next_token=opaque%2B%2F%3D%252B"
        )
    );
    let mut config = config;
    config["arguments"]["sinceId"] = Value::Null;
    config["arguments"]["nextToken"] = json!("null");
    let request = plan(&config).unwrap().unwrap().request.request_target();
    assert!(request.contains("start_time=2026-10-23T15%3A00%3A00Z"));
    assert!(request.ends_with("&next_token=null"));
}

#[test]
fn wrong_cursor_types_required_query_and_request_shapes_fail() {
    let mut config = json!({"operation":"searchPosts", "arguments":{"query":"swift"}});
    for key in ["nextToken", "sinceId"] {
        for value in [
            json!(123),
            json!(true),
            json!([null]),
            json!({"cursor":"x"}),
        ] {
            config["arguments"][key] = value;
            assert!(plan(&config).unwrap_err().contains(key));
        }
        config["arguments"][key] = Value::Null;
    }
    config["arguments"]["query"] = Value::Null;
    assert!(plan(&config).unwrap_err().contains("query"));
    assert!(plan(&json!({"operation":"me"})).unwrap().is_none());
    assert!(
        plan(&json!({"queryTemplate":"query { me }"}))
            .unwrap()
            .is_none()
    );
    assert!(plan(&json!({"queryTemplate":"q", "operation":"searchPosts"})).is_err());
}

#[test]
fn graphql_literal_search_applies_the_same_cursor_rules() {
    let doc = r#"query Page {
        searchPosts(query: "from:example", maxResults: 25, nextToken: null, sinceId: null) {
            posts { id }
            pageInfo { nextToken }
        }
    }"#;
    let request = plan(&json!({"queryTemplate": doc}))
        .unwrap()
        .unwrap()
        .request;
    assert_eq!(
        request.request_target(),
        format!("{RECENT_SEARCH_PATH}?query=from%3Aexample&max_results=25")
    );

    let literal = doc.replace("nextToken: null", r#"nextToken: "null""#);
    let request = plan(&json!({"queryTemplate": literal}))
        .unwrap()
        .unwrap()
        .request;
    assert!(request.request_target().ends_with("&next_token=null"));

    for malformed in ["nullish", "null0", "null.foo", "123", "true", "[null]"] {
        let document = doc.replace("nextToken: null", &format!("nextToken: {malformed}"));
        assert!(plan(&json!({"queryTemplate": document})).is_err());
    }
    let missing_query = doc.replace(r#"query: "from:example""#, "query: null");
    assert!(plan(&json!({"queryTemplate": missing_query})).is_err());
}

#[test]
fn legacy_graphql_planning_remains_limited_to_one_literal_search_field() {
    for unsupported in [
        "{ me { id } }",
        "query Q($cursor: String) { searchPosts(query: \"x\", nextToken: $cursor) { pageInfo { nextToken } } }",
        "mutation { searchPosts(query: \"x\") { posts { id } } }",
    ] {
        assert!(
            plan(&json!({"queryTemplate": unsupported}))
                .unwrap()
                .is_none()
        );
    }
    for invalid in [
        "{ searchPosts(query: \"x\") { posts { id } } me { id } }",
        "{ searchPosts(query: \"x\", nextToken: null, nextToken: null) { posts { id } } }",
        "{ searchPosts(query: \"x\") @skip(if: true) { posts { id } } }",
        "{ searchPosts(query: \"x\", maxResults: 20nextToken: null) { posts { id } } }",
        "{ searchPosts(query: \"x\") {} }",
    ] {
        assert!(plan(&json!({"queryTemplate": invalid})).is_err());
    }
}

#[test]
fn terminal_and_empty_pages_always_serialize_a_null_cursor() {
    for payload in [
        json!({"data":[{"id":"123","text":"fixture"}]}),
        json!({"meta":{"result_count":0}}),
        json!({"data":[],"meta":{"next_token":null}}),
    ] {
        let page = RecentSearchPage::from_provider_payload(payload).unwrap();
        let encoded = serde_json::to_string(&page).unwrap();
        let output: Value = serde_json::from_str(&encoded).unwrap();
        assert_eq!(output["pageInfo"].get("nextToken"), Some(&Value::Null));
        assert_eq!(output["pageInfo"]["resultCount"], page.posts.len());
    }
}

#[test]
fn empty_page_preserves_opaque_cursor_and_provider_watermarks() {
    for token in ["opaque+/=", "null"] {
        let page = RecentSearchPage::from_provider_payload(json!({"meta":{
            "next_token":token, "previous_token":"previous", "result_count":0,
            "newest_id":"200", "oldest_id":"124",
        }}))
        .unwrap();
        let output = serde_json::to_value(page).unwrap();
        assert_eq!(output["posts"], json!([]));
        assert_eq!(
            output["pageInfo"],
            json!({
                "resultCount":0, "nextToken":token, "previousToken":"previous",
                "newestId":"200", "oldestId":"124",
            })
        );
    }
}
