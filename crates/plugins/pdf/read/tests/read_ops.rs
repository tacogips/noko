use noko_plugin_pdf_core::{
    Limits,
    guard::run_guarded,
    load::{Budget, load_document},
    selection::parse_page_selection,
    synth,
};
use noko_plugin_pdf_read::{
    extract_attachments, extract_images, extract_text, info, list_attachments, list_images,
    outline, page_geometry, validate_structure,
};
#[test]
fn fixture_read_operations() {
    let l = Limits::default();
    run_guarded(&l, move || {
        let doc = load_document(&synth::simple(2, "Hello world"), &l, None, false)?;
        let selected = parse_page_selection("2", 2)?;
        let text = extract_text(&doc, &selected, &l, &mut Budget::new(&l))?;
        assert_eq!(text.pages[0].page, 2);
        assert!(text.pages[0].text.contains("Hello world"));
        assert_eq!(page_geometry(&doc, &l)?.len(), 2);
        let short = Limits {
            max_text_bytes: 4,
            ..l
        };
        let report = extract_text(&doc, &[1], &short, &mut Budget::new(&short))?;
        assert!(report.truncated && report.total_bytes <= 4);
        let metadata = load_document(&synth::with_info_and_xmp(), &l, None, false)?;
        let metadata = info(&metadata, &l)?;
        assert!(metadata.xmp.is_some());
        assert_eq!(
            metadata.info.get("Title").map(String::as_str),
            Some("Synthetic PDF")
        );
        assert_eq!(
            metadata.info.get("Author").map(String::as_str),
            Some("noko")
        );
        let tiny_xmp = Limits {
            max_stream_bytes: 1,
            ..l
        };
        let metadata_doc = load_document(&synth::with_info_and_xmp(), &l, None, false)?;
        assert_eq!(
            info(&metadata_doc, &tiny_xmp).unwrap_err().kind,
            noko_plugin_pdf_core::ErrorKind::LimitExceeded
        );
        let outlines = load_document(&synth::with_outline(), &l, None, false)?;
        let items = outline(&outlines, &l)?;
        assert_eq!(items.len(), 1);
        assert_eq!(items[0].title, "Chapter");
        assert_eq!(items[0].level, 1);
        assert_eq!(items[0].page, Some(1));
        let attached = load_document(
            &synth::with_attachment("file.txt", b"payload"),
            &l,
            None,
            false,
        )?;
        assert_eq!(list_attachments(&attached, &l)?.len(), 1);
        assert_eq!(
            extract_attachments(&attached, &l, &mut Budget::new(&l))?[0].bytes,
            b"payload"
        );
        let image = load_document(&synth::with_jpeg_image(), &l, None, false)?;
        let validation = validate_structure(&synth::with_jpeg_image(), &l);
        assert!(validation.valid);
        assert!(
            !validation
                .findings
                .iter()
                .any(|f| f.code == "undecodableStream")
        );
        assert_eq!(list_images(&image, &[1])?.len(), 1);
        assert!(
            extract_images(&image, &[1], &l, &mut Budget::new(&l))?[0]
                .file_name
                .ends_with(".jpg")
        );
        let encrypted = load_document(
            &synth::encrypted_aes256("secret"),
            &l,
            Some("secret"),
            false,
        )?;
        assert!(info(&encrypted, &l)?.encrypted);
        Ok(())
    })
    .unwrap();
}

#[test]
fn inherited_geometry_and_page_ranges() {
    let limits = Limits::default();
    run_guarded(&limits, move || {
        let mut doc = load_document(&synth::simple(2, "First page"), &limits, None, false)?;
        let pages = noko_plugin_pdf_core::load::page_ids(&doc);
        let parent = doc
            .doc
            .get_object(pages[0])
            .unwrap()
            .as_dict()
            .unwrap()
            .get(b"Parent")
            .unwrap()
            .as_reference()
            .unwrap();
        let parent_dict = doc
            .doc
            .get_object_mut(parent)
            .unwrap()
            .as_dict_mut()
            .unwrap();
        parent_dict.set("MediaBox", vec![0.into(), 0.into(), 400.into(), 600.into()]);
        parent_dict.set(
            "CropBox",
            vec![10.into(), 20.into(), 310.into(), 520.into()],
        );
        parent_dict.set("Rotate", 90);
        let geometry = page_geometry(&doc, &limits)?;
        for page in &geometry {
            assert_eq!(page.media_box, [0.0, 0.0, 400.0, 600.0]);
            assert_eq!(page.crop_box, [10.0, 20.0, 310.0, 520.0]);
            assert_eq!((page.width, page.height, page.rotate), (500.0, 300.0, 90));
        }
        let contents = doc
            .doc
            .get_object(pages[1])
            .unwrap()
            .as_dict()
            .unwrap()
            .get(b"Contents")
            .unwrap()
            .as_reference()
            .unwrap();
        let stream = doc
            .doc
            .get_object_mut(contents)
            .unwrap()
            .as_stream_mut()
            .unwrap();
        stream.content = b"BT /F1 12 Tf 20 700 Td (Second page) Tj ET".to_vec();
        let first = extract_text(&doc, &[1], &limits, &mut Budget::new(&limits))?;
        let second = extract_text(&doc, &[2], &limits, &mut Budget::new(&limits))?;
        assert!(first.pages[0].text.contains("First page"));
        assert!(second.pages[0].text.contains("Second page"));
        assert!(!second.pages[0].text.contains("First page"));
        Ok(())
    })
    .unwrap();
}

