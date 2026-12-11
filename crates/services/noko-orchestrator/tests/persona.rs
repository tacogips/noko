use noko_orchestrator::persona::Persona;

#[test]
fn persona_defaults_and_unknown_fields_rejected() {
    let p: Persona = "".parse().unwrap();
    assert_eq!(p, Persona::default());
    assert!(p.auto_generate_readonly && p.auto_approve_registered_mutations && p.allow_generation);
    assert!(!p.auto_approve_archetype_mutations);
    assert_eq!(
        (
            p.context_window_tokens,
            p.router_timeout_s,
            p.max_concurrent_drones,
            p.wait_user_timeout_s
        ),
        (200_000, 120, 8, 86_400)
    );
    assert!("unknown = true".parse::<Persona>().is_err());
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("persona.toml");
    Persona::write_default(&path).unwrap();
    assert_eq!(Persona::load(&path).unwrap(), p);
    assert!(Persona::write_default(&path).is_err());
    #[cfg(unix)]
    {
        use std::os::unix::fs::{PermissionsExt, symlink};
        assert_eq!(
            std::fs::metadata(&path).unwrap().permissions().mode() & 0o777,
            0o600
        );
        let link = dir.path().join("link");
        symlink(&path, &link).unwrap();
        assert!(Persona::load(link).is_err());
    }
}

#[test]
fn persona_accepts_catalog_backends_and_rejects_unknown_names() {
    for vendor in ["opencode", "cursor", "cursor-agent", "unknown"] {
        assert!(
            format!("default_vendor = '{vendor}'")
                .parse::<Persona>()
                .is_err()
        );
    }
    for backend in noko_modelcatalog::ExecutionBackend::ALL {
        assert!(
            format!("default_vendor = '{}'", backend.id())
                .parse::<Persona>()
                .is_ok()
        );
    }
}

#[test]
fn persona_system_prompt_size_cap() {
    assert!(
        format!("system_prompt = '{}'", "x".repeat(8192))
            .parse::<Persona>()
            .is_ok()
    );
    assert!(
        format!("system_prompt = '{}'", "x".repeat(8193))
            .parse::<Persona>()
            .is_err()
    );
}

#[test]
fn persona_rejects_unsupported_escalation_channel() {
    assert!("escalation_channels = ['cli']".parse::<Persona>().is_ok());
    assert!(
        "escalation_channels = ['cli', 'email']"
            .parse::<Persona>()
            .is_err()
    );
}
