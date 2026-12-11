use noko_plugin_anydoc_core::{Engine, Format};
use noko_plugin_anydoc_native::NativeEngine;

#[test]
fn skips_destinations_and_decodes_text_escapes() {
    let input = include_bytes!("fixtures/synthetic-unicode.rtf");
    assert_eq!(
        NativeEngine.convert(input, Format::Rtf),
        Ok("Café and ☃ é end\nSecond line".into())
    );
}
