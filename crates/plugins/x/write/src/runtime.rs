//! Strict mutation decoding and single-attempt authenticated transport.
use crate::{
    mutations::{Mutation, MutationRequest},
    social::SocialOperation,
};
use bytes::Bytes;
use noko_httpx::{ClientOptions, HttpDoer, HttpxClient, RedirectPolicy, read_body};
use noko_plugin_x_core::error::XErrorCode;
use serde_json::Value;
use std::{
    collections::{BTreeMap, BTreeSet},
    io,
    time::Duration,
};
use tokio_util::sync::CancellationToken;

fn invalid() -> io::Error {
    io::Error::new(
        io::ErrorKind::InvalidInput,
        "invalid or unsupported mutation document",
    )
}

struct Parser<'a> {
    text: &'a str,
    pos: usize,
}
impl<'a> Parser<'a> {
    fn ws(&mut self) {
        let bytes = self.text.as_bytes();
        while let Some(&byte) = bytes.get(self.pos) {
            if byte.is_ascii_whitespace() || byte == b',' {
                self.pos += 1;
            } else if byte == b'#' {
                while bytes
                    .get(self.pos)
                    .is_some_and(|b| *b != b'\n' && *b != b'\r')
                {
                    self.pos += 1;
                }
            } else {
                break;
            }
        }
    }
    fn take(&mut self, c: u8) -> bool {
        self.ws();
        if self.text.as_bytes().get(self.pos) == Some(&c) {
            self.pos += 1;
            true
        } else {
            false
        }
    }
    fn name(&mut self) -> io::Result<&'a str> {
        self.ws();
        let start = self.pos;
        if !self
            .text
            .as_bytes()
            .get(self.pos)
            .is_some_and(|c| c.is_ascii_alphabetic() || *c == b'_')
        {
            return Err(invalid());
        }
        self.pos += 1;
        while self
            .text
            .as_bytes()
            .get(self.pos)
            .is_some_and(|c| c.is_ascii_alphanumeric() || *c == b'_')
        {
            self.pos += 1;
        }
        Ok(&self.text[start..self.pos])
    }
    fn string(&mut self) -> io::Result<String> {
        self.ws();
        let start = self.pos;
        if !self.take(b'"') {
            return Err(invalid());
        }
        let bytes = self.text.as_bytes();
        while let Some(c) = bytes.get(self.pos) {
            self.pos += 1;
            if *c == b'\\' {
                if self.pos == bytes.len() {
                    return Err(invalid());
                }
                self.pos += 1;
            } else if *c == b'"' {
                return serde_json::from_str(&self.text[start..self.pos]).map_err(|_| invalid());
            }
        }
        Err(invalid())
    }
}
/// A supported post or social mutation.
pub enum DecodedAction {
    Post(Mutation),
    Social(SocialOperation),
    List(crate::lists::ListOperation),
    DirectMessage(crate::direct_messages::DirectMessageOperation),
    OpenApi(crate::openapi_writes::OpenApiWrite),
    Article(crate::articles::ArticleOperation),
    Media(crate::media::MediaMutation),
    StreamRules(
        crate::stream_rules::StreamRules,
        BTreeMap<String, Vec<String>>,
    ),
}

/// Decoded single-root operation and requested projection.
pub struct DecodedMutation {
    pub mutation: DecodedAction,
    pub field: String,
    pub selection: Vec<String>,
    pub attachments: Vec<crate::media::AttachmentInput>,
}

