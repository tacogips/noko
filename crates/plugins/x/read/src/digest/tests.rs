use noko_clock::InstantUtc;

use super::*;

const START: &str = "2026-06-23T03:00:00Z";
const END: &str = "2026-06-23T04:00:00Z";

fn input(payloads: Vec<Value>) -> Value {
    json!({
        "upstream": payloads.into_iter().map(|payload| json!({"output":{"payload":payload}})).collect::<Vec<_>>()
    })
}

fn row(id: &str, date: Value, name: &str, views: Value) -> Value {
    json!({
        "id":id,
        "text":format!("Invented   post {id}"),
        "createdAt":date,
        "promotionStatus":"NOT_PROMOTED",
        "author":{"id":"509","username":name,"name":"Fixture Display","ignoredAuthorField":true},
        "metrics":{"impressionCount":views,"likeCount":2,"privateRawMetric":1},
        "postUrl":"https://ignored.example.test/old",
        "privateRawField":"ignored"
    })
}

#[test]
fn explicit_account_then_configured_aliases_win_without_personal_default() {
    let mut env = EnvMap::new();
    assert_eq!(
        account_username(None, &env).unwrap_err().code,
        XErrorCode::ValidationError
    );
    env.insert("X_GW_ACCOUNT_USERNAME".into(), "legacy_fixture".into());
    assert_eq!(account_username(None, &env).unwrap(), "legacy_fixture");
    env.insert(
        "RIELA_X_DIGEST_ACCOUNT_USERNAME".into(),
        "riela_fixture".into(),
    );
    assert_eq!(account_username(None, &env).unwrap(), "riela_fixture");
    env.insert(
        "NOKO_X_DIGEST_ACCOUNT_USERNAME".into(),
        " noko_fixture ".into(),
    );
    assert_eq!(account_username(None, &env).unwrap(), "noko_fixture");
    assert_eq!(
        account_username(Some("@explicit_fixture"), &env).unwrap(),
        "@explicit_fixture"
    );
    assert_eq!(max_posts(0), 5);
    assert_eq!(max_posts(100), 50);
}

#[test]
fn normalizes_nested_gateway_projection_and_filters_the_inclusive_window() {
    let mut primary = row("102", json!(END), "@fixture_orange", json!(42));
    primary["media"] = json!([
        {"kind":"photo","sourceUrl":"https://cdn.example.test/fixture.jpg","privateAsset":true},
        "malformed fixture"
    ]);
    primary["referencedPosts"] = json!([null, {
        "relation":"quoted","id":"981","text":"invented reference","promotionStatus":"UNKNOWN",
        "author":{"username":"fixture_referenced"},"quote":{"id":"982"}
    }]);
    primary["quote"] = primary["referencedPosts"][1].clone();
    let gateway = json!({"xGateway":{"data":{"data":{"followingTimeline":{
        "posts":[
            row("099", json!(START), "fixture_cursor", json!(100)),
            row("101", json!(START), "fixture_amber", json!(null)),
            "not a post", primary,
            row("00110", json!("2026-06-23T04:00:01Z"), "fixture_late", json!(999)),
            row("unparseable", json!("bad time"), "", json!("125"))
        ],
        "pageInfo":{"resultCount":5,"nextToken":"cursor+/="}
    }}}}});
    let cursor = json!({"windowStartIso":START,"requestedAt":END,"sinceId":"100",
        "lookbackMinutes":60,"maxPosts":20});
    let result = normalize_from_upstream(
        &input(vec![json!({}), gateway, cursor]),
        END.parse::<InstantUtc>().unwrap(),
    )
    .unwrap();
    assert_eq!(result["fetchedPostCount"], 5);
    assert_eq!(result["selectedPostCount"], 3);
    assert_eq!(result["maxFetchedPostId"], "00110");
    assert_eq!(
        result["fetchWindow"],
        json!({"startIso":START,"endIso":END,"lookbackMinutes":60})
    );
    assert_eq!(result["pageInfo"]["nextToken"], "cursor+/=");
    assert_eq!(result["when"], json!({"always":true}));
    assert_eq!(result["selectedPosts"][0]["id"], "102");
    assert_eq!(result["selectedPosts"][1]["id"], "101");
    assert_eq!(result["selectedPosts"][2]["id"], "unparseable");
    assert_eq!(result["selectedPosts"][2]["authorUrl"], "");
    assert_eq!(result["selectedPosts"][2]["postUrl"], "");
    let post = &result["selectedPosts"][0];
    assert_eq!(post["authorUrl"], "https://x.com/fixture_orange");
    assert_eq!(post["postUrl"], "https://x.com/fixture_orange/status/102");
    assert_eq!(
        post["metrics"],
        json!({"impressionCount":42,"likeCount":2,"replyCount":null,
        "repostCount":null,"quoteCount":null,"bookmarkCount":null})
    );
    assert_eq!(
        post["media"],
        json!([{"kind":"photo","contentType":"","sourceUrl":"https://cdn.example.test/fixture.jpg",
        "previewImageUrl":"","localFilePath":""}])
    );
    assert!(post.get("privateRawField").is_none());
    assert!(post["author"].get("id").is_none());
    assert_eq!(post["quote"], post["referencedPosts"][0]);
    assert_eq!(post["quote"]["promotionStatus"], "UNKNOWN");
    assert!(post["quote"].get("quote").is_none());
}

