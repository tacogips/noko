#![forbid(unsafe_code)]
use http::Method;
pub use noko_plugin_resend_read::Operation;

/// Provider operations available in this tier.
#[must_use]
pub fn operations() -> Vec<Operation> {
    vec![
        Operation {
            name: "emails send",
            method: Method::POST,
            path: "emails",
        },
        Operation {
            name: "emails batch",
            method: Method::POST,
            path: "emails/batch",
        },
        Operation {
            name: "emails update",
            method: Method::PATCH,
            path: "emails/{id}",
        },
        Operation {
            name: "emails cancel",
            method: Method::POST,
            path: "emails/{id}/cancel",
        },
        Operation {
            name: "domains create",
            method: Method::POST,
            path: "domains",
        },
        Operation {
            name: "domains update",
            method: Method::PATCH,
            path: "domains/{id}",
        },
        Operation {
            name: "domains verify",
            method: Method::POST,
            path: "domains/{id}/verify",
        },
        Operation {
            name: "domains remove",
            method: Method::DELETE,
            path: "domains/{id}",
        },
        Operation {
            name: "domains claim create",
            method: Method::POST,
            path: "domains/claim",
        },
        Operation {
            name: "domains claim verify",
            method: Method::POST,
            path: "domains/{domain-id}/claim/verify",
        },
        Operation {
            name: "api-keys create",
            method: Method::POST,
            path: "api-keys",
        },
        Operation {
            name: "api-keys remove",
            method: Method::DELETE,
            path: "api-keys/{id}",
        },
        Operation {
            name: "segments create",
            method: Method::POST,
            path: "segments",
        },
        Operation {
            name: "segments remove",
            method: Method::DELETE,
            path: "segments/{id}",
        },
        Operation {
            name: "audiences create",
            method: Method::POST,
            path: "audiences",
        },
        Operation {
            name: "audiences remove",
            method: Method::DELETE,
            path: "audiences/{id}",
        },
        Operation {
            name: "contacts create",
            method: Method::POST,
            path: "contacts",
        },
        Operation {
            name: "contacts update",
            method: Method::PATCH,
            path: "contacts/{id}",
        },
        Operation {
            name: "contacts remove",
            method: Method::DELETE,
            path: "contacts/{id}",
        },
        Operation {
            name: "contacts topics update",
            method: Method::PATCH,
            path: "contacts/{contact-id}/topics",
        },
        Operation {
            name: "contacts segments add",
            method: Method::POST,
            path: "contacts/{contact-id}/segments/{segment-id}",
        },
        Operation {
            name: "contacts segments remove",
            method: Method::DELETE,
            path: "contacts/{contact-id}/segments/{segment-id}",
        },
        Operation {
            name: "contact-properties create",
            method: Method::POST,
            path: "contact-properties",
        },
        Operation {
            name: "contact-properties update",
            method: Method::PATCH,
            path: "contact-properties/{id}",
        },
        Operation {
            name: "contact-properties remove",
            method: Method::DELETE,
            path: "contact-properties/{id}",
        },
        Operation {
            name: "contacts imports create",
            method: Method::POST,
            path: "contacts/imports",
        },
        Operation {
            name: "broadcasts create",
            method: Method::POST,
            path: "broadcasts",
        },
        Operation {
            name: "broadcasts update",
            method: Method::PATCH,
            path: "broadcasts/{id}",
        },
        Operation {
            name: "broadcasts send",
            method: Method::POST,
            path: "broadcasts/{id}/send",
        },
        Operation {
            name: "broadcasts cancel",
            method: Method::POST,
            path: "broadcasts/{id}/cancel",
        },
        Operation {
            name: "broadcasts remove",
            method: Method::DELETE,
            path: "broadcasts/{id}",
        },
        Operation {
            name: "templates create",
            method: Method::POST,
            path: "templates",
        },
        Operation {
            name: "templates update",
            method: Method::PATCH,
            path: "templates/{id}",
        },
        Operation {
            name: "templates publish",
            method: Method::POST,
            path: "templates/{id}/publish",
        },
        Operation {
            name: "templates duplicate",
            method: Method::POST,
            path: "templates/{id}/duplicate",
        },
        Operation {
            name: "templates remove",
            method: Method::DELETE,
            path: "templates/{id}",
        },
        Operation {
            name: "topics create",
            method: Method::POST,
            path: "topics",
        },
        Operation {
            name: "topics update",
            method: Method::PATCH,
            path: "topics/{id}",
        },
        Operation {
            name: "topics remove",
            method: Method::DELETE,
            path: "topics/{id}",
        },
        Operation {
            name: "webhooks create",
            method: Method::POST,
            path: "webhooks",
        },
        Operation {
            name: "webhooks update",
            method: Method::PATCH,
            path: "webhooks/{id}",
        },
        Operation {
            name: "webhooks remove",
            method: Method::DELETE,
            path: "webhooks/{id}",
        },
        Operation {
            name: "events create",
            method: Method::POST,
            path: "events",
        },
        Operation {
            name: "events update",
            method: Method::PATCH,
            path: "events/{id}",
        },
        Operation {
            name: "events remove",
            method: Method::DELETE,
            path: "events/{id}",
        },
        Operation {
            name: "events send",
            method: Method::POST,
            path: "events/send",
        },
        Operation {
            name: "automations create",
            method: Method::POST,
            path: "automations",
        },
        Operation {
            name: "automations update",
            method: Method::PATCH,
            path: "automations/{id}",
        },
        Operation {
            name: "automations stop",
            method: Method::POST,
            path: "automations/{id}/stop",
        },
        Operation {
            name: "automations remove",
            method: Method::DELETE,
            path: "automations/{id}",
        },
        Operation {
            name: "oauth-grants revoke",
            method: Method::DELETE,
            path: "oauth/grants/{id}",
        },
        Operation {
            name: "suppressions add",
            method: Method::POST,
            path: "suppressions",
        },
        Operation {
            name: "suppressions remove",
            method: Method::DELETE,
            path: "suppressions/{id}",
        },
        Operation {
            name: "suppressions batch add",
            method: Method::POST,
            path: "suppressions/batch/add",
        },
        Operation {
            name: "suppressions batch remove",
            method: Method::POST,
            path: "suppressions/batch/remove",
        },
    ]
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn operation_names_are_unique_and_tier_is_correct() {
        let entries = operations();
        let names: std::collections::BTreeSet<_> = entries.iter().map(|op| op.name).collect();
        assert_eq!(names.len(), entries.len());
        assert_eq!(entries.len(), 55);
        assert!(entries.iter().all(|op| op.method != Method::GET));
    }
}

