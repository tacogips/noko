use std::{thread, time::Duration};

use noko_plugin_pdf_core::{
    error::ErrorKind,
    guard::run_guarded,
    limits::Limits,
    load::{Budget, decode_stream_limited, load_document, page_ids},
    synth,
};

fn checked_load(
    bytes: Vec<u8>,
    limits: Limits,
    password: Option<&'static str>,
    repair: bool,
) -> Result<(), ErrorKind> {
    run_guarded(&limits, move || {
        load_document(&bytes, &limits, password, repair).map(|_| ())
    })
    .map_err(|err| err.kind)
}

fn limits() -> Limits {
    Limits {
        timeout_ms: 5000,
        max_pages: 10,
        max_stream_bytes: 1024,
        ..Limits::default()
    }
}

#[test]
fn rejects_hostile_documents() {
    let l = limits();
    assert_eq!(
        checked_load(synth::pages_cycle(), l, None, false),
        Err(ErrorKind::InvalidPdf)
    );
    assert_eq!(
        checked_load(synth::deep_nesting(70), l, None, false),
        Err(ErrorKind::InvalidPdf)
    );
    assert_eq!(
        checked_load(synth::huge_declared_count(), l, None, false),
        Err(ErrorKind::LimitExceeded)
    );
    assert_eq!(
        checked_load(synth::many_pages(50), l, None, false),
        Err(ErrorKind::LimitExceeded)
    );
    assert_eq!(
        checked_load(synth::encrypted_aes256("secret"), l, None, false),
        Err(ErrorKind::PasswordRequired)
    );
    assert_eq!(
        checked_load(synth::encrypted_aes256("secret"), l, Some("wrong"), false),
        Err(ErrorKind::WrongPassword)
    );
    let tiny = Limits {
        max_input_bytes: 5,
        ..l
    };
    assert_eq!(
        checked_load(synth::simple(1, "text"), tiny, None, false),
        Err(ErrorKind::LimitExceeded)
    );
    let truncated = synth::truncated_xref();
    match checked_load(truncated.clone(), l, None, false) {
        Err(ErrorKind::InvalidPdf) => {}
        other => panic!("truncated input was accepted without repair: {other:?}"),
    }
    assert_eq!(checked_load(truncated, l, None, true), Ok(()));
    assert_eq!(
        checked_load(synth::self_referencing_object_chain(), l, None, false),
        Ok(())
    );
}

#[test]
fn encrypted_documents_preserve_encryption_status_and_hide_passwords() {
    let limits = limits();
    let bytes = synth::encrypted_aes256("secret");
    let loaded = load_document(&bytes, &limits, Some("secret"), false).unwrap();
    assert!(loaded.encrypted);
    assert_eq!(page_ids(&loaded).len(), 1);
    let error = load_document(&bytes, &limits, Some("wrong-password"), false).unwrap_err();
    assert_eq!(error.kind, ErrorKind::WrongPassword);
    assert!(!error.to_string().contains("wrong-password"));
    let error = load_document(&bytes, &limits, None, false).unwrap_err();
    assert_eq!(error.kind, ErrorKind::PasswordRequired);
    assert!(!error.to_string().contains("secret"));
    let bytes = synth::encrypted_aes256("");
    let loaded = load_document(&bytes, &limits, None, false).unwrap();
    assert!(loaded.encrypted);
    assert_eq!(page_ids(&loaded).len(), 1);
}

#[test]
fn cumulative_stream_budget_is_enforced_without_underflow() {
    let limits = Limits {
        max_stream_bytes: 8,
        max_total_decompressed_bytes: 10,
        ..limits()
    };
    let mut budget = Budget::new(&limits);
    let stream = lopdf::Stream::new(lopdf::dictionary! {}, vec![0; 4]);
    assert_eq!(
        decode_stream_limited(&stream, &mut budget).unwrap().len(),
        4
    );
    assert_eq!(
        decode_stream_limited(&stream, &mut budget).unwrap().len(),
        4
    );
    assert_eq!(budget.remaining, 2);
    assert_eq!(
        decode_stream_limited(&stream, &mut budget)
            .unwrap_err()
            .kind,
        ErrorKind::LimitExceeded
    );
    assert_eq!(budget.remaining, 2);
}

#[test]
fn guard_converts_panics_and_timeouts() {
    let l = limits();
    let result: Result<(), _> = run_guarded(&l, || panic!("fixture panic"));
    assert_eq!(result.unwrap_err().kind, ErrorKind::LibraryPanic);
    let short = Limits {
        timeout_ms: 10,
        ..l
    };
    let result = run_guarded(&short, || {
        thread::sleep(Duration::from_millis(100));
        Ok(())
    });
    assert_eq!(result.unwrap_err().kind, ErrorKind::Timeout);
}

#[test]
fn decompression_bomb_is_bounded() {
    let l = limits();
    let bytes = synth::flate_bomb(1024 * 1024);
    let result = run_guarded(&l, move || {
        let loaded = load_document(&bytes, &l, None, false)?;
        let stream = loaded
            .doc
            .objects
            .values()
            .find_map(|object| {
                if let lopdf::Object::Stream(stream) = object
                    && stream.dict.has(b"Filter")
                {
                    return Some(stream);
                }
                None
            })
            .expect("compressed fixture stream");
        decode_stream_limited(stream, &mut Budget::new(&l)).map(|_| ())
    });
    assert_eq!(result.unwrap_err().kind, ErrorKind::LimitExceeded);
}

#[test]
fn accepts_missing_page_types_and_nearby_xref() {
    let l = Limits::default();
    let bytes = synth::simple(1, "text");
    let mut doc = lopdf::Document::load_mem(&bytes).unwrap();
    let page = *doc.get_pages().values().next().unwrap();
    let parent = doc
        .get_object(page)
        .unwrap()
        .as_dict()
        .unwrap()
        .get(b"Parent")
        .unwrap()
        .as_reference()
        .unwrap();
    doc.get_object_mut(page)
        .unwrap()
        .as_dict_mut()
        .unwrap()
        .remove(b"Type");
    doc.get_object_mut(parent)
        .unwrap()
        .as_dict_mut()
        .unwrap()
        .remove(b"Type");
    let mut no_types = Vec::new();
    doc.save_to(&mut no_types).unwrap();
    let loaded = load_document(&no_types, &l, None, false).unwrap();
    assert_eq!(page_ids(&loaded).len(), 1);
    assert_eq!(loaded.doc.get_pages().len(), 1);

    let start = bytes.windows(9).rposition(|w| w == b"startxref").unwrap() + 9;
    let begin = start + bytes[start..].iter().position(u8::is_ascii_digit).unwrap();
    let end = begin
        + bytes[begin..]
            .iter()
            .position(|c| !c.is_ascii_digit())
            .unwrap();
    let offset: usize = std::str::from_utf8(&bytes[begin..end])
        .unwrap()
        .parse()
        .unwrap();
    let mut corrected = bytes[..begin].to_vec();
    corrected.extend_from_slice((offset + 1).to_string().as_bytes());
    corrected.extend_from_slice(&bytes[end..]);
    let loaded = load_document(&corrected, &l, None, false).unwrap();
    assert_eq!(
        loaded.doc.xref_recovery,
        Some(lopdf::xref::XrefRecovery::OffsetCorrected)
    );
}
