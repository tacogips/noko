use crate::{parse_workflow_request, workflow_envelope};
use noko_plugin_anydoc_core::{
    ConverterSelection, Engine, ErrorKind, ExecMode, Format, Limits, SafeRootReader, detect_format,
    format_from_extension, resolve_format, select_converter, truncate_markdown,
};
use noko_plugin_anydoc_external::ExternalEngine;
use noko_plugin_anydoc_native::NativeEngine;
use noko_procrun::SystemProcessRunner;
use serde_json::{Value, json};
use std::path::{Component, Path, PathBuf};
use tokio_util::sync::CancellationToken;

pub struct Context {
    pub working_directory: PathBuf,
    pub temporary_directory: PathBuf,
    pub operator_bin: Option<String>,
    pub plugin_mode: bool,
    pub input: String,
}
pub struct Outcome {
    pub code: i32,
    pub output: String,
}
#[derive(Default)]
struct Options {
    paths: Vec<String>,
    roots: Vec<PathBuf>,
    format: Option<Format>,
    limits: Limits,
    continue_on_error: bool,
    binary: Option<String>,
}

fn error(kind: ErrorKind, code: i32) -> Outcome {
    let mut value =
        json!({"status":"error","error":{"kind":kind_name(kind),"message":format!("{kind:?}")}});
    value.sort_all_objects();
    Outcome {
        code,
        output: value.to_string(),
    }
}

