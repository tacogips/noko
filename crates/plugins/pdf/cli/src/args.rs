use noko_plugin_pdf_core::{ErrorKind, Limits, PdfError};
use serde_json::{Value, json};

fn usage() -> PdfError {
    PdfError::new(ErrorKind::Usage, "invalid command or arguments")
}

type ParsedArgs = (String, serde_json::Map<String, Value>, Vec<String>, Limits);

pub(crate) fn parse(args: &[String]) -> Result<ParsedArgs, PdfError> {
    let mut op = None;
    let mut params = serde_json::Map::new();
    let mut paths = Vec::new();
    let mut limits = Limits::default();
    let mut i = 0;
    while i < args.len() {
        let arg = &args[i];
        i += 1;
        if arg.starts_with('-') {
            match arg.as_str() {
                "--pretty" => continue,
                "--repair" | "--force" | "--in-place" | "--password-stdin" | "--each-page"
                | "--allow-legacy-rc4" | "--clear-metadata" => {
                    let key = match arg.as_str() {
                        "--repair" => "repair",
                        "--force" => "force",
                        "--in-place" => "inPlace",
                        "--password-stdin" => "passwordStdin",
                        "--each-page" => "eachPage",
                        "--clear-metadata" => "clearMetadata",
                        _ => "allowLegacyRc4",
                    };
                    params.insert(key.into(), json!(true));
                }
                _ => {
                    let v = args
                        .get(i)
                        .filter(|value| !value.starts_with("--"))
                        .ok_or_else(usage)?;
                    i += 1;
                    match arg.as_str() {
                        "--max-input-bytes"
                        | "--max-objects"
                        | "--max-pages"
                        | "--max-stream-bytes"
                        | "--max-decompressed-bytes"
                        | "--max-output-bytes"
                        | "--max-text-bytes"
                        | "--max-extracted-files"
                        | "--timeout-ms" => {
                            let n = v.parse::<u64>().map_err(|_| usage())?;
                            match arg.as_str() {
                                "--max-input-bytes" => limits.max_input_bytes = n,
                                "--max-objects" => limits.max_objects = n,
                                "--max-pages" => limits.max_pages = n,
                                "--max-stream-bytes" => limits.max_stream_bytes = n,
                                "--max-decompressed-bytes" => {
                                    limits.max_total_decompressed_bytes = n
                                }
                                "--max-output-bytes" => limits.max_output_bytes = n,
                                "--max-text-bytes" => limits.max_text_bytes = n,
                                "--max-extracted-files" => limits.max_extracted_files = n,
                                _ => limits.timeout_ms = n,
                            }
                        }
                        _ => {
                            let key = match arg.as_str() {
                                "--pages" => "pages",
                                "--output" => "output",
                                "--output-dir" => "outputDir",
                                "--password-file" => "passwordFile",
                                "--ranges" => "ranges",
                                "--order" => "order",
                                "--degrees" => "degrees",
                                "--title" => "title",
                                "--author" => "author",
                                "--subject" => "subject",
                                "--keywords" => "keywords",
                                "--creator" => "creator",
                                "--producer" => "producer",
                                "--algorithm" => "algorithm",
                                "--user-password-file" => "userPasswordFile",
                                "--owner-password-file" => "ownerPasswordFile",
                                _ => return Err(usage()),
                            };
                            let val = if key == "degrees" {
                                json!(v.parse::<i32>().map_err(|_| usage())?)
                            } else {
                                json!(v)
                            };
                            params.insert(key.into(), val);
                        }
                    }
                }
            }
        } else if op.is_none() {
            op = Some(arg.clone());
        } else {
            paths.push(arg.clone());
        }
    }
    let mut op = op.ok_or_else(usage)?;
    if op == "set-metadata"
        && params
            .get("clearMetadata")
            .and_then(Value::as_bool)
            .unwrap_or(false)
    {
        op = "clear-metadata".to_owned();
    }
    Ok((op, params, paths, limits))
}
