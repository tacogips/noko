use proptest::prelude::*;

use super::*;

/// The straightforward per-byte reservation that `redact_bytes` must match.
fn reference(redactor: &Redactor, input: &[u8]) -> Vec<u8> {
    let mut occupied = vec![false; input.len()];
    let mut lengths = vec![0; input.len()];
    for secret in &redactor.secrets {
        let needle = secret.as_str().as_bytes();
        for (start, window) in input.windows(needle.len()).enumerate() {
            let end = start + needle.len();
            if window == needle && !occupied[start..end].contains(&true) {
                occupied[start..end].fill(true);
                lengths[start] = needle.len();
            }
        }
    }
    let mut output = Vec::new();
    let mut pos = 0;
    while pos < input.len() {
        if lengths[pos] == 0 {
            output.push(input[pos]);
            pos += 1;
        } else {
            output.extend_from_slice(REDACTED_MARKER.as_bytes());
            pos += lengths[pos];
        }
    }
    output
}

#[test]
fn reserved_ranges_are_sparse_disjoint_and_ordered() {
    let mut redactor = Redactor::with_min_secret_len(2);
    redactor.register_secret("abc");
    redactor.register_secret("cd");
    redactor.register_secret("aa");
    let input = b"aaaaa abcd cdabc zzzzzzzz";
    assert_eq!(
        redactor.reserve_matches(input),
        [(0, 2), (2, 4), (6, 9), (11, 13), (13, 16)]
    );
    assert!(redactor.reserve_matches(&[b'z'; 4096]).is_empty());
}

proptest! {
    #[test]
    fn sparse_reservation_matches_the_reference(
        secrets in proptest::collection::vec("[ab]{1,6}", 0..6),
        input in "[abc]{0,120}",
    ) {
        let mut redactor = Redactor::with_min_secret_len(1);
        redactor.register_env_values(secrets);
        prop_assert_eq!(
            redactor.redact_bytes(input.as_bytes()),
            reference(&redactor, input.as_bytes())
        );
    }
}
