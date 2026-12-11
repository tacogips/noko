use noko_plugin_pdf_core::{ErrorKind, Limits, load::load_document, synth};
use noko_plugin_pdf_write::{delete_pages, extract_pages, merge, reorder};
fn load() -> noko_plugin_pdf_core::load::LoadedDocument {
    load_document(&synth::simple(2, "test"), &Limits::default(), None, false).unwrap()
}
#[test]
fn limits_and_invalid_selections() {
    let limits = Limits {
        max_pages: 3,
        ..Limits::default()
    };
    assert_eq!(
        merge(vec![load(), load()], &limits).unwrap_err().kind,
        ErrorKind::LimitExceeded
    );
    let limits = Limits {
        max_output_bytes: 10,
        ..Limits::default()
    };
    assert_eq!(
        extract_pages(load(), &[1], &limits).unwrap_err().kind,
        ErrorKind::LimitExceeded
    );
    let limits = Limits::default();
    assert_eq!(
        reorder(load(), &[1, 1], &limits).unwrap_err().kind,
        ErrorKind::Usage
    );
    assert_eq!(
        delete_pages(load(), &[1, 2], &limits).unwrap_err().kind,
        ErrorKind::Usage
    );
}
