//! Bounded normalized output, with no raw vendor-controlled envelope.
use super::{AuthorizedGrant, SdkWorkerKind};
use noko_redact::Redactor;
use noko_session::AdapterError;
use serde_json::{Value, json};

fn invalid() -> AdapterError {
    AdapterError("invalid SDK worker output".into())
}

/// Accumulate a response without ever accepting bytes past the host cap.
pub struct TextAccumulator {
    text: String,
    limit: usize,
    overflowed: bool,
}
impl TextAccumulator {
    pub fn new(limit: usize) -> Self {
        Self {
            text: String::new(),
            limit,
            overflowed: false,
        }
    }
    pub fn push(&mut self, chunk: &str) -> Result<(), AdapterError> {
        if self
            .text
            .len()
            .checked_add(chunk.len())
            .is_none_or(|n| n > self.limit)
        {
            self.overflowed = true;
            return Err(invalid());
        }
        self.text.push_str(chunk);
        Ok(())
    }
    /// Builds metadata from the trusted kind and authorized model only.
    pub fn finish(
        self,
        kind: SdkWorkerKind,
        model: &str,
        authorized: &AuthorizedGrant<'_>,
        session_redactor: &Redactor,
    ) -> Result<Value, AdapterError> {
        let grant = authorized.0;
        if self.overflowed
            || kind != grant.kind
            || (kind == SdkWorkerKind::Cursor && !model.is_empty())
            || (kind != SdkWorkerKind::Cursor && !grant.models.contains(model))
            || self.text.len() > grant.max_output_bytes
        {
            return Err(invalid());
        }
        let mut redactor = session_redactor.clone();
        redactor.register_secret(grant.credential.expose_secret());
        // The session redactor may have a minimum length greater than one.
        let mut credential_redactor = Redactor::with_min_secret_len(1);
        credential_redactor.register_secret(grant.credential.expose_secret());
        let text = credential_redactor.redact_str(&redactor.redact_str(self.text.trim()));
        if text.is_empty() || text.len() > grant.max_output_bytes {
            return Err(invalid());
        }
        if credential_redactor.redact_str(&redactor.redact_str(model)) != model {
            return Err(invalid());
        }
        let mut result = json!({"status":"ok", "addon":kind.id(), "executionBackend":kind.backend(), "provider":kind.provider(), "text":text, "replyText":text, "liveExecution":true});
        if kind != SdkWorkerKind::Cursor {
            result["model"] = json!(model);
        }
        let encoded = serde_json::to_string(&result).map_err(|_| invalid())?;
        if encoded.len() > grant.max_output_bytes
            || credential_redactor.redact_str(&redactor.redact_str(&encoded)) != encoded
        {
            return Err(invalid());
        }
        Ok(result)
    }
}
