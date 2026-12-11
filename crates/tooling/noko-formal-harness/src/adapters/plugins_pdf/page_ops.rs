//! Page-operation observations through public PDF APIs.
use crate::adapter::{AdapterEntry, AdapterError, AdapterKind, Exemption};
use lopdf::{Document, Stream, dictionary};
use noko_plugin_pdf_core::{
    ErrorKind, Limits,
    load::{Budget, decode_stream_limited},
};
use serde_json::{Value, json};

pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: "Plugins.Pdf.PageOps",
        function: "mergeWithinLimits",
        kind: AdapterKind::Relational {
            call: merge_within_limits,
            relation: |_, a, b| a == b,
            why: "Real synthetic documents have known counts and no orphan objects.",
        },
    },
    AdapterEntry {
        module: "Plugins.Pdf.PageOps",
        function: "clearMetadata",
        kind: AdapterKind::Relational {
            call: clear_metadata,
            relation: |_, a, b| a == b,
            why: "Metadata is cleared from a serialized PDF and inspected after reload.",
        },
    },
    AdapterEntry {
        module: "Plugins.Pdf.PageOps",
        function: "defaultEncryption",
        kind: AdapterKind::Exempt(Exemption::NeedsHook {
            crate_name: "noko-plugin-pdf-cli-full",
            item: "default encryption selection",
            why: "Default selection occurs in the private CLI write-operation dispatcher; the write API requires an explicit algorithm.",
        }),
    },
    AdapterEntry {
        module: "Plugins.Pdf.PageOps",
        function: "setMetadata",
        kind: AdapterKind::Relational {
            call: set_metadata,
            relation: |_, a, b| a == b,
            why: "Metadata is written and read back from a serialized PDF.",
        },
    },
    AdapterEntry {
        module: "Plugins.Pdf.PageOps",
        function: "metadataPatchKey",
        kind: AdapterKind::Relational {
            call: metadata_patch_key,
            relation: |_, a, b| a == b,
            why: "The actual metadata writer determines whether the field is patched.",
        },
    },
    AdapterEntry {
        module: "Plugins.Pdf.PageOps",
        function: "dedupeNames",
        kind: AdapterKind::Direct { call: dedupe_names },
    },
    AdapterEntry {
        module: "Plugins.Pdf.PageOps",
        function: "splitEach",
        kind: AdapterKind::Relational {
            call: split_each,
            relation: |_, a, b| a == b,
            why: "Each serialized page retains its source page marker.",
        },
    },
    AdapterEntry {
        module: "Plugins.Pdf.PageOps",
        function: "parsePermutation",
        kind: AdapterKind::Direct {
            call: parse_permutation,
        },
    },
    AdapterEntry {
        module: "Plugins.Pdf.PageOps",
        function: "splitRanges",
        kind: AdapterKind::Relational {
            call: split_ranges,
            relation: |_, a, b| a == b,
            why: "Output pages retain markers identifying their source pages.",
        },
    },
    AdapterEntry {
        module: "Plugins.Pdf.PageOps",
        function: "rotate",
        kind: AdapterKind::Relational {
            call: rotate,
            relation: |_, a, b| a == b,
            why: "A page inherits its rotation from its parent and is rotated by the writer.",
        },
    },
    AdapterEntry {
        module: "Plugins.Pdf.PageOps",
        function: "saveBounded",
        kind: AdapterKind::Relational {
            call: save_bounded,
            relation: |_, a, b| a == b,
            why: "A real PDF is serialized with the requested output limit.",
        },
    },
    AdapterEntry {
        module: "Plugins.Pdf.PageOps",
        function: "decodeBudget",
        kind: AdapterKind::Direct {
            call: decode_budget,
        },
    },
    AdapterEntry {
        module: "Plugins.Pdf.PageOps",
        function: "encryptionAllowed",
        kind: AdapterKind::Relational {
            call: encryption_allowed,
            relation: |_, a, b| a == b,
            why: "The public encryption writer observes admission for each supported algorithm.",
        },
    },
];
fn number(input: &Value, field: &str) -> Result<u64, AdapterError> {
    let v = input
        .get(field)
        .ok_or_else(|| AdapterError::Decode(format!("missing {field}")))?;
    crate::canon::decode_u64(v).map_err(|e| AdapterError::Decode(e.to_string()))
}
fn merge_fixture(pages: u64, extras: u64) -> noko_plugin_pdf_core::load::LoadedDocument {
    let mut doc = Document::with_version("1.7");
    let parent = doc.new_object_id();
    let mut kids = Vec::new();
    for _ in 0..pages {
        let id = doc.add_object(dictionary! { "Type" => "Page", "Parent" => parent });
        kids.push(lopdf::Object::Reference(id));
    }
    doc.objects.insert(
        parent,
        lopdf::Object::Dictionary(dictionary! {
            "Type" => "Pages", "Count" => pages as i64, "Kids" => kids,
            "MediaBox" => vec![0.into(), 0.into(), 612.into(), 792.into()]
        }),
    );
    let refs: Vec<lopdf::Object> = (0..extras)
        .map(|_| lopdf::Object::Reference(doc.add_object(dictionary! {})))
        .collect();
    let root =
        doc.add_object(dictionary! { "Type" => "Catalog", "Pages" => parent, "Extras" => refs });
    doc.trailer.set("Root", root);
    noko_plugin_pdf_core::load::LoadedDocument {
        doc,
        encrypted: false,
        input_len: 0,
    }
}

