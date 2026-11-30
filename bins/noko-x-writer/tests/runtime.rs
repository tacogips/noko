use std::process::{Command, Output};
use wiremock::{
    Mock, MockServer, ResponseTemplate,
    matchers::{header, method, path},
};

#[tokio::test(flavor = "multi_thread")]
async fn openapi_hide_reply_projects_payload_and_never_retries() {
    use wiremock::matchers::body_json;
    for status in [200, 204, 307, 500] {
        let server = MockServer::start().await;
        let mut response = ResponseTemplate::new(status)
            .insert_header("location", format!("{}/redirected", server.uri()));
        if status == 200 {
            response =
                response.set_body_json(serde_json::json!({"data":{"hidden":true},"meta":[1,"x"]}));
        }
        Mock::given(method("PUT"))
            .and(path("/2/tweets/42/hidden"))
            .and(header("authorization", "Bearer synthetic-token"))
            .and(body_json(serde_json::json!({"hidden":true})))
            .respond_with(response)
            .expect(1)
            .mount(&server)
            .await;
        let output = invoke(
            &server,
            "mutation { hideReply(postId: \"42\", hidden: true) { ok payload } }",
        );
        assert_eq!(
            output.status.success(),
            status == 200 || status == 204,
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        if status == 200 || status == 204 {
            let result: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
            let payload = &result["data"]["data"]["hideReply"];
            assert_eq!(payload["ok"], true);
            assert_eq!(
                payload["payload"],
                if status == 200 {
                    serde_json::json!({"data":{"hidden":true},"meta":[1,"x"]})
                } else {
                    serde_json::json!({})
                }
            );
        }
        server.verify().await;
        assert_eq!(server.received_requests().await.unwrap().len(), 1);
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn list_relationships_use_exact_paths_and_single_write() {
    use wiremock::matchers::body_json;
    for (field, verb, endpoint, flag, expected) in [
        (
            "followList",
            "POST",
            "/2/users/12/followed_lists",
            "following",
            true,
        ),
        (
            "unfollowList",
            "DELETE",
            "/2/users/12/followed_lists/42",
            "following",
            false,
        ),
        (
            "pinList",
            "POST",
            "/2/users/12/pinned_lists",
            "pinned",
            true,
        ),
        (
            "unpinList",
            "DELETE",
            "/2/users/12/pinned_lists/42",
            "pinned",
            false,
        ),
    ] {
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .and(path("/2/users/me"))
            .respond_with(
                ResponseTemplate::new(200).set_body_json(serde_json::json!({"data":{"id":"12"}})),
            )
            .expect(1)
            .mount(&server)
            .await;
        let mock = Mock::given(method(verb)).and(path(endpoint));
        let mock = if verb == "POST" {
            mock.and(body_json(serde_json::json!({"list_id":"42"})))
        } else {
            mock
        };
        mock.respond_with(ResponseTemplate::new(200).set_body_json(serde_json::json!({"data":{}})))
            .expect(1)
            .mount(&server)
            .await;
        let output = invoke(
            &server,
            &format!("mutation {{ {field}(listId: \"42\") {{ id {flag} }} }}"),
        );
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        let result: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
        assert_eq!(result["data"]["data"][field][flag], expected);
        server.verify().await;
        assert_eq!(server.received_requests().await.unwrap().len(), 2);
    }
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/2/users/me"))
        .respond_with(ResponseTemplate::new(401))
        .expect(1)
        .mount(&server)
        .await;
    let output = invoke(
        &server,
        "mutation { followList(listId: \"42\") { id following } }",
    );
    assert_eq!(output.status.code(), Some(4));
    assert_eq!(server.received_requests().await.unwrap().len(), 1);
}

fn invoke(server: &MockServer, document: &str) -> Output {
    Command::new(env!("CARGO_BIN_EXE_noko-x-writer"))
        .args(["graphql", "query", document, "--json", "--retry", "3"])
        .env("X_GW_TOKEN", "synthetic-token")
        .env("NOKO_X_API_BASE_URL", server.uri())
        .output()
        .unwrap()
}

#[tokio::test(flavor = "multi_thread")]
async fn list_ids_are_encoded_as_path_components_once() {
    for status in [200, 500] {
        let server = MockServer::start().await;
        Mock::given(method("DELETE"))
            .and(path("/2/lists/a%2Fb%3Fc/members/u%2F1"))
            .respond_with(
                ResponseTemplate::new(status)
                    .set_body_json(serde_json::json!({"data":{"is_member":false}})),
            )
            .expect(1)
            .mount(&server)
            .await;
        let output = invoke(
            &server,
            r#"mutation { removeListMember(listId: "a/b?c", userId: "u/1") { id isMember } }"#,
        );
        assert_eq!(
            output.status.success(),
            status == 200,
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        if status == 200 {
            let value: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
            assert_eq!(
                value["data"]["data"]["removeListMember"],
                serde_json::json!({"id":"u/1","isMember":false})
            );
        }
        assert_eq!(
            invoke(
                &server,
                r#"mutation { deleteList(listId: "..") { id deleted } }"#
            )
            .status
            .code(),
            Some(2)
        );
        server.verify().await;
        assert_eq!(server.received_requests().await.unwrap().len(), 1);
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn community_note_optional_variable_defaults_and_never_retries() {
    use wiremock::matchers::body_json;
    for status in [200, 500] {
        let server = MockServer::start().await;
        Mock::given(method("POST"))
            .and(path("/2/notes"))
            .and(body_json(serde_json::json!({
                "post_id":"42", "test_mode":true,
                "info":{"classification":"helpful","text":"context"}
            })))
            .respond_with(
                ResponseTemplate::new(status).set_body_json(serde_json::json!({"data":{"id":"9"}})),
            )
            .expect(1)
            .mount(&server)
            .await;
        let query = "mutation M($id: ID!, $mode: Boolean) { createCommunityNote(postId: $id, classification: \"helpful\", text: \"context\", testMode: $mode) { ok payload } }";
        let input =
            serde_json::json!({"query":query,"variables":{"id":"42","mode":null}}).to_string();
        let output = invoke(&server, &input);
        assert_eq!(
            output.status.success(),
            status == 200,
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        if status == 200 {
            let value: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
            assert_eq!(
                value["data"]["data"]["createCommunityNote"],
                serde_json::json!({"ok":true,"payload":{"data":{"id":"9"}}})
            );
        }
        let invalid =
            serde_json::json!({"query":query,"variables":{"id":"42","mode":"true"}}).to_string();
        assert_eq!(invoke(&server, &invalid).status.code(), Some(2));
        server.verify().await;
        assert_eq!(server.received_requests().await.unwrap().len(), 1);
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn dispatches_once_and_refuses_redirects_and_failures() {
    for status in [200, 307, 500] {
        let server = MockServer::start().await;
        Mock::given(method("POST"))
            .and(path("/2/tweets"))
            .and(header("authorization", "Bearer synthetic-token"))
            .respond_with(
                ResponseTemplate::new(status)
                    .insert_header("location", format!("{}/redirected", server.uri()))
                    .set_body_json(serde_json::json!({"data":{"id":"42","text":"hello"}})),
            )
            .expect(1)
            .mount(&server)
            .await;
        let output = invoke(
            &server,
            r#"mutation { createPost(text: "hello") { id text } }"#,
        );
        assert_eq!(
            output.status.success(),
            status == 200,
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        if status == 200 {
            let value: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
            assert_eq!(value["data"]["data"]["createPost"]["id"], "42");
        }
        server.verify().await;
        assert_eq!(server.received_requests().await.unwrap().len(), 1);
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn rejects_invalid_and_read_documents_before_network() {
    let server = MockServer::start().await;
    for document in [
        "mutation { createPost(text: \"x\") { id } createPost(text: \"y\") { id } }",
        "mutation { createPost(text: 12) { id } }",
        "mutation {",
        "query { accountMe { id } }",
    ] {
        assert!(!invoke(&server, document).status.success());
    }
    assert!(server.received_requests().await.unwrap().is_empty());
    let output = Command::new(env!("CARGO_BIN_EXE_noko-x-writer"))
        .arg("version")
        .output()
        .unwrap();
    assert!(output.status.success());
    assert_eq!(
        serde_json::from_slice::<serde_json::Value>(&output.stdout).unwrap()["name"],
        "noko-x-writer"
    );
}

#[tokio::test(flavor = "multi_thread")]
async fn classifies_provider_errors_without_retrying() {
    for (status, exit, code) in [
        (401, 4, "AUTH_INVALID"),
        (403, 5, "PERMISSION_DENIED"),
        (404, 6, "RESOURCE_NOT_FOUND"),
        (409, 7, "CONFLICT"),
        (429, 8, "RATE_LIMITED"),
        (500, 9, "UPSTREAM_FAILURE"),
    ] {
        let server = MockServer::start().await;
        Mock::given(method("POST"))
            .and(path("/2/tweets"))
            .respond_with(ResponseTemplate::new(status))
            .expect(1)
            .mount(&server)
            .await;
        let output = invoke(&server, "mutation Named { createPost(text: \"x\") { id } }");
        assert_eq!(output.status.code(), Some(exit));
        let value: serde_json::Value = serde_json::from_slice(&output.stderr).unwrap();
        assert_eq!(value["error"]["code"], code);
        assert_eq!(server.received_requests().await.unwrap().len(), 1);
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn social_mutation_resolves_identity_then_writes_once() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/2/users/me"))
        .and(header("authorization", "Bearer synthetic-token"))
        .respond_with(
            ResponseTemplate::new(200).set_body_json(serde_json::json!({"data":{"id":"12"}})),
        )
        .expect(1)
        .mount(&server)
        .await;
    Mock::given(method("POST"))
        .and(path("/2/users/12/likes"))
        .and(header("authorization", "Bearer synthetic-token"))
        .respond_with(
            ResponseTemplate::new(200).set_body_json(serde_json::json!({"data":{"liked":true}})),
        )
        .expect(1)
        .mount(&server)
        .await;
    let output = invoke(
        &server,
        r#"mutation { likePost(postId: "34") { id liked } }"#,
    );
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let value: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(
        value["data"]["data"]["likePost"],
        serde_json::json!({"id":"34","liked":true})
    );
    assert_eq!(server.received_requests().await.unwrap().len(), 2);
}

#[tokio::test(flavor = "multi_thread")]
async fn failed_identity_lookup_never_writes() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/2/users/me"))
        .respond_with(ResponseTemplate::new(401))
        .expect(1)
        .mount(&server)
        .await;
    let output = invoke(
        &server,
        r#"mutation { likePost(postId: "34") { id liked } }"#,
    );
    assert_eq!(output.status.code(), Some(4));
    let requests = server.received_requests().await.unwrap();
    assert_eq!(requests.len(), 1);
    assert_eq!(requests[0].method.as_str(), "GET");
}

#[test]
fn writer_identity_and_read_only_commands_are_isolated() {
    for version in ["version", "--version"] {
        let result = Command::new(env!("CARGO_BIN_EXE_noko-x-writer"))
            .arg(version)
            .output()
            .unwrap();
        assert!(result.status.success());
        let json: serde_json::Value = serde_json::from_slice(&result.stdout).unwrap();
        assert_eq!(json["name"], "noko-x-writer");
        assert_eq!(json["runtime"], "rust");
    }
    for command in ["stream", "collect", "digest", "sdk-query"] {
        let result = Command::new(env!("CARGO_BIN_EXE_noko-x-writer"))
            .arg(command)
            .output()
            .unwrap();
        assert_eq!(result.status.code(), Some(10));
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn list_creation_dispatches_once_and_validates_boolean() {
    use wiremock::matchers::body_json;
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .and(path("/2/lists"))
        .and(header("authorization", "Bearer synthetic-token"))
        .and(body_json(
            serde_json::json!({"name":"sample","private":true}),
        ))
        .respond_with(
            ResponseTemplate::new(200)
                .set_body_json(serde_json::json!({"data":{"id":"44","name":"sample"}})),
        )
        .expect(1)
        .mount(&server)
        .await;
    let output = invoke(
        &server,
        r#"mutation { createList(name: "sample", private: true) { id name } }"#,
    );
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let value: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(value["data"]["data"]["createList"]["id"], "44");
    let invalid = invoke(
        &server,
        r#"mutation { createList(name: "sample", private: "true") { id } }"#,
    );
    assert_eq!(invalid.status.code(), Some(2));
    assert_eq!(server.received_requests().await.unwrap().len(), 1);
}

#[tokio::test(flavor = "multi_thread")]
async fn accepts_bounded_variable_envelope_and_rejects_invalid_inputs_before_writing() {
    use wiremock::matchers::body_json;
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .and(path("/2/tweets"))
        .and(body_json(serde_json::json!({"text":"hello"})))
        .respond_with(ResponseTemplate::new(200).set_body_json(serde_json::json!({
            "data":{"id":"42","text":"hello"}
        })))
        .expect(1)
        .mount(&server)
        .await;
    let query = "mutation Send($text: String!) { createPost(text: $text) { id text } }";
    let envelope = serde_json::json!({"query":query,"variables":{"text":"hello"}}).to_string();
    let result = invoke(&server, &envelope);
    assert!(
        result.status.success(),
        "{}",
        String::from_utf8_lossy(&result.stderr)
    );
    let nullable_query = "mutation Send($text: String) { createPost(text: $text) { id text } }";
    let nullable =
        serde_json::json!({"query":nullable_query,"variables":{"text":"hello"}}).to_string();
    assert_eq!(invoke(&server, &nullable).status.code(), Some(2));
    for variables in [
        serde_json::json!({}),
        serde_json::json!({"text":null}),
        serde_json::json!({"text":"hello","unknown":"x"}),
        serde_json::json!("invalid"),
    ] {
        let input = serde_json::json!({"query":query,"variables":variables}).to_string();
        assert_eq!(invoke(&server, &input).status.code(), Some(2));
    }
    for input in [
        "{",
        r#"{"query":12}"#,
        r#"{"query":"mutation {}","extra":true}"#,
    ] {
        assert_eq!(invoke(&server, input).status.code(), Some(2));
    }
    server.verify().await;
    assert_eq!(server.received_requests().await.unwrap().len(), 1);
}

#[tokio::test(flavor = "multi_thread")]
async fn direct_message_projects_event_and_sends_once() {
    use wiremock::matchers::body_json;
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .and(path("/2/dm_conversations/with/123/messages"))
        .and(body_json(serde_json::json!({"text":"hello"})))
        .respond_with(ResponseTemplate::new(200).set_body_json(serde_json::json!({
            "data":{"dm_event_id":"42","dm_conversation_id":"123-456",
                "participant_ids":["123","456"], "attachments":{"media_keys":["m1"]}}
        })))
        .expect(1)
        .mount(&server)
        .await;
    let output = invoke(
        &server,
        r#"mutation { createDirectMessage(participantId: "123", text: "hello") { id eventType text conversationId participantIds attachmentMediaKeys } }"#,
    );
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let value: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(
        value["data"]["data"]["createDirectMessage"],
        serde_json::json!({
            "id":"42", "eventType":"MessageCreate", "text":null,
            "conversationId":"123-456", "participantIds":["123","456"], "attachmentMediaKeys":["m1"]
        })
    );
    let invalid = invoke(
        &server,
        r#"mutation { createDirectMessage(participantId: "../123", text: "hello") { id } }"#,
    );
    assert_eq!(invalid.status.code(), Some(2));
    server.verify().await;
    assert_eq!(server.received_requests().await.unwrap().len(), 1);
}

#[tokio::test(flavor = "multi_thread")]
async fn direct_message_failures_and_redirects_do_not_retry() {
    for status in [307, 500] {
        let server = MockServer::start().await;
        Mock::given(method("POST"))
            .and(path("/2/dm_conversations/with/123/messages"))
            .respond_with(
                ResponseTemplate::new(status)
                    .insert_header("location", format!("{}/redirected", server.uri())),
            )
            .expect(1)
            .mount(&server)
            .await;
        let output = invoke(
            &server,
            r#"mutation { createDirectMessage(participantId: "123", text: "hello") { id } }"#,
        );
        assert_eq!(output.status.code(), Some(9));
        server.verify().await;
        assert_eq!(server.received_requests().await.unwrap().len(), 1);
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn activity_subscription_normalizes_optional_tag_before_one_write() {
    use wiremock::matchers::body_json;
    for (tag, body) in [
        (
            "  tagged  ",
            serde_json::json!({"event_type":"tweet", "filter":"filter", "tag":"tagged"}),
        ),
        (
            "   ",
            serde_json::json!({"event_type":"tweet", "filter":"filter"}),
        ),
    ] {
        let server = MockServer::start().await;
        Mock::given(method("POST"))
            .and(path("/2/activity/subscriptions"))
            .and(body_json(body))
            .respond_with(ResponseTemplate::new(200).set_body_json(serde_json::json!({})))
            .expect(1)
            .mount(&server)
            .await;
        let input = serde_json::json!({
            "query":"mutation M($tag: String) { createActivitySubscription(eventType: \"tweet\", filter: \"filter\", tag: $tag) { ok } }",
            "variables":{"tag":tag}
        }).to_string();
        let result = invoke(&server, &input);
        assert!(
            result.status.success(),
            "{}",
            String::from_utf8_lossy(&result.stderr)
        );
        let invalid = invoke(
            &server,
            r#"mutation { createActivitySubscription(filter: "filter") { ok } }"#,
        );
        assert_eq!(invalid.status.code(), Some(2));
        let blank = invoke(
            &server,
            r#"mutation { createActivitySubscription(eventType: "   ", filter: "filter") { ok } }"#,
        );
        assert_eq!(blank.status.code(), Some(2));
        server.verify().await;
        assert_eq!(server.received_requests().await.unwrap().len(), 1);
    }
}
