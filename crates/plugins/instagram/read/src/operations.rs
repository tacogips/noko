use std::collections::BTreeMap;

use crate::ReadRequest;

/// Build a Graph read from a supported operation and explicit arguments.
/// Identifiers and cursors are checked before they are interpolated into paths or field expressions.
pub fn plan_operation(
    command: &[String],
    options: &BTreeMap<String, String>,
    default_account: Option<&str>,
) -> Result<ReadRequest, &'static str> {
    let opt = |key: &str| options.get(key).map(String::as_str);
    let required = |key: &str| opt(key).ok_or("CONFIG_INVALID");
    let identifier = |value: &str| {
        if !value.is_empty()
            && value
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-'))
        {
            Ok(value.to_owned())
        } else {
            Err("CONFIG_INVALID")
        }
    };
    let id = |key: &str| identifier(required(key)?);
    let account = || {
        identifier(
            opt("account-id")
                .or(default_account)
                .ok_or("CONFIG_INVALID")?,
        )
    };
    let mut query = Vec::<(&str, String)>::new();
    let name = command.first().map(String::as_str).ok_or("UNSUPPORTED")?;
    let sub = command.get(1).map(String::as_str).unwrap_or("");
    let (path, fields) = match (name, sub) {
        ("accounts", "pages" | "instagram") => ("me/accounts".to_owned(), Some("id,name,instagram_business_account".to_owned())),
        ("accounts", "business-discovery") => {
            let username = identifier(required("username")?)?;
            (account()?, Some(format!("business_discovery.username({username}){{id,username,name,biography,website,followers_count,media_count}}")))
        }
        ("account", "get") => (account()?, Some("id,username,name,biography,website,followers_count,media_count".to_owned())),
        ("media", "list") => (format!("{}/media", account()?), Some("id,caption,media_type,media_product_type,media_url,permalink,timestamp,username".to_owned())),
        ("media", "get") => (id("media-id")?, Some("id,caption,media_type,media_product_type,media_url,permalink,timestamp,username".to_owned())),
        ("stories" | "live-media" | "tagged-media", "") => {
            let edge = match name { "stories" => "stories", "live-media" => "live_media", _ => "tags" };
            (format!("{}/{edge}", account()?), Some("id,caption,media_type,media_product_type,media_url,permalink,timestamp,username".to_owned()))
        }
        ("comments", "list") => (format!("{}/comments", id("media-id")?), Some("id,text,username,timestamp,hidden".to_owned())),
        ("comments", "get") => (id("comment-id")?, Some("id,text,username,timestamp,hidden".to_owned())),
        ("insights", "account" | "media") => {
            query.push(("metric", required("metric")?.to_owned()));
            if let Some(period) = opt("period") { query.push(("period", period.to_owned())); }
            (format!("{}/insights", id(if sub == "account" { "account-id" } else { "media-id" })?), None)
        }
        ("oembed", "get") => {
            let raw = required("url")?;
            let parsed = url::Url::parse(raw).map_err(|_| "CONFIG_INVALID")?;
            if parsed.scheme() != "https" || parsed.host_str().is_none() || !parsed.username().is_empty() || parsed.password().is_some() || parsed.fragment().is_some() || parsed.query_pairs().any(|(k, _)| k.to_ascii_lowercase().contains("token")) {
                return Err("CONFIG_INVALID");
            }
            query.push(("url", raw.to_owned()));
            if let Some(width) = opt("max-width") {
                if !width.parse::<u16>().is_ok_and(|n| (320..=658).contains(&n)) { return Err("CONFIG_INVALID"); }
                query.push(("maxwidth", width.to_owned()));
            }
            for (option, key) in [("hide-caption", "hidecaption"), ("omit-script", "omitscript")] {
                if let Some(value) = opt(option) {
                    if value != "true" { return Err("CONFIG_INVALID"); }
                    query.push((key, value.to_owned()));
                }
            }
            ("instagram_oembed".to_owned(), None)
        }
        ("hashtags", "search") => {
            let term = required("query")?.trim();
            if term.is_empty() || term.contains('#') { return Err("CONFIG_INVALID"); }
            query.push(("user_id", account()?));
            query.push(("q", term.to_owned()));
            ("ig_hashtag_search".to_owned(), None)
        }
        ("hashtags", "top" | "recent") => {
            query.push(("user_id", account()?));
            (format!("{}/{}_media", id("hashtag-id")?, if sub == "top" { "top" } else { "recent" }), Some("id,caption,media_type,media_url,permalink,timestamp".to_owned()))
        }
        ("hashtags", "recently-searched") => (format!("{}/recently_searched_hashtags", account()?), Some("id,name".to_owned())),
        ("mentions", "media" | "comment") => {
            let item = id(if sub == "media" { "media-id" } else { "comment-id" })?;
            let fields = if sub == "media" {
                let mut media_fields = "id,caption,media_type,media_url,permalink".to_owned();
                if opt("comments-limit").is_some() || opt("comments-after").is_some() {
                    let limit = opt("comments-limit").unwrap_or("25");
                    if !limit.parse::<u32>().is_ok_and(|n| n > 0) { return Err("CONFIG_INVALID"); }
                    media_fields.push_str(&format!(",comments.limit({limit})"));
                    if let Some(after) = opt("comments-after") {
                        if !noko_plugin_instagram_core::safe_cursor(after) { return Err("CONFIG_INVALID"); }
                        media_fields.push_str(&format!(".after({after})"));
                    }
                    media_fields.push_str("{id,text,username,timestamp}");
                }
                format!("mentioned_media.media_id({item}){{{media_fields}}}")
            } else { format!("mentioned_comment.comment_id({item}){{id,text,username}}") };
            (account()?, Some(fields))
        }
        ("shopping", "eligibility") => (format!("{}/shopping_eligibility", account()?), Some("eligible,reason".to_owned())),
        ("shopping", "catalogs") => (format!("{}/available_catalogs", account()?), Some("id,name".to_owned())),
        ("shopping", "products") => { query.push(("user_id", account()?)); if let Some(value) = opt("query") { query.push(("q", value.to_owned())); } (format!("{}/products", id("catalog-id")?), Some("id,name,review_status,variants{id,name}".to_owned())) },
        ("shopping", "product-tags") => (format!("{}/product_tags", id("media-id")?), Some("product_id,x,y".to_owned())),
        ("shopping", "media-children") => (format!("{}/children", id("media-id")?), Some("id,media_type,media_url,permalink".to_owned())),
        ("shopping", "appeal-status") => { query.push(("product_id", id("product-id")?)); (format!("{}/product_appeal", account()?), None) },
        ("messaging", "conversations") => {
            if !matches!(command.get(2).map(String::as_str), None | Some("list") | Some("find")) { return Err("UNSUPPORTED"); }
            if command.get(2).is_some_and(|v| v == "find") { query.push(("user_id", id("recipient-igsid")?)); }
            if opt("facebook-login") == Some("true") { query.push(("platform", "instagram".to_owned())); }
            (format!("{}/conversations", account()?), Some("id,updated_time,participants{id,username}".to_owned()))
        }
        ("messaging", "conversation") if command.get(2).is_some_and(|v| v == "find") => {
            query.push(("user_id", id("instagram-scoped-user-id")?));
            if opt("facebook-login") == Some("true") { query.push(("platform", "instagram".to_owned())); }
            (format!("{}/conversations", account()?), Some("id,updated_time,participants{id,username}".to_owned()))
        }
        ("messaging", "messages") if command.get(2).is_none_or(|v| v == "list") => {
            let mut fields = "messages".to_owned();
            if let Some(limit) = opt("limit") {
                if !limit.parse::<u32>().is_ok_and(|n| n > 0) { return Err("CONFIG_INVALID"); }
                fields.push_str(&format!(".limit({limit})"));
            }
            if let Some(cursor) = opt("after") {
                if !noko_plugin_instagram_core::safe_cursor(cursor) { return Err("CONFIG_INVALID"); }
                fields.push_str(&format!(".after({cursor})"));
            }
            fields.push_str("{id,created_time,is_unsupported,from{id,username},to{id,username},message,attachments{type,url}}");
            (id("conversation-id")?, Some(fields))
        }
        ("messaging", "get") | ("messaging", "messages") if sub == "get" || command.get(2).is_some_and(|v| v == "get") => {
            (id("message-id")?, Some("id,created_time,is_unsupported,from{id,username},to{id,username},message,attachments{type,url}".to_owned()))
        }
        ("messaging", "user-profile") if command.get(2).is_some_and(|v| v == "get") => {
            (id("instagram-scoped-user-id")?, Some("id,name,username,profile_pic,follower_count,is_verified_user,is_user_follow_business,is_business_follow_user".to_owned()))
        }
        ("messaging", "profile" | "ice-breakers" | "persistent-menu") if command.get(2).is_some_and(|v| v == "get") => {
            let fields = match sub { "ice-breakers" => "ice_breakers", "persistent-menu" => "persistent_menu", _ => "ice_breakers,persistent_menu" };
            (format!("{}/messenger_profile", account()?), Some(fields.to_owned()))
        }
        ("publishing-limit", "") => (format!("{}/content_publishing_limit", account()?), Some("config,quota_usage".to_owned())),
        _ => return Err("UNSUPPORTED"),
    };
    if command.len()
        > if name == "messaging" {
            3
        } else if sub.is_empty() {
            1
        } else {
            2
        }
    {
        return Err("UNSUPPORTED");
    }
    if let Some(fields) = fields {
        query.push(("fields", fields));
    }
    let nested_paging =
        name == "messaging" && sub == "messages" && command.get(2).is_none_or(|v| v == "list");
    if let Some(limit) = opt("limit").filter(|_| !nested_paging) {
        if limit.parse::<u32>().ok().filter(|n| *n > 0).is_none() {
            return Err("CONFIG_INVALID");
        }
        query.push(("limit", limit.to_owned()));
    }
    if let Some(cursor) = opt("after").filter(|_| !nested_paging) {
        if !noko_plugin_instagram_core::safe_cursor(cursor) {
            return Err("CONFIG_INVALID");
        }
        query.push(("after", cursor.to_owned()));
    }
    let mut result = path;
    if !query.is_empty() {
        let mut encoder = url::form_urlencoded::Serializer::new(String::new());
        for (key, value) in query {
            encoder.append_pair(key, &value);
        }
        result.push('?');
        result.push_str(&encoder.finish());
    }
    Ok(ReadRequest { path: result })
}