fn merge_within_limits(input: &Value) -> Result<Value, AdapterError> {
    let pages = number(input, "pages")?;
    let objects = number(input, "objects")?;
    if pages > 32 || objects < pages + 4 || objects > pages + 36 {
        return Err(AdapterError::Domain(
            "merge fixture count outside realizable domain".into(),
        ));
    }
    let documents = vec![
        merge_fixture(pages / 2, objects - pages - 4),
        merge_fixture(pages - pages / 2, 0),
    ];
    let limits = Limits {
        max_pages: number(input, "maxPages")?,
        max_objects: number(input, "maxObjects")?,
        ..Limits::default()
    };
    match noko_plugin_pdf_write::merge(documents, &limits) {
        Ok(_) => Ok(Value::Bool(true)),
        Err(error) if error.kind == ErrorKind::LimitExceeded => Ok(Value::Bool(false)),
        Err(error) => Err(AdapterError::Rust(error.to_string())),
    }
}

fn encryption_allowed(input: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_pdf_write::crypt::{Algorithm, EncryptRequest};
    let algorithm_name = input.get("algorithm").and_then(Value::as_str);
    if matches!(algorithm_name, Some("v1" | "r5")) {
        return legacy_encryption_allowed(algorithm_name == Some("v1"));
    }
    let algorithm = match algorithm_name {
        Some("aes256") => Algorithm::Aes256,
        Some("aes128") => Algorithm::Aes128,
        Some("rc4_128") => Algorithm::Rc4_128,
        _ => {
            return Err(AdapterError::Domain(
                "encryption variant is outside writer API".into(),
            ));
        }
    };
    let flag = input
        .get("allowLegacyRc4")
        .and_then(Value::as_bool)
        .ok_or_else(|| AdapterError::Decode("missing allowLegacyRc4".into()))?;
    let limits = Limits::default();
    let bytes = noko_plugin_pdf_core::synth::simple(1, "fixture");
    let doc = noko_plugin_pdf_core::load::load_document(&bytes, &limits, None, false)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let request = EncryptRequest {
        algorithm,
        user_password: "fixture".into(),
        owner_password: None,
        allow_legacy_rc4: flag,
    };
    match noko_plugin_pdf_write::crypt::encrypt(doc, request, &limits) {
        Ok(_) => Ok(Value::Bool(true)),
        Err(error) if error.kind == ErrorKind::Unsupported => Ok(Value::Bool(false)),
        Err(error) => Err(AdapterError::Rust(error.to_string())),
    }
}

