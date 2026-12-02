/// Whether a name can be supplied as a plugin environment grant.
#[must_use]
pub fn granted_environment_name_allowed(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 64
        && name.as_bytes()[0].is_ascii_uppercase()
        && name
            .bytes()
            .all(|b| b.is_ascii_uppercase() || b.is_ascii_digit() || b == b'_')
        && !["PATH", "HOME", "TMPDIR", "TMP", "TEMP"].contains(&name)
        && !["NOKO_", "LD_", "DYLD_", "RIELA_", "VEMNA_"]
            .iter()
            .any(|prefix| name.starts_with(prefix))
}

#[cfg(test)]
mod tests {
    use super::granted_environment_name_allowed as allowed;

    #[test]
    fn full_grant_name_conformance() {
        for name in ["A", "A1_", "WEBHOOKY_API_KEY", &"A".repeat(64)] {
            assert!(allowed(name), "{name}");
        }
        for name in [
            "",
            "a",
            "_A",
            "1A",
            "A-b",
            "A.B",
            "PATH",
            "HOME",
            "TMPDIR",
            "TMP",
            "TEMP",
            "NOKO_X",
            "LD_X",
            "DYLD_X",
            "RIELA_X",
            "VEMNA_X",
            &"A".repeat(65),
        ] {
            assert!(!allowed(name), "{name}");
        }
    }
}
