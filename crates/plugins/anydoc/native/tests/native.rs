use noko_plugin_anydoc_core::{Engine, ErrorKind, Format};
use noko_plugin_anydoc_native::NativeEngine;

#[test]
fn compressed_container_fixtures() {
    let archive0: &[u8] = &[
        80, 75, 3, 4, 20, 0, 0, 0, 8, 0, 227, 76, 125, 93, 75, 145, 150, 9, 44, 0, 0, 0, 45, 0, 0,
        0, 17, 0, 0, 0, 119, 111, 114, 100, 47, 100, 111, 99, 117, 109, 101, 110, 116, 46, 120,
        109, 108, 179, 41, 202, 207, 47, 177, 179, 41, 176, 243, 72, 205, 201, 201, 87, 72, 206,
        207, 45, 40, 74, 45, 46, 78, 77, 81, 72, 201, 79, 46, 205, 77, 205, 43, 177, 209, 47, 176,
        179, 209, 7, 43, 3, 0, 80, 75, 1, 2, 20, 3, 20, 0, 0, 0, 8, 0, 227, 76, 125, 93, 75, 145,
        150, 9, 44, 0, 0, 0, 45, 0, 0, 0, 17, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 128, 1, 0, 0, 0, 0,
        119, 111, 114, 100, 47, 100, 111, 99, 117, 109, 101, 110, 116, 46, 120, 109, 108, 80, 75,
        5, 6, 0, 0, 0, 0, 1, 0, 1, 0, 63, 0, 0, 0, 91, 0, 0, 0, 0, 0,
    ];
    assert!(
        NativeEngine
            .convert(archive0, Format::Docx)
            .unwrap()
            .contains("Hello compressed document")
    );
    let archive1: &[u8] = &[
        80, 75, 3, 4, 20, 0, 0, 0, 8, 0, 227, 76, 125, 93, 75, 145, 150, 9, 44, 0, 0, 0, 45, 0, 0,
        0, 21, 0, 0, 0, 112, 112, 116, 47, 115, 108, 105, 100, 101, 115, 47, 115, 108, 105, 100,
        101, 49, 46, 120, 109, 108, 179, 41, 202, 207, 47, 177, 179, 41, 176, 243, 72, 205, 201,
        201, 87, 72, 206, 207, 45, 40, 74, 45, 46, 78, 77, 81, 72, 201, 79, 46, 205, 77, 205, 43,
        177, 209, 47, 176, 179, 209, 7, 43, 3, 0, 80, 75, 1, 2, 20, 3, 20, 0, 0, 0, 8, 0, 227, 76,
        125, 93, 75, 145, 150, 9, 44, 0, 0, 0, 45, 0, 0, 0, 21, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        128, 1, 0, 0, 0, 0, 112, 112, 116, 47, 115, 108, 105, 100, 101, 115, 47, 115, 108, 105,
        100, 101, 49, 46, 120, 109, 108, 80, 75, 5, 6, 0, 0, 0, 0, 1, 0, 1, 0, 67, 0, 0, 0, 95, 0,
        0, 0, 0, 0,
    ];
    assert!(
        NativeEngine
            .convert(archive1, Format::Pptx)
            .unwrap()
            .contains("Hello compressed document")
    );
    let archive2: &[u8] = &[
        80, 75, 3, 4, 20, 0, 0, 0, 8, 0, 227, 76, 125, 93, 75, 145, 150, 9, 44, 0, 0, 0, 45, 0, 0,
        0, 20, 0, 0, 0, 120, 108, 47, 115, 104, 97, 114, 101, 100, 83, 116, 114, 105, 110, 103,
        115, 46, 120, 109, 108, 179, 41, 202, 207, 47, 177, 179, 41, 176, 243, 72, 205, 201, 201,
        87, 72, 206, 207, 45, 40, 74, 45, 46, 78, 77, 81, 72, 201, 79, 46, 205, 77, 205, 43, 177,
        209, 47, 176, 179, 209, 7, 43, 3, 0, 80, 75, 1, 2, 20, 3, 20, 0, 0, 0, 8, 0, 227, 76, 125,
        93, 75, 145, 150, 9, 44, 0, 0, 0, 45, 0, 0, 0, 20, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 128, 1,
        0, 0, 0, 0, 120, 108, 47, 115, 104, 97, 114, 101, 100, 83, 116, 114, 105, 110, 103, 115,
        46, 120, 109, 108, 80, 75, 5, 6, 0, 0, 0, 0, 1, 0, 1, 0, 66, 0, 0, 0, 94, 0, 0, 0, 0, 0,
    ];
    assert!(
        NativeEngine
            .convert(archive2, Format::Excel)
            .unwrap()
            .contains("Hello compressed document")
    );
    let archive3: &[u8] = &[
        80, 75, 3, 4, 20, 0, 0, 0, 8, 0, 227, 76, 125, 93, 75, 145, 150, 9, 44, 0, 0, 0, 45, 0, 0,
        0, 11, 0, 0, 0, 99, 111, 110, 116, 101, 110, 116, 46, 120, 109, 108, 179, 41, 202, 207, 47,
        177, 179, 41, 176, 243, 72, 205, 201, 201, 87, 72, 206, 207, 45, 40, 74, 45, 46, 78, 77,
        81, 72, 201, 79, 46, 205, 77, 205, 43, 177, 209, 47, 176, 179, 209, 7, 43, 3, 0, 80, 75, 1,
        2, 20, 3, 20, 0, 0, 0, 8, 0, 227, 76, 125, 93, 75, 145, 150, 9, 44, 0, 0, 0, 45, 0, 0, 0,
        11, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 128, 1, 0, 0, 0, 0, 99, 111, 110, 116, 101, 110, 116,
        46, 120, 109, 108, 80, 75, 5, 6, 0, 0, 0, 0, 1, 0, 1, 0, 57, 0, 0, 0, 85, 0, 0, 0, 0, 0,
    ];
    assert!(
        NativeEngine
            .convert(archive3, Format::Odt)
            .unwrap()
            .contains("Hello compressed document")
    );
    let archive4: &[u8] = &[
        80, 75, 3, 4, 20, 0, 0, 0, 8, 0, 227, 76, 125, 93, 75, 145, 150, 9, 44, 0, 0, 0, 45, 0, 0,
        0, 11, 0, 0, 0, 99, 111, 110, 116, 101, 110, 116, 46, 120, 109, 108, 179, 41, 202, 207, 47,
        177, 179, 41, 176, 243, 72, 205, 201, 201, 87, 72, 206, 207, 45, 40, 74, 45, 46, 78, 77,
        81, 72, 201, 79, 46, 205, 77, 205, 43, 177, 209, 47, 176, 179, 209, 7, 43, 3, 0, 80, 75, 1,
        2, 20, 3, 20, 0, 0, 0, 8, 0, 227, 76, 125, 93, 75, 145, 150, 9, 44, 0, 0, 0, 45, 0, 0, 0,
        11, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 128, 1, 0, 0, 0, 0, 99, 111, 110, 116, 101, 110, 116,
        46, 120, 109, 108, 80, 75, 5, 6, 0, 0, 0, 0, 1, 0, 1, 0, 57, 0, 0, 0, 85, 0, 0, 0, 0, 0,
    ];
    assert!(
        NativeEngine
            .convert(archive4, Format::Ods)
            .unwrap()
            .contains("Hello compressed document")
    );
    let archive5: &[u8] = &[
        80, 75, 3, 4, 20, 0, 0, 0, 8, 0, 227, 76, 125, 93, 75, 145, 150, 9, 44, 0, 0, 0, 45, 0, 0,
        0, 11, 0, 0, 0, 99, 111, 110, 116, 101, 110, 116, 46, 120, 109, 108, 179, 41, 202, 207, 47,
        177, 179, 41, 176, 243, 72, 205, 201, 201, 87, 72, 206, 207, 45, 40, 74, 45, 46, 78, 77,
        81, 72, 201, 79, 46, 205, 77, 205, 43, 177, 209, 47, 176, 179, 209, 7, 43, 3, 0, 80, 75, 1,
        2, 20, 3, 20, 0, 0, 0, 8, 0, 227, 76, 125, 93, 75, 145, 150, 9, 44, 0, 0, 0, 45, 0, 0, 0,
        11, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 128, 1, 0, 0, 0, 0, 99, 111, 110, 116, 101, 110, 116,
        46, 120, 109, 108, 80, 75, 5, 6, 0, 0, 0, 0, 1, 0, 1, 0, 57, 0, 0, 0, 85, 0, 0, 0, 0, 0,
    ];
    assert!(
        NativeEngine
            .convert(archive5, Format::Odp)
            .unwrap()
            .contains("Hello compressed document")
    );
    let archive6: &[u8] = &[
        80, 75, 3, 4, 20, 0, 0, 0, 8, 0, 227, 76, 125, 93, 75, 145, 150, 9, 44, 0, 0, 0, 45, 0, 0,
        0, 17, 0, 0, 0, 79, 80, 83, 47, 99, 104, 97, 112, 116, 101, 114, 46, 120, 104, 116, 109,
        108, 179, 41, 202, 207, 47, 177, 179, 41, 176, 243, 72, 205, 201, 201, 87, 72, 206, 207,
        45, 40, 74, 45, 46, 78, 77, 81, 72, 201, 79, 46, 205, 77, 205, 43, 177, 209, 47, 176, 179,
        209, 7, 43, 3, 0, 80, 75, 1, 2, 20, 3, 20, 0, 0, 0, 8, 0, 227, 76, 125, 93, 75, 145, 150,
        9, 44, 0, 0, 0, 45, 0, 0, 0, 17, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 128, 1, 0, 0, 0, 0, 79,
        80, 83, 47, 99, 104, 97, 112, 116, 101, 114, 46, 120, 104, 116, 109, 108, 80, 75, 5, 6, 0,
        0, 0, 0, 1, 0, 1, 0, 63, 0, 0, 0, 91, 0, 0, 0, 0, 0,
    ];
    assert!(
        NativeEngine
            .convert(archive6, Format::Epub)
            .unwrap()
            .contains("Hello compressed document")
    );
}