#[allow(deprecated)]
fn legacy_encryption_allowed(v1: bool) -> Result<Value, AdapterError> {
    use lopdf::encryption::crypt_filters::{Aes256CryptFilter, CryptFilter};
    use lopdf::{EncryptionState, EncryptionVersion, Permissions};
    use std::{collections::BTreeMap, sync::Arc};
    let mut doc = Document::load_mem(&noko_plugin_pdf_core::synth::simple(1, "fixture"))
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let id = lopdf::Object::string_literal("fixture-id");
    doc.trailer.set("ID", vec![id.clone(), id]);
    let key = [42u8; 32];
    let filters: BTreeMap<Vec<u8>, Arc<dyn CryptFilter>> = BTreeMap::from([(
        b"StdCF".to_vec(),
        Arc::new(Aes256CryptFilter) as Arc<dyn CryptFilter>,
    )]);
    let version = if v1 {
        EncryptionVersion::V1 {
            document: &doc,
            owner_password: "owner",
            user_password: "user",
            permissions: Permissions::all(),
        }
    } else {
        EncryptionVersion::R5 {
            encrypt_metadata: true,
            crypt_filters: filters,
            file_encryption_key: &key,
            stream_filter: b"StdCF".to_vec(),
            string_filter: b"StdCF".to_vec(),
            owner_password: "owner",
            user_password: "user",
            permissions: Permissions::all(),
        }
    };
    let state =
        EncryptionState::try_from(version).map_err(|e| AdapterError::Rust(e.to_string()))?;
    doc.encrypt(&state)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let mut bytes = Vec::new();
    doc.save_to(&mut bytes)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    match noko_plugin_pdf_core::load::load_document(&bytes, &Limits::default(), Some("user"), false)
    {
        Ok(_) => Ok(Value::Bool(true)),
        Err(error) if error.kind == ErrorKind::Unsupported => Ok(Value::Bool(false)),
        Err(error) => Err(AdapterError::Rust(error.to_string())),
    }
}

fn fixture(payload_len: usize) -> Document {
    let mut doc = Document::with_version("1.7");
    if payload_len > 0 {
        doc.add_object(Stream::new(dictionary! {}, vec![b'x'; payload_len]));
    }
    doc
}
fn serialized_size(payload_len: usize) -> u64 {
    let mut bytes = Vec::new();
    fixture(payload_len)
        .save_to(&mut bytes)
        .expect("fixture serialization");
    bytes.len() as u64
}
pub(crate) fn fixture_sizes() -> Vec<u64> {
    [0, 32, 512].into_iter().map(serialized_size).collect()
}
fn save_bounded(input: &Value) -> Result<Value, AdapterError> {
    let size = number(input, "size")?;
    let limit = number(input, "limit")?;
    let payload_len = [0, 32, 512]
        .into_iter()
        .find(|&len| serialized_size(len) == size)
        .ok_or_else(|| {
            AdapterError::Domain("size must equal a serializable fixture size".into())
        })?;
    let limits = Limits {
        max_output_bytes: limit,
        ..Limits::default()
    };
    match noko_plugin_pdf_write::save_bounded(&mut fixture(payload_len), &limits) {
        Ok(bytes) => Ok(Value::String(bytes.len().to_string())),
        Err(error) if error.kind == ErrorKind::LimitExceeded => Ok(Value::Null),
        Err(error) => Err(AdapterError::Rust(error.to_string())),
    }
}
fn decode_budget(input: &Value) -> Result<Value, AdapterError> {
    let size = number(input, "size")?;
    let size = usize::try_from(size).map_err(|e| AdapterError::Domain(e.to_string()))?;
    if size > 65536 {
        return Err(AdapterError::Domain(
            "stream fixture exceeds 65536 bytes".into(),
        ));
    }
    let mut budget = Budget {
        remaining: number(input, "remaining")?,
        max_stream_bytes: number(input, "maxStreamBytes")?,
    };
    let mut stream = Stream::new(dictionary! {}, vec![0; size]);
    if size == 65536 {
        stream
            .compress()
            .map_err(|e| AdapterError::Rust(e.to_string()))?;
    }
    match decode_stream_limited(&stream, &mut budget) {
        Ok(_) => Ok(
            json!({"remaining":budget.remaining.to_string(), "maxStreamBytes":budget.max_stream_bytes.to_string()}),
        ),
        Err(error) if error.kind == ErrorKind::LimitExceeded => Ok(Value::Null),
        Err(error) => Err(AdapterError::Rust(error.to_string())),
    }
}

