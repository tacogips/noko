#![forbid(unsafe_code)]
//! Write-only Threads operations and token exchanges.
use bytes::Bytes;
use http::{Method, Request};
use noko_plugin_thread_core::{InvalidInput, PageQuery, request};
use std::collections::BTreeMap;

/// The writer command set excludes all reader operations.
pub const COMMANDS: &[&str] = &[
    "create",
    "publish",
    "repost",
    "delete",
    "hide-reply",
    "unhide-reply",
    "approve-reply",
    "ignore-reply",
    "oauth-exchange",
    "token-long-lived",
    "token-refresh",
    "app-token",
];
fn required<'a>(o: &'a BTreeMap<String, String>, name: &str) -> Result<&'a str, InvalidInput> {
    o.get(name)
        .filter(|s| !s.is_empty())
        .map(String::as_str)
        .ok_or(InvalidInput)
}
/// Return whether the operation explicitly produces a token.
pub fn is_token_command(command: &str) -> bool {
    matches!(
        command,
        "oauth-exchange" | "token-long-lived" | "token-refresh" | "app-token"
    )
}
/// Build a single write or token request without performing network I/O.
pub fn request_for(
    command: &str,
    options: &BTreeMap<String, String>,
    token: &str,
) -> Result<Request<Bytes>, InvalidInput> {
    let mut query: Vec<(&str, &str)> = Vec::new();
    let mut form: Vec<(&str, &str)> = Vec::new();
    let (method, path, unauthenticated) = match command {
        "create" => {
            let encoded =
                noko_plugin_thread_core::publishing::CreatePostRequest { options }.form()?;
            let fields: Vec<_> = encoded
                .iter()
                .map(|(key, value)| (key.as_str(), value.as_str()))
                .collect();
            return request::authenticated(
                Method::POST,
                &format!("{}/threads", required(options, "user-id")?),
                &[],
                &fields,
                token,
                &PageQuery::default(),
            );
        }
        "publish" => {
            form.push(("creation_id", required(options, "creation-id")?));
            (
                Method::POST,
                format!("{}/threads_publish", required(options, "user-id")?),
                false,
            )
        }
        "repost" => (
            Method::POST,
            format!("{}/repost", required(options, "media-id")?),
            false,
        ),
        "delete" => (Method::DELETE, required(options, "media-id")?.into(), false),
        "hide-reply" | "unhide-reply" => {
            form.push((
                "hide",
                if command == "hide-reply" {
                    "true"
                } else {
                    "false"
                },
            ));
            (
                Method::POST,
                format!("{}/manage_reply", required(options, "reply-id")?),
                false,
            )
        }
        "approve-reply" | "ignore-reply" => {
            form.push((
                "approve",
                if command == "approve-reply" {
                    "true"
                } else {
                    "false"
                },
            ));
            (
                Method::POST,
                format!("{}/manage_pending_reply", required(options, "reply-id")?),
                false,
            )
        }
        "oauth-exchange" => {
            for (name, key) in [
                ("client_id", "client-id"),
                ("client_secret", "client-secret"),
                ("redirect_uri", "redirect-uri"),
                ("code", "code"),
            ] {
                form.push((name, required(options, key)?));
            }
            form.push(("grant_type", "authorization_code"));
            (Method::POST, "oauth/access_token".into(), true)
        }
        "token-long-lived" => {
            query.push(("grant_type", "th_exchange_token"));
            query.push(("client_secret", required(options, "client-secret")?));
            query.push(("access_token", required(options, "short-lived-token")?));
            (Method::GET, "access_token".into(), true)
        }
        "token-refresh" => {
            query.push(("grant_type", "th_refresh_token"));
            query.push(("access_token", required(options, "access-token")?));
            (Method::GET, "refresh_access_token".into(), true)
        }
        "app-token" => {
            query.push(("grant_type", "client_credentials"));
            query.push(("client_id", required(options, "client-id")?));
            query.push(("client_secret", required(options, "client-secret")?));
            (Method::GET, "oauth/access_token".into(), true)
        }
        _ => return Err(InvalidInput),
    };
    if unauthenticated {
        request::unauthenticated(method, &path, false, &query, &form)
    } else {
        request::authenticated(method, &path, &query, &form, token, &PageQuery::default())
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn writer_requests_and_token_grants() {
        let mut o = BTreeMap::new();
        for (key, value) in [
            ("user-id", "u"),
            ("media-id", "m"),
            ("reply-id", "r"),
            ("media-type", "TEXT"),
            ("creation-id", "c"),
            ("client-id", "id"),
            ("client-secret", "secret"),
            ("redirect-uri", "https://example.test"),
            ("code", "code"),
            ("short-lived-token", "short"),
            ("access-token", "access"),
        ] {
            o.insert(key.into(), value.into());
        }
        for command in COMMANDS {
            assert!(request_for(command, &o, "token").is_ok(), "{command}");
        }
        let request = request_for("publish", &o, "token").unwrap();
        assert!(request.uri().path().ends_with("/u/threads_publish"));
        assert_eq!(request.body().as_ref(), b"creation_id=c");
        assert!(request_for("posts", &o, "token").is_err());
    }
    #[test]
    fn token_and_reply_contracts() {
        let options = BTreeMap::from([
            ("reply-id".into(), "reply".into()),
            ("client-id".into(), "app".into()),
            ("client-secret".into(), "secret".into()),
            ("access-token".into(), "token".into()),
            ("short-lived-token".into(), "short".into()),
        ]);
        let reply = request_for("ignore-reply", &options, "token").unwrap();
        assert_eq!(reply.uri().path(), "/v1.0/reply/manage_pending_reply");
        assert_eq!(reply.body().as_ref(), b"approve=false");
        let token = request_for("token-refresh", &options, "").unwrap();
        assert_eq!(token.uri().path(), "/refresh_access_token");
        assert!(
            token
                .uri()
                .query()
                .unwrap()
                .contains("grant_type=th_refresh_token")
        );
        assert!(!is_token_command("publish"));
        assert!(is_token_command("app-token"));
    }
}