pub fn decode_mutation(document: &str, variables: &Value) -> io::Result<DecodedMutation> {
    if document.len() > 262_144 || !(variables.is_null() || variables.is_object()) {
        return Err(invalid());
    }
    let mut p = Parser {
        text: document,
        pos: 0,
    };
    if p.name()? != "mutation" {
        return Err(invalid());
    }
    let mut declarations = BTreeMap::new();
    if !p.take(b'{') {
        p.ws();
        if p.text.as_bytes().get(p.pos) != Some(&b'(') {
            p.name()?;
        }
        if p.take(b'(') {
            loop {
                if !p.take(b'$') {
                    return Err(invalid());
                }
                let name = p.name()?;
                if !p.take(b':') {
                    return Err(invalid());
                }
                let is_list = p.take(b'[');
                let kind = p.name()?;
                let element_required = is_list && p.take(b'!');
                if is_list && (!element_required || !p.take(b']')) {
                    return Err(invalid());
                }
                let required = p.take(b'!');
                if !matches!(
                    kind,
                    "String" | "ID" | "Boolean" | "Int" | "PostAttachmentInput"
                ) || (is_list && !matches!(kind, "ID" | "PostAttachmentInput"))
                    || (!is_list && kind == "PostAttachmentInput")
                    || declarations
                        .insert(name, (kind, is_list, required))
                        .is_some()
                {
                    return Err(invalid());
                }
                if p.take(b')') {
                    break;
                }
            }
        }
        if !p.take(b'{') {
            return Err(invalid());
        }
    }
    let supplied = variables.as_object();
    if supplied.is_some_and(|map| {
        map.keys()
            .any(|key| !declarations.contains_key(key.as_str()))
    }) {
        return Err(invalid());
    }
    for (name, (_, _, required)) in &declarations {
        if *required
            && supplied
                .and_then(|map| map.get(*name))
                .is_none_or(Value::is_null)
        {
            return Err(invalid());
        }
    }
    let mut used = BTreeSet::new();
    let field = p.name()?;
    let has_args = p.take(b'(');
    if !has_args && field != "initializeChatGroup" {
        return Err(invalid());
    }
    let mut args = BTreeMap::new();
    while has_args && !p.take(b')') {
        let key = p.name()?;
        if field == "updateStreamRules"
            && !matches!(key, "addJSON" | "deleteJSON" | "dryRun" | "deleteAll")
        {
            return Err(invalid());
        }
        if !p.take(b':') {
            return Err(invalid());
        }
        let expected = match key {
            "attachments" => "PostAttachmentInput",
            "text"
            | "name"
            | "title"
            | "contentStateJSON"
            | "filePath"
            | "mediaCategory"
            | "mediaType"
            | "description"
            | "type"
            | "classification"
            | "noteText"
            | "altText"
            | "languageCode"
            | "url"
            | "fromDate"
            | "toDate"
            | "eventType"
            | "filter"
            | "tag"
            | "messageId"
            | "encodedMessageCreateEvent"
            | "encodedMessageEventSignature"
            | "conversationToken"
            | "addJSON"
            | "deleteJSON" => "String",
            "private" | "hidden" | "resumable" | "testMode" | "shared" | "dryRun" | "deleteAll" => {
                "Boolean"
            }
            "segmentIndex" => "Int",
            _ => "ID",
        };
        let list = matches!(key, "participantIds" | "additionalOwners" | "attachments");
        let mut omitted_variable = false;
        let value = if p.take(b'$') {
            let name = p.name()?;
            let (kind, is_list, required) = declarations.get(name).ok_or_else(invalid)?;
            let optional = matches!(
                (field, key),
                (
                    "updateStreamRules",
                    "addJSON" | "deleteJSON" | "dryRun" | "deleteAll"
                ) | (_, "attachments")
                    | ("uploadMedia", "mediaType" | "shared" | "additionalOwners")
                    | ("createArticleDraft", "text" | "contentStateJSON")
                    | ("createList", "description" | "private")
                    | ("updateList", "name" | "description" | "private")
                    | ("createComplianceJob", "resumable")
                    | ("createCommunityNote", "testMode")
                    | ("createActivitySubscription", "tag" | "webhookId")
                    | (
                        "updateActivitySubscription",
                        "eventType" | "filter" | "tag" | "webhookId"
                    )
                    | (
                        "sendEncryptedChatMessage",
                        "encodedMessageEventSignature" | "conversationToken"
                    )
            );
            if *kind != expected || *is_list != list || (!optional && !required) {
                return Err(invalid());
            }
            used.insert(name);
            let supplied_value = supplied.and_then(|map| map.get(name));
            omitted_variable = supplied_value.is_none();
            let value = supplied_value.cloned().unwrap_or(Value::Null);
            if !value.is_null()
                && if key == "attachments" {
                    !value
                        .as_array()
                        .is_some_and(|items| items.iter().all(Value::is_object))
                } else if list {
                    !value
                        .as_array()
                        .is_some_and(|items| items.iter().all(Value::is_string))
                } else if expected == "Boolean" {
                    !value.is_boolean()
                } else if expected == "Int" {
                    !value.is_i64() && !value.is_u64()
                } else {
                    !value.is_string()
                }
            {
                return Err(invalid());
            }
            value
        } else if key == "attachments" {
            p.ws();
            if p.text[p.pos..].starts_with("null") {
                if p.name()? != "null" {
                    return Err(invalid());
                }
                Value::Null
            } else {
                if !p.take(b'[') {
                    return Err(invalid());
                }
                let mut values = Vec::new();
                while !p.take(b']') {
                    if !p.take(b'{') {
                        return Err(invalid());
                    }
                    let mut object = serde_json::Map::new();
                    while !p.take(b'}') {
                        let name = p.name()?;
                        if !matches!(name, "kind" | "filePath" | "altText") || !p.take(b':') {
                            return Err(invalid());
                        }
                        let value = Value::String(p.string()?);
                        if object.insert(name.to_owned(), value).is_some() {
                            return Err(invalid());
                        }
                    }
                    values.push(Value::Object(object));
                }
                Value::Array(values)
            }
        } else if list {
            if !p.take(b'[') {
                return Err(invalid());
            }
            let mut values = Vec::new();
            while !p.take(b']') {
                values.push(Value::String(p.string()?));
            }
            Value::Array(values)
        } else if expected == "Int" {
            p.ws();
            let start = p.pos;
            while p.text.as_bytes().get(p.pos).is_some_and(u8::is_ascii_digit) {
                p.pos += 1;
            }
            let digits = &p.text[start..p.pos];
            if digits.is_empty() || (digits.len() > 1 && digits.starts_with('0')) {
                return Err(invalid());
            }
            Value::from(digits.parse::<i64>().map_err(|_| invalid())?)
        } else if expected == "Boolean" {
            match p.name()? {
                "true" => Value::Bool(true),
                "false" => Value::Bool(false),
                "null" => Value::Null,
                _ => return Err(invalid()),
            }
        } else {
            p.ws();
            if p.text[p.pos..].starts_with("null") {
                if p.name()? != "null" {
                    return Err(invalid());
                }
                Value::Null
            } else {
                Value::String(p.string()?)
            }
        };
        if field == "updateStreamRules" && value.is_null() && !omitted_variable {
            return Err(invalid());
        }
        if args.contains_key(key) {
            return Err(invalid());
        }
        args.insert(key.to_owned(), value);
    }
    if !p.take(b'{') {
        return Err(invalid());
    }
    let mut selection = Vec::new();
    let mut nested_selection = BTreeMap::new();
    while !p.take(b'}') {
        let selected = p.name()?;
        let allowed = if field == "updateStreamRules" {
            matches!(
                selected,
                "rules" | "pageInfo" | "sent" | "summary" | "errors"
            )
        } else if crate::media::supports(field) {
            crate::openapi_writes::selection_allowed(selected)
        } else if crate::articles::supports(field) {
            crate::articles::selection_allowed(field, selected)
        } else if crate::openapi_writes::supports(field) {
            crate::openapi_writes::selection_allowed(selected)
        } else if crate::direct_messages::supports(field) {
            crate::direct_messages::selection_allowed(field, selected)
        } else if crate::lists::supports(field) {
            crate::lists::selection_allowed(field, selected)
        } else if let Some(boolean_field) = crate::social::selection_field(field) {
            selected == "id" || selected == boolean_field
        } else if field == "deletePost" {
            selected == "deleted"
        } else {
            matches!(selected, "id" | "text")
        };
        if !allowed {
            return Err(invalid());
        }
        if selection.iter().any(|item: &String| item == selected) {
            return Err(invalid());
        }
        if field == "updateStreamRules" {
            let mut children = Vec::new();
            if selected != "sent" {
                if !p.take(b'{') {
                    return Err(invalid());
                }
                while !p.take(b'}') {
                    let child = p.name()?;
                    let allowed = match selected {
                        "rules" => matches!(child, "id" | "value" | "tag"),
                        "pageInfo" => matches!(
                            child,
                            "resultCount" | "nextToken" | "previousToken" | "newestId" | "oldestId"
                        ),
                        "summary" => matches!(
                            child,
                            "created"
                                | "deleted"
                                | "invalid"
                                | "notCreated"
                                | "notDeleted"
                                | "valid"
                        ),
                        "errors" => matches!(child, "title" | "type" | "detail" | "status"),
                        _ => false,
                    };
                    if !allowed || children.iter().any(|v| v == child) {
                        return Err(invalid());
                    }
                    children.push(child.to_owned());
                }
                if children.is_empty() {
                    return Err(invalid());
                }
            }
            nested_selection.insert(selected.to_owned(), children);
        }
        selection.push(selected.to_string());
    }
    if selection.is_empty() || !p.take(b'}') {
        return Err(invalid());
    }
    p.ws();
    if p.pos != document.len() {
        return Err(invalid());
    }
    if used.len() != declarations.len() {
        return Err(invalid());
    }
    // Optional null values have the same meaning as omitted arguments.
    args.retain(|_, value| !value.is_null());
    let attachments = match args.remove("attachments") {
        None => Vec::new(),
        Some(Value::Array(items))
            if !items.is_empty()
                && matches!(
                    field,
                    "createPost"
                        | "replyToPost"
                        | "quotePost"
                        | "createDirectMessage"
                        | "createDirectMessageInConversation"
                        | "createDirectMessageConversation"
                ) =>
        {
            items
                .into_iter()
                .map(|item| {
                    let mut object = item.as_object().cloned().ok_or_else(invalid)?;
                    let kind = object
                        .remove("kind")
                        .and_then(|v| v.as_str().map(str::to_owned))
                        .ok_or_else(invalid)?;
                    let file_path = object
                        .remove("filePath")
                        .and_then(|v| v.as_str().map(str::to_owned))
                        .ok_or_else(invalid)?;
                    let alt_text = match object.remove("altText") {
                        None => None,
                        Some(Value::String(value)) => Some(value),
                        _ => return Err(invalid()),
                    };
                    if !object.is_empty() {
                        return Err(invalid());
                    }
                    Ok(crate::media::AttachmentInput {
                        kind,
                        file_path,
                        alt_text,
                    })
                })
                .collect::<io::Result<Vec<_>>>()?
        }
        _ => return Err(invalid()),
    };
    if field == "updateStreamRules" {
        let operation = crate::stream_rules::StreamRules::new(args).map_err(|_| invalid())?;
        return Ok(DecodedMutation {
            mutation: DecodedAction::StreamRules(operation, nested_selection),
            field: field.to_owned(),
            selection,
            attachments,
        });
    }
    if crate::media::supports(field) {
        let operation = crate::media::MediaMutation::new(field, args).map_err(|_| invalid())?;
        return Ok(DecodedMutation {
            mutation: DecodedAction::Media(operation),
            field: field.to_owned(),
            selection,
            attachments,
        });
    }
    if crate::articles::supports(field) {
        let operation =
            crate::articles::ArticleOperation::new(field, args).map_err(|_| invalid())?;
        return Ok(DecodedMutation {
            mutation: DecodedAction::Article(operation),
            field: field.to_owned(),
            selection,
            attachments,
        });
    }
    if crate::openapi_writes::supports(field) {
        let operation =
            crate::openapi_writes::OpenApiWrite::new(field, args).map_err(|_| invalid())?;
        return Ok(DecodedMutation {
            mutation: DecodedAction::OpenApi(operation),
            field: field.to_owned(),
            selection,
            attachments,
        });
    }
    if crate::direct_messages::supports(field) {
        let operation = crate::direct_messages::DirectMessageOperation::new(field, args)
            .map_err(|_| invalid())?;
        return Ok(DecodedMutation {
            mutation: DecodedAction::DirectMessage(operation),
            field: field.to_owned(),
            selection,
            attachments,
        });
    }
    if crate::lists::supports(field) {
        let list = crate::lists::ListOperation::new(field, args).map_err(|_| invalid())?;
        return Ok(DecodedMutation {
            mutation: DecodedAction::List(list),
            field: field.to_owned(),
            selection,
            attachments,
        });
    }
    let mut take = |key| {
        args.remove(key)
            .and_then(|value| value.as_str().map(str::to_owned))
            .ok_or_else(invalid)
    };
    let result = match field {
        "createPost" => DecodedAction::Post(Mutation::CreatePost {
            text: take("text")?,
        }),
        "deletePost" => DecodedAction::Post(Mutation::DeletePost {
            post_id: take("postId")?,
        }),
        "replyToPost" => DecodedAction::Post(Mutation::ReplyToPost {
            text: take("text")?,
            post_id: take("replyToPostId")?,
        }),
        "quotePost" => DecodedAction::Post(Mutation::QuotePost {
            text: take("text")?,
            post_id: take("quotedPostId")?,
        }),
        _ => {
            let key = crate::social::argument_name(field).ok_or_else(invalid)?;
            DecodedAction::Social(SocialOperation::new(field, take(key)?).map_err(|_| invalid())?)
        }
    };
    if !args.is_empty() || used.len() != declarations.len() {
        return Err(invalid());
    }
    if let DecodedAction::Post(mutation) = &result {
        mutation.request()?;
    }
    Ok(DecodedMutation {
        mutation: result,
        field: field.to_string(),
        selection,
        attachments,
    })
}
/// Send one authenticated request, with a bounded response and no retries or redirects.
pub async fn execute(
    mutation: &Mutation,
    base_url: &str,
    bearer_token: &str,
    timeout: Duration,
) -> Result<Value, XErrorCode> {
    let request = mutation
        .request()
        .map_err(|_| XErrorCode::ValidationError)?;
    execute_request(request, base_url, bearer_token, timeout).await
}

