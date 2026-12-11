use crate::{MailboxUrlParser, enabled, mailbox_specifier, parse_mime};
use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
use noko_plugin_apple_config::AppleConfig;
use noko_plugin_apple_core::{AppleError, ErrorCode};
use noko_plugin_apple_osa::{OsaRunner, classify_osa_error};
use serde::{Deserialize, Serialize, de::DeserializeOwned};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MailAccount {
    pub id: String,
    pub name: String,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Mailbox {
    pub id: String,
    pub name: String,
    pub account: String,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MailMessage {
    pub id: String,
    pub subject: String,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MailMessageDetail {
    pub id: String,
    pub subject: String,
    pub body: String,
}
#[derive(Deserialize)]
struct RawMessage {
    id: String,
    subject: String,
    source: String,
}
#[derive(Debug, Serialize)]
pub struct MessagePage {
    pub items: Vec<MailMessage>,
    pub next_cursor: Option<String>,
}

fn message_body(part: &crate::MimePart) -> Option<(u8, String)> {
    if part
        .headers
        .get("content-disposition")
        .is_some_and(|value| {
            value
                .split(';')
                .next()
                .unwrap_or("")
                .trim()
                .eq_ignore_ascii_case("attachment")
        })
    {
        return None;
    }
    let content_type = part
        .headers
        .get("content-type")
        .map_or("text/plain", String::as_str);
    let media_type = content_type
        .split(';')
        .next()
        .unwrap_or("")
        .trim()
        .to_ascii_lowercase();
    if media_type.starts_with("multipart/") {
        let children = part.parts.iter().filter_map(message_body);
        if media_type == "multipart/alternative" {
            children.min_by_key(|(priority, _)| *priority)
        } else {
            let bodies: Vec<_> = children.collect();
            let priority = bodies.iter().map(|(priority, _)| *priority).min()?;
            Some((
                priority,
                bodies
                    .into_iter()
                    .map(|(_, text)| text)
                    .collect::<Vec<_>>()
                    .join("\n"),
            ))
        }
    } else if media_type.starts_with("text/") {
        let priority = match media_type.as_str() {
            "text/plain" => 0,
            "text/html" => 1,
            _ => 2,
        };
        Some((priority, part.text.clone()))
    } else {
        None
    }
}

/// Read Mail through the caller-supplied automation backend.
pub struct MailReader<'a, R: OsaRunner + ?Sized> {
    pub config: &'a AppleConfig,
    pub runner: &'a R,
}
impl<R: OsaRunner + ?Sized> MailReader<'_, R> {
    async fn run<T: DeserializeOwned>(&self, script: &str) -> Result<T, AppleError> {
        enabled(self.config)?;
        let text = self.runner.run(script).await.map_err(|e| {
            let (_, code) = classify_osa_error(&e, false);
            AppleError::coded(code, "Mail automation failed")
        })?;
        serde_json::from_str(&text)
            .map_err(|_| AppleError::coded(ErrorCode::NativeFailure, "Invalid Mail response"))
    }
    pub async fn accounts(&self) -> Result<Vec<MailAccount>, AppleError> {
        self.run("// mailAccounts\nconst app = Application('Mail'); JSON.stringify(app.accounts().map(a => ({id: String(a.id()), name: a.name()})))").await
    }
    pub async fn mailboxes(&self, account: Option<&str>) -> Result<Vec<Mailbox>, AppleError> {
        let account = serde_json::to_string(&account)
            .map_err(|_| AppleError::coded(ErrorCode::InvalidArgument, "Invalid account"))?;
        self.run(&format!(r#"// mailboxes
const app = Application('Mail'); const selected = {account};
function collect(boxes, prefix, account, scheme) {{
  return boxes.flatMap(m => {{
    const path = prefix.concat([m.name()]);
    const encodeSegment = value => value === '.' || value === '..' ? value.replace(/\./g, '%2E') : encodeURIComponent(value);
    const id = scheme + '://' + (scheme === 'local' ? '' : encodeURIComponent(account)) + '/' + path.map(encodeSegment).join('/');
    return [{{id, name: m.name(), account}}, ...collect(m.mailboxes(), path, account, scheme)];
  }});
}}
const accounts = app.accounts().filter(a => selected === null || String(a.id()) === selected);
let result = accounts.flatMap(a => {{
  const kind = String(a.accountType()).toLowerCase();
  return collect(a.mailboxes(), [], String(a.id()), kind.includes('exchange') || kind.includes('ews') ? 'ews' : 'imap');
}});
if (selected === null || selected === '') result = result.concat(collect(app.mailboxes(), [], '', 'local'));
JSON.stringify(result)"#)).await
    }
    pub async fn messages(
        &self,
        mailbox: &str,
        first: usize,
        after: Option<&str>,
    ) -> Result<MessagePage, AppleError> {
        enabled(self.config)?;
        let offset = after
            .map(|s| {
                let invalid = || AppleError::coded(ErrorCode::InvalidArgument, "Invalid cursor");
                let bytes = URL_SAFE_NO_PAD.decode(s).map_err(|_| invalid())?;
                let decoded = std::str::from_utf8(&bytes).map_err(|_| invalid())?;
                let (scope, offset) = decoded.rsplit_once(':').ok_or_else(invalid)?;
                if scope != mailbox {
                    return Err(invalid());
                }
                offset.parse::<usize>().map_err(|_| invalid())
            })
            .transpose()?
            .unwrap_or(0);
        let source = mailbox_specifier(&MailboxUrlParser::parse(mailbox)?)?;
        let limit = first.min(self.config.limits.max_items as usize);
        if limit == 0 {
            return Err(AppleError::coded(
                ErrorCode::InvalidArgument,
                "Invalid page limit",
            ));
        }
        let end = offset
            .checked_add(limit)
            .and_then(|n| n.checked_add(1))
            .ok_or_else(|| AppleError::coded(ErrorCode::InvalidArgument, "Invalid page limit"))?;
        let mut items: Vec<MailMessage> = self.run(&format!("// mailMessages\nconst app = Application('Mail'); JSON.stringify({source}.messages().slice({offset}, {end}).map(m => ({{id: String(m.id()), subject: m.subject()}})))")).await?;
        let next_cursor = if items.len() > limit && limit > 0 {
            items.truncate(limit);
            Some(URL_SAFE_NO_PAD.encode(format!("{mailbox}:{}", offset + limit)))
        } else {
            None
        };
        Ok(MessagePage { items, next_cursor })
    }
    pub async fn message(&self, id: &str) -> Result<MailMessageDetail, AppleError> {
        let id = serde_json::to_string(id).map_err(|_| {
            AppleError::coded(ErrorCode::InvalidArgument, "Invalid message identifier")
        })?;
        let raw: Option<RawMessage> = self.run(&format!(r#"// mailMessage
const app = Application('Mail'); const id = {id}; let found = null;
function search(boxes) {{
  for (const b of boxes) {{
    for (const m of b.messages()) {{
      if (String(m.id()) === id) return {{id: String(m.id()), subject: m.subject(), source: m.source()}};
    }}
    const nested = search(b.mailboxes()); if (nested) return nested;
  }}
  return null;
}}
for (const a of app.accounts()) {{ found = search(a.mailboxes()); if (found) break; }}
if (!found) found = search(app.mailboxes());
JSON.stringify(found)"#)).await?;
        let raw =
            raw.ok_or_else(|| AppleError::coded(ErrorCode::NotFound, "Mail message not found"))?;
        if raw.source.len() as u64 > self.config.limits.max_attachment_bytes {
            return Err(AppleError::coded(
                ErrorCode::FileTooLarge,
                "Message exceeds the configured limit",
            ));
        }
        let mime = parse_mime(raw.source.as_bytes())?;
        Ok(MailMessageDetail {
            id: raw.id,
            subject: raw.subject,
            body: message_body(&mime)
                .map(|(_, text)| text)
                .unwrap_or_default(),
        })
    }
}
