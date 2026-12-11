use serde_json::Value;

/// Parse Docker's security options strictly; malformed output is never treated as rootful.
pub(super) fn security_is_rootless(security: &[u8]) -> Option<bool> {
    let Value::Array(options) = serde_json::from_slice::<Value>(security).ok()? else {
        return None;
    };
    let mut rootless = false;
    for option in options {
        let option = option.as_str()?;
        rootless |= option.split(',').any(|field| field == "name=rootless");
    }
    Some(rootless)
}

/// Validate both daemon security options and the selected local context endpoint.
pub(super) fn detected(security: &[u8], context: &[u8], uid: u32) -> bool {
    let rootless = security_is_rootless(security) == Some(true);
    let Ok(Value::Array(contexts)) = serde_json::from_slice::<Value>(context) else {
        return false;
    };
    let expected = format!("unix:///run/user/{uid}/docker.sock");
    rootless
        && contexts.len() == 1
        && contexts[0]
            .pointer("/Endpoints/docker/Host")
            .and_then(Value::as_str)
            == Some(expected.as_str())
}

#[cfg(test)]
mod tests {
    use super::detected;

    #[test]
    fn rootless_requires_both_security_and_matching_context() {
        let security = br#"["name=seccomp,profile=default","name=rootless"]"#;
        let context = br#"[{"Endpoints":{"docker":{"Host":"unix:///run/user/1000/docker.sock"}}}]"#;
        assert!(detected(security, context, 1000));
        assert!(!detected(security, context, 1001));
        assert!(!detected(br#"["name=seccomp"]"#, context, 1000));
        assert!(!detected(security, b"{}", 1000));
        assert!(!detected(security, b"invalid json", 1000));
        assert!(!detected(security, br#"[{"Endpoints":{"docker":{"Host":"unix:///run/user/1000/docker.sock"}}},{"Endpoints":{"docker":{"Host":"unix:///run/user/1000/docker.sock"}}}]"#, 1000));
        assert!(!detected(br#"["name=rootless-extra"]"#, context, 1000));
        assert_eq!(super::security_is_rootless(b"invalid"), None);
        assert_eq!(
            super::security_is_rootless(br#"["name=rootless-extra"]"#),
            Some(false)
        );
    }
}