/// Send one validated provider request without retrying or following redirects.
pub async fn execute_request(
    request: MutationRequest,
    base_url: &str,
    bearer_token: &str,
    timeout: Duration,
) -> Result<Value, XErrorCode> {
    let base = noko_httpx::validate_endpoint(base_url).map_err(|_| XErrorCode::ValidationError)?;
    let host = base.host_str().ok_or(XErrorCode::ValidationError)?;
    if !((base.scheme() == "https" && host == "api.x.com" && base.port().is_none())
        || (base.scheme() == "http" && crate::is_loopback_origin(&base)))
        || !base.username().is_empty()
        || base.password().is_some()
        || base.query().is_some()
        || base.fragment().is_some()
        || bearer_token.is_empty()
        || timeout.is_zero()
    {
        return Err(XErrorCode::ValidationError);
    }
    let valid_query = request.path.split_once('?').is_none_or(|(path, query)| {
        path == "/2/tweets/search/stream/rules"
            && request.method == "POST"
            && !query.is_empty()
            && query.split('&').all(|part| {
                matches!(
                    part,
                    "dry_run=true" | "dry_run=false" | "delete_all=true" | "delete_all=false"
                )
            })
    });
    if !request.path.starts_with("/2/") || request.path.contains(['#', '\\']) || !valid_query {
        return Err(XErrorCode::ValidationError);
    }
    let url = base
        .join(&request.path)
        .map_err(|_| XErrorCode::ValidationError)?;
    let has_body = request.body.is_some();
    let body = match request.body {
        Some(mut value) => {
            value.sort_all_objects();
            serde_json::to_vec(&value).map_err(|_| XErrorCode::InternalError)?
        }
        None => Vec::new(),
    };
    let mut builder = http::Request::builder()
        .method(request.method)
        .uri(url.as_str())
        .header(
            http::header::AUTHORIZATION,
            format!("Bearer {bearer_token}"),
        );
    if has_body {
        builder = builder.header(http::header::CONTENT_TYPE, "application/json");
    }
    let outbound = builder
        .body(Bytes::from(body))
        .map_err(|_| XErrorCode::ValidationError)?;
    let client = HttpxClient::new(ClientOptions {
        timeout: Some(timeout),
        header_timeout: Some(timeout),
        redirect: RedirectPolicy::RefuseRedirects,
        ..ClientOptions::default()
    });
    let operation = async {
        let response = client
            .execute(outbound, &CancellationToken::new())
            .await
            .map_err(|_| XErrorCode::NetworkFailure)?;
        let status = response.status();
        if !status.is_success() {
            return Err(match status.as_u16() {
                401 => XErrorCode::AuthInvalid,
                403 => XErrorCode::PermissionDenied,
                404 => XErrorCode::ResourceNotFound,
                409 => XErrorCode::Conflict,
                429 => XErrorCode::RateLimited,
                _ => XErrorCode::UpstreamFailure,
            });
        }
        let bytes = read_body(response, 1024 * 1024)
            .await
            .map_err(|_| XErrorCode::UpstreamFailure)?;
        if bytes.is_empty() {
            Ok(serde_json::json!({}))
        } else {
            serde_json::from_slice(&bytes).map_err(|_| XErrorCode::UpstreamFailure)
        }
    };
    tokio::time::timeout(timeout, operation)
        .await
        .map_err(|_| XErrorCode::NetworkFailure)?
}