fn rotate(input: &Value) -> Result<Value, AdapterError> {
    let integer = |field: &str| -> Result<i64, AdapterError> {
        let value = input
            .get(field)
            .ok_or_else(|| AdapterError::Decode(format!("missing {field}")))?;
        crate::canon::decode_i64(value).map_err(|e| AdapterError::Decode(e.to_string()))
    };
    let inherited = integer("inherited")?;
    let degrees = integer("degrees")?;
    let degrees = i32::try_from(degrees).map_err(|e| AdapterError::Domain(e.to_string()))?;
    if inherited.checked_add(i64::from(degrees)).is_none() {
        return Err(AdapterError::Domain("rotation sum overflows i64".into()));
    }
    let limits = Limits::default();
    let bytes = noko_plugin_pdf_core::synth::simple(1, "fixture");
    let mut doc = noko_plugin_pdf_core::load::load_document(&bytes, &limits, None, false)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let page = noko_plugin_pdf_core::load::page_ids(&doc)[0];
    let parent = doc
        .doc
        .get_dictionary(page)
        .map_err(|e| AdapterError::Rust(e.to_string()))?
        .get(b"Parent")
        .and_then(lopdf::Object::as_reference)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    doc.doc
        .get_dictionary_mut(parent)
        .map_err(|e| AdapterError::Rust(e.to_string()))?
        .set("Rotate", inherited);
    let bytes = match noko_plugin_pdf_write::rotate(doc, &[1], degrees, &limits) {
        Ok(bytes) => bytes,
        Err(error) if error.kind == ErrorKind::Usage => return Ok(Value::Null),
        Err(error) => return Err(AdapterError::Rust(error.to_string())),
    };
    let doc = noko_plugin_pdf_core::load::load_document(&bytes, &limits, None, false)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let page = noko_plugin_pdf_core::load::page_ids(&doc)[0];
    let rotation = doc
        .doc
        .get_dictionary(page)
        .and_then(|dict| dict.get(b"Rotate"))
        .and_then(lopdf::Object::as_i64)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    Ok(Value::String(rotation.to_string()))
}

fn parse_permutation(input: &Value) -> Result<Value, AdapterError> {
    let spec = input
        .get("spec")
        .and_then(Value::as_str)
        .ok_or_else(|| AdapterError::Decode("missing spec".into()))?;
    let count = u32::try_from(number(input, "pageCount")?)
        .map_err(|e| AdapterError::Domain(e.to_string()))?;
    match noko_plugin_pdf_core::selection::parse_permutation(spec, count) {
        Ok(pages) => Ok(Value::Array(
            pages
                .into_iter()
                .map(|n| Value::String(n.to_string()))
                .collect(),
        )),
        Err(error) if error.kind == ErrorKind::Usage => Ok(Value::Null),
        Err(error) => Err(AdapterError::Rust(error.to_string())),
    }
}

fn clear_metadata(input: &Value) -> Result<Value, AdapterError> {
    let limits = Limits::default();
    let bytes = noko_plugin_pdf_core::synth::simple(1, "fixture");
    let mut doc = noko_plugin_pdf_core::load::load_document(&bytes, &limits, None, false)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    if let Some(info) = input.get("info").and_then(Value::as_array) {
        let mut dictionary = lopdf::Dictionary::new();
        for pair in info {
            let pair = pair
                .as_array()
                .filter(|p| p.len() == 2)
                .ok_or_else(|| AdapterError::Decode("invalid info pair".into()))?;
            let key = pair[0]
                .as_str()
                .ok_or_else(|| AdapterError::Decode("invalid info key".into()))?;
            let value = pair[1]
                .as_str()
                .ok_or_else(|| AdapterError::Decode("invalid info value".into()))?;
            dictionary.set(key, lopdf::Object::string_literal(value));
        }
        let id = doc.doc.add_object(dictionary);
        doc.doc.trailer.set("Info", id);
    }
    if let Some(xmp) = input.get("xmp").and_then(Value::as_str) {
        let id = doc.doc.add_object(Stream::new(
            dictionary! { "Type" => "Metadata", "Subtype" => "XML" },
            xmp.as_bytes().to_vec(),
        ));
        let root = doc
            .doc
            .trailer
            .get(b"Root")
            .and_then(lopdf::Object::as_reference)
            .map_err(|e| AdapterError::Rust(e.to_string()))?;
        doc.doc
            .get_dictionary_mut(root)
            .map_err(|e| AdapterError::Rust(e.to_string()))?
            .set("Metadata", id);
    }
    let bytes = noko_plugin_pdf_write::clear_metadata(doc, &limits)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let doc = noko_plugin_pdf_core::load::load_document(&bytes, &limits, None, false)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let info = doc.doc.trailer.get(b"Info").is_ok();
    let root = doc
        .doc
        .trailer
        .get(b"Root")
        .and_then(lopdf::Object::as_reference)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let xmp = doc
        .doc
        .get_dictionary(root)
        .map_err(|e| AdapterError::Rust(e.to_string()))?
        .get(b"Metadata")
        .is_ok();
    if info || xmp {
        return Err(AdapterError::Rust(
            "metadata remained after clearing".into(),
        ));
    }
    Ok(json!({"info":null,"xmp":null}))
}

