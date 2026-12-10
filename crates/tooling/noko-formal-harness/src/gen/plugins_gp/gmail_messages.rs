//! Gmail message identifier inputs, including hostile path segments.

use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};

pub fn boundaries(function: &str) -> Vec<Value> {
    if function == "mimeTotalSize" {
        return vec![
            json!({"subject":"", "bodyBytes":"0", "attachments":["0"]}),
            json!({"subject":"", "bodyBytes":"19156330", "attachments":["0"]}),
        ];
    }
    if function == "boundedMimeSize" {
        return vec![
            json!({"subject":"", "bodyBytes":"0", "attachments":["0"]}),
            json!({"subject":"", "bodyBytes":"19156330", "attachments":["0"]}),
            json!({"subject":"x", "bodyBytes":"19156330", "attachments":["0"]}),
            json!({"subject":"bad\nheader", "bodyBytes":"1", "attachments":["1"]}),
            json!({"subject":"bad\r\nheader", "bodyBytes":"1", "attachments":["1"]}),
            json!({"subject":"\u{2028}", "bodyBytes":"1", "attachments":["1"]}),
            json!({"subject":"\u{2029}", "bodyBytes":"1", "attachments":["1"]}),
            json!({"subject":"=?UTF-8?Q?=0D=0A?=", "bodyBytes":"1", "attachments":["1"]}),
        ];
    }
    if function == "plainMimeSize" {
        return [
            json!({"subject":"", "bodyBytes":"0"}),
            json!({"subject":"ok", "bodyBytes":"57"}),
            json!({"subject":"ok", "bodyBytes":"58"}),
            json!({"subject":"x\ny", "bodyBytes":"0"}),
            json!({"subject":"x\r\ny", "bodyBytes":"0"}),
            json!({"subject":"=?UTF-8?Q?=0D=0A?=", "bodyBytes":"0"}),
            json!({"subject":"Fwd: Fwd: chain", "bodyBytes":"0"}),
            json!({"subject":"ab", "bodyBytes":"19156582"}),
            json!({"subject":"abc", "bodyBytes":"19156582"}),
            json!({"subject":"", "bodyBytes":"26214401"}),
        ]
        .into();
    }
    if function == "applyReplyMetadata" {
        return [
            json!({"thread":"t", "subject":"", "messageId":"id", "references":[]}),
            json!({"thread":"../", "subject":"hello", "messageId":"id", "references":[]}),
            json!({"thread":"t", "subject":"RE: hi", "messageId":"id", "references":["old","id"]}),
            json!({"thread":"t", "subject":"bad\nsubject", "messageId":"id", "references":[]}),
            json!({"thread":"t", "subject":"é", "messageId":"<id@example.invalid>", "references":["<old@example.invalid>", "<id@example.invalid>"]}),
            json!({"thread":"t", "subject":"subject", "messageId":"id", "references":["é"]}),
            json!({"thread":"t", "subject":"subject", "messageId":"id", "references":["bad\u{0}id"]}),
            json!({"thread":"t", "subject":"subject", "messageId":"bad\r\nid", "references":[]}),
        ]
        .into();
    }
    if function == "splitMessage" {
        return [
            vec![],
            b"a\n\nb".to_vec(),
            b"a\r\n\r\nb".to_vec(),
            b"a\n\nb\r\n\r\nc".to_vec(),
            vec![255, 10, 10, 97],
            vec![97, 10, 10, 255],
        ]
        .into_iter()
        .map(|raw| json!({"raw": raw.iter().map(u8::to_string).collect::<Vec<_>>()}))
        .collect();
    }
    if function == "forwardSubject" {
        return [
            "",
            "Fwd: Fwd: chain",
            "fWD: subject",
            "bad\nsubject",
            "bad\r\nsubject",
            "\u{2028}",
            "\u{2029}",
            "=?UTF-8?Q?=0D=0A?=",
            "é",
        ]
        .into_iter()
        .map(|subject| json!({"subject": subject}))
        .collect();
    }
    if function == "replyHeaders" {
        return [
            json!({"subject":"", "messageId":"id", "references":[]}),
            json!({"subject":"RE: hello", "messageId":"id", "references":["id"]}),
            json!({"subject":"bad\nheader", "messageId":"id", "references":[]}),
            json!({"subject":"\u{2028}", "messageId":"id", "references":[]}),
            json!({"subject":"\u{2029}", "messageId":"id", "references":[]}),
            json!({"subject":"hello", "messageId":"", "references":[]}),
            json!({"subject":"hello", "messageId":"id", "references":["prior"]}),
        ]
        .into();
    }
    if matches!(function, "validHeader" | "validateAscii") {
        return [
            "",
            "subject",
            "bad\r\nheader",
            "bad\nheader",
            "\u{2028}",
            "\u{2029}",
            "=?UTF-8?Q?=0D=0A?=",
        ]
        .into_iter()
        .map(|value| json!({"value": value}))
        .collect();
    }
    if function != "validIdText" {
        return vec![];
    }
    [
        "", "a", "A0_-", "/", "..", "%2F", "a/b", "a\nb", "é", "\u{2028}",
    ]
    .into_iter()
    .map(|id| json!({"id": id}))
    .collect()
}

