//! Differential adapters for Gmail message helpers.

use crate::adapter::{AdapterEntry, AdapterError, AdapterKind};
use serde_json::{Value, json};

pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: "Plugins.Google.GmailMessages",
        function: "mimeTotalSize",
        kind: AdapterKind::Direct {
            call: multipart_total_size,
        },
    },
    AdapterEntry {
        module: "Plugins.Google.GmailMessages",
        function: "boundedMimeSize",
        kind: AdapterKind::Direct {
            call: multipart_bounded_size,
        },
    },
    AdapterEntry {
        module: "Plugins.Google.GmailMessages",
        function: "plainMimeSize",
        kind: AdapterKind::Direct {
            call: plain_mime_size,
        },
    },
    AdapterEntry {
        module: "Plugins.Google.GmailMessages",
        function: "applyReplyMetadata",
        kind: AdapterKind::Direct {
            call: apply_reply_metadata,
        },
    },
    AdapterEntry {
        module: "Plugins.Google.GmailMessages",
        function: "splitMessage",
        kind: AdapterKind::Direct {
            call: split_message,
        },
    },
    AdapterEntry {
        module: "Plugins.Google.GmailMessages",
        function: "forwardSubject",
        kind: AdapterKind::Direct {
            call: forward_subject,
        },
    },
    AdapterEntry {
        module: "Plugins.Google.GmailMessages",
        function: "replyHeaders",
        kind: AdapterKind::Direct {
            call: reply_headers,
        },
    },
    AdapterEntry {
        module: "Plugins.Google.GmailMessages",
        function: "validIdText",
        kind: AdapterKind::Direct { call: valid_id },
    },
    AdapterEntry {
        module: "Plugins.Google.GmailMessages",
        function: "validHeader",
        kind: AdapterKind::Direct { call: valid_header },
    },
    AdapterEntry {
        module: "Plugins.Google.GmailMessages",
        function: "validateAscii",
        kind: AdapterKind::Direct {
            call: validate_ascii,
        },
    },
];

fn multipart_total_size(args: &Value) -> Result<Value, AdapterError> {
    let result = multipart_bounded_size(args)?;
    if result.is_null() {
        return Err(AdapterError::Domain(
            "total-size inputs must produce MIME".into(),
        ));
    }
    Ok(result)
}

fn multipart_bounded_size(args: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_gmail_outbound::{Attachment, MAX_MESSAGE_BYTES, OutboundMail};
    let subject = args["subject"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("subject".into()))?;
    let parse = |value: &Value| {
        value
            .as_str()
            .and_then(|s| s.parse::<usize>().ok())
            .ok_or_else(|| AdapterError::Decode("byte count".into()))
    };
    let body = parse(&args["bodyBytes"])?;
    let lengths = args["attachments"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("attachments".into()))?
        .iter()
        .map(parse)
        .collect::<Result<Vec<_>, _>>()?;
    if lengths.is_empty()
        || !subject.is_ascii()
        || body > MAX_MESSAGE_BYTES
        || lengths.iter().any(|&n| n > MAX_MESSAGE_BYTES)
        || lengths
            .iter()
            .try_fold(body, |sum, n| sum.checked_add(*n))
            .is_none_or(|n| n > MAX_MESSAGE_BYTES)
    {
        return Ok(Value::Null);
    }
    let mail = OutboundMail {
        from: "a".into(),
        to: vec!["b".into()],
        cc: vec![],
        subject: subject.into(),
        text: "x".repeat(body),
        attachments: lengths
            .into_iter()
            .map(|n| Attachment {
                filename: "x".into(),
                content_type: "application/octet-stream".into(),
                bytes: vec![0; n],
            })
            .collect(),
        in_reply_to: None,
        references: vec![],
    };
    Ok(match mail.to_mime() {
        Ok(mime) => json!(mime.len().to_string()),
        Err(_) => Value::Null,
    })
}

