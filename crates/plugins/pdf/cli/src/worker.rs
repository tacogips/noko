use crate::{WriteOps, WriteOutcome};
use noko_plugin_pdf_core::{
    ErrorKind, Limits, PdfError,
    load::{Budget, load_document, page_ids},
    selection::parse_page_selection,
};
use serde_json::{Value, json};

fn value<T: serde::Serialize>(v: T) -> Result<Value, PdfError> {
    serde_json::to_value(v).map_err(|_| PdfError::new(ErrorKind::Internal, "serialization failed"))
}
pub fn execute(
    operation: &str,
    bytes: Vec<Vec<u8>>,
    password: Option<&str>,
    repair: bool,
    params: &Value,
    limits: &Limits,
    ops: Option<&dyn WriteOps>,
) -> Result<WriteOutcome, PdfError> {
    if bytes.is_empty() {
        return Err(PdfError::new(ErrorKind::Usage, "input required"));
    }
    if operation == "validate" {
        return Ok(WriteOutcome {
            files: vec![],
            report: value(noko_plugin_pdf_read::validate_structure(&bytes[0], limits))?,
        });
    }
    let mut docs = bytes
        .iter()
        .map(|b| load_document(b, limits, password, repair))
        .collect::<Result<Vec<_>, _>>()?;
    if matches!(
        operation,
        "merge"
            | "split"
            | "extract-pages"
            | "delete-pages"
            | "reorder"
            | "rotate"
            | "set-metadata"
            | "clear-metadata"
            | "optimize"
            | "encrypt"
            | "decrypt"
    ) {
        return ops
            .ok_or_else(|| PdfError::new(ErrorKind::TierDenied, "operation requires full tier"))?
            .execute(operation, docs, params, limits);
    }
    let doc = docs.remove(0);
    let count = page_ids(&doc).len() as u32;
    let pages = if let Some(spec) = params.get("pages").and_then(Value::as_str) {
        parse_page_selection(spec, count)?
    } else {
        (1..=count).collect()
    };
    let mut budget = Budget::new(limits);
    let mut files = Vec::new();
    let report = match operation {
        "info" => value(noko_plugin_pdf_read::info(&doc, limits)?)?,
        "outline" => value(noko_plugin_pdf_read::outline(&doc, limits)?)?,
        "pages" => value(noko_plugin_pdf_read::page_geometry(&doc, limits)?)?,
        "text" => {
            let text = noko_plugin_pdf_read::extract_text(&doc, &pages, limits, &mut budget)?;
            if text
                .pages
                .iter()
                .any(|page| page.error_kind == Some(ErrorKind::LimitExceeded))
            {
                return Err(PdfError::new(
                    ErrorKind::LimitExceeded,
                    "PDF limit exceeded",
                ));
            }
            value(text)?
        }
        "attachments" => value(noko_plugin_pdf_read::list_attachments(&doc, limits)?)?,
        "images" => value(noko_plugin_pdf_read::list_images(&doc, &pages)?)?,
        "extract-attachments" | "extract-images" => {
            let blobs = if operation == "extract-attachments" {
                noko_plugin_pdf_read::extract_attachments(&doc, limits, &mut budget)?
            } else {
                noko_plugin_pdf_read::extract_images(&doc, &pages, limits, &mut budget)?
            };
            let names: Vec<_> = blobs.iter().map(|b| b.file_name.clone()).collect();
            files = blobs.into_iter().map(|b| (b.file_name, b.bytes)).collect();
            json!({"files":names})
        }
        _ => return Err(PdfError::new(ErrorKind::Usage, "unknown operation")),
    };
    Ok(WriteOutcome { files, report })
}

#[derive(serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct WorkerRequest {
    pub operation: String,
    pub limits: Limits,
    pub inputs: Vec<String>,
    pub password: Option<String>,
    #[serde(default)]
    pub repair: bool,
    pub params: Value,
}

#[derive(serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct WorkerFile {
    pub name: String,
    pub base64: String,
}

#[derive(serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct WorkerError {
    pub kind: String,
    pub message: String,
}

#[derive(serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct WorkerResponse {
    pub ok: bool,
    #[serde(default)]
    pub result: Value,
    #[serde(default)]
    pub files: Vec<WorkerFile>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<WorkerError>,
}

const B64: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

pub(crate) fn encode(data: &[u8]) -> String {
    let mut output = String::with_capacity(data.len().saturating_add(2) / 3 * 4);
    for chunk in data.chunks(3) {
        let bits = (u32::from(chunk[0]) << 16)
            | (u32::from(*chunk.get(1).unwrap_or(&0)) << 8)
            | u32::from(*chunk.get(2).unwrap_or(&0));
        output.push(B64[((bits >> 18) & 63) as usize] as char);
        output.push(B64[((bits >> 12) & 63) as usize] as char);
        output.push(if chunk.len() > 1 {
            B64[((bits >> 6) & 63) as usize] as char
        } else {
            '='
        });
        output.push(if chunk.len() > 2 {
            B64[(bits & 63) as usize] as char
        } else {
            '='
        });
    }
    output
}