#[test]
fn text_and_legacy_fixtures() {
    assert!(
        NativeEngine
            .convert(b"name,value\na,2", Format::Csv)
            .unwrap()
            .contains("| name | value |")
    );
    assert!(
        NativeEngine
            .convert(br"{\rtf1 Hello\par world}", Format::Rtf)
            .unwrap()
            .contains("Hello")
    );
    assert!(
        NativeEngine
            .convert(b"%PDF-1.4\nBT (Hello) Tj ET", Format::Pdf)
            .unwrap()
            .contains("Hello")
    );
}

#[test]
fn malformed_and_encrypted_inputs_rejected() {
    assert_eq!(
        NativeEngine.convert(b"%PDF-1.4 /Encrypt", Format::Pdf),
        Err(ErrorKind::Encrypted)
    );
    assert_eq!(
        NativeEngine.convert(b"not a zip", Format::Docx),
        Err(ErrorKind::Malformed)
    );
}

#[test]
fn spreadsheet_resolves_shared_strings_in_cell_order() {
    let data = include_bytes!("fixtures/synthetic-shared-strings.xlsx");
    assert_eq!(
        NativeEngine.convert(data, Format::Excel),
        Ok("Maple\tOrchid".into())
    );
}

#[test]
fn pdf_flate_stream_extracts_invented_text() {
    let pdf = include_bytes!("fixtures/synthetic-flate.pdf");
    assert_eq!(
        NativeEngine.convert(pdf, Format::Pdf),
        Ok("Invented violet comet".into())
    );
}

