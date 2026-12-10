use noko_plugin_pdf_core::{
    ErrorKind, Limits,
    guard::run_guarded,
    load::{Budget, load_document},
    synth,
};
use noko_plugin_pdf_read::{
    extract_attachments, extract_text, list_attachments, validate_structure,
};
#[test]
fn hostile_fixtures_are_bounded() {
    let l = Limits {
        max_stream_bytes: 1024,
        ..Limits::default()
    };
    run_guarded(&l, move || {
        let bomb = load_document(&synth::flate_bomb(1024 * 1024), &l, None, false)?;
        let report = extract_text(&bomb, &[1], &l, &mut Budget::new(&l))?;
        assert!(report.pages[0].error.is_some());
        assert_eq!(report.pages[0].error_kind, Some(ErrorKind::LimitExceeded));
        let attached = load_document(
            &synth::with_attachment("../../passwd", b"payload"),
            &l,
            None,
            false,
        )?;
        assert_eq!(list_attachments(&attached, &l)?[0].sanitized_name, "passwd");
        let zero = Limits {
            max_extracted_files: 0,
            ..l
        };
        assert_eq!(
            extract_attachments(&attached, &zero, &mut Budget::new(&zero))
                .unwrap_err()
                .kind,
            ErrorKind::LimitExceeded
        );
        let truncated = validate_structure(&synth::truncated_xref(), &l);
        assert!(!truncated.valid);
        assert!(
            truncated
                .findings
                .iter()
                .any(|f| f.code == "xrefReconstructed")
        );
        let cycle = validate_structure(&synth::pages_cycle(), &l);
        assert!(cycle.findings.iter().any(|f| f.code == "pageTreeCycle"));
        Ok(())
    })
    .unwrap();
}

#[test]
fn text_charges_font_cmaps_to_cumulative_budget() {
    let limits = Limits {
        max_stream_bytes: 4096,
        max_total_decompressed_bytes: 64,
        ..Limits::default()
    };
    run_guarded(&limits, move || {
        let mut loaded = load_document(&synth::simple(1, "text"), &limits, None, false)?;
        let cmap = loaded
            .doc
            .add_object(lopdf::Stream::new(lopdf::dictionary! {}, vec![b'x'; 128]));
        let font = loaded
            .doc
            .objects
            .values_mut()
            .find_map(|object| {
                let dict = object.as_dict_mut().ok()?;
                dict.has_type(b"Font").then_some(dict)
            })
            .unwrap();
        font.set("ToUnicode", cmap);
        let mut budget = Budget::new(&limits);
        let report = extract_text(&loaded, &[1], &limits, &mut budget)?;
        assert_eq!(report.pages[0].error.as_deref(), Some("PDF limit exceeded"));
        assert_eq!(budget.remaining, 64);
        Ok(())
    })
    .unwrap();
}