/// Retain a provider JSON response without normalizing its representation.
pub fn raw_response(
    body: &str,
) -> Result<noko_plugin_resend_model::RawResponse, serde_json::Error> {
    serde_json::from_str(body)
}

/// Validate the original JSON body for writer payloads before credentials or transport.
pub fn validate_payload(operation: &str, body: &str) -> Result<(), &'static str> {
    use noko_plugin_resend_model::{
        Automation, BatchSend, Broadcast, Contact, ContactProperty, SendEmail,
    };
    match operation {
        "emails send" => {
            let email: SendEmail = serde_json::from_str(body).map_err(|_| "invalid email input")?;
            validate_typed_email(&email)
        }
        "emails batch" => {
            let emails: BatchSend =
                serde_json::from_str(body).map_err(|_| "invalid batch input")?;
            if emails.is_empty() || emails.len() > 100 {
                return Err("batch must contain 1 to 100 messages");
            }
            for email in &emails {
                validate_typed_email(email)?;
            }
            Ok(())
        }
        "broadcasts create" | "broadcasts update" | "broadcasts send" => {
            serde_json::from_str::<Broadcast>(body).map_err(|_| "invalid broadcast input")?;
            Ok(())
        }
        "contacts create" | "contacts update" => {
            serde_json::from_str::<Contact>(body).map_err(|_| "invalid contact input")?;
            Ok(())
        }
        "contact-properties create" | "contact-properties update" => {
            serde_json::from_str::<ContactProperty>(body)
                .map_err(|_| "invalid contact property input")?;
            Ok(())
        }
        "automations create" | "automations update" => {
            serde_json::from_str::<Automation>(body).map_err(|_| "invalid automation input")?;
            Ok(())
        }
        _ => Ok(()),
    }
}

fn validate_typed_email(email: &noko_plugin_resend_model::SendEmail) -> Result<(), &'static str> {
    use noko_plugin_resend_model::Recipients;
    fn addresses(recipients: &Recipients) -> &[String] {
        match recipients {
            Recipients::One(value) => std::slice::from_ref(value),
            Recipients::Many(values) => values,
        }
    }
    if email.from.trim().is_empty() {
        return Err("from is required");
    }
    let has_template = email.extra.get("template").is_some_and(|v| !v.is_null());
    if !has_template && email.subject.as_deref().is_none_or(|s| s.trim().is_empty()) {
        return Err("subject is required");
    }
    let to = addresses(&email.to);
    if to.is_empty() || to.iter().any(|s| s.trim().is_empty()) {
        return Err("to is required");
    }
    if to.len() > 50 {
        return Err("at most 50 recipients are allowed");
    }
    if email.from.contains(['\r', '\n'])
        || email
            .subject
            .as_deref()
            .is_some_and(|s| s.contains(['\r', '\n']))
    {
        return Err("header fields must not contain CR or LF");
    }
    if email.from.len() > 254 {
        return Err("address is too long");
    }
    for address in std::iter::once(&email.to)
        .chain(email.cc.iter())
        .chain(email.bcc.iter())
        .chain(email.reply_to.iter())
        .flat_map(addresses)
    {
        if address.contains(['\r', '\n']) {
            return Err("header fields must not contain CR or LF");
        }
        if address.len() > 254 {
            return Err("address is too long");
        }
    }
    if email.html.is_none() && email.text.is_none() && !has_template {
        return Err("html or text is required");
    }
    Ok(())
}

