use noko_telemetry::Propagation;

#[test]
fn traceparent_requires_exact_envelope_and_preserves_validation() {
    let valid = "00-0123456789abcdef0123456789abcdef-0123456789abcdef-01";
    assert!(Propagation::parse(valid, None, None).is_ok());
    assert!(Propagation::parse(&valid[..54], None, None).is_err());
    assert!(Propagation::parse(&format!("{valid}-extra"), None, None).is_err());
    assert!(Propagation::parse(&"-".repeat(100_000), None, None).is_err());
    for malformed in [
        "01-0123456789abcdef0123456789abcdef-0123456789abcdef-01",
        "00-00000000000000000000000000000000-0123456789abcdef-01",
        "00-0123456789abcdef0123456789abcdef-0000000000000000-01",
        "00-0123456789abcdef0123456789abcdeF-0123456789abcdef-01",
    ] {
        assert!(Propagation::parse(malformed, None, None).is_err());
    }
}
