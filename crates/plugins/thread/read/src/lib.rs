#![forbid(unsafe_code)]
//! Read-only Threads API operations.
use bytes::Bytes;
use http::{Method, Request};
use noko_plugin_thread_core::{InvalidInput, PageQuery, parse_fields, request};
use std::collections::BTreeMap;

/// Reader operation names. The writer crate is not reachable from this crate.
pub const COMMANDS: &[&str] = &[
    "me",
    "posts",
    "post",
    "replies",
    "conversation",
    "mentions",
    "insights",
    "user-insights",
    "publishing-limit",
    "container-status",
    "keyword-search",
    "location-search",
    "location",
    "oembed",
    "profile-lookup",
    "profile-posts",
    "pending-replies",
    "ghost-posts",
    "reposts",
    "token-debug",
];
const MEDIA_FIELDS: &[&str] = &[
    "id",
    "media_product_type",
    "media_type",
    "media_url",
    "permalink",
    "owner",
    "username",
    "text",
    "timestamp",
    "shortcode",
    "thumbnail_url",
    "children",
    "is_quote_post",
    "alt_text",
    "link_attachment_url",
    "has_replies",
    "is_reply",
    "is_reply_owned_by_me",
    "root_post",
    "replied_to",
    "hide_status",
    "reply_audience",
    "quoted_post",
    "reposted_post",
    "gif_url",
    "poll_attachment",
    "topic_tag",
    "is_spoiler_media",
    "text_entities",
    "text_attachment",
    "ghost_post_status",
    "ghost_post_expiration_timestamp",
    "location_id",
    "location",
    "is_verified",
    "profile_picture_url",
    "reply_approval_status",
];
const USER_FIELDS: &[&str] = &[
    "id",
    "username",
    "name",
    "threads_profile_picture_url",
    "threads_biography",
    "is_verified",
    "recently_searched_keywords",
];
const LOCATION_FIELDS: &[&str] = &[
    "id",
    "name",
    "address",
    "city",
    "country",
    "latitude",
    "longitude",
    "postal_code",
];
const LIMIT_FIELDS: &[&str] = &[
    "quota_usage",
    "config",
    "reply_quota_usage",
    "reply_config",
    "delete_quota_usage",
    "delete_config",
    "location_search_quota_usage",
    "location_search_config",
];
const STATUS_FIELDS: &[&str] = &["id", "status", "error_message"];
fn required<'a>(
    options: &'a BTreeMap<String, String>,
    name: &str,
) -> Result<&'a str, InvalidInput> {
    options
        .get(name)
        .filter(|s| !s.is_empty())
        .map(String::as_str)
        .ok_or(InvalidInput)
}
/// Construct a validated request without performing I/O.
pub fn request_for(
    command: &str,
    options: &BTreeMap<String, String>,
    token: &str,
) -> Result<Request<Bytes>, InvalidInput> {
    let user = || required(options, "user-id");
    let media = || required(options, "media-id");
    let path = match command {
        "me" => options
            .get("user-id")
            .map_or("me", String::as_str)
            .to_owned(),
        "posts" => format!("{}/threads", user()?),
        "post" => media()?.to_owned(),
        "replies" => format!("{}/replies", media()?),
        "conversation" => format!("{}/conversation", media()?),
        "mentions" => format!("{}/mentions", user()?),
        "ghost-posts" => format!("{}/ghost_posts", user()?),
        "reposts" => format!("{}/reposts", media()?),
        "insights" => format!("{}/insights", media()?),
        "user-insights" => format!("{}/threads_insights", user()?),
        "publishing-limit" => format!("{}/threads_publishing_limit", user()?),
        "container-status" => required(options, "container-id")?.to_owned(),
        "keyword-search" => "keyword_search".into(),
        "location-search" => "location_search".into(),
        "location" => required(options, "location-id")?.to_owned(),
        "oembed" => "oembed".into(),
        "profile-lookup" => "profile_lookup".into(),
        "profile-posts" => "profile_posts".into(),
        "pending-replies" => format!("{}/pending_replies", media()?),
        "token-debug" => "debug_token".into(),
        _ => return Err(InvalidInput),
    };
    let page = PageQuery {
        before: options.get("before").cloned(),
        after: options.get("after").cloned(),
        limit: options
            .get("limit")
            .map(|v| v.parse().map_err(|_| InvalidInput))
            .transpose()?,
    };
    page.validate()?;
    if let Some(fields) = options.get("fields") {
        let allowed = match command {
            "me" | "profile-lookup" => USER_FIELDS,
            "location" | "location-search" => LOCATION_FIELDS,
            "publishing-limit" => LIMIT_FIELDS,
            "container-status" => STATUS_FIELDS,
            _ => MEDIA_FIELDS,
        };
        parse_fields(fields, allowed)?;
    }
    if command == "location-search" {
        let lat = options.get("latitude");
        let lon = options.get("longitude");
        if lat.is_some() != lon.is_some() || (lat.is_none() && !options.contains_key("query")) {
            return Err(InvalidInput);
        }
        for coordinate in [lat, lon].into_iter().flatten() {
            coordinate.parse::<f64>().map_err(|_| InvalidInput)?;
        }
    }
    if command == "oembed" {
        required(options, "url")?;
        if let Some(width) = options.get("max-width") {
            let width = width.parse::<u16>().map_err(|_| InvalidInput)?;
            if !(320..=658).contains(&width) {
                return Err(InvalidInput);
            }
        }
    }
    if matches!(command, "profile-lookup" | "profile-posts") {
        required(options, "username")?;
    }
    if command == "keyword-search" {
        required(options, "query")?;
    }
    if matches!(command, "insights" | "user-insights") {
        required(options, "metrics")?;
    }
    let mut query: Vec<(&str, &str)> = Vec::new();
    for (key, value) in options {
        let name = match key.as_str() {
            "fields" | "since" | "until" | "username" | "latitude" | "longitude" | "url"
            | "reverse" | "breakdown" => Some(key.as_str()),
            "query" => Some(if command == "keyword-search" {
                "q"
            } else {
                "query"
            }),
            "metrics" => Some("metric"),
            "max-width" => Some("maxwidth"),
            "search-type" => Some("search_type"),
            "search-mode" => Some("search_mode"),
            "media-type" => Some("media_type"),
            "author-username" => Some("author_username"),
            "approval-status" => Some("approval_status"),
            _ => None,
        };
        if let Some(name) = name {
            query.push((name, value));
        }
    }
    if !options.contains_key("fields") {
        let fields = match command {
            "me" => Some(
                "id,username,name,threads_profile_picture_url,threads_biography,is_verified,recently_searched_keywords",
            ),
            "location" | "location-search" => {
                Some("id,name,address,city,country,latitude,longitude,postal_code")
            }
            "publishing-limit" => Some(
                "quota_usage,config,reply_quota_usage,reply_config,delete_quota_usage,delete_config,location_search_quota_usage,location_search_config",
            ),
            "container-status" => Some("id,status,error_message"),
            "posts" | "post" | "replies" | "conversation" | "mentions" | "ghost-posts"
            | "reposts" | "profile-posts" | "keyword-search" => Some(
                "id,text,media_product_type,media_type,media_url,permalink,username,timestamp,shortcode,is_quote_post,is_reply",
            ),
            "pending-replies" => Some(
                "id,text,media_product_type,media_type,media_url,permalink,username,timestamp,shortcode,is_quote_post,is_reply,reply_approval_status",
            ),
            _ => None,
        };
        if let Some(fields) = fields {
            query.push(("fields", fields));
        }
    }
    if command == "token-debug" {
        query.push(("input_token", required(options, "input-token")?));
        query.push(("access_token", required(options, "app-access-token")?));
        return request::unauthenticated(Method::GET, &path, true, &query, &[]);
    }
    if command == "oembed" {
        return request::unauthenticated(Method::GET, &path, true, &query, &[]);
    }
    request::authenticated(Method::GET, &path, &query, &[], token, &page)
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn reader_paths_and_validation() {
        let mut o = BTreeMap::new();
        for (key, value) in [
            ("user-id", "u"),
            ("media-id", "m"),
            ("container-id", "c"),
            ("location-id", "l"),
            ("query", "x"),
            ("username", "n"),
            ("url", "https://example.test"),
            ("metrics", "views"),
            ("input-token", "i"),
            ("app-access-token", "a"),
        ] {
            o.insert(key.into(), value.into());
        }
        for command in COMMANDS {
            assert!(request_for(command, &o, "token").is_ok(), "{command}");
        }
        o.insert("before".into(), "one".into());
        o.insert("after".into(), "two".into());
        assert!(request_for("posts", &o, "token").is_err());
        o.remove("before");
        o.remove("after");
        o.insert("fields".into(), "id,unknown".into());
        assert!(request_for("post", &o, "token").is_err());
    }
    #[test]
    fn endpoint_paths_and_constraints() {
        let mut options = BTreeMap::from([
            ("user-id".into(), "u".into()),
            ("media-id".into(), "m".into()),
        ]);
        for (command, expected) in [
            ("posts", "/v1.0/u/threads"),
            ("replies", "/v1.0/m/replies"),
            ("conversation", "/v1.0/m/conversation"),
            ("insights", "/v1.0/m/insights"),
            ("user-insights", "/v1.0/u/threads_insights"),
        ] {
            options.insert("metrics".into(), "views".into());
            let request = request_for(command, &options, "secret").unwrap();
            assert_eq!(request.uri().host(), Some("graph.threads.com"));
            assert_eq!(request.uri().path(), expected);
        }
        options.insert("limit".into(), "101".into());
        assert!(request_for("posts", &options, "secret").is_err());
        options.remove("limit");
        options.insert("fields".into(), "text,id".into());
        let req = request_for("post", &options, "secret").unwrap();
        assert!(req.uri().query().unwrap().contains("fields=text%2Cid"));
        options.remove("fields");
        assert!(request_for("location-search", &options, "secret").is_err());
        options.insert("url".into(), "https://example.test/post".into());
        options.insert("max-width".into(), "659".into());
        assert!(request_for("oembed", &options, "").is_err());
        options.insert("max-width".into(), "658".into());
        assert!(request_for("oembed", &options, "").is_ok());
    }
    #[tokio::test]
    async fn invalid_pages_do_not_dispatch() {
        use wiremock::{Mock, MockServer, ResponseTemplate, matchers::any};
        let server = MockServer::start().await;
        Mock::given(any())
            .respond_with(ResponseTemplate::new(200))
            .expect(0)
            .mount(&server)
            .await;
        for (before, after, limit) in [(Some("a"), Some("b"), None), (None, None, Some("101"))] {
            let mut options = BTreeMap::from([("user-id".into(), "u".into())]);
            for (key, value) in [("before", before), ("after", after), ("limit", limit)] {
                if let Some(value) = value {
                    options.insert(key.into(), value.into());
                }
            }
            let request = request_for("posts", &options, "secret");
            assert!(request.is_err());
        }
    }
}
