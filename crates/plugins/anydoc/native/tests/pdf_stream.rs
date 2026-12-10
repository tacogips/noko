use noko_plugin_anydoc_core::{Engine, Format};
use noko_plugin_anydoc_native::NativeEngine;

#[test]
fn pdf_skips_images_and_extracts_nested_flate_dictionary_and_tj() {
    let pdf = include_bytes!("fixtures/synthetic-pdf-image-nested.pdf");
    assert_eq!(NativeEngine.convert(pdf, Format::Pdf), Ok("Hello".into()));
}

#[test]
fn pdf_skips_compressed_binary_resources_and_xref_streams() {
    let pdf = include_bytes!("fixtures/synthetic-pdf-binary-streams.pdf");
    assert_eq!(
        NativeEngine.convert(pdf, Format::Pdf),
        Ok("Content only".into())
    );
}