/// Validate a send request locally before using an idempotency key.
pub fn validate_email(value: &serde_json::Value) -> Result<(), &'static str> {
    validate_payload("emails send", &value.to_string())
}

/// Validate all messages in a batch, which must contain 1 to 100 messages.
pub fn validate_batch(value: &serde_json::Value) -> Result<(), &'static str> {
    validate_payload("emails batch", &value.to_string())
}

/// Build the file part of a multipart CSV import without altering file bytes.
pub fn multipart_csv(filename: &str, csv: &[u8], boundary: &str) -> Result<Vec<u8>, &'static str> {
    multipart_csv_with_fields(filename, csv, boundary, &[])
}

/// Build a CSV import with provider-supported metadata fields.
pub fn multipart_csv_with_fields(
    filename: &str,
    csv: &[u8],
    boundary: &str,
    fields: &[(&str, &str)],
) -> Result<Vec<u8>, &'static str> {
    if csv.is_empty() {
        return Err("file is required");
    }
    if filename.is_empty()
        || filename
            .chars()
            .any(|c| c.is_control() || c == '"' || c == '\\')
    {
        return Err("invalid filename");
    }
    if boundary.is_empty()
        || boundary.len() > 70
        || !boundary
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
    {
        return Err("invalid boundary");
    }
    if csv
        .windows(boundary.len())
        .any(|part| part == boundary.as_bytes())
    {
        return Err("boundary appears in file");
    }
    let mut body = Vec::new();
    for (name, value) in fields {
        if !matches!(*name, "column_map" | "on_conflict" | "segments" | "topics")
            || value.contains(boundary)
        {
            return Err("invalid multipart field");
        }
        body.extend_from_slice(
            format!(
                "--{boundary}\r\nContent-Disposition: form-data; name=\"{name}\"\r\n\r\n{value}\r\n"
            )
            .as_bytes(),
        );
    }
    body.extend_from_slice(format!("--{boundary}\r\nContent-Disposition: form-data; name=\"file\"; filename=\"{filename}\"\r\nContent-Type: text/csv\r\n\r\n").as_bytes());
    body.extend_from_slice(csv);
    body.extend_from_slice(format!("\r\n--{boundary}--\r\n").as_bytes());
    Ok(body)
}

#[cfg(test)]
mod validation_tests {
    use super::*;
    #[test]
    fn checks_send_batch_and_csv() {
        let email = serde_json::json!({"from":"sender@example.com","to":["a@example.com"],"subject":"hi","text":"body"});
        assert!(validate_email(&email).is_ok());
        assert!(validate_batch(&serde_json::json!([email])).is_ok());
        assert!(validate_batch(&serde_json::json!([])).is_err());
        for bad in [
            serde_json::json!({"from":"a@example.com\r\nBcc: x@example.com","to":["b@example.com"],"subject":"s","text":"t"}),
            serde_json::json!({"from":"a@example.com","to":["b@example.com\n"],"subject":"s","text":"t"}),
            serde_json::json!({"from":"a@example.com","to":["b@example.com"],"subject":"s\r\nX: y","text":"t"}),
            serde_json::json!({"from":"a@example.com","to":[format!("{}@example.com", "a".repeat(250))],"subject":"s","text":"t"}),
        ] {
            assert!(validate_email(&bad).is_err(), "{bad}");
        }
        let body =
            multipart_csv("contacts.csv", b"email\r\na@example.com\r\n", "boundary123").unwrap();
        let expected = b"a@example.com\r\n\r\n--boundary123--\r\n";
        assert!(body.windows(expected.len()).any(|w| w == expected));
        assert!(multipart_csv("x\".csv", b"x", "boundary123").is_err());
    }
}

#[cfg(test)]
mod parity_tests {
    use super::*;
    #[test]
    fn nested_and_alias_routes_match_provider_and_cli_flags() {
        let entries = operations();
        for (name, method, path) in [
            ("templates publish", Method::POST, "templates/{id}/publish"),
            ("events update", Method::PATCH, "events/{id}"),
            ("suppressions remove", Method::DELETE, "suppressions/{id}"),
            (
                "contacts segments add",
                Method::POST,
                "contacts/{contact-id}/segments/{segment-id}",
            ),
        ] {
            let op = entries.iter().find(|op| op.name == name).unwrap();
            assert_eq!((&op.method, op.path), (&method, path));
        }
    }
    #[test]
    fn rejects_invalid_recipients_and_oversize_batches() {
        let invalid =
            serde_json::json!({"from":"sender", "to":["valid", 42], "subject":"s", "text":"body"});
        assert!(validate_email(&invalid).is_err());
        assert!(validate_batch(&serde_json::Value::Array(vec![invalid; 101])).is_err());
    }
}