pub fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    match function {
        "mimeTotalSize" | "boundedMimeSize" => Some(("[ -~]{0,40}", 0usize..512,
            prop::collection::vec(0usize..128, 1..4))
            .prop_map(|(subject, body, attachments)| json!({"subject":subject,"bodyBytes":body.to_string(),
                "attachments":attachments.iter().map(usize::to_string).collect::<Vec<_>>() })).boxed()),
        "plainMimeSize" => Some(("[ -~]{0,40}", 0usize..512)
            .prop_map(|(subject, body_bytes)| json!({"subject":subject,"bodyBytes":body_bytes.to_string()})).boxed()),
        "applyReplyMetadata" => Some((".{0,20}", ".{0,30}", ".{0,20}",
            prop::collection::vec(".{1,20}".prop_filter("references are extracted whitespace-free tokens", |s| !s.chars().any(char::is_whitespace)), 0..4))
            .prop_map(|(thread, subject, message_id, references)| json!({"thread":thread,"subject":subject,"messageId":message_id,"references":references})).boxed()),
        "splitMessage" => Some(prop_oneof![
            prop::collection::vec(any::<u8>(), 0..100),
            (prop::collection::vec(any::<u8>(), 0..40), any::<bool>(), prop::collection::vec(any::<u8>(), 0..40))
                .prop_map(|(mut head, crlf, body)| {
                    head.extend_from_slice(if crlf { b"\r\n\r\n" } else { b"\n\n" });
                    head.extend(body);
                    head
                })
        ].prop_map(|raw| json!({"raw":raw.iter().map(u8::to_string).collect::<Vec<_>>()})).boxed()),
        "forwardSubject" => Some(prop_oneof![".{0,80}", Just("\u{2028}".to_owned()), Just("\u{2029}".to_owned())].prop_map(|subject| json!({"subject": subject})).boxed()),
        "replyHeaders" => Some((prop_oneof![".{0,40}", Just("\u{2028}".to_owned()), Just("\u{2029}".to_owned())], ".{0,40}", prop::collection::vec(".{0,40}", 0..4))
            .prop_map(|(subject, message_id, references)| json!({"subject":subject,"messageId":message_id,"references":references}))
            .boxed()),
        "validHeader" | "validateAscii" => {
            Some(prop_oneof![".{0,80}", Just("\u{2028}".to_owned()), Just("\u{2029}".to_owned())].prop_map(|value| json!({"value": value})).boxed())
        }
        "validIdText" => Some(".{0,80}".prop_map(|id| json!({"id": id})).boxed()),
        _ => None,
    }
}

pub fn exhaustive_domain_size(_function: &str) -> Option<usize> {
    None
}
pub fn exhaustive_domain(_function: &str) -> Option<Vec<Value>> {
    None
}

pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Plugins.Google.GmailMessages",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