fn metadata_patch_key(input: &Value) -> Result<Value, AdapterError> {
    let key = input
        .get("key")
        .and_then(Value::as_str)
        .ok_or_else(|| AdapterError::Decode("missing key".into()))?;
    let observed = set_metadata(&json!({"old":null,"key":key,"value":"patched","query":key}))?;
    Ok(Value::Bool(observed == json!("patched")))
}

fn set_metadata(input: &Value) -> Result<Value, AdapterError> {
    let get = |field: &str| {
        input
            .get(field)
            .and_then(Value::as_str)
            .ok_or_else(|| AdapterError::Decode(format!("missing {field}")))
    };
    let key = get("key")?;
    let value = get("value")?;
    let query = get("query")?;
    if !key.is_ascii()
        || !value.is_ascii()
        || !query.is_ascii()
        || input
            .get("old")
            .and_then(Value::as_str)
            .is_some_and(|s| !s.is_ascii())
    {
        return Err(AdapterError::Domain(
            "metadata fixture requires ASCII".into(),
        ));
    }
    let limits = Limits::default();
    let bytes = noko_plugin_pdf_core::synth::simple(1, "fixture");
    let mut doc = noko_plugin_pdf_core::load::load_document(&bytes, &limits, None, false)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    if let Some(old) = input.get("old").and_then(Value::as_str) {
        let mut info = lopdf::Dictionary::new();
        info.set(query, lopdf::Object::string_literal(old));
        let id = doc.doc.add_object(info);
        doc.doc.trailer.set("Info", id);
    }
    let mut patch = noko_plugin_pdf_write::MetadataPatch::default();
    match key {
        "Title" => patch.title = Some(value.to_owned()),
        "Author" => patch.author = Some(value.to_owned()),
        "Subject" => patch.subject = Some(value.to_owned()),
        "Keywords" => patch.keywords = Some(value.to_owned()),
        "Creator" => patch.creator = Some(value.to_owned()),
        "Producer" => patch.producer = Some(value.to_owned()),
        _ => {}
    }
    let bytes = noko_plugin_pdf_write::set_metadata(doc, &patch, &limits)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let doc = noko_plugin_pdf_core::load::load_document(&bytes, &limits, None, false)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let observed = doc
        .doc
        .trailer
        .get(b"Info")
        .ok()
        .and_then(|info| doc.doc.dereference(info).ok())
        .and_then(|(_, obj)| obj.as_dict().ok())
        .and_then(|dict| dict.get(query.as_bytes()).ok())
        .and_then(|obj| obj.as_str().ok())
        .map(|bytes| String::from_utf8_lossy(bytes).into_owned());
    Ok(json!(observed))
}

fn dedupe_names(input: &Value) -> Result<Value, AdapterError> {
    let names: Vec<String> = serde_json::from_value(
        input
            .get("names")
            .cloned()
            .ok_or_else(|| AdapterError::Decode("missing names".into()))?,
    )
    .map_err(|e| AdapterError::Decode(e.to_string()))?;
    Ok(json!(noko_plugin_pdf_core::names::dedupe_names(&names)))
}

fn split_ranges(input: &Value) -> Result<Value, AdapterError> {
    split(input, false)
}

fn split_each(input: &Value) -> Result<Value, AdapterError> {
    split(input, true)
}