#[test]
fn structured_office_and_ebook_documents_extract_paragraphs() {
    let cases: &[(Format, &[u8], &[&str])] = &[
        (
            Format::Docx,
            include_bytes!("fixtures/synthetic-structured.docx"),
            &["Blue lantern", "Across the pond"],
        ),
        (
            Format::Pptx,
            include_bytes!("fixtures/synthetic-structured.pptx"),
            &["Amber kite", "North wind"],
        ),
        (
            Format::Odt,
            include_bytes!("fixtures/synthetic-structured.odt"),
            &["Silver otter", "River bend"],
        ),
        (
            Format::Ods,
            include_bytes!("fixtures/synthetic-structured.ods"),
            &["Green pear", "Seven boxes"],
        ),
        (
            Format::Odp,
            include_bytes!("fixtures/synthetic-structured.odp"),
            &["Quiet planet", "Third moon"],
        ),
        (
            Format::Epub,
            include_bytes!("fixtures/synthetic-structured.epub"),
            &["Paper crane", "Over the hill"],
        ),
    ];
    for &(format, bytes, expected) in cases {
        let output = NativeEngine.convert(bytes, format).unwrap();
        for text in expected {
            assert!(
                output.contains(text),
                "{format:?}: missing {text:?} in {output:?}"
            );
        }
    }
}
