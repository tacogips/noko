#![forbid(unsafe_code)]
use noko_plugin_anydoc_core::{Engine, ErrorKind, Format};
use noko_plugin_anydoc_native::NativeEngine;

fn put16(b: &mut [u8], p: usize, v: u16) {
    b[p..p + 2].copy_from_slice(&v.to_le_bytes());
}
fn put32(b: &mut [u8], p: usize, v: u32) {
    b[p..p + 4].copy_from_slice(&v.to_le_bytes());
}
fn compound(streams: &[(&str, Vec<u8>)]) -> Vec<u8> {
    const END: u32 = 0xffff_fffe;
    let sectors = 2 + streams.len() * 8;
    let mut out = vec![0u8; (sectors + 1) * 512];
    out[..8].copy_from_slice(&[0xd0, 0xcf, 0x11, 0xe0, 0xa1, 0xb1, 0x1a, 0xe1]);
    put16(&mut out, 24, 0x3e);
    put16(&mut out, 26, 3);
    put16(&mut out, 28, 0xfffe);
    put16(&mut out, 30, 9);
    put16(&mut out, 32, 6);
    put32(&mut out, 44, 1);
    put32(&mut out, 48, 1);
    put32(&mut out, 56, 4096);
    put32(&mut out, 60, END);
    put32(&mut out, 68, END);
    for i in 0..109 {
        put32(&mut out, 76 + i * 4, 0xffff_ffff);
    }
    put32(&mut out, 76, 0);
    for i in 0..128 {
        put32(&mut out, 512 + i * 4, 0xffff_ffff);
    }
    put32(&mut out, 512, 0xffff_fffd);
    put32(&mut out, 516, END);
    let dir = 1024;
    for (i, unit) in "Root Entry".encode_utf16().enumerate() {
        put16(&mut out, dir + i * 2, unit);
    }
    put16(&mut out, dir + 64, 22);
    out[dir + 66] = 5;
    out[dir + 67] = 1;
    put32(&mut out, dir + 68, 0xffff_ffff);
    put32(&mut out, dir + 72, 0xffff_ffff);
    put32(&mut out, dir + 76, 1);
    put32(&mut out, dir + 116, END);
    for (index, (name, data)) in streams.iter().enumerate() {
        assert!(data.len() <= 4096);
        let entry = dir + (index + 1) * 128;
        for (i, unit) in name.encode_utf16().enumerate() {
            put16(&mut out, entry + i * 2, unit);
        }
        put16(
            &mut out,
            entry + 64,
            (name.encode_utf16().count() as u16 + 1) * 2,
        );
        out[entry + 66] = 2;
        out[entry + 67] = if index == 0 { 1 } else { 0 };
        put32(
            &mut out,
            entry + 68,
            if index == 0 && streams.len() > 1 {
                2
            } else {
                0xffff_ffff
            },
        );
        put32(&mut out, entry + 72, 0xffff_ffff);
        put32(&mut out, entry + 76, 0xffff_ffff);
        let first = 2 + index * 8;
        put32(&mut out, entry + 116, first as u32);
        put32(&mut out, entry + 120, 4096);
        for i in 0..8 {
            put32(
                &mut out,
                512 + (first + i) * 4,
                if i == 7 { END } else { (first + i + 1) as u32 },
            );
        }
        let start = (first + 1) * 512;
        out[start..start + data.len()].copy_from_slice(data);
    }
    out
}
#[test]
fn doc_piece_table_extracts_text_without_metadata() {
    let mut word = vec![0u8; 4096];
    put16(&mut word, 0, 0xa5ec);
    put32(&mut word, 0x1a2, 0);
    put32(&mut word, 0x1a6, 21);
    let text = b"Invented \x93green\x94 planet \x80";
    word[512..512 + text.len()].copy_from_slice(text);
    let mut table = vec![0u8; 4096];
    table[0] = 2;
    put32(&mut table, 1, 16);
    put32(&mut table, 9, text.len() as u32);
    put32(&mut table, 15, 0x4000_0000 | 1024);
    let bytes = compound(&[("WordDocument", word), ("0Table", table)]);
    assert_eq!(
        NativeEngine.convert(&bytes, Format::Doc),
        Ok("Invented \u{201c}green\u{201d} planet \u{20ac}".into())
    );
}
#[test]
fn excel_compound_file_reports_unsupported() {
    let bytes = compound(&[("Workbook", vec![0x09, 0x08, 0x00, 0x00])]);
    assert_eq!(
        NativeEngine.convert(&bytes, Format::Excel),
        Err(ErrorKind::Unsupported)
    );
}
#[test]
fn ppt_extracts_text_atoms_and_ignores_unrelated_records() {
    let mut stream = vec![0u8; 4096];
    let text: Vec<u8> = "Invented blue satellite"
        .encode_utf16()
        .flat_map(u16::to_le_bytes)
        .collect();
    put16(&mut stream, 2, 4000);
    put32(&mut stream, 4, text.len() as u32);
    stream[8..8 + text.len()].copy_from_slice(&text);
    let pos = 8 + text.len();
    put16(&mut stream, pos + 2, 999);
    put32(&mut stream, pos + 4, (4096 - pos - 8) as u32);
    let bytes = compound(&[("PowerPoint Document", stream)]);
    assert_eq!(
        NativeEngine.convert(&bytes, Format::Ppt),
        Ok("Invented blue satellite".into())
    );
    assert_eq!(
        NativeEngine.convert(b"\xd0\xcf\x11\xe0\xa1\xb1\x1a\xe1junk", Format::Ppt),
        Err(ErrorKind::Malformed)
    );
}