#[test]
fn explicit_window_wrapper_rejects_malformed_ranges_and_does_not_roll_back_an_existing_cursor() {
    let gateway = json!({"xGateway":{"data":{"data":{"followingTimeline":{
        "posts":[row("99", json!(START), "fixture_old", json!(2))]
    }}}}});
    let result = normalize_fetched_posts(&gateway, START, END, "100", 0).unwrap();
    assert_eq!(result["maxPosts"], 5);
    assert_eq!(result["maxFetchedPostId"], "100");
    assert_eq!(result["selectedPosts"], json!([]));
    assert!(normalize_fetched_posts(&gateway, END, START, "100", 50).is_err());
    assert!(normalize_fetched_posts(&gateway, "invalid", END, "100", 50).is_err());
}

#[test]
fn summary_rebuilds_rankings_and_rejects_hallucinated_ids() {
    let posts = vec![
        row("101", json!(START), "fixture_amber", json!(null)),
        row("102", json!(START), "@fixture_orange", json!(42)),
        row("103", json!(START), "FIXTURE_ORANGE", json!(2)),
        row("104", json!(START), "", json!(12)),
        row("105", json!(START), "fixture_cobalt", json!(30)),
    ]
    .into_iter()
    .map(|mut post| {
        post.as_object_mut().unwrap().remove("postUrl");
        post
    })
    .collect::<Vec<_>>();
    let normalized = json!({"fetchWindow":{},"selectedPosts":posts,"maxFetchedPostId":"105"});
    let proposal = json!({
        "shouldSendTelegram":false,
        "discardedCount":2,
        "maxFetchedPostId":"untrusted",
        "topicDigests":[
            {"topic":" lower\trank ","id":"101"},
            {"topic":" fabricated ","sourcePostIds":["missing"]},
            {"topic":" Invented   AI topic ","reason":" \n ","summary":"\n Multiple \n lines  ",
             "sourcePostIds":["101","102","missing","103","102","104","105",false,""],
             "totalViewCount":9999,"userLinks":[],"sourcePosts":[],
             "articleUrl":"https://status.example.test/paper"}
        ]
    });
    let result = validate_summary_output(&input(vec![normalized, proposal])).unwrap();
    assert_eq!(result["maxFetchedPostId"], "105");
    assert_eq!(result["shouldSendTelegram"], true);
    assert_eq!(result["when"], json!({"should_send_telegram":true}));
    assert_eq!(result["discardedCount"].as_f64(), Some(3.0));
    assert_eq!(result["droppedInvalidTopicDigestCount"], 1);
    assert_eq!(result["droppedInvalidSourcePostIdCount"], 1);
    let first = &result["topicDigests"][0];
    assert_eq!(
        first["sourcePostIds"],
        json!(["101", "102", "103", "104", "105"])
    );
    assert_eq!(first["totalViewCount"].as_f64(), Some(86.0));
    assert_eq!(first["postUserCount"], 3);
    assert_eq!(first["reason"], "AI/business relevant");
    assert_eq!(first["summary"], "Multiple lines");
    assert_eq!(
        first["userLinks"],
        json!([
            {"handle":"@fixture_amber","url":"https://x.com/fixture_amber"},
            {"handle":"@fixture_orange","url":"https://x.com/fixture_orange"},
            {"handle":"@fixture_cobalt","url":"https://x.com/fixture_cobalt"},
        ])
    );
    assert_eq!(
        first["sourcePosts"]
            .as_array()
            .unwrap()
            .iter()
            .map(|post| post["id"].as_str().unwrap())
            .collect::<Vec<_>>(),
        ["102", "105", "104"]
    );
    assert_eq!(first["sourcePosts"][2]["postUrl"], "");
    assert!(first["sourcePosts"][0].get("authorHandle").is_none());
    assert_eq!(result["topicDigests"][1]["summary"], "Invented post 101");
    let reply = result["replyText"].as_str().unwrap();
    assert!(reply.starts_with(
        "1. Invented AI topic (86 views, 3 users)\nMultiple lines\nUsers: @fixture_amber"
    ));
    assert!(reply.contains("Posts: https://x.com/fixture_orange/status/102 https://x.com/fixture_cobalt/status/105\nArticle: https://status.example.test/paper\n2. lower rank"));
    assert!(!reply.contains("missing"));
}