#[cfg(test)]
mod tests {
    use super::*;
    fn cmd(a: &[&str]) -> Vec<String> {
        a.iter().map(|s| (*s).to_owned()).collect()
    }
    #[test]
    fn operation_paths_encode_and_validate_inputs() {
        let mut options = BTreeMap::new();
        options.insert("account-id".into(), "123".into());
        options.insert("query".into(), "cute cats".into());
        assert_eq!(
            plan_operation(&cmd(&["hashtags", "search"]), &options, None)
                .unwrap()
                .path,
            "ig_hashtag_search?user_id=123&q=cute+cats"
        );
        options.insert("media-id".into(), "42".into());
        assert!(
            plan_operation(&cmd(&["mentions", "media"]), &options, None)
                .unwrap()
                .path
                .starts_with("123?fields=mentioned_media")
        );
        options.insert("after".into(), "bad/cursor".into());
        assert!(plan_operation(&cmd(&["media", "list"]), &options, None).is_err());
        options.remove("after");
        options.insert("media-id".into(), "../unsafe".into());
        assert!(plan_operation(&cmd(&["media", "get"]), &options, None).is_err());
    }

    #[test]
    fn business_messaging_and_oembed_are_planned_with_required_inputs() {
        let mut options = BTreeMap::new();
        options.insert("username".into(), "example_user".into());
        let discovery = plan_operation(
            &cmd(&["accounts", "business-discovery"]),
            &options,
            Some("123"),
        )
        .unwrap();
        assert!(discovery.path.contains("business_discovery.username"));
        options.insert("facebook-login".into(), "true".into());
        options.insert("recipient-igsid".into(), "456".into());
        let messages = plan_operation(
            &cmd(&["messaging", "conversations", "find"]),
            &options,
            Some("123"),
        )
        .unwrap();
        assert!(messages.path.starts_with("123/conversations?"));
        assert!(messages.path.contains("user_id=456"));
        assert!(messages.path.contains("platform=instagram"));
        options.insert("url".into(), "https://www.instagram.com/p/example/".into());
        assert!(
            plan_operation(&cmd(&["oembed", "get"]), &options, None)
                .unwrap()
                .path
                .starts_with("instagram_oembed?url=")
        );
        options.insert(
            "url".into(),
            "https://example.test/p?access_token=secret".into(),
        );
        assert!(plan_operation(&cmd(&["oembed", "get"]), &options, None).is_err());
    }