fn kind_name(kind: ErrorKind) -> &'static str {
    match kind {
        ErrorKind::Unsupported => "unsupported",
        ErrorKind::Malformed => "malformed",
        ErrorKind::Encrypted => "encrypted",
        ErrorKind::ResourceLimit => "resourceLimit",
        ErrorKind::MissingPart => "missingPart",
        ErrorKind::Io => "io",
        ErrorKind::InvalidArgument => "invalidArgument",
        ErrorKind::Panic => "panic",
        ErrorKind::Internal => "internal",
        ErrorKind::Unknown => "unknown",
        ErrorKind::PolicyBlocked => "policyBlocked",
    }
}
fn name(format: Format) -> &'static str {
    match format {
        Format::Doc => "doc",
        Format::Docx => "docx",
        Format::Odt => "odt",
        Format::Pdf => "pdf",
        Format::Ppt => "ppt",
        Format::Pptx => "pptx",
        Format::Rtf => "rtf",
        Format::Epub => "epub",
        Format::Excel => "excel",
        Format::Ods => "ods",
        Format::Odp => "odp",
        Format::Csv => "csv",
    }
}
const HELP: &str = "Usage: noko-anydoc <convert|detect|formats|workflow-convert> [options]\n\nconvert <path...> [--format <fmt>] [--json] [--max-input-bytes N] [--max-markdown-bytes N] [--max-documents N] [--allowed-root <dir>...] [--continue-on-error] [--anydoc-bin <path>]\ndetect <path>\nformats";
fn parse(args: &[String]) -> Result<Options, ErrorKind> {
    let mut opts = Options::default();
    let mut i = 0;
    while i < args.len() {
        let arg = &args[i];
        match arg.as_str() {
            "--json" => {}
            "--continue-on-error" => opts.continue_on_error = true,
            "--format"
            | "--max-input-bytes"
            | "--max-markdown-bytes"
            | "--max-documents"
            | "--allowed-root"
            | "--anydoc-bin" => {
                i += 1;
                let value = args
                    .get(i)
                    .filter(|value| !value.starts_with("--"))
                    .ok_or(ErrorKind::InvalidArgument)?;
                match arg.as_str() {
                    "--format" => {
                        opts.format =
                            Some(format_from_extension(value).ok_or(ErrorKind::InvalidArgument)?)
                    }
                    "--max-input-bytes" => {
                        opts.limits.max_input_bytes =
                            value.parse().map_err(|_| ErrorKind::InvalidArgument)?
                    }
                    "--max-markdown-bytes" => {
                        opts.limits.max_markdown_bytes =
                            value.parse().map_err(|_| ErrorKind::InvalidArgument)?
                    }
                    "--max-documents" => {
                        opts.limits.max_documents =
                            value.parse().map_err(|_| ErrorKind::InvalidArgument)?
                    }
                    "--allowed-root" => opts.roots.push(value.into()),
                    _ => opts.binary = Some(value.clone()),
                }
            }
            _ if arg.starts_with('-') => return Err(ErrorKind::InvalidArgument),
            _ => opts.paths.push(arg.clone()),
        }
        i += 1;
    }
    opts.limits.validate()?;
    Ok(opts)
}
fn absolute(path: &Path, cwd: &Path) -> Result<PathBuf, ErrorKind> {
    if path.as_os_str().is_empty()
        || path
            .components()
            .any(|c| matches!(c, Component::ParentDir | Component::Prefix(_)))
    {
        return Err(ErrorKind::PolicyBlocked);
    }
    Ok(if path.is_absolute() {
        path.to_path_buf()
    } else {
        cwd.join(path)
    })
}
fn read(
    path: &str,
    opts: &Options,
    context: &Context,
    workflow: bool,
) -> Result<Vec<u8>, ErrorKind> {
    let target = absolute(Path::new(path), &context.working_directory)?;
    let roots: Vec<PathBuf> = if opts.roots.is_empty() {
        vec![if workflow {
            context.working_directory.clone()
        } else {
            target
                .parent()
                .ok_or(ErrorKind::InvalidArgument)?
                .to_path_buf()
        }]
    } else {
        opts.roots
            .iter()
            .map(|r| absolute(r, &context.working_directory))
            .collect::<Result<_, _>>()?
    };
    // Acquire every configured root before opening a document.
    let readers = roots
        .iter()
        .map(|r| SafeRootReader::open_root(r, &()))
        .collect::<Result<Vec<_>, _>>()?;
    for (root, reader) in roots.iter().zip(readers) {
        if let Ok(relative) = target.strip_prefix(root) {
            let relative = relative.to_str().ok_or(ErrorKind::InvalidArgument)?;
            return reader.read_bounded(relative, opts.limits.max_input_bytes as u64, &());
        }
    }
    Err(ErrorKind::PolicyBlocked)
}
async fn document(
    path: &str,
    opts: &Options,
    context: &Context,
    workflow: bool,
) -> Result<Value, ErrorKind> {
    let selection = select_converter(
        if workflow {
            ExecMode::WorkflowPlugin
        } else {
            ExecMode::StandaloneCli
        },
        context.operator_bin.as_deref(),
        opts.binary.as_deref(),
    )?;
    let bytes = read(path, opts, context, workflow)?;
    let extension = Path::new(path)
        .extension()
        .and_then(|s| s.to_str())
        .and_then(format_from_extension);
    let format = resolve_format(opts.format, detect_format(&bytes), extension)
        .ok_or(ErrorKind::Unsupported)?;
    let markdown = if let ConverterSelection::OperatorBin(binary)
    | ConverterSelection::StandaloneBin(binary) = selection
    {
        let engine = ExternalEngine::new(
            binary.into(),
            context.temporary_directory.clone(),
            SystemProcessRunner,
            &context
                .operator_bin
                .iter()
                .map(std::path::PathBuf::from)
                .collect::<Vec<_>>(),
        )?;
        engine
            .convert(&bytes, format, CancellationToken::new())
            .await?
    } else {
        NativeEngine.convert(&bytes, format)?
    };
    let truncated = truncate_markdown(&markdown, opts.limits.max_markdown_bytes);
    Ok(
        json!({"status":"ok","path":path,"requestedPath":path,"fileName":Path::new(path).file_name().and_then(|s|s.to_str()).unwrap_or(""),"format":name(format),"inputByteCount":bytes.len(),"markdown":truncated,"markdownByteCount":truncated.len(),"truncated":truncated.len()!=markdown.len()}),
    )
}
fn workflow_options(request: &Value) -> Result<Options, ErrorKind> {
    let parsed = parse_workflow_request(request, false)?;
    let addon = request.get("addon").unwrap_or(request);
    let config = addon.get("config").or_else(|| request.get("config"));
    let format = match config.and_then(|v| v.get("format")) {
        None | Some(Value::Null) => None,
        Some(v) => Some(
            format_from_extension(v.as_str().ok_or(ErrorKind::InvalidArgument)?)
                .ok_or(ErrorKind::InvalidArgument)?,
        ),
    };
    let roots = match config.and_then(|v| v.get("allowedRoots")) {
        None | Some(Value::Null) => Vec::new(),
        Some(v) => v
            .as_array()
            .ok_or(ErrorKind::InvalidArgument)?
            .iter()
            .map(|v| {
                v.as_str()
                    .map(PathBuf::from)
                    .ok_or(ErrorKind::InvalidArgument)
            })
            .collect::<Result<_, _>>()?,
    };
    Ok(Options {
        paths: parsed.paths,
        limits: parsed.limits,
        continue_on_error: parsed.continue_on_error,
        format,
        roots,
        binary: None,
    })
}
pub async fn run(args: &[String], context: &Context) -> Outcome {
    let Some(command) = args.first().map(String::as_str) else {
        return error(ErrorKind::InvalidArgument, 2);
    };
    if command == "--help" || command == "-h" {
        return Outcome {
            code: 0,
            output: HELP.into(),
        };
    }
    if command == "--version" || command == "-V" {
        return Outcome {
            code: 0,
            output: format!("noko-anydoc {}", env!("CARGO_PKG_VERSION")),
        };
    }
    if command == "formats" && args.len() == 1 {
        return Outcome {code:0,output:json!({"formats":["doc","docx","odt","pdf","ppt","pptx","rtf","epub","excel","ods","odp","csv"]}).to_string()};
    }
    let workflow = command == "workflow-convert";
    if context.plugin_mode && !workflow {
        return error(ErrorKind::PolicyBlocked, 1);
    }
    if !matches!(command, "convert" | "detect" | "workflow-convert") {
        return error(ErrorKind::InvalidArgument, 2);
    }
    if workflow && args.len() != 1 {
        return match parse(&args[1..]) {
            Err(ErrorKind::InvalidArgument) => error(ErrorKind::InvalidArgument, 2),
            _ => error(ErrorKind::PolicyBlocked, 1),
        };
    }
    let request = if workflow {
        match serde_json::from_str::<Value>(&context.input) {
            Ok(v) => v,
            Err(_) => return error(ErrorKind::InvalidArgument, 2),
        }
    } else {
        Value::Null
    };
    let opts = match if workflow {
        workflow_options(&request)
    } else {
        parse(&args[1..])
    } {
        Ok(v) => v,
        Err(e) => {
            return error(
                e,
                if e == ErrorKind::InvalidArgument {
                    2
                } else {
                    1
                },
            );
        }
    };
    if opts.paths.is_empty() || (command == "detect" && (opts.paths.len() != 1 || args.len() != 2))
    {
        return error(ErrorKind::InvalidArgument, 2);
    }
    if opts.paths.len() > opts.limits.max_documents {
        return error(ErrorKind::ResourceLimit, 1);
    }
    if command == "detect" {
        return match read(&opts.paths[0], &opts, context, false) {
            Ok(bytes) => {
                let ext = Path::new(&opts.paths[0])
                    .extension()
                    .and_then(|v| v.to_str())
                    .and_then(format_from_extension);
                match resolve_format(None, detect_format(&bytes), ext) {
                    Some(format) => Outcome {
                        code: 0,
                        output: json!({"format":name(format)}).to_string(),
                    },
                    None => error(ErrorKind::Unsupported, 1),
                }
            }
            Err(e) => error(e, 1),
        };
    }
    let mut documents = Vec::new();
    for path in &opts.paths {
        match document(path,&opts,context,workflow).await { Ok(d)=>documents.push(d), Err(e) if opts.continue_on_error=>documents.push(json!({"status":"failed","path":path,"requestedPath":path,"fileName":Path::new(path).file_name().and_then(|v|v.to_str()).unwrap_or(""),"inputByteCount":0,"error":{"kind":kind_name(e),"message":format!("{e:?}")}})), Err(e)=>return error(e,1) }
    }
    let result = workflow_envelope(
        request.get("addon").cloned().unwrap_or(Value::Null),
        request.get("stepId").cloned().unwrap_or(Value::Null),
        documents,
        opts.binary.is_some() || context.operator_bin.is_some(),
    );
    let mut output = if workflow {
        result
    } else {
        json!({"status":"ok", "documents":result["fileMarkdown"]["documents"], "markdown":result["markdown"], "documentCount":result["documentCount"], "convertedCount":result["convertedCount"], "failedCount":result["failedCount"]})
    };
    output.sort_all_objects();
    Outcome {
        code: 0,
        output: output.to_string(),
    }
}

#[cfg(test)]
mod serialization_tests {
    use super::*;

    #[test]
    fn error_uses_feature_off_json_order() {
        assert_eq!(
            error(ErrorKind::InvalidArgument, 2).output,
            r#"{"error":{"kind":"invalidArgument","message":"InvalidArgument"},"status":"error"}"#
        );
    }

    #[tokio::test]
    async fn generated_output_sorts_nested_document_objects() {
        let context = Context {
            working_directory: PathBuf::from("."),
            temporary_directory: PathBuf::from("."),
            operator_bin: None,
            plugin_mode: false,
            input: String::new(),
        };
        let args = [
            "convert",
            "missing-document-for-order-test.pdf",
            "--continue-on-error",
        ]
        .map(String::from);
        let outcome = run(&args, &context).await;
        assert_eq!(outcome.code, 0);
        let mut value: Value = serde_json::from_str(&outcome.output).unwrap();
        assert_eq!(value["failedCount"], 1);
        value.sort_all_objects();
        assert_eq!(outcome.output, value.to_string());
    }
}
