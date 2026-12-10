use crate::adapter::{AdapterEntry, AdapterError, AdapterKind};
use noko_plugin_pdf_core::{
    self as pdf, ErrorKind, Limits,
    policy::{self, Operation, OutputRequest, Tier},
};
use serde_json::{Value, json};
const MODULE: &str = "Plugins.SocialWebApple.PdfPolicy";
macro_rules! entry {
    ($name:literal, $fun:ident) => {
        AdapterEntry {
            module: MODULE,
            function: $name,
            kind: AdapterKind::Direct { call: $fun },
        }
    };
}
pub const ENTRIES: &[AdapterEntry] = &[
    entry!("kindName", kind_name),
    entry!("exitCode", exit_code),
    entry!("validPdfLimits", limits),
    entry!("isWrite", is_write),
    entry!("admit", admit),
    entry!("decideOutput", decide_output),
    entry!("parsePageSelection", parse_page_selection),
    entry!("sanitizeEmbeddedName", sanitize_embedded_name),
];
fn keys(v: &Value, k: &[&str]) -> Result<(), AdapterError> {
    crate::canon::exact_keys(v, k)
        .map(|_| ())
        .map_err(|e| AdapterError::Decode(e.to_string()))
}
fn field<'a>(v: &'a Value, k: &str) -> Result<&'a Value, AdapterError> {
    v.get(k).ok_or_else(|| AdapterError::Decode(k.into()))
}
fn string<'a>(v: &'a Value, k: &str) -> Result<&'a str, AdapterError> {
    field(v, k)?
        .as_str()
        .ok_or_else(|| AdapterError::Decode(k.into()))
}
fn nat(v: &Value, k: &str) -> Result<u64, AdapterError> {
    crate::canon::decode_u64(field(v, k)?).map_err(|e| AdapterError::Decode(e.to_string()))
}
fn boolean(v: &Value, k: &str) -> Result<bool, AdapterError> {
    field(v, k)?
        .as_bool()
        .ok_or_else(|| AdapterError::Decode(k.into()))
}
fn variant(v: &Value) -> Result<&str, AdapterError> {
    keys(v, &["kind", "fields"])?;
    keys(field(v, "fields")?, &[])?;
    string(v, "kind")
}
fn tag(s: &str) -> Value {
    json!({"kind":s,"fields":{}})
}
fn error(v: &Value) -> Result<ErrorKind, AdapterError> {
    Ok(match variant(v)? {
        "usage" => ErrorKind::Usage,
        "policyDenied" => ErrorKind::PolicyDenied,
        "tierDenied" => ErrorKind::TierDenied,
        "outputExists" => ErrorKind::OutputExists,
        "pathEscape" => ErrorKind::PathEscape,
        "invalidPdf" => ErrorKind::InvalidPdf,
        "unsupported" => ErrorKind::Unsupported,
        "limitExceeded" => ErrorKind::LimitExceeded,
        "timeout" => ErrorKind::Timeout,
        "passwordRequired" => ErrorKind::PasswordRequired,
        "wrongPassword" => ErrorKind::WrongPassword,
        "io" => ErrorKind::Io,
        "libraryPanic" => ErrorKind::LibraryPanic,
        "workerFailed" => ErrorKind::WorkerFailed,
        "internal" => ErrorKind::Internal,
        _ => return Err(AdapterError::Decode("error kind".into())),
    })
}
fn operation(v: &Value) -> Result<Operation, AdapterError> {
    Ok(match variant(v)? {
        "info" => Operation::Info,
        "outline" => Operation::Outline,
        "text" => Operation::Text,
        "pages" => Operation::Pages,
        "attachments" => Operation::Attachments,
        "images" => Operation::Images,
        "extractAttachments" => Operation::ExtractAttachments,
        "extractImages" => Operation::ExtractImages,
        "validate" => Operation::Validate,
        "merge" => Operation::Merge,
        "split" => Operation::Split,
        "extractPages" => Operation::ExtractPages,
        "deletePages" => Operation::DeletePages,
        "reorder" => Operation::Reorder,
        "rotate" => Operation::Rotate,
        "setMetadata" => Operation::SetMetadata,
        "optimize" => Operation::Optimize,
        "decrypt" => Operation::Decrypt,
        "encrypt" => Operation::Encrypt,
        "workflowRead" => Operation::WorkflowRead,
        "workflowWrite" => Operation::WorkflowWrite,
        _ => return Err(AdapterError::Decode("operation".into())),
    })
}
fn kind_name(v: &Value) -> Result<Value, AdapterError> {
    keys(v, &["k"])?;
    Ok(json!(pdf::kind_name(error(field(v, "k")?)?)))
}
fn exit_code(v: &Value) -> Result<Value, AdapterError> {
    keys(v, &["k"])?;
    Ok(json!(pdf::exit_code(error(field(v, "k")?)?).to_string()))
}
fn limits(v: &Value) -> Result<Value, AdapterError> {
    keys(v, &["l"])?;
    let l = field(v, "l")?;
    keys(
        l,
        &[
            "maxInputBytes",
            "maxObjects",
            "maxPages",
            "maxStreamBytes",
            "maxTotalDecompressedBytes",
            "maxOutputBytes",
            "maxTextBytes",
            "maxExtractedFiles",
            "maxMergeInputs",
            "timeoutMs",
        ],
    )?;
    Ok(json!(
        Limits {
            max_input_bytes: nat(l, "maxInputBytes")?,
            max_objects: nat(l, "maxObjects")?,
            max_pages: nat(l, "maxPages")?,
            max_stream_bytes: nat(l, "maxStreamBytes")?,
            max_total_decompressed_bytes: nat(l, "maxTotalDecompressedBytes")?,
            max_output_bytes: nat(l, "maxOutputBytes")?,
            max_text_bytes: nat(l, "maxTextBytes")?,
            max_extracted_files: nat(l, "maxExtractedFiles")?,
            max_merge_inputs: nat(l, "maxMergeInputs")?,
            timeout_ms: nat(l, "timeoutMs")?
        }
        .validate()
        .is_ok()
    ))
}
fn is_write(v: &Value) -> Result<Value, AdapterError> {
    keys(v, &["op"])?;
    Ok(json!(policy::operation_is_write(operation(field(
        v, "op"
    )?)?)))
}
fn outcome(r: Result<(), pdf::PdfError>) -> Value {
    match r {
        Ok(()) => Value::Null,
        Err(e) => tag(pdf::kind_name(e.kind)),
    }
}
fn admit(v: &Value) -> Result<Value, AdapterError> {
    keys(v, &["tier", "op", "pluginMode"])?;
    let tier = match variant(field(v, "tier")?)? {
        "reader" => Tier::Reader,
        "full" => Tier::Full,
        _ => return Err(AdapterError::Decode("tier".into())),
    };
    Ok(outcome(policy::admit(
        tier,
        operation(field(v, "op")?)?,
        boolean(v, "pluginMode")?,
    )))
}
fn decide_output(v: &Value) -> Result<Value, AdapterError> {
    keys(v, &["r"])?;
    let r = field(v, "r")?;
    keys(
        r,
        &[
            "inPlace",
            "inPlaceFlag",
            "targetExists",
            "force",
            "sameAsInput",
            "pluginMode",
        ],
    )?;
    Ok(outcome(policy::decide_output(&OutputRequest {
        in_place: boolean(r, "inPlace")?,
        in_place_flag: boolean(r, "inPlaceFlag")?,
        target_exists: boolean(r, "targetExists")?,
        force: boolean(r, "force")?,
        same_as_input: boolean(r, "sameAsInput")?,
        plugin_mode: boolean(r, "pluginMode")?,
    })))
}
fn parse_page_selection(v: &Value) -> Result<Value, AdapterError> {
    keys(v, &["spec", "pageCount"])?;
    let n = u32::try_from(nat(v, "pageCount")?)
        .map_err(|_| AdapterError::Domain("pageCount".into()))?;
    Ok(
        match pdf::selection::parse_page_selection(string(v, "spec")?, n) {
            Ok(pages) => json!(pages.iter().map(u32::to_string).collect::<Vec<_>>()),
            Err(_) => Value::Null,
        },
    )
}
fn sanitize_embedded_name(v: &Value) -> Result<Value, AdapterError> {
    keys(v, &["raw", "index"])?;
    let index =
        usize::try_from(nat(v, "index")?).map_err(|_| AdapterError::Domain("index".into()))?;
    Ok(json!(pdf::names::sanitize_embedded_name(
        string(v, "raw")?,
        index
    )))
}
#[cfg(test)]
mod tests {
    #[test]
    fn replay_pdf_policy() {
        let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../../testdata/formal/Plugins.SocialWebApple.PdfPolicy.jsonl");
        crate::vectors::replay_vectors(&path).expect("PdfPolicy vectors must replay");
    }
}