#[test]
fn image_sidecar_and_attachment_annotation() {
    let limits = Limits::default();
    run_guarded(&limits, move || {
        let mut image = load_document(&synth::with_jpeg_image(), &limits, None, false)?;
        let image_id = list_images(&image, &[1])?[0].object_id;
        let stream = image
            .doc
            .get_object_mut(image_id)
            .unwrap()
            .as_stream_mut()
            .unwrap();
        stream.dict.remove(b"Filter");
        stream.content = vec![1, 2, 3];
        let extracted = extract_images(&image, &[1], &limits, &mut Budget::new(&limits))?;
        assert_eq!(extracted.len(), 2);
        assert_eq!(extracted[0].bytes, [1, 2, 3]);
        assert!(extracted[1].file_name.ends_with(".json"));
        let stream = image
            .doc
            .get_object_mut(image_id)
            .unwrap()
            .as_stream_mut()
            .unwrap();
        stream.dict.set(
            "Filter",
            vec![
                lopdf::Object::Name(b"ASCIIHexDecode".to_vec()),
                lopdf::Object::Name(b"DCTDecode".to_vec()),
            ],
        );
        stream.content = b"FFD8FFD9>".to_vec();
        let chained = extract_images(&image, &[1], &limits, &mut Budget::new(&limits))?;
        assert_eq!(chained[0].bytes, [0xff, 0xd8, 0xff, 0xd9]);
        assert!(chained[0].file_name.ends_with(".jpg"));
        let stream = image
            .doc
            .get_object_mut(image_id)
            .unwrap()
            .as_stream_mut()
            .unwrap();
        stream
            .dict
            .set("Filter", lopdf::Object::Name(b"CCITTFaxDecode".to_vec()));
        stream.content = vec![1, 2, 3];
        let scanned = extract_images(&image, &[1, 1], &limits, &mut Budget::new(&limits))?;
        assert_eq!(scanned[0].bytes, [1, 2, 3]);
        assert!(scanned[0].file_name.ends_with(".bin"));
        assert!(scanned[1].file_name.ends_with(".json"));
        assert_ne!(scanned[0].file_name, scanned[2].file_name);
        assert!(String::from_utf8_lossy(&scanned[1].bytes).contains("CCITTFaxDecode"));
        let tiny = Limits {
            max_total_decompressed_bytes: 2,
            ..limits
        };
        assert_eq!(
            extract_images(&image, &[1], &tiny, &mut Budget::new(&tiny))
                .unwrap_err()
                .kind,
            noko_plugin_pdf_core::ErrorKind::LimitExceeded
        );

        let mut attached = load_document(
            &synth::with_attachment("name.txt", b"content"),
            &limits,
            None,
            false,
        )?;
        let root = attached
            .doc
            .catalog()
            .unwrap()
            .get(b"Names")
            .unwrap()
            .clone();
        let names = attached
            .doc
            .dereference(&root)
            .unwrap()
            .1
            .as_dict()
            .unwrap()
            .get(b"EmbeddedFiles")
            .unwrap();
        let tree = attached
            .doc
            .dereference(names)
            .unwrap()
            .1
            .as_dict()
            .unwrap();
        let file = tree.get(b"Names").unwrap().as_array().unwrap()[1].clone();
        let page = noko_plugin_pdf_core::load::page_ids(&attached)[0];
        let annotation = attached.doc.add_object(
            lopdf::dictionary! { "Type" => "Annot", "Subtype" => "FileAttachment", "FS" => file },
        );
        attached
            .doc
            .get_object_mut(page)
            .unwrap()
            .as_dict_mut()
            .unwrap()
            .set("Annots", vec![lopdf::Object::Reference(annotation)]);
        let items = list_attachments(&attached, &limits)?;
        assert_eq!(items.len(), 2);
        assert_eq!(items[1].source, "annotation");
        let blobs = extract_attachments(&attached, &limits, &mut Budget::new(&limits))?;
        assert_ne!(blobs[0].file_name, blobs[1].file_name);
        Ok(())
    })
    .unwrap();
}