fn plain_mime_size(args: &Value) -> Result<Value, AdapterError> {
    let subject = args["subject"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("subject".into()))?;
    let body_bytes = args["bodyBytes"]
        .as_str()
        .and_then(|n| n.parse::<usize>().ok())
        .ok_or_else(|| AdapterError::Decode("bodyBytes".into()))?;
    if body_bytes > noko_plugin_gmail_outbound::MAX_MESSAGE_BYTES + 1 {
        return Err(AdapterError::Decode(
            "bodyBytes exceeds generator bound".into(),
        ));
    }
    if !subject.is_ascii() {
        return Ok(Value::Null);
    }
    let mail = noko_plugin_gmail_outbound::OutboundMail {
        from: "a".into(),
        to: vec!["b".into()],
        cc: vec![],
        subject: subject.into(),
        text: "x".repeat(body_bytes),
        attachments: vec![],
        in_reply_to: None,
        references: vec![],
    };
    Ok(match mail.to_mime() {
        Ok(mime) => json!(mime.len().to_string()),
        Err(_) => Value::Null,
    })
}

fn apply_reply_metadata(args: &Value) -> Result<Value, AdapterError> {
    let get = |key: &str| {
        args[key]
            .as_str()
            .ok_or_else(|| AdapterError::Decode(key.into()))
    };
    let thread = get("thread")?;
    let subject = get("subject")?;
    let message_id = get("messageId")?;
    let references: Vec<String> = serde_json::from_value(args["references"].clone())
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    if references
        .iter()
        .any(|s| s.is_empty() || s.chars().any(char::is_whitespace))
    {
        return Err(AdapterError::Decode(
            "references must be nonempty whitespace-free tokens".into(),
        ));
    }
    let original = json!({"threadId":thread,"payload":{"headers":[
        {"name":"Subject","value":subject},
        {"name":"Message-ID","value":message_id},
        {"name":"References","value":references.join(" ")}
    ]}});
    let mail = noko_plugin_gmail_outbound::OutboundMail {
        from: String::new(),
        to: vec![],
        cc: vec![],
        subject: String::new(),
        text: String::new(),
        attachments: vec![],
        in_reply_to: None,
        references: vec![],
    };
    let mut draft_mail = mail.clone();
    let mut send_mail = mail;
    let draft =
        noko_plugin_gmail_draft::formal_hooks::apply_reply_metadata(&original, &mut draft_mail)
            .ok()
            .map(str::to_owned);
    let send =
        noko_plugin_gmail_send::formal_hooks::apply_reply_metadata(&original, &mut send_mail)
            .ok()
            .map(str::to_owned);
    if draft != send || draft_mail != send_mail {
        return Err(AdapterError::Domain(
            "Gmail reply metadata implementations disagree".into(),
        ));
    }
    Ok(match draft {
        None => Value::Null,
        Some(thread) => json!({"thread":thread, "subject":draft_mail.subject,
            "messageId":draft_mail.in_reply_to, "references":draft_mail.references}),
    })
}

fn split_message(args: &Value) -> Result<Value, AdapterError> {
    let raw: Vec<u8> = args["raw"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("raw".into()))?
        .iter()
        .map(|value| {
            value
                .as_str()
                .and_then(|v| v.parse::<u8>().ok())
                .ok_or_else(|| AdapterError::Decode("raw byte".into()))
        })
        .collect::<Result<_, _>>()?;
    let draft = noko_plugin_gmail_draft::formal_hooks::split_message(&raw).ok();
    let send = noko_plugin_gmail_send::formal_hooks::split_message(&raw).ok();
    if draft != send {
        return Err(AdapterError::Domain(
            "Gmail split implementations disagree".into(),
        ));
    }
    Ok(match draft {
        Some((headers, body)) => json!({
            "headers": headers.as_bytes().iter().map(u8::to_string).collect::<Vec<_>>(),
            "body": body.iter().map(u8::to_string).collect::<Vec<_>>()
        }),
        None => Value::Null,
    })
}

