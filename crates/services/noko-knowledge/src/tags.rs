use crate::{KnowledgeError, Result, TagClass};
pub(crate) fn validate(tags: &[(TagClass, String)]) -> Result<()> {
    for (class, _) in tags {
        if let TagClass::Custom(s) = class
            && (s.is_empty()
                || s.len() > 64
                || !s
                    .bytes()
                    .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-'))
        {
            return Err(KnowledgeError::Invalid("custom tag class"));
        }
    }
    Ok(())
}
