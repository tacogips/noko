//! Scrub invocation credentials before exposing provider output.
use zeroize::Zeroizing;

#[derive(Default)]
pub struct Redactor {
    secrets: Vec<Zeroizing<String>>,
}
impl Redactor {
    pub fn add(&mut self, secret: String) {
        if !secret.is_empty() {
            self.secrets.push(Zeroizing::new(secret));
        }
    }
    #[must_use]
    pub fn scrub(&self, input: &str) -> String {
        let mut output = input.to_owned();
        for secret in &self.secrets {
            let encoded: String = form_urlencoded::byte_serialize(secret.as_bytes()).collect();
            let form = encoded.replace('+', "%20");
            let lower_encoded = lower_escapes(&encoded);
            let lower_form = lower_escapes(&form);
            for value in [
                secret.as_str(),
                encoded.as_str(),
                form.as_str(),
                lower_encoded.as_str(),
                lower_form.as_str(),
            ] {
                if !value.is_empty() {
                    output = output.replace(value, "[REDACTED]");
                }
            }
        }
        output
    }
}
fn lower_escapes(input: &str) -> String {
    let mut result = String::with_capacity(input.len());
    let mut chars = input.chars();
    while let Some(ch) = chars.next() {
        result.push(ch);
        if ch == '%' {
            if let Some(high) = chars.next() {
                result.push(high.to_ascii_lowercase());
            }
            if let Some(low) = chars.next() {
                result.push(low.to_ascii_lowercase());
            }
        }
    }
    result
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn scrubs_both_url_encodings_and_raw() {
        let mut redactor = Redactor::default();
        redactor.add("a+b c".into());
        assert_eq!(
            redactor.scrub("a+b c a%2Bb%20c a%2Bb+c a%2bb%20c"),
            "[REDACTED] [REDACTED] [REDACTED] [REDACTED]"
        );
    }
}