fn forward_subject(args: &Value) -> Result<Value, AdapterError> {
    let subject = args["subject"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("subject".into()))?;
    Ok(match noko_plugin_gmail_outbound::forward_subject(subject) {
        Ok(forwarded) => {
            // Raw headers are trimmed by the draft parser, so compare only inputs
            // that survive that parsing unchanged.
            if subject.trim() == subject && !subject.contains(['\r', '\n']) {
                let raw = format!("Subject: {subject}\r\n\r\nbody");
                for mode in [
                    noko_plugin_gmail_draft::ForwardMode::Quoted,
                    noko_plugin_gmail_draft::ForwardMode::Attachment,
                ] {
                    let mut mail = noko_plugin_gmail_outbound::OutboundMail {
                        from: "a".into(),
                        to: vec!["b".into()],
                        cc: vec![],
                        subject: String::new(),
                        text: "intro".into(),
                        attachments: vec![],
                        in_reply_to: None,
                        references: vec![],
                    };
                    noko_plugin_gmail_draft::formal_hooks::add_forward_content(
                        &mut mail,
                        raw.as_bytes(),
                        mode,
                    )
                    .map_err(|e| AdapterError::Rust(format!("forward composition: {e:?}")))?;
                    if mail.subject != forwarded {
                        return Err(AdapterError::Domain(
                            "forward subject and composer disagree".into(),
                        ));
                    }
                    mail.to_mime()
                        .map_err(|e| AdapterError::Rust(format!("forward MIME: {e:?}")))?;
                }
            }
            json!(forwarded)
        }
        Err(_) => Value::Null,
    })
}

fn reply_headers(args: &Value) -> Result<Value, AdapterError> {
    let subject = args["subject"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("subject".into()))?;
    let message_id = args["messageId"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("messageId".into()))?;
    let references: Vec<String> = serde_json::from_value(args["references"].clone())
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    Ok(
        match noko_plugin_gmail_outbound::reply_headers(subject, message_id, &references) {
            Ok((subject, message_id, references)) => json!({
                "subject": subject, "messageId": message_id, "references": references
            }),
            Err(_) => Value::Null,
        },
    )
}

fn value(args: &Value) -> Result<&str, AdapterError> {
    args["value"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("value".into()))
}

fn valid_header(args: &Value) -> Result<Value, AdapterError> {
    Ok(json!(
        noko_plugin_gmail_outbound::formal_hooks::valid_header(value(args)?)
    ))
}

fn validate_ascii(args: &Value) -> Result<Value, AdapterError> {
    Ok(json!(
        noko_plugin_gmail_outbound::formal_hooks::validate_ascii(value(args)?).is_ok()
    ))
}

