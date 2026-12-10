use noko_plugin_pdf_core::{ErrorKind, Limits, load::load_document, synth};
use noko_plugin_pdf_write::{Algorithm, EncryptRequest, decrypt, encrypt};
#[test]
fn encrypt_roundtrip() {
    let limits = Limits::default();
    let source = synth::simple(1, "secret text");
    for algorithm in [Algorithm::Aes256, Algorithm::Aes128, Algorithm::Rc4_128] {
        let input = load_document(&source, &limits, None, false).unwrap();
        let bytes = encrypt(
            input,
            EncryptRequest {
                algorithm,
                user_password: "secret-password".into(),
                owner_password: None,
                allow_legacy_rc4: true,
            },
            &limits,
        )
        .unwrap();
        assert_eq!(
            load_document(&bytes, &limits, None, false)
                .unwrap_err()
                .kind,
            ErrorKind::PasswordRequired
        );
        let wrong = load_document(&bytes, &limits, Some("wrong-password"), false).unwrap_err();
        assert_eq!(wrong.kind, ErrorKind::WrongPassword);
        assert!(!wrong.to_string().contains("wrong-password"));
        let loaded = load_document(&bytes, &limits, Some("secret-password"), false).unwrap();
        let clear = decrypt(loaded, &limits).unwrap();
        let loaded = load_document(&clear, &limits, None, false).unwrap();
        assert!(!loaded.encrypted);
        let mut budget = noko_plugin_pdf_core::load::Budget::new(&limits);
        let report =
            noko_plugin_pdf_read::extract_text(&loaded, &[1], &limits, &mut budget).unwrap();
        assert!(report.pages[0].text.contains("secret text"));
    }
    let doc = load_document(&source, &limits, None, false).unwrap();
    let err = encrypt(
        doc,
        EncryptRequest {
            algorithm: Algorithm::Rc4_128,
            user_password: "secret-password".into(),
            owner_password: None,
            allow_legacy_rc4: false,
        },
        &limits,
    )
    .unwrap_err();
    assert_eq!(err.kind, ErrorKind::Unsupported);
    assert!(!err.to_string().contains("secret-password"));
}

#[test]
fn decrypt_synthetic_fixture() {
    let limits = Limits::default();
    let input = synth::encrypted_aes256("fixture-password");
    let loaded = load_document(&input, &limits, Some("fixture-password"), false).unwrap();
    let output = decrypt(loaded, &limits).unwrap();
    assert!(
        !load_document(&output, &limits, None, false)
            .unwrap()
            .encrypted
    );
}
