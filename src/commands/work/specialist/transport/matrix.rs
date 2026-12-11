use super::{HttpRequest, MatrixAuth, SpecialistHttpTransport};
use ring::digest::{SHA256, digest};
use serde_json::{Value, json};

#[derive(Debug, PartialEq, Eq)]
pub(crate) enum RemoteError {
    Retryable(Option<u64>),
    Permanent,
    Uncertain,
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Principal {
    pub account_id: String,
    pub actor_id: String,
    pub room_id: String,
    pub thread_id: Option<String>,
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Inbound {
    pub source_event_id: String,
    pub request_id: String,
    pub principal: Principal,
    pub body: String,
    pub route: &'static str,
}
#[derive(Debug, PartialEq, Eq)]
pub(crate) struct Page {
    pub next_batch: Option<String>,
    pub events: Vec<Inbound>,
}

fn endpoint(auth: &MatrixAuth, path: &str) -> url::Url {
    let mut url = auth.homeserver.clone();
    url.set_path(&format!("{}/{}", url.path().trim_end_matches('/'), path));
    url
}
fn request(auth: &MatrixAuth, method: &'static str, url: &url::Url, body: Vec<u8>) -> HttpRequest {
    HttpRequest {
        method,
        url: url.to_string(),
        token: auth.token.clone(),
        body,
    }
}
fn classify(status: u16, retry: Option<u64>) -> RemoteError {
    match status {
        408 | 425 | 429 | 500..=599 => RemoteError::Retryable(retry.map(|s| s.min(60))),
        _ => RemoteError::Permanent,
    }
}
fn encode_segment(value: &str) -> Option<String> {
    if value.is_empty() || value.len() > 512 || value.chars().any(|c| c.is_control()) {
        return None;
    }
    let mut result = String::new();
    for byte in value.bytes() {
        if byte.is_ascii_alphanumeric() || b"-._~".contains(&byte) {
            result.push(char::from(byte));
        } else {
            use std::fmt::Write;
            let _ = write!(result, "%{byte:02X}");
        }
    }
    Some(result)
}

pub(crate) struct MatrixIntake<'a> {
    pub auth: &'a MatrixAuth,
    pub transport: &'a dyn SpecialistHttpTransport,
}
impl MatrixIntake<'_> {
    pub async fn poll(&self, since: Option<&str>) -> Result<Page, RemoteError> {
        let mut url = endpoint(self.auth, "_matrix/client/v3/sync");
        if let Some(since) = since.filter(|s| !s.is_empty()) {
            url.query_pairs_mut().append_pair("since", since);
        }
        let response = self
            .transport
            .send(request(self.auth, "GET", &url, Vec::new()))
            .await
            .map_err(|_| RemoteError::Uncertain)?;
        if !(200..300).contains(&response.status) {
            return Err(classify(response.status, None));
        }
        let document: Value =
            serde_json::from_slice(&response.body).map_err(|_| RemoteError::Uncertain)?;
        if !document.is_object() {
            return Err(RemoteError::Uncertain);
        }
        let mut events = Vec::new();
        if let Some(rooms) = document.pointer("/rooms/join").and_then(Value::as_object)
            && let Some(records) = rooms
                .get(&self.auth.room_id)
                .and_then(|v| v.pointer("/timeline/events"))
                .and_then(Value::as_array)
        {
            for record in records {
                let Some((event_id, sender, body)) = record
                    .get("event_id")
                    .and_then(Value::as_str)
                    .zip(record.get("sender").and_then(Value::as_str))
                    .zip(record.pointer("/content/body").and_then(Value::as_str))
                    .map(|((a, b), c)| (a, b, c))
                else {
                    continue;
                };
                if record.get("type").and_then(Value::as_str) != Some("m.room.message")
                    || sender == self.auth.local_user_id
                    || body.is_empty()
                {
                    continue;
                }
                let body: String = body.chars().take(32768).collect();
                let route = match body
                    .split_whitespace()
                    .next()
                    .map(str::to_ascii_lowercase)
                    .as_deref()
                {
                    Some("/status") => "status",
                    Some("/cancel") => "cancel",
                    _ => "work",
                };
                let hash = digest(&SHA256, event_id.as_bytes());
                let hex: String = hash
                    .as_ref()
                    .iter()
                    .take(24)
                    .map(|b| format!("{b:02x}"))
                    .collect();
                let relation = record.pointer("/content/m.relates_to");
                let thread_id = relation
                    .filter(|r| r.get("rel_type").and_then(Value::as_str) == Some("m.thread"))
                    .and_then(|r| r.get("event_id"))
                    .and_then(Value::as_str)
                    .map(str::to_owned);
                events.push(Inbound {
                    source_event_id: event_id.into(),
                    request_id: format!("matrix-{hex}"),
                    principal: Principal {
                        account_id: self.auth.account_id.clone(),
                        actor_id: sender.into(),
                        room_id: self.auth.room_id.clone(),
                        thread_id,
                    },
                    body,
                    route,
                });
            }
        }
        Ok(Page {
            next_batch: document
                .get("next_batch")
                .and_then(Value::as_str)
                .map(str::to_owned),
            events,
        })
    }
}
pub(crate) struct MatrixDelivery<'a> {
    pub auth: &'a MatrixAuth,
    pub transport: &'a dyn SpecialistHttpTransport,
}
impl MatrixDelivery<'_> {
    pub async fn deliver(
        &self,
        event_id: &str,
        payload: &str,
        room: &str,
        thread: Option<&str>,
    ) -> Result<String, RemoteError> {
        let room = encode_segment(room).ok_or(RemoteError::Permanent)?;
        let event_id = encode_segment(event_id).ok_or(RemoteError::Permanent)?;
        // URL's path setter preserves percent escapes already present in the segment.
        let url = endpoint(
            self.auth,
            &format!("_matrix/client/v3/rooms/{room}/send/m.room.message/{event_id}"),
        );
        let mut content = json!({"msgtype":"m.text", "body":payload});
        if let Some(thread) = thread.filter(|thread| !thread.is_empty()) {
            content["m.relates_to"] = json!({"rel_type":"m.thread", "event_id":thread});
        }
        let response = self
            .transport
            .send(request(
                self.auth,
                "PUT",
                &url,
                content.to_string().into_bytes(),
            ))
            .await
            .map_err(|_| RemoteError::Uncertain)?;
        if (200..300).contains(&response.status) {
            let value: Value =
                serde_json::from_slice(&response.body).map_err(|_| RemoteError::Uncertain)?;
            return value
                .get("event_id")
                .and_then(Value::as_str)
                .filter(|s| {
                    s.starts_with('$') && s.len() > 1 && !s.chars().any(char::is_whitespace)
                })
                .map(str::to_owned)
                .ok_or(RemoteError::Uncertain);
        }
        // Only delta-seconds are interpreted; HTTP-date values use the worker's
        // one-second fallback because this adapter has no injected clock.
        let retry = response
            .retry_after
            .as_deref()
            .and_then(|v| v.trim().parse().ok());
        Err(classify(response.status, retry))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::commands::work::specialist::transport::{HttpRequest, HttpResponse};
    use std::sync::Mutex;
    struct Stub {
        response: Mutex<Option<Result<HttpResponse, ()>>>,
        seen: Mutex<Vec<HttpRequest>>,
    }
    impl SpecialistHttpTransport for Stub {
        fn send<'a>(
            &'a self,
            request: HttpRequest,
        ) -> std::pin::Pin<
            Box<dyn std::future::Future<Output = Result<HttpResponse, ()>> + Send + 'a>,
        > {
            self.seen.lock().unwrap().push(request);
            let result = self.response.lock().unwrap().take().unwrap();
            Box::pin(async move { result })
        }
    }
    fn auth() -> MatrixAuth {
        MatrixAuth {
            homeserver: url::Url::parse("https://example.invalid/base").unwrap(),
            token: "invented-secret".into(),
            room_id: "!room:example".into(),
            account_id: "account".into(),
            local_user_id: "@self".into(),
        }
    }
    fn make_stub(status: u16, body: &str, retry: Option<&str>) -> Stub {
        Stub {
            response: Mutex::new(Some(Ok(HttpResponse {
                status,
                body: body.as_bytes().to_vec(),
                retry_after: retry.map(str::to_owned),
            }))),
            seen: Mutex::new(Vec::new()),
        }
    }
    #[tokio::test]
    async fn filters_and_routes_sync() {
        let auth = auth();
        let body = serde_json::json!({"next_batch":"next", "rooms":{"join":{"!room:example":{"timeline":{"events":[{"type":"m.room.message","event_id":"$1","sender":"@other","content":{"body":"/status hello","m.relates_to":{"rel_type":"m.thread","event_id":"$root"}}},{"type":"m.room.message","event_id":"$2","sender":"@self","content":{"body":"skip"}}]}},"!other":{"timeline":{"events":[{"type":"m.room.message","event_id":"$3","sender":"@other","content":{"body":"skip"}}]}}}}});
        let stub = make_stub(200, &body.to_string(), None);
        let page = MatrixIntake {
            auth: &auth,
            transport: &stub,
        }
        .poll(Some("a/b"))
        .await
        .unwrap();
        assert_eq!(page.next_batch.as_deref(), Some("next"));
        assert_eq!(page.events.len(), 1);
        assert_eq!(page.events[0].route, "status");
        assert_eq!(page.events[0].principal.thread_id.as_deref(), Some("$root"));
        assert!(stub.seen.lock().unwrap()[0].url.contains("since=a%2Fb"));
    }
    #[tokio::test]
    async fn skips_empty_and_non_message_events_and_classifies_sync_errors() {
        let auth = auth();
        let body = json!({"rooms":{"join":{"!room:example":{"timeline":{"events":[
            {"type":"m.room.message","event_id":"$empty","sender":"other","content":{"body":""}},
            {"type":"m.room.topic","event_id":"$topic","sender":"other","content":{"body":"ignored"}},
            {"type":"m.room.message","event_id":"$valid","sender":"other","content":{"body":"hello"}}
        ]}}}}});
        let stub = make_stub(200, &body.to_string(), None);
        let page = MatrixIntake {
            auth: &auth,
            transport: &stub,
        }
        .poll(None)
        .await
        .unwrap();
        assert_eq!(page.next_batch, None);
        assert_eq!(page.events.len(), 1);
        assert_eq!(page.events[0].source_event_id, "$valid");
        for (status, expected) in [
            (429, RemoteError::Retryable(None)),
            (401, RemoteError::Permanent),
        ] {
            let stub = make_stub(status, "", None);
            let error = MatrixIntake {
                auth: &auth,
                transport: &stub,
            }
            .poll(None)
            .await
            .unwrap_err();
            assert_eq!(error, expected);
            assert!(!format!("{error:?}").contains(&auth.token));
        }
    }
    #[tokio::test]
    async fn errors_never_include_the_auth_token() {
        let auth = auth();
        for (status, body) in [(401, ""), (429, ""), (200, "invalid json")] {
            let stub = make_stub(status, body, None);
            let error = MatrixIntake {
                auth: &auth,
                transport: &stub,
            }
            .poll(None)
            .await
            .unwrap_err();
            assert!(!format!("{error:?}").contains(&auth.token));
            let stub = make_stub(status, body, None);
            let error = MatrixDelivery {
                auth: &auth,
                transport: &stub,
            }
            .deliver("id", "body", "room", None)
            .await
            .unwrap_err();
            assert!(!format!("{error:?}").contains(&auth.token));
        }
        let stub = Stub {
            response: Mutex::new(Some(Err(()))),
            seen: Mutex::new(Vec::new()),
        };
        let error = MatrixDelivery {
            auth: &auth,
            transport: &stub,
        }
        .deliver("id", "body", "room", None)
        .await
        .unwrap_err();
        assert!(!format!("{error:?}").contains(&auth.token));
    }
    #[tokio::test]
    async fn delivery_classifies_and_encodes() {
        let auth = auth();
        let stub = make_stub(200, r#"{"event_id":"$sent"}"#, None);
        assert_eq!(
            MatrixDelivery {
                auth: &auth,
                transport: &stub
            }
            .deliver("event/one", "hello", "!room:example", Some("$thread"))
            .await
            .unwrap(),
            "$sent"
        );
        assert!(stub.seen.lock().unwrap()[0].url.contains("event%2Fone"));
        assert!(
            stub.seen.lock().unwrap()[0]
                .url
                .contains("%21room%3Aexample")
        );
        let stub = make_stub(429, "", Some("1000"));
        assert_eq!(
            MatrixDelivery {
                auth: &auth,
                transport: &stub
            }
            .deliver("event", "hello", "room", None)
            .await,
            Err(RemoteError::Retryable(Some(60)))
        );
        let stub = make_stub(200, "{}", None);
        assert_eq!(
            MatrixDelivery {
                auth: &auth,
                transport: &stub
            }
            .deliver("event", "hello", "room", None)
            .await,
            Err(RemoteError::Uncertain)
        );
    }
    #[tokio::test]
    async fn rejects_unsafe_segments_without_sending() {
        let auth = auth();
        let too_long = "x".repeat(513);
        for invalid in ["", too_long.as_str(), "room\n", "room\u{7f}"] {
            for (event, room) in [("event", invalid), (invalid, "room")] {
                let stub = make_stub(200, r#"{"event_id":"$ok"}"#, None);
                assert_eq!(
                    MatrixDelivery {
                        auth: &auth,
                        transport: &stub
                    }
                    .deliver(event, "hello", room, None)
                    .await,
                    Err(RemoteError::Permanent)
                );
                assert!(stub.seen.lock().unwrap().is_empty());
            }
        }
    }
    #[tokio::test]
    async fn omits_relation_without_thread() {
        let auth = auth();
        for thread in [None, Some("")] {
            let stub = make_stub(200, r#"{"event_id":"$ok"}"#, None);
            MatrixDelivery {
                auth: &auth,
                transport: &stub,
            }
            .deliver("event", "hello", "room", thread)
            .await
            .unwrap();
            let requests = stub.seen.lock().unwrap();
            let body: Value = serde_json::from_slice(&requests[0].body).unwrap();
            assert!(body.get("m.relates_to").is_none());
        }
    }
    #[tokio::test]
    async fn caps_body_and_classifies_failures() {
        let auth = auth();
        let long = "あ".repeat(33000);
        let body = serde_json::json!({"rooms":{"join":{"!room:example":{"timeline":{"events":[{"type":"m.room.message","event_id":"$one","sender":"other","content":{"body":long}}]}}}}});
        let stub = make_stub(200, &body.to_string(), None);
        let page = MatrixIntake {
            auth: &auth,
            transport: &stub,
        }
        .poll(None)
        .await
        .unwrap();
        assert_eq!(page.events[0].body.chars().count(), 32768);
        let stub = make_stub(403, "", None);
        assert_eq!(
            MatrixDelivery {
                auth: &auth,
                transport: &stub
            }
            .deliver("id", "x", "room", None)
            .await,
            Err(RemoteError::Permanent)
        );
        let stub = Stub {
            response: Mutex::new(Some(Err(()))),
            seen: Mutex::new(Vec::new()),
        };
        assert_eq!(
            MatrixDelivery {
                auth: &auth,
                transport: &stub
            }
            .deliver("id", "x", "room", None)
            .await,
            Err(RemoteError::Uncertain)
        );
    }
    #[tokio::test]
    async fn transaction_identifier_is_stable_for_recreated_adapter() {
        let auth = auth();
        let first = make_stub(429, "", None);
        let _ = MatrixDelivery {
            auth: &auth,
            transport: &first,
        }
        .deliver("stable", "x", "room", None)
        .await;
        let second = make_stub(200, r#"{"event_id":"$ok"}"#, None);
        let _ = MatrixDelivery {
            auth: &auth,
            transport: &second,
        }
        .deliver("stable", "x", "room", None)
        .await;
        assert_eq!(
            first.seen.lock().unwrap()[0].url,
            second.seen.lock().unwrap()[0].url
        );
    }
}
