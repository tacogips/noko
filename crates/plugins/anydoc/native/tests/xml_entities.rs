use noko_plugin_anydoc_core::{Engine, Format};
use noko_plugin_anydoc_native::NativeEngine;

#[test]
fn epub_decodes_numeric_entities_once() {
    let data = include_bytes!("fixtures/synthetic-entities.epub");
    assert_eq!(
        NativeEngine.convert(data, Format::Epub),
        Ok("Decimal é hex 🚀 escaped &#38; &amp;".into())
    );
}
