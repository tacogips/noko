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
    pub fn scrub(&self, input: &str) -> Result<String, noko_redact::RedactionFailure> {
        let mut redactor = noko_redact::Redactor::with_min_secret_len(1);
        for secret in &self.secrets {
            redactor.register_exact_secret(secret.as_str());
        }
        redactor.scrub_response(input)
    }

    pub fn scrub_json(&self, input: &str) -> Result<String, noko_redact::RedactionFailure> {
        let mut redactor = noko_redact::Redactor::with_min_secret_len(1);
        for secret in &self.secrets {
            redactor.register_exact_secret(secret.as_str());
        }
        redactor.scrub_json_response(input)
    }
}
/// Scrub the final serialized response envelope with all invocation credentials.
pub fn scrub_envelope(
    value: &serde_json::Value,
    secrets: &[&str],
) -> Result<serde_json::Value, noko_redact::RedactionFailure> {
    let mut redactor = Redactor::default();
    for secret in secrets {
        redactor.add((*secret).to_owned());
    }
    let mut value = value.clone();
    value.sort_all_objects();
    let clean = redactor.scrub_json(&value.to_string())?;
    serde_json::from_str(&clean).map_err(|_| noko_redact::RedactionFailure)
}

#[cfg(test)]
mod tests {
    use super::*;
    proptest::proptest! {
        #[test]
        fn generated_overlap_adjacency_repetition_and_scalar_secrets(part in "[qxyz]{2,8}") {
            let secret = format!("q{part}q");
            let overlap = secret[1..].to_owned();
            let input = format!("prefix:{secret}{secret}{overlap}:suffix");
            let mut redactor = Redactor::default();
            redactor.add(secret.clone());
            redactor.add(overlap.clone());
            let output = redactor.scrub(&input).expect("safe response");
            proptest::prop_assert!(!output.contains(&secret));
            proptest::prop_assert!(!output.contains(&overlap));
            for scalar in ["null", "0", "1"] {
                let mut scalar_redactor = Redactor::default();
                scalar_redactor.add(scalar.into());
                let result = scalar_redactor.scrub(&format!("prefix:{scalar}{scalar}:suffix")).expect("safe scalar response");
                proptest::prop_assert!(!result.contains(scalar));
            }
        }
        #[test]
        fn repeated_secrets_are_removed(secret in "[a-z]{3,12}", separator in "[-_]{0,3}") {
            let input = format!("prefix:{secret}{separator}{secret}:suffix");
            let mut redactor = Redactor::default();
            redactor.add(secret.clone());
            let output = redactor.scrub(&input).expect("safe replacement");
            proptest::prop_assert!(!output.contains(&secret));
        }
    }
    #[test]
    fn final_envelope_is_scrubbed_and_marker_collisions_fail_closed() {
        let value = serde_json::json!({"data": {}, "request_id": "fixture"});
        let clean = scrub_envelope(&value, &["fixture"]).unwrap();
        assert!(!clean.to_string().contains("fixture"));
        assert!(scrub_envelope(&value, &["R", "fixture"]).is_err());
    }
    #[test]
    fn scalar_and_marker_secrets_fail_closed_or_are_removed() {
        for secret in ["null", "0", "1"] {
            let mut redactor = Redactor::default();
            redactor.add(secret.into());
            let result = redactor
                .scrub(&format!("before:{secret}{secret}:after"))
                .unwrap();
            assert!(!result.contains(secret));
        }
    }
    #[test]
    fn overlapping_secrets_and_marker_never_survive() {
        let mut redactor = Redactor::default();
        redactor.add("a[REDACTED]c".into());
        redactor.add("b".into());
        let output = redactor.scrub("abc secret").unwrap();
        assert!(!output.contains("a[REDACTED]c"));
        assert!(!output.contains('b'));
        let mut unsafe_redactor = Redactor::default();
        unsafe_redactor.add("REDACTED".into());
        unsafe_redactor.add("secret".into());
        assert!(unsafe_redactor.scrub("abc secret").is_err());
    }
    #[test]
    fn scrubs_both_url_encodings_and_raw() {
        let mut redactor = Redactor::default();
        redactor.add("a+b c".into());
        assert_eq!(
            redactor.scrub("a+b c a%2Bb%20c a%2Bb+c a%2bb%20c").unwrap(),
            "[REDACTED] [REDACTED] [REDACTED] [REDACTED]"
        );
    }
}