fn split(input: &Value, each: bool) -> Result<Value, AdapterError> {
    let page_count = u32::try_from(number(input, "pageCount")?)
        .map_err(|e| AdapterError::Domain(e.to_string()))?;
    if page_count == 0 || page_count > 64 {
        return Err(AdapterError::Domain(
            "page count outside fixture domain".into(),
        ));
    }
    let empty = Vec::new();
    let values = if each {
        &empty
    } else {
        input
            .get("ranges")
            .and_then(Value::as_array)
            .ok_or_else(|| AdapterError::Decode("missing ranges".into()))?
    };
    let ranges: Vec<Vec<u32>> = values
        .iter()
        .map(|range| {
            range
                .as_array()
                .ok_or_else(|| AdapterError::Decode("invalid range".into()))?
                .iter()
                .map(|v| {
                    let n = crate::canon::decode_u64(v)
                        .map_err(|e| AdapterError::Decode(e.to_string()))?;
                    u32::try_from(n).map_err(|e| AdapterError::Domain(e.to_string()))
                })
                .collect()
        })
        .collect::<Result<_, _>>()?;
    let limits = Limits {
        max_extracted_files: number(input, "maxFiles")?,
        ..Limits::default()
    };
    let bytes = noko_plugin_pdf_core::synth::many_pages(page_count);
    let mut doc = noko_plugin_pdf_core::load::load_document(&bytes, &limits, None, false)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    for (index, page) in noko_plugin_pdf_core::load::page_ids(&doc)
        .into_iter()
        .enumerate()
    {
        doc.doc
            .get_dictionary_mut(page)
            .map_err(|e| AdapterError::Rust(e.to_string()))?
            .set("NokoPage", (index + 1) as i64);
    }
    let output = match if each {
        noko_plugin_pdf_write::split_each(doc, &limits)
    } else {
        noko_plugin_pdf_write::split_ranges(doc, ranges, &limits)
    } {
        Ok(output) => output,
        Err(error) if matches!(error.kind, ErrorKind::Usage | ErrorKind::LimitExceeded) => {
            return Ok(Value::Null);
        }
        Err(error) => return Err(AdapterError::Rust(error.to_string())),
    };
    let mut result = Vec::new();
    for bytes in output {
        let doc = noko_plugin_pdf_core::load::load_document(&bytes, &limits, None, false)
            .map_err(|e| AdapterError::Rust(e.to_string()))?;
        let pages: Vec<Value> = noko_plugin_pdf_core::load::page_ids(&doc)
            .into_iter()
            .map(|id| {
                let n = doc
                    .doc
                    .get_dictionary(id)
                    .and_then(|d| d.get(b"NokoPage"))
                    .and_then(lopdf::Object::as_i64)
                    .map_err(|e| AdapterError::Rust(e.to_string()))?;
                Ok(Value::String(n.to_string()))
            })
            .collect::<Result<_, AdapterError>>()?;
        result.push(Value::Array(pages));
    }
    Ok(Value::Array(result))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn save_fixture_observes_exact_limit() {
        for size in fixture_sizes() {
            assert_eq!(
                save_bounded(&json!({"size":size.to_string(),"limit":size.to_string()})).unwrap(),
                json!(size.to_string())
            );
            assert_eq!(
                save_bounded(&json!({"size":size.to_string(),"limit":(size - 1).to_string()}))
                    .unwrap(),
                Value::Null
            );
        }
    }

    #[test]
    fn decode_observes_both_limits_and_consumes_budget() {
        assert_eq!(
            decode_budget(&json!({"remaining":"4","maxStreamBytes":"3","size":"3"})).unwrap(),
            json!({"remaining":"1","maxStreamBytes":"3"})
        );
        assert_eq!(
            decode_budget(&json!({"remaining":"4","maxStreamBytes":"2","size":"3"})).unwrap(),
            Value::Null
        );
        assert_eq!(
            decode_budget(&json!({"remaining":"2","maxStreamBytes":"4","size":"3"})).unwrap(),
            Value::Null
        );
        assert_eq!(
            decode_budget(&json!({"remaining":"32","maxStreamBytes":"32","size":"65536"})).unwrap(),
            Value::Null
        );
    }
}