    #[test]
    fn oembed_options_and_mention_comment_paging_are_validated() {
        let mut options = BTreeMap::new();
        options.insert("url".into(), "https://www.instagram.com/p/example/".into());
        options.insert("hide-caption".into(), "true".into());
        options.insert("omit-script".into(), "true".into());
        let embed = plan_operation(&cmd(&["oembed", "get"]), &options, None).unwrap();
        assert!(embed.path.contains("hidecaption=true"));
        assert!(embed.path.contains("omitscript=true"));
        options.insert("media-id".into(), "123".into());
        options.insert("comments-after".into(), "abc_=".into());
        let request = plan_operation(&cmd(&["mentions", "media"]), &options, Some("456")).unwrap();
        let query = request.path.split_once('?').unwrap().1;
        let fields = url::form_urlencoded::parse(query.as_bytes())
            .next()
            .unwrap()
            .1
            .into_owned();
        assert!(fields.contains("comments.limit(25).after(abc_=)"));
        options.insert("comments-after".into(), "bad/cursor".into());
        assert!(plan_operation(&cmd(&["mentions", "media"]), &options, Some("456")).is_err());
    }

    #[test]
    fn message_pagination_is_nested_in_fields() {
        let mut options = BTreeMap::new();
        options.insert("conversation-id".into(), "123".into());
        options.insert("limit".into(), "5".into());
        options.insert("after".into(), "abc".into());
        let planned =
            plan_operation(&cmd(&["messaging", "messages", "list"]), &options, None).unwrap();
        let decoded: Vec<_> =
            url::form_urlencoded::parse(planned.path.split_once('?').unwrap().1.as_bytes())
                .collect();
        assert_eq!(decoded.len(), 1);
        assert!(decoded[0].1.contains("messages.limit(5).after(abc)"));
        options.insert("after".into(), "a/b".into());
        assert!(plan_operation(&cmd(&["messaging", "messages", "list"]), &options, None).is_err());
    }
}
