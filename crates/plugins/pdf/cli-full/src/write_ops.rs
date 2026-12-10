use noko_plugin_pdf_cli::{WriteOps, WriteOutcome};
use noko_plugin_pdf_core::{
    ErrorKind, Limits, PdfError,
    load::{LoadedDocument, page_ids},
    selection::{parse_page_selection, parse_permutation},
};
use noko_plugin_pdf_write as pdf;
use serde_json::{Value, json};
pub struct FullWriteOps;
fn invalid() -> PdfError {
    PdfError::new(ErrorKind::Usage, "invalid write parameters")
}
impl FullWriteOps {
    fn run(
        &self,
        op: &str,
        mut docs: Vec<LoadedDocument>,
        params: &Value,
        limits: &Limits,
    ) -> Result<WriteOutcome, PdfError> {
        if op == "merge" {
            let bytes = pdf::merge(docs, limits)?;
            return Ok(WriteOutcome {
                files: vec![(String::new(), bytes)],
                report: json!({}),
            });
        }
        if docs.len() != 1 {
            return Err(invalid());
        }
        let doc = docs.remove(0);
        let n = page_ids(&doc).len() as u32;
        let selection = |key: &str| -> Result<Vec<u32>, PdfError> {
            parse_page_selection(
                params
                    .get(key)
                    .and_then(Value::as_str)
                    .ok_or_else(invalid)?,
                n,
            )
        };
        let mut report = json!({});
        let files = match op {
            "split" => {
                let parts = if params
                    .get("eachPage")
                    .and_then(Value::as_bool)
                    .unwrap_or(false)
                {
                    pdf::split_each_with_warnings(doc, limits)?
                } else {
                    let ranges = params
                        .get("ranges")
                        .and_then(Value::as_str)
                        .ok_or_else(invalid)?
                        .split(';')
                        .map(|s| parse_page_selection(s, n))
                        .collect::<Result<Vec<_>, _>>()?;
                    pdf::split_ranges_with_warnings(doc, ranges, limits)?
                };
                report = json!({"warnings": parts.warnings});
                parts
                    .output
                    .into_iter()
                    .enumerate()
                    .map(|(i, b)| (format!("part-{}.pdf", i + 1), b))
                    .collect()
            }
            _ => {
                let bytes = match op {
                    "extract-pages" => {
                        let result =
                            pdf::extract_pages_with_warnings(doc, &selection("pages")?, limits)?;
                        report = json!({"warnings": result.warnings});
                        result.output
                    }
                    "delete-pages" => {
                        let result =
                            pdf::delete_pages_with_warnings(doc, &selection("pages")?, limits)?;
                        report = json!({"warnings": result.warnings});
                        result.output
                    }
                    "reorder" => pdf::reorder(
                        doc,
                        &parse_permutation(
                            params
                                .get("order")
                                .and_then(Value::as_str)
                                .ok_or_else(invalid)?,
                            n,
                        )?,
                        limits,
                    )?,
                    "rotate" => pdf::rotate(
                        doc,
                        &selection("pages")?,
                        params
                            .get("degrees")
                            .and_then(Value::as_i64)
                            .and_then(|v| i32::try_from(v).ok())
                            .ok_or_else(invalid)?,
                        limits,
                    )?,
                    "set-metadata" => {
                        let patch =
                            serde_json::from_value(params.clone()).map_err(|_| invalid())?;
                        pdf::set_metadata(doc, &patch, limits)?
                    }
                    "clear-metadata" => pdf::clear_metadata(doc, limits)?,
                    "optimize" => {
                        let (bytes, r) = pdf::optimize(doc, limits)?;
                        report = serde_json::to_value(r).map_err(|_| invalid())?;
                        bytes
                    }
                    "decrypt" => pdf::decrypt(doc, limits)?,
                    "encrypt" => {
                        let algorithm = match params
                            .get("algorithm")
                            .and_then(Value::as_str)
                            .unwrap_or("aes256")
                        {
                            "aes-256" | "aes256" => pdf::Algorithm::Aes256,
                            "aes-128" | "aes128" => pdf::Algorithm::Aes128,
                            "rc4-128" => pdf::Algorithm::Rc4_128,
                            _ => return Err(invalid()),
                        };
                        let request = pdf::EncryptRequest {
                            algorithm,
                            user_password: params
                                .get("userPassword")
                                .and_then(Value::as_str)
                                .ok_or_else(invalid)?
                                .to_owned(),
                            owner_password: params
                                .get("ownerPassword")
                                .and_then(Value::as_str)
                                .map(str::to_owned),
                            allow_legacy_rc4: params
                                .get("allowLegacyRc4")
                                .and_then(Value::as_bool)
                                .unwrap_or(false),
                        };
                        pdf::encrypt(doc, request, limits)?
                    }
                    _ => return Err(invalid()),
                };
                vec![(String::new(), bytes)]
            }
        };
        Ok(WriteOutcome { files, report })
    }
}

macro_rules! write_method {
    ($name:ident, $operation:literal) => {
        fn $name(
            &self,
            docs: Vec<LoadedDocument>,
            params: &Value,
            limits: &Limits,
        ) -> Result<WriteOutcome, PdfError> {
            self.run($operation, docs, params, limits)
        }
    };
}
impl WriteOps for FullWriteOps {
    fn owned(&self) -> std::sync::Arc<dyn WriteOps> {
        std::sync::Arc::new(Self)
    }
    write_method!(merge, "merge");
    write_method!(split, "split");
    write_method!(extract_pages, "extract-pages");
    write_method!(delete_pages, "delete-pages");
    write_method!(reorder, "reorder");
    write_method!(rotate, "rotate");
    write_method!(set_metadata, "set-metadata");
    write_method!(clear_metadata, "clear-metadata");
    write_method!(optimize, "optimize");
    write_method!(encrypt, "encrypt");
    write_method!(decrypt, "decrypt");
}