pub(crate) fn decode(data: &str) -> Result<Vec<u8>, PdfError> {
    let bad = || PdfError::new(ErrorKind::WorkerFailed, "invalid worker encoding");
    let data = data.as_bytes();
    if !data.len().is_multiple_of(4) {
        return Err(bad());
    }
    let mut output = Vec::with_capacity(data.len() / 4 * 3);
    let (chunks, _) = data.as_chunks::<4>();
    let last = chunks.len().saturating_sub(1);
    for (index, chunk) in chunks.iter().enumerate() {
        let n = |byte| {
            B64.iter()
                .position(|&b| b == byte)
                .map(|n| n as u32)
                .ok_or_else(bad)
        };
        let a = n(chunk[0])?;
        let b = n(chunk[1])?;
        let c = if chunk[2] == b'=' { 0 } else { n(chunk[2])? };
        let d = if chunk[3] == b'=' { 0 } else { n(chunk[3])? };
        if (chunk[2] == b'=' && (chunk[3] != b'=' || b & 15 != 0))
            || (chunk[3] == b'=' && chunk[2] != b'=' && c & 3 != 0)
            || (index != last && (chunk[2] == b'=' || chunk[3] == b'='))
        {
            return Err(bad());
        }
        let bits = (a << 18) | (b << 12) | (c << 6) | d;
        output.push((bits >> 16) as u8);
        if chunk[2] != b'=' {
            output.push((bits >> 8) as u8);
        }
        if chunk[3] != b'=' {
            output.push(bits as u8);
        }
    }
    Ok(output)
}

pub(crate) fn error_kind(name: &str) -> Option<ErrorKind> {
    use ErrorKind::*;
    Some(match name {
        "usage" => Usage,
        "policyDenied" => PolicyDenied,
        "tierDenied" => TierDenied,
        "outputExists" => OutputExists,
        "pathEscape" => PathEscape,
        "invalidPdf" => InvalidPdf,
        "unsupported" => Unsupported,
        "limitExceeded" => LimitExceeded,
        "timeout" => Timeout,
        "passwordRequired" => PasswordRequired,
        "wrongPassword" => WrongPassword,
        "io" => Io,
        "libraryPanic" => LibraryPanic,
        "workerFailed" => WorkerFailed,
        "internal" => Internal,
        _ => return None,
    })
}

pub fn run_worker(stdin: &[u8], ops: Option<&dyn WriteOps>) -> (Vec<u8>, u8) {
    let result = (|| {
        if stdin.is_empty() {
            return Err(PdfError::new(
                ErrorKind::WorkerFailed,
                "empty worker request",
            ));
        }
        let request: WorkerRequest = serde_json::from_slice(stdin)
            .map_err(|_| PdfError::new(ErrorKind::WorkerFailed, "invalid worker request"))?;
        let limits = request.limits.validate()?;
        crate::check_worker_request_size(stdin.len() as u64, &limits)?;
        if request.inputs.len() as u64 > limits.max_merge_inputs {
            return Err(PdfError::new(ErrorKind::LimitExceeded, "too many inputs"));
        }
        let inputs = request
            .inputs
            .iter()
            .map(|input| {
                let max_encoded = limits.max_input_bytes.saturating_add(2) / 3 * 4;
                if input.len() as u64 > max_encoded {
                    return Err(PdfError::new(
                        ErrorKind::LimitExceeded,
                        "input exceeds limit",
                    ));
                }
                let bytes = decode(input)?;
                if bytes.len() as u64 > limits.max_input_bytes {
                    return Err(PdfError::new(
                        ErrorKind::LimitExceeded,
                        "input exceeds limit",
                    ));
                }
                Ok(bytes)
            })
            .collect::<Result<Vec<_>, PdfError>>()?;
        let owned_ops = ops.map(WriteOps::owned);
        noko_plugin_pdf_core::guard::run_guarded(&limits, move || {
            execute(
                &request.operation,
                inputs,
                request.password.as_deref(),
                request.repair,
                &request.params,
                &limits,
                owned_ops.as_deref(),
            )
        })
    })();
    let (mut response, code) = match result {
        Ok(outcome) => (
            WorkerResponse {
                ok: true,
                result: outcome.report,
                files: outcome
                    .files
                    .into_iter()
                    .map(|(name, bytes)| WorkerFile {
                        name,
                        base64: encode(&bytes),
                    })
                    .collect(),
                error: None,
            },
            0,
        ),
        Err(err) => (
            WorkerResponse {
                ok: false,
                result: Value::Null,
                files: Vec::new(),
                error: Some(WorkerError {
                    kind: noko_plugin_pdf_core::kind_name(err.kind).to_owned(),
                    message: noko_plugin_pdf_core::kind_name(err.kind).to_owned(),
                }),
            },
            noko_plugin_pdf_core::exit_code(err.kind),
        ),
    };
    response.result.sort_all_objects();
    match serde_json::to_vec(&response) {
        Ok(bytes) => (bytes, code),
        Err(_) => (
            b"{\"ok\":false,\"error\":{\"kind\":\"workerFailed\",\"message\":\"workerFailed\"}}"
                .to_vec(),
            8,
        ),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn base64_round_trip_and_reject_invalid_padding() {
        for bytes in [b"".as_slice(), b"a", b"ab", b"abc", &[0, 255, 127]] {
            assert_eq!(decode(&encode(bytes)).expect("decode"), bytes);
        }
        for invalid in ["a", "a===", "aA=A", "aB==", "aAB=", "YQ==YQ=="] {
            assert!(decode(invalid).is_err(), "{invalid}");
        }
    }

    #[test]
    fn worker_rejects_empty_request_without_exposing_password() {
        assert_eq!(run_worker(&[], None).1, 8);
        let request = WorkerRequest {
            operation: "unknown".into(),
            limits: Limits::default(),
            inputs: vec![encode(b"not a PDF")],
            password: Some("secret-password".into()),
            repair: false,
            params: Value::Null,
        };
        let (output, code) = run_worker(&serde_json::to_vec(&request).expect("serialize"), None);
        assert_ne!(code, 0);
        assert!(!String::from_utf8_lossy(&output).contains("secret-password"));
    }
}
