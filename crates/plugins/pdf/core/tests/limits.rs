use noko_plugin_pdf_core::{error::ErrorKind, limits::Limits};

#[test]
fn defaults_and_camel_case_are_stable() {
    let limits = Limits::default();
    assert_eq!(limits.max_input_bytes, 128 * 1024 * 1024);
    assert_eq!(limits.max_objects, 500_000);
    assert_eq!(limits.max_pages, 10_000);
    assert_eq!(limits.max_stream_bytes, 64 * 1024 * 1024);
    assert_eq!(limits.max_total_decompressed_bytes, 512 * 1024 * 1024);
    assert_eq!(limits.max_output_bytes, 512 * 1024 * 1024);
    assert_eq!(limits.max_text_bytes, 16 * 1024 * 1024);
    assert_eq!(limits.max_extracted_files, 1000);
    assert_eq!(limits.max_merge_inputs, 64);
    assert_eq!(limits.timeout_ms, 30_000);
    limits.validate().expect("defaults are valid");
    let json = serde_json::to_value(limits).expect("serialize limits");
    assert_eq!(json["maxInputBytes"], 128 * 1024 * 1024);
    assert_eq!(json["timeoutMs"], 30_000);
}

#[test]
fn rejects_zero_and_above_cap_for_every_field() {
    macro_rules! check {
        ($field:ident, $cap:expr) => {{
            let mut l = Limits::default();
            l.$field = 0;
            assert_eq!(
                l.validate().expect_err("zero rejected").kind,
                ErrorKind::Usage
            );
            l.$field = $cap;
            l.validate().expect("cap accepted");
            l.$field = $cap + 1;
            assert_eq!(
                l.validate().expect_err("above cap rejected").kind,
                ErrorKind::Usage
            );
        }};
    }
    check!(max_input_bytes, 1024 * 1024 * 1024);
    check!(max_objects, 5_000_000);
    check!(max_pages, 100_000);
    check!(max_stream_bytes, 1024 * 1024 * 1024);
    check!(max_total_decompressed_bytes, 4 * 1024 * 1024 * 1024);
    check!(max_output_bytes, 4 * 1024 * 1024 * 1024);
    check!(max_text_bytes, 16 * 1024 * 1024);
    check!(max_extracted_files, 1000);
    check!(max_merge_inputs, 64);
    check!(timeout_ms, 600_000);
}
#[test]
fn rejects_unknown_limit_fields() {
    assert!(
        serde_json::from_str::<noko_plugin_pdf_core::limits::Limits>(r#"{"maxPage": 10}"#).is_err()
    );
}
