#![forbid(unsafe_code)]

/// Access to production helpers for differential verification.
#[cfg(feature = "formal-hooks")]
pub mod formal_hooks;

use base64::{Engine as _, engine::general_purpose::STANDARD};

/// Maximum serialized message size (25 MiB).
pub const MAX_MESSAGE_BYTES: usize = 25 * 1024 * 1024;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Attachment {
    pub filename: String,
    pub content_type: String,
    pub bytes: Vec<u8>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OutboundMail {
    pub from: String,
    pub to: Vec<String>,
    pub cc: Vec<String>,
    pub subject: String,
    pub text: String,
    pub attachments: Vec<Attachment>,
    pub in_reply_to: Option<String>,
    pub references: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum MailError {
    #[error("invalid mail header")]
    InvalidHeader,
    #[error("a sender and at least one recipient are required")]
    MissingAddress,
    #[error("message exceeds the 25 MiB limit")]
    TooLarge,
}

fn valid_header(value: &str) -> bool {
    !value.chars().any(char::is_control)
}

fn validate_ascii(value: &str) -> Result<(), MailError> {
    if value.is_ascii() && valid_header(value) && !value.is_empty() {
        Ok(())
    } else {
        Err(MailError::InvalidHeader)
    }
}

/// Encode UTF-8 subject as independent RFC 2047 encoded words of at most 45 bytes.
fn encode_subject(value: &str) -> Result<String, MailError> {
    if !valid_header(value) {
        return Err(MailError::InvalidHeader);
    }
    if value.is_ascii() {
        return Ok(value.to_owned());
    }
    let mut words = Vec::new();
    let mut start = 0;
    while start < value.len() {
        let mut end = (start + 45).min(value.len());
        while !value.is_char_boundary(end) {
            end -= 1;
        }
        words.push(format!(
            "=?UTF-8?B?{}?=",
            STANDARD.encode(&value.as_bytes()[start..end])
        ));
        start = end;
    }
    Ok(words.join("\r\n "))
}

fn append_base64(out: &mut String, bytes: &[u8]) {
    let encoded = STANDARD.encode(bytes);
    for line in encoded.as_bytes().chunks(76) {
        // Base64 always consists of ASCII bytes.
        for &byte in line {
            out.push(char::from(byte));
        }
        out.push_str("\r\n");
    }
}

impl OutboundMail {
    /// Serialize the message with base64 body parts, rejecting unsafe headers.
    pub fn to_mime(&self) -> Result<Vec<u8>, MailError> {
        if self.from.is_empty() || self.to.is_empty() {
            return Err(MailError::MissingAddress);
        }
        validate_ascii(&self.from)?;
        for address in self.to.iter().chain(&self.cc) {
            validate_ascii(address)?;
        }
        for id in self.in_reply_to.iter().chain(&self.references) {
            validate_ascii(id)?;
        }
        // Avoid allocating an unbounded encoded payload before the final limit check.
        let raw_size = self
            .attachments
            .iter()
            .try_fold(self.text.len(), |size, item| {
                size.checked_add(item.bytes.len())
                    .ok_or(MailError::TooLarge)
            })?;
        if raw_size > MAX_MESSAGE_BYTES {
            return Err(MailError::TooLarge);
        }
        let mut out = format!("From: {}\r\nTo: {}\r\n", self.from, self.to.join(", "));
        if !self.cc.is_empty() {
            out.push_str(&format!("Cc: {}\r\n", self.cc.join(", ")));
        }
        out.push_str(&format!("Subject: {}\r\n", encode_subject(&self.subject)?));
        if let Some(id) = &self.in_reply_to {
            out.push_str(&format!("In-Reply-To: {id}\r\n"));
        }
        if !self.references.is_empty() {
            out.push_str(&format!("References: {}\r\n", self.references.join(" ")));
        }
        out.push_str("MIME-Version: 1.0\r\n");
        if self.attachments.is_empty() {
            out.push_str("Content-Type: text/plain; charset=UTF-8\r\nContent-Transfer-Encoding: base64\r\n\r\n");
            append_base64(&mut out, self.text.as_bytes());
        } else {
            let boundary = format!("noko-{}", uuid::Uuid::new_v4());
            out.push_str(&format!("Content-Type: multipart/mixed; boundary=\"{boundary}\"\r\n\r\n--{boundary}\r\nContent-Type: text/plain; charset=UTF-8\r\nContent-Transfer-Encoding: base64\r\n\r\n"));
            append_base64(&mut out, self.text.as_bytes());
            for attachment in &self.attachments {
                validate_ascii(&attachment.filename)?;
                validate_ascii(&attachment.content_type)?;
                if attachment.filename.contains(['"', '\\']) {
                    return Err(MailError::InvalidHeader);
                }
                out.push_str(&format!("--{boundary}\r\nContent-Type: {}\r\nContent-Disposition: attachment; filename=\"{}\"\r\nContent-Transfer-Encoding: base64\r\n\r\n", attachment.content_type, attachment.filename));
                append_base64(&mut out, &attachment.bytes);
            }
            out.push_str(&format!("--{boundary}--\r\n"));
        }
        if out.len() > MAX_MESSAGE_BYTES {
            return Err(MailError::TooLarge);
        }
        Ok(out.into_bytes())
    }
}

/// Plan reply headers while preserving the conversation reference chain.
pub fn reply_headers(
    subject: &str,
    message_id: &str,
    references: &[String],
) -> Result<(String, String, Vec<String>), MailError> {
    if !valid_header(subject) {
        return Err(MailError::InvalidHeader);
    }
    validate_ascii(message_id)?;
    for id in references {
        validate_ascii(id)?;
    }
    let subject = if subject
        .get(..3)
        .is_some_and(|s| s.eq_ignore_ascii_case("re:"))
    {
        subject.to_owned()
    } else {
        format!("Re: {subject}")
    };
    let mut chain = references.to_vec();
    if chain.last().is_none_or(|id| id != message_id) {
        chain.push(message_id.to_owned());
    }
    Ok((subject, message_id.to_owned(), chain))
}

/// Plan a forward subject without duplicating the prefix.
pub fn forward_subject(subject: &str) -> Result<String, MailError> {
    if !valid_header(subject) {
        return Err(MailError::InvalidHeader);
    }
    Ok(
        if subject
            .get(..4)
            .is_some_and(|s| s.eq_ignore_ascii_case("fwd:"))
        {
            subject.to_owned()
        } else {
            format!("Fwd: {subject}")
        },
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    fn mail() -> OutboundMail {
        OutboundMail {
            from: "sender@example.com".into(),
            to: vec!["reader@example.com".into()],
            cc: vec![],
            subject: "Hello".into(),
            text: "Hello world".into(),
            attachments: vec![],
            in_reply_to: None,
            references: vec![],
        }
    }

    #[test]
    fn mime_encodes_utf8_and_wraps_payload() {
        let mut message = mail();
        message.subject = "郵便".repeat(20);
        message.attachments.push(Attachment {
            filename: "note.txt".into(),
            content_type: "text/plain".into(),
            bytes: vec![42; 256],
        });
        let mime = String::from_utf8(message.to_mime().unwrap()).unwrap();
        assert!(mime.contains("=?UTF-8?B?"));
        assert!(mime.contains("Content-Disposition: attachment; filename=\"note.txt\""));
        assert!(
            mime.lines()
                .filter(|line| line
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b == b'+' || b == b'/' || b == b'='))
                .all(|line| line.len() <= 76)
        );
    }

    #[test]
    fn rejects_injection_and_oversize() {
        let mut message = mail();
        message.subject = "hello\r\nBcc: attacker".into();
        assert_eq!(message.to_mime(), Err(MailError::InvalidHeader));
        message.subject = "ok".into();
        message.text = "x".repeat(MAX_MESSAGE_BYTES);
        assert_eq!(message.to_mime(), Err(MailError::TooLarge));
    }

    #[test]
    fn reply_and_forward_preserve_existing_prefixes() {
        let (subject, reply, refs) =
            reply_headers("Re: subject", "<new>", &["<old>".into()]).unwrap();
        assert_eq!(subject, "Re: subject");
        assert_eq!(reply, "<new>");
        assert_eq!(refs, ["<old>", "<new>"]);
        assert_eq!(forward_subject("fWd: subject").unwrap(), "fWd: subject");
        assert!(reply_headers("ok", "<id>\r\nX: x", &[]).is_err());
    }
}