fn valid_id(args: &Value) -> Result<Value, AdapterError> {
    let id = args["id"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("id".into()))?;
    let draft = noko_plugin_gmail_draft::validate_id(id).is_ok();
    let ingest = noko_plugin_gmail_ingest::formal_hooks::valid_id(id).is_ok();
    if draft != ingest {
        return Err(AdapterError::Domain(
            "Gmail identifier validators disagree".into(),
        ));
    }
    Ok(json!(draft))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn plain_mime_size_cap_boundary() {
        assert_eq!(
            plain_mime_size(&json!({"subject":"", "bodyBytes":"0"})).unwrap(),
            json!("124")
        );
        assert_eq!(
            plain_mime_size(&json!({"subject":"ab", "bodyBytes":"19156582"})).unwrap(),
            json!("26214400")
        );
        assert_eq!(
            plain_mime_size(&json!({"subject":"abc", "bodyBytes":"19156582"})).unwrap(),
            Value::Null
        );
    }

    #[test]
    fn reply_metadata_matches_both_copies() {
        assert_eq!(
            apply_reply_metadata(
                &json!({"thread":"t", "subject":"", "messageId":"id", "references":[]})
            )
            .unwrap(),
            json!({"thread":"t", "subject":"Re: ", "messageId":"id", "references":["id"]})
        );
        assert_eq!(
            apply_reply_metadata(
                &json!({"thread":"../", "subject":"hello", "messageId":"id", "references":[]})
            )
            .unwrap(),
            Value::Null
        );
        for references in [vec!["é"], vec!["bad\0id"]] {
            assert_eq!(
                apply_reply_metadata(&json!({"thread":"t", "subject":"subject", "messageId":"id", "references":references})).unwrap(),
                Value::Null
            );
        }
    }

    #[test]
    fn forward_content_uses_production_quoted_and_attachment_modes() {
        use noko_plugin_gmail_draft::{ForwardMode, formal_hooks::add_forward_content};
        use noko_plugin_gmail_outbound::OutboundMail;
        let mail = OutboundMail {
            from: "a".into(),
            to: vec!["b".into()],
            cc: vec![],
            subject: String::new(),
            text: "intro".into(),
            attachments: vec![],
            in_reply_to: None,
            references: vec![],
        };
        let raw = b"From: sender\r\nDate: today\r\nSubject: Fwd: test\r\n\r\nhello\r\nworld";
        let mut quoted = mail.clone();
        add_forward_content(&mut quoted, raw, ForwardMode::Quoted).unwrap();
        assert_eq!(quoted.subject, "Fwd: test");
        assert!(
            quoted
                .text
                .contains("From: sender\nDate: today\nSubject: Fwd: test\n")
        );
        assert!(quoted.text.contains("> hello\n> world\n"));
        let mut attached = mail;
        add_forward_content(&mut attached, raw, ForwardMode::Attachment).unwrap();
        assert_eq!(attached.subject, "Fwd: test");
        assert_eq!(attached.attachments.len(), 1);
        assert_eq!(attached.attachments[0].filename, "forwarded.eml");
        assert_eq!(attached.attachments[0].content_type, "message/rfc822");
        assert_eq!(attached.attachments[0].bytes, raw);
    }

    #[test]
    fn generated_forward_subjects_reach_both_composers() {
        for subject in ["", "Fwd: Fwd: chain", "=?UTF-8?Q?=0D=0A?=", "é"] {
            assert!(
                forward_subject(&json!({"subject":subject}))
                    .unwrap()
                    .is_string()
            );
        }
    }

    #[test]
    fn split_matches_both_implementations() {
        for (raw, expected) in [
            (b"a\n\nb".to_vec(), json!({"headers":["97"],"body":["98"]})),
            (
                b"a\n\nb\r\n\r\nc".to_vec(),
                json!({"headers":["97","10","10","98"],"body":["99"]}),
            ),
            (vec![255, 10, 10, 97], Value::Null),
            (
                vec![97, 10, 10, 255],
                json!({"headers":["97"],"body":["255"]}),
            ),
        ] {
            assert_eq!(
                split_message(&json!({"raw":raw.iter().map(u8::to_string).collect::<Vec<_>>()}))
                    .unwrap(),
                expected
            );
        }
    }

    #[test]
    fn identifier_boundaries_and_hostile_values() {
        for (id, expected) in [
            ("", false),
            ("a", true),
            ("A0_-", true),
            ("a/b", false),
            ("..", false),
            ("%2F", false),
            ("é", false),
        ] {
            assert_eq!(valid_id(&json!({"id": id})).unwrap(), json!(expected));
        }
        assert!(valid_id(&json!({"id": 1})).is_err());
    }

    #[test]
    fn header_validation_matches_control_character_rules() {
        for (input, header, ascii) in [
            ("", true, false),
            ("safe", true, true),
            ("x\r\ny", false, false),
            ("x\ny", false, false),
            ("\u{85}", false, false),
            ("\u{2028}", true, false),
            ("=?UTF-8?Q?=0D=0A?=", true, true),
        ] {
            assert_eq!(
                valid_header(&json!({"value": input})).unwrap(),
                json!(header)
            );
            assert_eq!(
                validate_ascii(&json!({"value": input})).unwrap(),
                json!(ascii)
            );
        }
    }

    #[test]
    fn multipart_size_boundaries_reach_production_composer() {
        for (subject, body, expected) in [
            ("", "0", json!("472")),
            ("", "19156330", json!("26214400")),
            ("x", "19156330", Value::Null),
        ] {
            let args = json!({"subject":subject, "bodyBytes":body, "attachments":["0"]});
            assert_eq!(multipart_bounded_size(&args).unwrap(), expected);
        }
    }
}
