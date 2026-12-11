use crate::{Context, Response, Role, WriteOps, envelope, help, io, supervisor, workflow};
use noko_plugin_pdf_core::{
    ErrorKind, Limits, PdfError,
    policy::{self, Operation, Tier},
};
use serde_json::{Value, json};

fn operation(s: &str) -> Option<Operation> {
    Some(match s {
        "info" => Operation::Info,
        "outline" => Operation::Outline,
        "text" => Operation::Text,
        "pages" => Operation::Pages,
        "attachments" => Operation::Attachments,
        "images" => Operation::Images,
        "extract-attachments" => Operation::ExtractAttachments,
        "extract-images" => Operation::ExtractImages,
        "validate" => Operation::Validate,
        "merge" => Operation::Merge,
        "split" => Operation::Split,
        "extract-pages" => Operation::ExtractPages,
        "delete-pages" => Operation::DeletePages,
        "reorder" => Operation::Reorder,
        "rotate" => Operation::Rotate,
        "set-metadata" | "clear-metadata" => Operation::SetMetadata,
        "optimize" => Operation::Optimize,
        "decrypt" => Operation::Decrypt,
        "encrypt" => Operation::Encrypt,
        "workflow-read" => Operation::WorkflowRead,
        "workflow-write" => Operation::WorkflowWrite,
        _ => return None,
    })
}
fn usage() -> PdfError {
    PdfError::new(ErrorKind::Usage, "invalid command or arguments")
}
fn string(params: &Value, k: &str) -> Option<String> {
    params.get(k).and_then(Value::as_str).map(str::to_owned)
}
fn execute(
    role: Role,
    op: &str,
    params: &Value,
    limits: Limits,
    ctx: &Context,
    ops: Option<&dyn WriteOps>,
) -> Result<(Value, Value), PdfError> {
    let kind = operation(op).ok_or_else(usage)?;
    policy::admit(
        if role == Role::Reader {
            Tier::Reader
        } else {
            Tier::Full
        },
        kind,
        ctx.plugin_mode,
    )?;
    if params
        .get("inPlace")
        .and_then(Value::as_bool)
        .unwrap_or(false)
        && (ctx.plugin_mode
            || !policy::operation_is_write(kind)
            || op == "split"
            || op == "merge"
            || params.get("output").is_some()
            || params.get("outputDir").is_some())
    {
        return Err(PdfError::new(
            ErrorKind::PolicyDenied,
            "in-place output denied",
        ));
    }
    let paths: Vec<String> = if let Some(paths) = params.get("paths").and_then(Value::as_array) {
        paths
            .iter()
            .map(|v| v.as_str().map(str::to_owned).ok_or_else(usage))
            .collect::<Result<_, _>>()?
    } else {
        vec![string(params, "path").ok_or_else(usage)?]
    };
    if params
        .get("inPlace")
        .and_then(Value::as_bool)
        .unwrap_or(false)
        && paths.len() != 1
    {
        return Err(PdfError::new(
            ErrorKind::PolicyDenied,
            "in-place output requires one input",
        ));
    }
    if op == "merge" && (paths.len() < 2 || paths.len() as u64 > limits.max_merge_inputs) {
        return Err(usage());
    }
    let bytes = paths
        .iter()
        .map(|p| io::read(ctx, p, limits.max_input_bytes))
        .collect::<Result<Vec<_>, _>>()?;
    let password = if let Some(path) = string(params, "passwordFile") {
        Some(
            String::from_utf8(io::read_password(ctx, &path)?)
                .map_err(|_| usage())?
                .trim_end_matches(['\r', '\n'])
                .to_owned(),
        )
    } else if params
        .get("passwordStdin")
        .and_then(Value::as_bool)
        .unwrap_or(false)
    {
        if ctx.stdin.len() > 4096 {
            return Err(PdfError::new(
                ErrorKind::LimitExceeded,
                "password exceeds limit",
            ));
        }
        Some(
            String::from_utf8(ctx.stdin.clone())
                .map_err(|_| usage())?
                .trim_end_matches(['\r', '\n'])
                .to_owned(),
        )
    } else {
        string(params, "password")
    };
    let mut worker_params = params.clone();
    if op == "encrypt" {
        for (file_key, password_key) in [
            ("userPasswordFile", "userPassword"),
            ("ownerPasswordFile", "ownerPassword"),
        ] {
            if let Some(path) = string(params, file_key) {
                let password =
                    String::from_utf8(io::read_password(ctx, &path)?).map_err(|_| usage())?;
                let password = password.trim_end_matches(['\r', '\n']);
                worker_params
                    .as_object_mut()
                    .ok_or_else(usage)?
                    .insert(password_key.to_owned(), json!(password));
            }
        }
    }
    let outcome = supervisor::execute(
        op,
        bytes,
        password.as_deref(),
        params
            .get("repair")
            .and_then(Value::as_bool)
            .unwrap_or(false),
        &worker_params,
        &limits,
        ops,
        ctx,
    )?;
    let force = params
        .get("force")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let in_place = params
        .get("inPlace")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    if matches!(op, "split" | "extract-attachments" | "extract-images") {
        let dir = string(params, "outputDir").ok_or_else(usage)?;
        let outputs = io::write_many(ctx, &dir, &outcome.files, &paths, force)?;
        return Ok((outcome.report, json!(outputs)));
    }
    let mut outputs = Vec::new();
    for (name, bytes) in outcome.files {
        let path = if name.is_empty() {
            if in_place {
                paths.first().cloned().ok_or_else(usage)?
            } else {
                string(params, "output").ok_or_else(usage)?
            }
        } else {
            io::join_dir(&string(params, "outputDir").ok_or_else(usage)?, &name)?
        };
        io::write(ctx, &path, &bytes, &paths, force, in_place)?;
        outputs.push(path);
    }
    Ok((outcome.report, json!(outputs)))
}
pub fn dispatch(
    role: Role,
    args: &[String],
    ctx: &Context,
    ops: Option<&dyn WriteOps>,
) -> Response {
    let pretty = args.iter().any(|v| v == "--pretty");
    let result = inner(role, args, ctx, ops);
    match result {
        Ok(response) => response,
        Err(error) => envelope::error(error, pretty),
    }
}
fn inner(
    role: Role,
    args: &[String],
    ctx: &Context,
    ops: Option<&dyn WriteOps>,
) -> Result<Response, PdfError> {
    let tool = if role == Role::Reader {
        "noko-pdf-reader"
    } else {
        "noko-pdf"
    };
    if args.iter().any(|a| a == "--help" || a == "-h") {
        return Ok(Response {
            output: help::usage(role),
            suppressed: false,
            exit_code: 0,
        });
    }
    if args.iter().any(|a| a == "--version" || a == "-V") {
        if args
            .iter()
            .any(|a| a == "--pretty" || a == "--json" || a == "--output=json")
            || args.windows(2).any(|pair| pair == ["--output", "json"])
        {
            return Ok(envelope::render(
                json!({"name": tool, "version": env!("CARGO_PKG_VERSION"), "runtime": "rust"}),
                0,
                args.iter().any(|a| a == "--pretty"),
            ));
        }
        return Ok(Response {
            output: format!("{tool} {}", env!("CARGO_PKG_VERSION")),
            suppressed: false,
            exit_code: 0,
        });
    }
    let (op, mut params, paths, limits) = crate::args::parse(args)?;
    let kind = operation(&op).ok_or_else(usage)?;
    policy::admit(
        if role == Role::Reader {
            Tier::Reader
        } else {
            Tier::Full
        },
        kind,
        ctx.plugin_mode,
    )?;
    if op == "workflow-read" || op == "workflow-write" {
        let request: Value = serde_json::from_slice(&ctx.stdin).map_err(|_| usage())?;
        let (actual, inputs, workflow_limits) = workflow::parse_workflow_request(
            &request,
            if op == "workflow-read" {
                Role::Reader
            } else {
                role
            },
        )?;
        if ctx.stdin.len() as u64 > crate::workflow_request_cap(workflow_limits.max_input_bytes) {
            return Err(PdfError::new(
                ErrorKind::LimitExceeded,
                "workflow request exceeds limit",
            ));
        }
        let mut workflow_ctx = ctx.clone();
        workflow_ctx.plugin_mode = true;
        let (result, outputs) =
            execute(role, &actual, &inputs, workflow_limits, &workflow_ctx, ops)?;
        let response = match workflow::workflow_envelope(
            &request["addon"],
            &request["stepId"],
            &actual,
            result,
            outputs,
        ) {
            Ok(response) => response,
            Err(_) => {
                return Ok(Response {
                    output: String::new(),
                    suppressed: true,
                    exit_code: 2,
                });
            }
        };
        return Ok(envelope::render(
            response,
            0,
            args.iter().any(|v| v == "--pretty"),
        ));
    }
    if paths.len() == 1 {
        params.insert("path".into(), json!(paths[0]));
    } else {
        params.insert("paths".into(), json!(paths));
    }
    let (result, outputs) = execute(
        role,
        &op,
        &Value::Object(params),
        limits.validate()?,
        ctx,
        ops,
    )?;
    Ok(envelope::success(
        tool,
        &op,
        result,
        outputs,
        args.iter().any(|v| v == "--pretty"),
    ))
}
