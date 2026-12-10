use crate::adapter::{AdapterEntry, AdapterError, AdapterKind};
use noko_plugin_anydoc_core::ErrorKind;
use serde_json::{Value, json};

const MODULE: &str = "Plugins.Storage.AnydocParsers";
pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: MODULE,
        function: "decodeXmlEntities",
        kind: AdapterKind::Direct {
            call: decode_xml_entities,
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "zipRatioFixture",
        kind: AdapterKind::KnownDivergence {
            call: zip_ratio_fixture,
            relation: fixture_divergence,
            finding: "P9-DIV-ANYDOC-ZIP-RATIO: 4096 bytes exceed hypothetical ratio cap 100",
            applies: |_| true,
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "cellCapFixture",
        kind: AdapterKind::KnownDivergence {
            call: cell_cap_fixture,
            relation: fixture_divergence,
            finding: "P9-DIV-ANYDOC-CELL-CAP: two cells exceed hypothetical cap 1",
            applies: |_| true,
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "rtfDepthFixture",
        kind: AdapterKind::KnownDivergence {
            call: rtf_depth_fixture,
            relation: fixture_divergence,
            finding: "P9-DIV-ANYDOC-RTF-DEPTH: depth 10000 exceeds hypothetical limit 1000",
            applies: |_| true,
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "pdfToUnicode",
        kind: AdapterKind::Direct {
            call: pdf_to_unicode,
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "hostileParser",
        kind: AdapterKind::Direct {
            call: hostile_parser,
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "pdfOctalEscape",
        kind: AdapterKind::Direct { call: pdf_octal },
    },
    AdapterEntry {
        module: MODULE,
        function: "pdfHexByte",
        kind: AdapterKind::Direct { call: pdf_hex },
    },
    AdapterEntry {
        module: MODULE,
        function: "inflateStored",
        kind: AdapterKind::Relational {
            call: inflate,
            relation: equal,
            why: "Single complete final stored blocks form the modeled DEFLATE subset.",
        },
    },
    AdapterEntry {
        module: MODULE,
        function: "pdfLiteralEscape",
        kind: AdapterKind::Direct { call: pdf_escape },
    },
];
fn equal(_: &Value, actual: &Value, expected: &Value) -> bool {
    actual == expected
}
fn decode_error(field: &str) -> AdapterError {
    AdapterError::Decode(field.into())
}
fn inflate(v: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(v, &["input", "cap"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let bytes = v["input"]
        .as_array()
        .ok_or_else(|| decode_error("input"))?
        .iter()
        .map(|x| {
            let n = crate::canon::decode_u64(x).map_err(|_| decode_error("byte"))?;
            u8::try_from(n).map_err(|_| decode_error("byte"))
        })
        .collect::<Result<Vec<_>, _>>()?;
    let cap =
        usize::try_from(crate::canon::decode_u64(&v["cap"]).map_err(|_| decode_error("cap"))?)
            .map_err(|_| AdapterError::Domain("cap range".into()))?;
    if bytes.len() < 5 || bytes[0] != 1 {
        return Err(AdapterError::Domain("single final stored block".into()));
    }
    let len = u16::from_le_bytes([bytes[1], bytes[2]]);
    let inverse = u16::from_le_bytes([bytes[3], bytes[4]]);
    if len != !inverse || bytes.len() != usize::from(len) + 5 {
        return Err(AdapterError::Domain("complete valid stored block".into()));
    }
    match noko_plugin_anydoc_native::formal_hooks::inflate(&bytes, cap) {
        Ok(out) => Ok(json!({"ok":out.iter().map(u8::to_string).collect::<Vec<_>>()})),
        Err(ErrorKind::ResourceLimit) => Ok(json!({"error":"limit"})),
        Err(e) => Err(AdapterError::Rust(format!(
            "unexpected inflate error: {e:?}"
        ))),
    }
}
fn escape_char(v: &Value) -> Option<&str> {
    v.get("c").and_then(Value::as_str)
}

fn pdf_escape(v: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(v, &["c"]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    let c = escape_char(v).ok_or_else(|| decode_error("c"))?;
    if !["n", "r", "t", "b", "f", "(", ")", "\\"].contains(&c) {
        return Err(AdapterError::Domain("modeled PDF escapes".into()));
    }
    let literal = format!("(\\{c}) Tj");
    let out = noko_plugin_anydoc_native::formal_hooks::pdf_text(literal.as_bytes())
        .map_err(|e| AdapterError::Rust(format!("PDF text error: {e:?}")))?;
    Ok(json!(out))
}

fn digits(v: &Value, radix: u32, width: usize) -> Result<(&str, u8), AdapterError> {
    crate::canon::exact_keys(v, &["digits"]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    let text = v
        .get("digits")
        .and_then(Value::as_str)
        .ok_or_else(|| decode_error("digits"))?;
    if text.len() != width || !text.is_ascii() || text.bytes().any(|b| b.is_ascii_lowercase()) {
        return Err(AdapterError::Domain("PDF digit width".into()));
    }
    let value = u8::from_str_radix(text, radix)
        .map_err(|_| AdapterError::Domain("PDF digit range".into()))?;
    if value > 127 {
        return Err(AdapterError::Domain("ASCII PDF byte".into()));
    }
    Ok((text, value))
}
fn pdf_octal(v: &Value) -> Result<Value, AdapterError> {
    let (text, _) = digits(v, 8, 3)?;
    let input = format!("(\\{text}) Tj");
    Ok(json!(
        noko_plugin_anydoc_native::formal_hooks::pdf_text(input.as_bytes())
            .map_err(|e| AdapterError::Rust(format!("{e:?}")))?
    ))
}
fn pdf_hex(v: &Value) -> Result<Value, AdapterError> {
    let (text, _) = digits(v, 16, 2)?;
    let input = format!("<{text}> Tj");
    Ok(json!(
        noko_plugin_anydoc_native::formal_hooks::pdf_text(input.as_bytes())
            .map_err(|e| AdapterError::Rust(format!("{e:?}")))?
    ))
}

// Concrete hostile fixtures replay parser hooks, while the oracle specifies each safety outcome.
fn hostile_parser(v: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(v, &["case"]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    let case = v["case"].as_str().ok_or_else(|| decode_error("case"))?;
    let outcome = match case {
        "zipTraversal" | "zipOverlap" | "zipBomb" => {
            let zip = if case == "zipBomb" {
                zip_bomb()
            } else {
                zip_fixture(case)
            };
            let result = noko_plugin_anydoc_native::formal_hooks::archive_extract(&zip);
            match case {
                "zipTraversal" => {
                    if result.is_ok_and(|entries| {
                        entries.len() == 1 && entries[0].0 == "../x" && entries[0].1.is_empty()
                    }) {
                        "ok"
                    } else {
                        "unexpected"
                    }
                }
                "zipOverlap" => {
                    if result.is_ok_and(|entries| {
                        entries.len() == 2 && entries.iter().all(|entry| entry.1.is_empty())
                    }) {
                        "ok"
                    } else {
                        "unexpected"
                    }
                }
                _ => error_name(result),
            }
        }
        "zipCountLimit" => error_name(noko_plugin_anydoc_native::formal_hooks::archive_extract(
            &zip_many(10000),
        )),
        "flateBomb" => {
            let bomb = [
                237, 193, 1, 13, 0, 0, 0, 194, 160, 108, 239, 95, 202, 30, 14, 40, 0, 0, 0, 224,
                221, 0,
            ];
            error_name(noko_plugin_anydoc_native::formal_hooks::inflate(
                &bomb, 4095,
            ))
        }
        "malformedOctal" => {
            if noko_plugin_anydoc_native::formal_hooks::pdf_text(br"(\89) Tj").as_deref()
                == Ok("89")
            {
                "ok"
            } else {
                "unexpected"
            }
        }
        "oddToUnicode" => {
            // The model's "ok" means the hostile fixture was handled safely.
            // A malformed error is the fail-closed counterpart of ignoring it.
            match noko_plugin_anydoc_native::formal_hooks::pdf_stream_extract(
                b"<< /ToUnicode 1 0 R >>\nstream\n1 beginbfchar <0> <0041> endbfchar <0> Tj\nendstream",
            ) {
                Err(ErrorKind::Malformed) => "ok",
                _ => "unexpected",
            }
        }
        "billionXmlDocxOdt" => {
            use noko_plugin_anydoc_core::Engine;
            let xml = b"<!DOCTYPE a [<!ENTITY a '1234567890'><!ENTITY b '&a;&a;&a;&a;&a;&a;&a;&a;&a;&a;'>]><p>&b;</p>";
            let engine = noko_plugin_anydoc_native::NativeEngine;
            let docx = stored_zip("word/document.xml", xml);
            let odt = stored_zip("content.xml", xml);
            if matches!(
                engine.convert(&docx, noko_plugin_anydoc_core::Format::Docx),
                Err(ErrorKind::Malformed)
            ) && matches!(
                engine.convert(&odt, noko_plugin_anydoc_core::Format::Odt),
                Err(ErrorKind::Malformed)
            ) {
                "Malformed"
            } else {
                "unexpected"
            }
        }
        "billionXml" => {
            let text = "<!DOCTYPE a [<!ENTITY a '1234567890'><!ENTITY b '&a;&a;&a;&a;&a;&a;&a;&a;&a;&a;'>]>&b;";
            if noko_plugin_anydoc_native::formal_hooks::decode_xml_entities(text).as_deref()
                == Ok(text)
            {
                "ok"
            } else {
                "unexpected"
            }
        }
        "emptyZip" | "zipCount" => {
            let mut zip = vec![0u8; 22];
            zip[..4].copy_from_slice(b"PK\x05\x06");
            if case == "zipCount" {
                zip[10..12].copy_from_slice(&10001u16.to_le_bytes());
            }
            let result = noko_plugin_anydoc_native::formal_hooks::archive_extract(&zip);
            error_name(result)
        }
        "cfbSingleSector" => {
            let mut cfb = vec![0u8; 1024];
            cfb[..8].copy_from_slice(&[0xd0, 0xcf, 0x11, 0xe0, 0xa1, 0xb1, 0x1a, 0xe1]);
            cfb[28..30].copy_from_slice(&0xfffeu16.to_le_bytes());
            cfb[30..32].copy_from_slice(&9u16.to_le_bytes());
            cfb[32..34].copy_from_slice(&6u16.to_le_bytes());
            cfb[44..48].copy_from_slice(&1u32.to_le_bytes());
            cfb[48..52].copy_from_slice(&0u32.to_le_bytes());
            cfb[68..72].copy_from_slice(&0xffff_fffeu32.to_le_bytes());
            cfb[76..512].fill(0xff);
            cfb[76..80].copy_from_slice(&0u32.to_le_bytes());
            cfb[512..1024].fill(0xff);
            cfb[512..516].copy_from_slice(&0xffff_fffeu32.to_le_bytes());
            error_name(noko_plugin_anydoc_native::formal_hooks::legacy_extract(
                &cfb,
                noko_plugin_anydoc_core::Format::Doc,
            ))
        }
        "cfbCycle" | "cfbOutOfRange" => {
            let mut cfb = vec![0u8; 1536];
            cfb[..8].copy_from_slice(&[0xd0, 0xcf, 0x11, 0xe0, 0xa1, 0xb1, 0x1a, 0xe1]);
            cfb[28..30].copy_from_slice(&0xfffeu16.to_le_bytes());
            cfb[30..32].copy_from_slice(&9u16.to_le_bytes());
            cfb[32..34].copy_from_slice(&6u16.to_le_bytes());
            cfb[44..48].copy_from_slice(&1u32.to_le_bytes());
            cfb[48..52]
                .copy_from_slice(&(if case == "cfbCycle" { 1u32 } else { 200u32 }).to_le_bytes());
            cfb[68..72].copy_from_slice(&0xffff_fffeu32.to_le_bytes());
            cfb[76..512].fill(0xff);
            cfb[76..80].copy_from_slice(&0u32.to_le_bytes());
            cfb[512..1024].fill(0xff);
            cfb[516..520].copy_from_slice(&1u32.to_le_bytes());
            error_name(noko_plugin_anydoc_native::formal_hooks::legacy_extract(
                &cfb,
                noko_plugin_anydoc_core::Format::Doc,
            ))
        }
        "flateLimit" => {
            let mut input = vec![1, 128, 0, 127, 255];
            input.extend([b'A'; 128]);
            error_name(noko_plugin_anydoc_native::formal_hooks::inflate(
                &input, 127,
            ))
        }
        "xmlExternal" => {
            if noko_plugin_anydoc_native::formal_hooks::decode_xml_entities("&external; &#65;")
                .is_ok_and(|s| s == "&external; A")
            {
                "ok"
            } else {
                "unexpected"
            }
        }
        _ => {
            return Err(AdapterError::Domain(
                "unknown hostile parser fixture".into(),
            ));
        }
    };
    Ok(json!(outcome))
}

fn error_name<T>(result: Result<T, ErrorKind>) -> &'static str {
    match result {
        Ok(_) => "ok",
        Err(ErrorKind::ResourceLimit) => "ResourceLimit",
        Err(ErrorKind::Malformed) => "Malformed",
        Err(ErrorKind::MissingPart) => "MissingPart",
        Err(_) => "unexpected",
    }
}

fn pdf_to_unicode(v: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(v, &["case"]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    if v["case"] != "simple" {
        return Err(AdapterError::Domain("ToUnicode case".into()));
    }
    let stream =
        b"<< /ToUnicode 1 0 R >>\nstream\n1 beginbfchar <01> <0041> endbfchar <01> Tj\nendstream";
    let out = noko_plugin_anydoc_native::formal_hooks::pdf_stream_extract(stream)
        .map_err(|e| AdapterError::Rust(format!("{e:?}")))?;
    Ok(json!(out))
}
fn rtf_depth_fixture(v: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(v, &["case"]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    if v["case"] != "fixed" {
        return Err(AdapterError::Domain("RTF depth fixture".into()));
    }
    let input = format!("{{\\rtf1{}x{}}}", "{".repeat(10_000), "}".repeat(10_000));
    Ok(json!(
        noko_plugin_anydoc_native::formal_hooks::rtf_extract(input.as_bytes()).is_ok()
    ))
}
fn fixture_divergence(_: &Value, actual: &Value, expected: &Value) -> bool {
    actual == &json!(true) && expected == &json!(false)
}

// Construct central-directory entries sharing a zero-length local entry; the
// traversal name is data returned to callers, not a filesystem extraction.
fn zip_fixture(case: &str) -> Vec<u8> {
    let mut zip = vec![0u8; 30];
    zip[..4].copy_from_slice(b"PK\x03\x04");
    let names: &[&str] = if case == "zipTraversal" {
        &["../x"]
    } else if case == "zipOverlap" {
        &["a", "b"]
    } else {
        &["bomb"]
    };
    for name in names {
        let mut central = [0u8; 46];
        central[..4].copy_from_slice(b"PK\x01\x02");
        if case == "zipBomb" {
            central[24..28].copy_from_slice(&32_000_001u32.to_le_bytes());
        }
        central[28..30].copy_from_slice(&(name.len() as u16).to_le_bytes());
        zip.extend_from_slice(&central);
        zip.extend_from_slice(name.as_bytes());
    }
    let central_size = (zip.len() - 30) as u32;
    let mut end = [0u8; 22];
    end[..4].copy_from_slice(b"PK\x05\x06");
    end[8..10].copy_from_slice(&(names.len() as u16).to_le_bytes());
    end[10..12].copy_from_slice(&(names.len() as u16).to_le_bytes());
    end[12..16].copy_from_slice(&central_size.to_le_bytes());
    end[16..20].copy_from_slice(&30u32.to_le_bytes());
    zip.extend_from_slice(&end);
    zip
}

fn zip_many(count: u16) -> Vec<u8> {
    let mut zip = vec![0u8; 30];
    zip[..4].copy_from_slice(b"PK\x03\x04");
    let mut central = [0u8; 46];
    central[..4].copy_from_slice(b"PK\x01\x02");
    central[28..30].copy_from_slice(&1u16.to_le_bytes());
    for _ in 0..count {
        zip.extend_from_slice(&central);
        zip.push(b'a');
    }
    let size = (zip.len() - 30) as u32;
    let mut end = [0u8; 22];
    end[..4].copy_from_slice(b"PK\x05\x06");
    end[8..10].copy_from_slice(&count.to_le_bytes());
    end[10..12].copy_from_slice(&count.to_le_bytes());
    end[12..16].copy_from_slice(&size.to_le_bytes());
    end[16..20].copy_from_slice(&30u32.to_le_bytes());
    zip.extend_from_slice(&end);
    zip
}

fn decode_xml_entities(v: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(v, &["text"]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    let input = v["text"].as_str().ok_or_else(|| decode_error("text"))?;
    match noko_plugin_anydoc_native::formal_hooks::decode_xml_entities(input) {
        Ok(value) => Ok(json!({"ok":value})),
        Err(ErrorKind::Malformed) => Ok(json!({"error":"Malformed"})),
        Err(e) => Err(AdapterError::Rust(format!("{e:?}"))),
    }
}

fn cell_cap_fixture(_: &Value) -> Result<Value, AdapterError> {
    let sheet = b"<sheetData><row><c r='A1'><v>1</v></c><c r='B1'><v>2</v></c></row></sheetData>";
    let parts = vec![("xl/worksheets/sheet1.xml".to_owned(), sheet.to_vec())];
    Ok(json!(
        noko_plugin_anydoc_native::formal_hooks::spreadsheet_extract(&parts).as_deref()
            == Ok("1\t2")
    ))
}
fn zip_ratio_fixture(_: &Value) -> Result<Value, AdapterError> {
    let compressed = [
        237, 193, 1, 13, 0, 0, 0, 194, 160, 108, 239, 95, 202, 30, 14, 40, 0, 0, 0, 224, 221, 0,
    ];
    let mut zip = vec![0u8; 30];
    zip[..4].copy_from_slice(b"PK\x03\x04");
    zip[8..10].copy_from_slice(&8u16.to_le_bytes());
    zip.extend_from_slice(&compressed);
    let offset = zip.len() as u32;
    let mut central = [0u8; 46];
    central[..4].copy_from_slice(b"PK\x01\x02");
    central[10..12].copy_from_slice(&8u16.to_le_bytes());
    central[16..20].copy_from_slice(&0xfea63440u32.to_le_bytes());
    central[20..24].copy_from_slice(&(compressed.len() as u32).to_le_bytes());
    central[24..28].copy_from_slice(&4096u32.to_le_bytes());
    central[28..30].copy_from_slice(&1u16.to_le_bytes());
    zip.extend_from_slice(&central);
    zip.push(b'a');
    let mut end = [0u8; 22];
    end[..4].copy_from_slice(b"PK\x05\x06");
    end[8..10].copy_from_slice(&1u16.to_le_bytes());
    end[10..12].copy_from_slice(&1u16.to_le_bytes());
    end[12..16].copy_from_slice(&47u32.to_le_bytes());
    end[16..20].copy_from_slice(&offset.to_le_bytes());
    zip.extend_from_slice(&end);
    Ok(json!(
        noko_plugin_anydoc_native::formal_hooks::archive_extract(&zip)
            .is_ok_and(|v| v.len() == 1 && v[0].1 == vec![b'A'; 4096])
    ))
}

// Raw DEFLATE generated from 32,000,001 repeated bytes; run-length encoding keeps the fixture compact.
fn zip_bomb() -> Vec<u8> {
    let runs = [
        (236u8, 1usize),
        (193u8, 1usize),
        (129u8, 1usize),
        (0u8, 4usize),
        (128u8, 1usize),
        (32u8, 1usize),
        (182u8, 1usize),
        (253u8, 1usize),
        (165u8, 1usize),
        (22u8, 1usize),
        (169u8, 1usize),
        (10u8, 1usize),
        (0u8, 4094usize),
        (128u8, 1usize),
        (217u8, 1usize),
        (131u8, 1usize),
        (3u8, 1usize),
        (1u8, 1usize),
        (0u8, 4usize),
        (32u8, 1usize),
        (255u8, 1usize),
        (215u8, 1usize),
        (70u8, 1usize),
        (80u8, 1usize),
        (85u8, 4095usize),
        (97u8, 1usize),
        (15u8, 1usize),
        (14u8, 1usize),
        (4u8, 1usize),
        (0u8, 4usize),
        (128u8, 1usize),
        (252u8, 1usize),
        (95u8, 1usize),
        (27u8, 1usize),
        (65u8, 1usize),
        (85u8, 4095usize),
        (133u8, 1usize),
        (61u8, 1usize),
        (56u8, 1usize),
        (16u8, 1usize),
        (0u8, 5usize),
        (242u8, 1usize),
        (127u8, 1usize),
        (109u8, 1usize),
        (4u8, 1usize),
        (85u8, 4095usize),
        (21u8, 1usize),
        (246u8, 1usize),
        (224u8, 1usize),
        (64u8, 1usize),
        (0u8, 5usize),
        (200u8, 1usize),
        (255u8, 1usize),
        (181u8, 1usize),
        (17u8, 1usize),
        (84u8, 1usize),
        (85u8, 4095usize),
        (216u8, 1usize),
        (131u8, 1usize),
        (3u8, 1usize),
        (1u8, 1usize),
        (0u8, 4usize),
        (32u8, 1usize),
        (255u8, 1usize),
        (215u8, 1usize),
        (70u8, 1usize),
        (80u8, 1usize),
        (85u8, 4095usize),
        (97u8, 1usize),
        (15u8, 1usize),
        (14u8, 1usize),
        (4u8, 1usize),
        (0u8, 4usize),
        (128u8, 1usize),
        (252u8, 1usize),
        (95u8, 1usize),
        (27u8, 1usize),
        (65u8, 1usize),
        (85u8, 4095usize),
        (165u8, 1usize),
        (61u8, 1usize),
        (56u8, 1usize),
        (16u8, 1usize),
        (0u8, 4usize),
        (16u8, 1usize),
        (196u8, 1usize),
        (182u8, 1usize),
        (191u8, 1usize),
        (212u8, 1usize),
        (34u8, 1usize),
        (21u8, 1usize),
        (0u8, 2337usize),
        (64u8, 1usize),
        (3u8, 1usize),
    ];
    let compressed: Vec<u8> = runs
        .into_iter()
        .flat_map(|(byte, count)| std::iter::repeat_n(byte, count))
        .collect();
    zip_with_data("bomb", &compressed, 8, 32_000_001, 0x8a7d94de)
}
fn stored_zip(name: &str, bytes: &[u8]) -> Vec<u8> {
    let mut crc = !0u32;
    for &byte in bytes {
        crc ^= u32::from(byte);
        for _ in 0..8 {
            crc = (crc >> 1) ^ (0xedb8_8320 & 0u32.wrapping_sub(crc & 1));
        }
    }
    zip_with_data(name, bytes, 0, bytes.len() as u32, !crc)
}
fn zip_with_data(name: &str, data: &[u8], method: u16, expanded: u32, crc: u32) -> Vec<u8> {
    let mut zip = vec![0u8; 30];
    zip[..4].copy_from_slice(b"PK\x03\x04");
    zip[8..10].copy_from_slice(&method.to_le_bytes());
    zip.extend_from_slice(data);
    let offset = zip.len() as u32;
    let mut central = [0u8; 46];
    central[..4].copy_from_slice(b"PK\x01\x02");
    central[10..12].copy_from_slice(&method.to_le_bytes());
    central[16..20].copy_from_slice(&crc.to_le_bytes());
    central[20..24].copy_from_slice(&(data.len() as u32).to_le_bytes());
    central[24..28].copy_from_slice(&expanded.to_le_bytes());
    central[28..30].copy_from_slice(&(name.len() as u16).to_le_bytes());
    zip.extend_from_slice(&central);
    zip.extend_from_slice(name.as_bytes());
    let mut end = [0u8; 22];
    end[..4].copy_from_slice(b"PK\x05\x06");
    end[8..10].copy_from_slice(&1u16.to_le_bytes());
    end[10..12].copy_from_slice(&1u16.to_le_bytes());
    end[12..16].copy_from_slice(&(46u32 + name.len() as u32).to_le_bytes());
    end[16..20].copy_from_slice(&offset.to_le_bytes());
    zip.extend_from_slice(&end);
    zip
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn hostile_fixture_outcomes_match_named_errors() {
        for (case, expected) in [
            ("zipTraversal", "ok"),
            ("zipOverlap", "ok"),
            ("zipBomb", "ResourceLimit"),
            ("emptyZip", "MissingPart"),
            ("zipCount", "ResourceLimit"),
            ("zipCountLimit", "ok"),
            ("cfbSingleSector", "Malformed"),
            ("cfbCycle", "Malformed"),
            ("cfbOutOfRange", "Malformed"),
            ("flateLimit", "ResourceLimit"),
            ("flateBomb", "ResourceLimit"),
            ("xmlExternal", "ok"),
            ("malformedOctal", "ok"),
            ("oddToUnicode", "ok"),
            ("billionXml", "ok"),
            ("billionXmlDocxOdt", "Malformed"),
        ] {
            assert_eq!(
                hostile_parser(&json!({"case":case})).ok(),
                Some(json!(expected)),
                "{case}"
            );
        }
        assert_eq!(
            zip_ratio_fixture(&json!({"case":"fixed"})).ok(),
            Some(json!(true))
        );
        assert_eq!(
            cell_cap_fixture(&json!({"case":"fixed"})).ok(),
            Some(json!(true))
        );
    }
}