#[test]
fn summary_empty_result_preserves_cursor_and_rejects_duplicate_selected_ids() {
    let post = row("101", json!(START), "fixture_amber", json!(2));
    let normalize = json!({"fetchWindow":{},"selectedPosts":[post],"maxFetchedPostId":"101"});
    let result = validate_summary_output(&input(vec![
        normalize.clone(),
        json!({
            "shouldSendTelegram":true,"topicDigests":[{"sourcePostIds":["missing"]}]
        }),
    ]))
    .unwrap();
    assert_eq!(result["maxFetchedPostId"], "101");
    assert_eq!(result["shouldSendTelegram"], false);
    assert_eq!(result["when"], json!({"should_send_telegram":false}));
    assert_eq!(result["replyText"], "");
    assert_eq!(result["topicDigests"], json!([]));
    assert_eq!(result["discardedCount"], 1);
    let mut duplicate = normalize.clone();
    let row = normalize["selectedPosts"][0].clone();
    duplicate["selectedPosts"].as_array_mut().unwrap().push(row);
    assert_eq!(
        validate_summary_output(&input(vec![duplicate]))
            .unwrap_err()
            .code,
        XErrorCode::ValidationError
    );
}

#[test]
fn no_digest_preserves_only_the_last_upstream_state_result() {
    let result = no_digest_from_upstream(&input(vec![
        json!({"maxFetchedPostId":"101","persisted":false}),
        json!({"maxFetchedPostId":"102","stateFile":".private/fixture.json","persisted":true,
            "replyText":"discarded","shouldSendTelegram":true}),
    ]));
    assert_eq!(
        result,
        json!({
            "status":"no_digest","shouldSendTelegram":false,"replyText":"","when":{"always":true},
            "maxFetchedPostId":"102","stateFile":".private/fixture.json","persisted":true
        })
    );
    assert_eq!(no_digest_output()["persisted"], false);
}

#[test]
fn workflow_cursor_uses_signed_64_bit_ids_and_preserves_highest_spelling() {
    let boundary = "9223372036854775807";
    let overflow = "9223372036854775808";
    let cursor = json!({"windowStartIso":START,"requestedAt":END,"sinceId":"100","maxPosts":5});
    let gateway = json!({"xGateway":{"data":{"data":{"followingTimeline":{
        "posts":[row(overflow, json!(START), "fixture_first", json!(null)),
            row(boundary, json!(START), "fixture_second", json!(null))]
    }}}}});
    let result =
        normalize_from_upstream(&input(vec![cursor, gateway]), END.parse().unwrap()).unwrap();
    assert_eq!(result["maxFetchedPostId"], boundary);
    assert_eq!(result["selectedPosts"][0]["id"], boundary);
    assert_eq!(result["selectedPosts"][1]["id"], overflow);
}

#[test]
fn summary_caps_repeated_fallback_text_before_building_an_oversized_reply() {
    let normalized = json!({"fetchWindow":{},"selectedPosts":[
        {"id":"101","author":{"username":"fixture_one"},"text":"f".repeat(2_800_000)}
    ],"maxFetchedPostId":"101"});
    let summary = json!({"shouldSendTelegram":true,"topicDigests":[
        {"sourcePostIds":["101"]},{"sourcePostIds":["101"]},{"sourcePostIds":["101"]}
    ]});
    let error = validate_summary_output(&input(vec![normalized, summary])).unwrap_err();
    assert_eq!(error.code, XErrorCode::ValidationError);
    assert_eq!(error.message, "Digest output exceeds its byte limit");
}
