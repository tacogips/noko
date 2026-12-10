//! Structural validation of untrusted PDF bytes.
use std::collections::{HashMap, HashSet};

use lopdf::{Document, LoadOptions, Object, ObjectId};
use noko_plugin_pdf_core::{
    ErrorKind, Limits, PdfError,
    guard::run_guarded,
    load::{Budget, decode_stream_limited},
};
use serde::Serialize;

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Finding {
    pub severity: String,
    pub code: String,
    pub message: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub object_id: Option<ObjectId>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ValidationReport {
    pub valid: bool,
    pub findings: Vec<Finding>,
}

fn finding(
    report: &mut ValidationReport,
    severity: &str,
    code: &str,
    message: &str,
    id: Option<ObjectId>,
) {
    if severity == "error" {
        report.valid = false;
    }
    if report.findings.len() >= 256 {
        if severity != "error" {
            return;
        }
        if let Some(index) = report
            .findings
            .iter()
            .position(|finding| finding.severity != "error")
        {
            report.findings.remove(index);
        } else {
            let fatal = |code: &str| {
                matches!(
                    code,
                    "pageTreeCycle" | "missingRoot" | "missingPages" | "limitExceeded"
                )
            };
            if report.findings.iter().any(|finding| finding.code == code) || !fatal(code) {
                return;
            }
            if let Some(index) = report
                .findings
                .iter()
                .position(|finding| !fatal(&finding.code))
            {
                report.findings.remove(index);
            } else {
                return;
            }
        }
    }
    report.findings.push(Finding {
        severity: severity.into(),
        code: code.into(),
        message: message.into(),
        object_id: id,
    });
}

fn error_report(code: &str, message: &str) -> ValidationReport {
    let mut report = ValidationReport {
        valid: true,
        findings: Vec::new(),
    };
    finding(&mut report, "error", code, message, None);
    report
}

/// Validate bytes with bounded loading, decoding, and execution time.
pub fn validate_structure(bytes: &[u8], limits: &Limits) -> ValidationReport {
    if bytes.len() as u64 > limits.max_input_bytes {
        return error_report("limitExceeded", "PDF input exceeds its size limit");
    }
    if !bytes[..bytes.len().min(1024)]
        .windows(5)
        .any(|w| w == b"%PDF-")
    {
        return error_report("missingHeader", "PDF header is missing");
    }
    let owned = bytes.to_vec();
    let limits = *limits;
    match run_guarded(&limits, move || inspect(&owned, &limits)) {
        Ok(report) => report,
        Err(err) => error_report(
            if matches!(err.kind, ErrorKind::LimitExceeded | ErrorKind::Timeout) {
                "limitExceeded"
            } else {
                "invalidPdf"
            },
            &err.message,
        ),
    }
}

fn inspect(bytes: &[u8], limits: &Limits) -> Result<ValidationReport, PdfError> {
    let mut report = ValidationReport {
        valid: true,
        findings: Vec::new(),
    };
    let header = bytes.windows(5).position(|w| w == b"%PDF-");
    if let Some(offset) = header {
        let version = bytes.get(offset + 5..offset + 8);
        if !matches!(
            version,
            Some(b"1.0" | b"1.1" | b"1.2" | b"1.3" | b"1.4" | b"1.5" | b"1.6" | b"1.7" | b"2.0")
        ) {
            finding(
                &mut report,
                "warning",
                "versionUnknown",
                "Unknown PDF version",
                None,
            );
        }
    }
    let options = |strict| LoadOptions {
        strict,
        max_decompressed_size: Some(usize::try_from(limits.max_stream_bytes).unwrap_or(usize::MAX)),
        ..Default::default()
    };
    let strict = Document::load_mem_with_options(bytes, options(true));
    let doc = match Document::load_mem_with_options(bytes, options(false)) {
        Ok(doc) => doc,
        Err(e) => {
            let err = PdfError::from(e);
            let code = match err.kind {
                ErrorKind::LimitExceeded => "limitExceeded",
                ErrorKind::WrongPassword | ErrorKind::PasswordRequired => "encrypted",
                _ => "invalidPdf",
            };
            finding(&mut report, "error", code, &err.message, None);
            return Ok(report);
        }
    };
    if doc.xref_recovery == Some(lopdf::xref::XrefRecovery::Reconstructed) {
        finding(
            &mut report,
            "error",
            "xrefReconstructed",
            "Cross-reference data required full reconstruction",
            None,
        );
    } else if strict.is_err() || doc.xref_recovery.is_some() {
        finding(
            &mut report,
            "warning",
            "xrefRepaired",
            "Cross-reference data required recovery",
            None,
        );
    }
    if doc.was_encrypted() || doc.trailer.has(b"Encrypt") {
        finding(
            &mut report,
            "info",
            "encrypted",
            "Document is encrypted",
            None,
        );
    }
    if doc.objects.len() as u64 > limits.max_objects {
        return Err(PdfError::new(
            ErrorKind::LimitExceeded,
            "PDF object limit exceeded",
        ));
    }
    inspect_tree(&doc, limits, &mut report)?;
    inspect_objects(&doc, limits, &mut report);
    Ok(report)
}

fn inspect_tree(
    doc: &Document,
    limits: &Limits,
    report: &mut ValidationReport,
) -> Result<(), PdfError> {
    let root = doc
        .trailer
        .get(b"Root")
        .ok()
        .and_then(|o| o.as_reference().ok())
        .and_then(|id| doc.objects.get(&id))
        .and_then(|o| o.as_dict().ok());
    let Some(root) = root else {
        finding(report, "error", "missingRoot", "Catalog is missing", None);
        return Ok(());
    };
    let Some(root_id) = root.get(b"Pages").ok().and_then(|o| o.as_reference().ok()) else {
        finding(
            report,
            "error",
            "missingPages",
            "Page tree is missing",
            None,
        );
        return Ok(());
    };
    let mut stack = vec![(root_id, 0_u8, false)];
    let mut visited = HashSet::new();
    let mut counts: HashMap<ObjectId, u64> = HashMap::new();
    let mut page_count = 0_u64;
    while let Some((id, depth, post)) = stack.pop() {
        if depth > 64 {
            return Err(PdfError::new(
                ErrorKind::LimitExceeded,
                "Page tree depth exceeded",
            ));
        }
        let Some(dict) = doc.objects.get(&id).and_then(|o| o.as_dict().ok()) else {
            finding(
                report,
                "error",
                "missingPages",
                "Page tree node is missing",
                Some(id),
            );
            continue;
        };
        let kids = dict.get(b"Kids").ok().and_then(|o| o.as_array().ok());
        if post {
            let count = kids
                .into_iter()
                .flatten()
                .filter_map(|kid| kid.as_reference().ok())
                .map(|kid| counts.get(&kid).copied().unwrap_or(0))
                .sum();
            counts.insert(id, count);
            if dict
                .get(b"Count")
                .ok()
                .and_then(|v| v.as_i64().ok())
                .is_some_and(|n| n < 0 || n as u64 != count)
            {
                finding(
                    report,
                    "warning",
                    "pageCountMismatch",
                    "Page count does not match the page tree",
                    Some(id),
                );
            }
            continue;
        }
        if !visited.insert(id) {
            finding(
                report,
                "error",
                "pageTreeCycle",
                "Page tree contains a repeated node",
                Some(id),
            );
            continue;
        }
        let node_type = dict.get(b"Type").ok().and_then(|v| v.as_name().ok());
        if node_type.is_none() {
            finding(
                report,
                "warning",
                "pageTypeInferred",
                "Page tree node type was inferred",
                Some(id),
            );
        }
        let is_pages = node_type == Some(b"Pages") || (node_type.is_none() && kids.is_some());
        if is_pages {
            if let Some(kids) = kids {
                stack.push((id, depth, true));
                for kid in kids.iter().rev() {
                    if let Ok(child) = kid.as_reference() {
                        stack.push((child, depth + 1, false));
                    } else {
                        finding(
                            report,
                            "error",
                            "missingPages",
                            "Invalid page tree child",
                            Some(id),
                        );
                    }
                }
            } else {
                finding(
                    report,
                    "error",
                    "missingPages",
                    "Page tree children are missing",
                    Some(id),
                );
            }
        } else {
            counts.insert(id, 1);
            page_count += 1;
            if page_count > limits.max_pages {
                return Err(PdfError::new(
                    ErrorKind::LimitExceeded,
                    "Page limit exceeded",
                ));
            }
        }
    }
    if counts.get(&root_id).copied().unwrap_or(0) > limits.max_pages {
        return Err(PdfError::new(
            ErrorKind::LimitExceeded,
            "Page limit exceeded",
        ));
    }
    Ok(())
}

fn inspect_objects(doc: &Document, limits: &Limits, report: &mut ValidationReport) {
    let mut budget = Budget::new(limits);
    let mut decode_exhausted = false;
    for (&id, object) in &doc.objects {
        let mut stack = vec![(object, 0_u8)];
        while let Some((value, depth)) = stack.pop() {
            if depth > 64 {
                finding(
                    report,
                    "error",
                    "limitExceeded",
                    "Object nesting limit exceeded",
                    Some(id),
                );
                break;
            }
            match value {
                Object::Reference(reference) if !doc.objects.contains_key(reference) => finding(
                    report,
                    "warning",
                    "danglingReference",
                    "Reference points to a missing object",
                    Some(id),
                ),
                Object::Array(values) => stack.extend(values.iter().map(|v| (v, depth + 1))),
                Object::Dictionary(dict) => stack.extend(dict.iter().map(|(_, v)| (v, depth + 1))),
                Object::Stream(stream) => {
                    stack.extend(stream.dict.iter().map(|(_, v)| (v, depth + 1)));
                    let length = stream
                        .dict
                        .get(b"Length")
                        .ok()
                        .and_then(|v| match v {
                            Object::Reference(id) => doc.objects.get(id),
                            _ => Some(v),
                        })
                        .and_then(|v| v.as_i64().ok());
                    if length.is_some_and(|n| n < 0 || n as usize != stream.content.len()) {
                        finding(
                            report,
                            "warning",
                            "streamLengthMismatch",
                            "Stream length does not match its content",
                            Some(id),
                        );
                    }
                    let image_codec = stream
                        .filters()
                        .ok()
                        .and_then(|filters| filters.last().copied())
                        .is_some_and(|filter| {
                            matches!(
                                filter,
                                b"DCTDecode" | b"JPXDecode" | b"JBIG2Decode" | b"CCITTFaxDecode"
                            )
                        });
                    if !decode_exhausted
                        && !image_codec
                        && let Err(err) = decode_stream_limited(stream, &mut budget)
                    {
                        let code = if err.kind == ErrorKind::LimitExceeded {
                            decode_exhausted = true;
                            "limitExceeded"
                        } else {
                            "undecodableStream"
                        };
                        finding(
                            report,
                            if code == "limitExceeded" {
                                "error"
                            } else {
                                "warning"
                            },
                            code,
                            "Stream could not be decoded within the limits",
                            Some(id),
                        );
                    }
                }
                _ => {}
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use noko_plugin_pdf_core::synth;

    #[test]
    fn validates_recovery_cycles_and_limits() {
        let limits = Limits::default();
        let repaired = validate_structure(&synth::truncated_xref(), &limits);
        assert!(!repaired.valid);
        assert!(
            repaired
                .findings
                .iter()
                .any(|f| f.code == "xrefReconstructed")
        );
        let mut offset = synth::simple(1, "offset");
        let start = offset.windows(9).rposition(|w| w == b"startxref").unwrap() + 10;
        let end = start + offset[start..].iter().position(|b| *b == b'\n').unwrap();
        let old = std::str::from_utf8(&offset[start..end])
            .unwrap()
            .parse::<usize>()
            .unwrap();
        offset.splice(start..end, (old + 1).to_string().bytes());
        let corrected = validate_structure(&offset, &limits);
        assert!(corrected.valid);
        assert!(
            corrected
                .findings
                .iter()
                .any(|f| f.code == "xrefRepaired" && f.severity == "warning")
        );
        let cyclic = validate_structure(&synth::pages_cycle(), &limits);
        assert!(!cyclic.valid);
        assert!(cyclic.findings.iter().any(|f| f.code == "pageTreeCycle"));
        let tiny = Limits {
            max_input_bytes: 2,
            ..limits
        };
        assert_eq!(
            validate_structure(&synth::simple(1, "test"), &tiny).findings[0].code,
            "limitExceeded"
        );
    }

    #[test]
    fn cycle_survives_full_findings_buffer() {
        let mut report = ValidationReport {
            valid: true,
            findings: Vec::new(),
        };
        for _ in 0..256 {
            finding(&mut report, "warning", "warning", "warning", None);
        }
        let doc = Document::load_mem(&synth::pages_cycle()).unwrap();
        inspect_tree(&doc, &Limits::default(), &mut report).unwrap();
        assert!(!report.valid);
        assert_eq!(report.findings.len(), 256);
        assert!(
            report
                .findings
                .iter()
                .any(|item| item.code == "pageTreeCycle")
        );
    }

    #[test]
    fn cycle_survives_full_distinct_error_buffer() {
        let mut report = ValidationReport {
            valid: true,
            findings: Vec::new(),
        };
        for index in 0..256 {
            finding(
                &mut report,
                "error",
                &format!("nonFatal{index}"),
                "error",
                None,
            );
        }
        let doc = Document::load_mem(&synth::pages_cycle()).unwrap();
        inspect_tree(&doc, &Limits::default(), &mut report).unwrap();
        assert!(!report.valid);
        assert_eq!(report.findings.len(), 256);
        assert!(
            report
                .findings
                .iter()
                .any(|item| item.code == "pageTreeCycle")
        );
    }

    #[test]
    fn bounds_findings_and_reports_decode_exhaustion_once() {
        let limits = Limits {
            max_total_decompressed_bytes: 1,
            ..Limits::default()
        };
        let mut doc = Document::with_version("1.7");
        for _ in 0..3 {
            doc.add_object(lopdf::Stream::new(lopdf::Dictionary::new(), vec![1, 2]));
        }
        let mut report = ValidationReport {
            valid: true,
            findings: Vec::new(),
        };
        inspect_objects(&doc, &limits, &mut report);
        assert_eq!(
            report
                .findings
                .iter()
                .filter(|f| f.code == "limitExceeded")
                .count(),
            1
        );
        assert!(!report.valid);
        for _ in 0..300 {
            doc.add_object(Object::Reference((9999, 0)));
        }
        inspect_objects(&doc, &limits, &mut report);
        assert_eq!(report.findings.len(), 256);
    }
}