#[cfg(test)]
mod decoder_tests {
    use super::decode_mutation;
    use serde_json::json;

    #[tokio::test]
    async fn execute_request_sorts_nested_wire_body() {
        use crate::mutations::MutationRequest;
        use std::time::Duration;
        use wiremock::{
            Mock, MockServer, ResponseTemplate,
            matchers::{method, path},
        };

        let server = MockServer::start().await;
        Mock::given(method("POST"))
            .and(path("/2/tweets"))
            .respond_with(ResponseTemplate::new(200).set_body_json(json!({})))
            .mount(&server)
            .await;
        let request = MutationRequest {
            method: "POST",
            path: "/2/tweets".into(),
            body: Some(serde_json::from_str(r#"{"z":{"z":1,"a":2},"a":3}"#).unwrap()),
        };
        super::execute_request(request, &server.uri(), "token", Duration::from_secs(5))
            .await
            .unwrap();
        let requests = server.received_requests().await.unwrap();
        assert_eq!(requests.len(), 1);
        assert_eq!(requests[0].body, br#"{"a":3,"z":{"a":2,"z":1}}"#);
    }

    #[test]
    fn decodes_attachment_literals_and_variables() {
        let literal = r#"mutation { createPost(text: "hi", attachments: [{kind: "image", filePath: "/tmp/a.png", altText: "a"}]) { id } }"#;
        let decoded = decode_mutation(literal, &json!({})).unwrap();
        assert_eq!(decoded.attachments[0].kind, "image");
        assert_eq!(decoded.attachments[0].alt_text.as_deref(), Some("a"));
        let variable = r#"mutation M($a: [PostAttachmentInput!]) { createDirectMessage(participantId: "1", text: "hi", attachments: $a) { id } }"#;
        let decoded = decode_mutation(
            variable,
            &json!({"a":[{"kind":"image","filePath":"/tmp/a.png"}]}),
        )
        .unwrap();
        assert_eq!(decoded.attachments[0].file_path, "/tmp/a.png");
        assert!(
            decode_mutation(
                variable,
                &json!({"a":[{"kind":"image","filePath":"/tmp/a.png","other":"x"}]})
            )
            .is_err()
        );
    }

    #[test]
    fn named_comment_and_comma_syntax_is_deterministic() {
        let doc = "mutation Named # operation\n { # field\n replyToPost(text: \"hello\" # argument\n replyToPostId: \"123\",) { id, text } } # trailing";
        let decoded = decode_mutation(doc, &json!({})).unwrap();
        assert_eq!(decoded.field, "replyToPost");
        assert_eq!(decoded.selection, ["id", "text"]);
        let super::DecodedAction::Post(mutation) = decoded.mutation else {
            panic!("expected post")
        };
        assert_eq!(
            mutation.request().unwrap().body.unwrap()["reply"]["in_reply_to_tweet_id"],
            "123"
        );
    }

    #[test]
    fn social_arguments_and_selection_are_validated() {
        let valid = decode_mutation(
            r#"mutation { likePost(postId: "123") { id liked } }"#,
            &json!({}),
        )
        .unwrap();
        assert!(matches!(valid.mutation, super::DecodedAction::Social(_)));
        for doc in [
            r#"mutation { likePost(postId: "x") { id liked } }"#,
            r#"mutation { likePost(userId: "1", postId: "2") { id liked } }"#,
            r#"mutation { likePost(postId: "1") { following } }"#,
        ] {
            assert!(decode_mutation(doc, &json!({})).is_err());
        }
    }

    #[test]
    fn resolves_declared_string_and_id_variables_and_rejects_mismatches() {
        let doc = "mutation Reply($text: String!, $id: ID!) { replyToPost(text: $text, replyToPostId: $id) { id } }";
        let decoded = decode_mutation(doc, &json!({"text":"hello", "id":"123"})).unwrap();
        let super::DecodedAction::Post(mutation) = decoded.mutation else {
            panic!("expected post")
        };
        assert_eq!(
            mutation.request().unwrap().body.unwrap()["reply"]["in_reply_to_tweet_id"],
            "123"
        );
        for vars in [
            json!({"text":"hello"}),
            json!({"text":"hello", "id":123}),
            json!({"text":"hello", "id":"123", "extra":"x"}),
        ] {
            assert!(decode_mutation(doc, &vars).is_err());
        }
        assert!(
            decode_mutation(
                "mutation M($id: String!) { deletePost(postId: $id) { deleted } }",
                &json!({"id":"1"})
            )
            .is_err()
        );
        assert!(
            decode_mutation(
                r#"mutation M($id: ID!) { deletePost(postId: "1") { deleted } }"#,
                &json!({"id":"1"})
            )
            .is_err()
        );
    }

    #[test]
    fn optional_variables_and_direct_message_arrays() {
        let doc = "mutation M($name: String!, $description: String) { createList(name: $name, description: $description) { id } }";
        for vars in [
            json!({"name":"news"}),
            json!({"name":"news", "description":null}),
        ] {
            assert!(decode_mutation(doc, &vars).is_ok());
        }
        assert!(decode_mutation(doc, &json!({"name":"news", "other":null})).is_err());
        let group = "mutation M($ids: [ID!]!) { createDirectMessageConversation(participantIds: $ids, text: \"hi\") { id eventType } }";
        let decoded = decode_mutation(group, &json!({"ids":["1","2"]})).unwrap();
        let super::DecodedAction::DirectMessage(operation) = decoded.mutation else {
            panic!("expected DM")
        };
        assert_eq!(
            operation.request().body.unwrap()["participant_ids"],
            json!(["1", "2"])
        );
        assert!(decode_mutation(group, &json!({"ids":["1",null]})).is_err());
        assert!(decode_mutation("mutation { createDirectMessageInConversation(conversationId: \"1-2\", text: \"hi\") { id } }", &json!({})).is_ok());
    }

    #[test]
    fn rejects_nullable_declarations_for_required_arguments() {
        for (doc, vars) in [
            (
                "mutation M($text: String) { createPost(text: $text) { id } }",
                json!({"text":"hello"}),
            ),
            (
                "mutation M($id: ID) { deletePost(postId: $id) { deleted } }",
                json!({"id":"1"}),
            ),
            (
                "mutation M($ids: [ID!]) { createDirectMessageConversation(participantIds: $ids, text: \"hi\") { id } }",
                json!({"ids":["1","2"]}),
            ),
        ] {
            assert!(decode_mutation(doc, &vars).is_err());
        }
        let optional =
            "mutation M($private: Boolean) { createList(name: \"n\", private: $private) { id } }";
        for vars in [json!({}), json!({"private":null}), json!({"private":true})] {
            assert!(decode_mutation(optional, &vars).is_ok());
        }
        let required = "mutation M($text: String!) { createPost(text: $text) { id } }";
        assert!(decode_mutation(required, &json!({"text":"hello"})).is_ok());
        assert!(decode_mutation(required, &json!({"text":null})).is_err());
    }

    #[test]
    fn decodes_openapi_fields_and_validates_hidden_type() {
        let doc = "mutation M($id: ID!, $hidden: Boolean!) { hideReply(postId: $id, hidden: $hidden) { ok payload } }";
        let decoded = decode_mutation(doc, &json!({"id":"42", "hidden":true})).unwrap();
        let super::DecodedAction::OpenApi(operation) = decoded.mutation else {
            panic!("expected OpenAPI operation")
        };
        assert_eq!(
            operation.request().unwrap().body,
            Some(json!({"hidden":true}))
        );
        assert!(decode_mutation(doc, &json!({"id":"42", "hidden":"true"})).is_err());
        assert!(decode_mutation("mutation M($hidden: Boolean) { hideReply(postId: \"42\", hidden: $hidden) { ok } }", &json!({"hidden":true})).is_err());
        assert!(
            decode_mutation(
                "mutation { deleteWebhook(webhookId: \"42\") { id } }",
                &json!({})
            )
            .is_err()
        );
    }

    #[test]
    fn decodes_openapi_scalar_and_optional_variables() {
        let doc = "mutation M($url: String!) { createWebhook(url: $url) { ok payload } }";
        assert!(decode_mutation(doc, &json!({"url":"https://example.test"})).is_ok());
        assert!(decode_mutation(doc, &json!({"url":null})).is_err());
        let wrong = "mutation M($url: ID!) { createWebhook(url: $url) { ok } }";
        assert!(decode_mutation(wrong, &json!({"url":"x"})).is_err());
        let optional = "mutation M($tag: String, $webhook: ID) { createActivitySubscription(eventType: \"tweet\", filter: \"x\", tag: $tag, webhookId: $webhook) { ok } }";
        assert!(decode_mutation(optional, &json!({})).is_ok());
        assert!(decode_mutation(optional, &json!({"tag":null,"webhook":"1"})).is_ok());
        assert!(decode_mutation(optional, &json!({"tag":true})).is_err());
        let flag = "mutation M($flag: Boolean) { createComplianceJob(type: \"tweets\", name: \"n\", resumable: $flag) { ok } }";
        assert!(decode_mutation(flag, &json!({"flag":true})).is_ok());
        assert!(
            decode_mutation(
                "mutation { initializeChatGroup { ok payload } }",
                &json!({})
            )
            .is_ok()
        );
    }

    #[test]
    fn rejects_alias_multiple_roots_and_invalid_syntax() {
        for doc in [
            "mutation Named { x: createPost(text: \"x\") { id } }",
            "mutation { createPost(text: \"x\") { id } deletePost(postId: \"1\") { deleted } }",
            "mutation { createPost(text: \"x\") { id } } mutation { deletePost(postId: \"1\") { deleted } }",
        ] {
            assert!(decode_mutation(doc, &json!({})).is_err(), "{doc}");
        }
    }
}
