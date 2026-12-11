//! Publishing form construction.
use crate::{InvalidInput, TextRange};
use serde_json::{Map, Value, json};
use std::collections::BTreeMap;
/// A post request's CLI values, encoded as a Threads form.
pub struct CreatePostRequest<'a> {
    pub options: &'a BTreeMap<String, String>,
}
impl CreatePostRequest<'_> {
    /// Validate and encode provider form fields and attachments.
    pub fn form(&self) -> Result<BTreeMap<String, String>, InvalidInput> {
        let o = self.options;
        let media = o
            .get("media-type")
            .ok_or(InvalidInput)?
            .to_ascii_uppercase();
        if !["TEXT", "IMAGE", "VIDEO", "CAROUSEL"].contains(&media.as_str()) {
            return Err(InvalidInput);
        }
        // Threads post text is limited to 500 Unicode characters.
        if o.get("text").is_some_and(|text| text.chars().count() > 500) {
            return Err(InvalidInput);
        }
        let image = o.get("image-url").is_some_and(|value| !value.is_empty());
        let video = o.get("video-url").is_some_and(|value| !value.is_empty());
        let valid_media = match media.as_str() {
            "IMAGE" => image && !o.contains_key("video-url"),
            "VIDEO" => video && !o.contains_key("image-url"),
            _ => !o.contains_key("image-url") && !o.contains_key("video-url"),
        };
        if !valid_media {
            return Err(InvalidInput);
        }
        if (media == "CAROUSEL") != o.contains_key("children") {
            return Err(InvalidInput);
        }
        if let Some(children) = o.get("children") {
            let ids: Vec<_> = children.split(',').collect();
            if !(2..=20).contains(&ids.len()) || ids.iter().any(|id| id.trim().is_empty()) {
                return Err(InvalidInput);
            }
        }
        let mut result = BTreeMap::from([("media_type".into(), media)]);
        for (flag, field) in [
            ("text", "text"),
            ("image-url", "image_url"),
            ("video-url", "video_url"),
            ("children", "children"),
            ("carousel-item", "is_carousel_item"),
            ("reply-to-id", "reply_to_id"),
            ("quote-post-id", "quote_post_id"),
            ("reply-control", "reply_control"),
            ("topic-tag", "topic_tag"),
            ("link-attachment", "link_attachment"),
            ("alt-text", "alt_text"),
            ("allowlisted-country-codes", "allowlisted_country_codes"),
            ("spoiler-media", "is_spoiler_media"),
            ("auto-publish-text", "auto_publish_text"),
            ("ghost-post", "is_ghost_post"),
            ("enable-reply-approvals", "enable_reply_approvals"),
            ("location-id", "location_id"),
            ("cross-share-to-instagram", "crossreshare_to_ig"),
            ("cross-share-dark-mode", "crossreshare_to_ig_dark_mode"),
        ] {
            if let Some(value) = o.get(flag) {
                result.insert(field.into(), value.clone());
            }
        }
        if let Some(value) = o.get("reply-control")
            && ![
                "everyone",
                "accounts_you_follow",
                "mentioned_only",
                "parent_post_author_only",
                "followers_only",
            ]
            .contains(&value.as_str())
        {
            return Err(InvalidInput);
        }
        if let Some(raw) = o.get("spoiler-ranges") {
            let mut entities = Vec::new();
            for raw in raw.split(',') {
                let range = TextRange::parse(raw)?;
                if !range.styles.is_empty() {
                    return Err(InvalidInput);
                }
                entities.push(
                    json!({"entity_type":"SPOILER","offset":range.offset,"length":range.length}),
                );
            }
            let mut entities = Value::Array(entities);
            entities.sort_all_objects();
            result.insert(
                "text_entities".into(),
                serde_json::to_string(&entities).map_err(|_| InvalidInput)?,
            );
        }
        if o.contains_key("text-attachment-text")
            || o.contains_key("text-attachment-url")
            || o.contains_key("text-attachment-styles")
        {
            let text = o
                .get("text-attachment-text")
                .filter(|s| !s.is_empty())
                .ok_or(InvalidInput)?;
            let mut attachment = Map::new();
            attachment.insert("plaintext".into(), json!(text));
            if let Some(url) = o.get("text-attachment-url") {
                attachment.insert("link_attachment_url".into(), json!(url));
            }
            if let Some(raw) = o.get("text-attachment-styles") {
                let mut ranges = Vec::new();
                for raw in raw.split(',') {
                    let range = TextRange::parse(raw)?;
                    if range.styles.is_empty()
                        || range.styles.iter().any(|s| {
                            !["bold", "italic", "highlight", "underline", "strikethrough"]
                                .contains(&s.as_str())
                        })
                    {
                        return Err(InvalidInput);
                    }
                    ranges.push(json!({"offset":range.offset,"length":range.length,"styling_info":range.styles}));
                }
                attachment.insert("text_with_styling_info".into(), Value::Array(ranges));
            }
            let mut attachment = Value::Object(attachment);
            attachment.sort_all_objects();
            result.insert(
                "text_attachment".into(),
                serde_json::to_string(&attachment).map_err(|_| InvalidInput)?,
            );
        }
        if let Some(id) = o.get("gif-id") {
            let provider = o
                .get("gif-provider")
                .filter(|s| !s.is_empty())
                .ok_or(InvalidInput)?;
            let mut attachment = json!({"gif_id":id,"provider":provider});
            attachment.sort_all_objects();
            result.insert("gif_attachment".into(), attachment.to_string());
        }
        if let Some(raw) = o.get("poll-options") {
            let values: Vec<_> = raw.split(',').collect();
            if !(2..=4).contains(&values.len()) || values.iter().any(|s| s.is_empty()) {
                return Err(InvalidInput);
            }
            let mut poll = Map::new();
            for (name, value) in ["option_a", "option_b", "option_c", "option_d"]
                .into_iter()
                .zip(values)
            {
                poll.insert(name.into(), json!(value));
            }
            let mut poll = Value::Object(poll);
            poll.sort_all_objects();
            result.insert("poll_attachment".into(), poll.to_string());
        }
        Ok(result)
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn text_limit_counts_unicode_characters() {
        let mut options = BTreeMap::from([
            ("media-type".into(), "TEXT".into()),
            ("text".into(), "あ".repeat(500)),
        ]);
        assert!(CreatePostRequest { options: &options }.form().is_ok());
        options.insert("text".into(), "あ".repeat(501));
        assert!(CreatePostRequest { options: &options }.form().is_err());
    }
    #[test]
    fn carousel_accepts_up_to_twenty_children() {
        let mut options = BTreeMap::from([("media-type".into(), "CAROUSEL".into())]);
        assert!(CreatePostRequest { options: &options }.form().is_err());
        for (count, valid) in [(1, false), (2, true), (20, true), (21, false)] {
            options.insert("children".into(), vec!["id"; count].join(","));
            assert_eq!(
                CreatePostRequest { options: &options }.form().is_ok(),
                valid
            );
        }
    }
    #[test]
    fn media_type_requires_its_single_matching_media_url() {
        for (kind, image, video, valid) in [
            ("IMAGE", Some("https://example.test/image"), None, true),
            ("VIDEO", None, Some("https://example.test/video"), true),
            ("IMAGE", None, None, false),
            ("VIDEO", None, None, false),
            ("TEXT", Some("https://example.test/image"), None, false),
            ("IMAGE", Some("image"), Some("video"), false),
        ] {
            let mut options = BTreeMap::from([("media-type".into(), kind.into())]);
            if let Some(value) = image {
                options.insert("image-url".into(), value.into());
            }
            if let Some(value) = video {
                options.insert("video-url".into(), value.into());
            }
            assert_eq!(
                CreatePostRequest { options: &options }.form().is_ok(),
                valid
            );
        }
    }
    #[test]
    fn children_are_only_valid_for_carousels() {
        let options = BTreeMap::from([
            ("media-type".into(), "TEXT".into()),
            ("children".into(), "a,b".into()),
        ]);
        assert!(CreatePostRequest { options: &options }.form().is_err());
    }
    #[test]
    fn encodes_post_attachments_and_rejects_bad_ranges() {
        let mut o = BTreeMap::from([
            ("media-type".into(), "text".into()),
            ("spoiler-ranges".into(), "0:2".into()),
            ("text-attachment-text".into(), "hi".into()),
            ("text-attachment-styles".into(), "0:2:bold+italic".into()),
            ("poll-options".into(), "yes,no".into()),
        ]);
        let form = CreatePostRequest { options: &o }.form().unwrap();
        assert_eq!(form["media_type"], "TEXT");
        assert!(form["text_entities"].contains("SPOILER"));
        assert!(form["text_attachment"].contains("bold"));
        assert!(form["poll_attachment"].contains("option_a"));
        o.insert("text-attachment-styles".into(), "0:2:unknown".into());
        assert!(CreatePostRequest { options: &o }.form().is_err());
    }
}
