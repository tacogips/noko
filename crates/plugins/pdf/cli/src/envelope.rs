use crate::Response;
use noko_plugin_pdf_core::{PdfError, exit_code, kind_name};
use serde_json::{Value, json};

pub fn success(
    tool: &str,
    operation: &str,
    result: Value,
    outputs: Value,
    pretty: bool,
) -> Response {
    render(
        json!({"status":"ok", "tool":tool, "operation":operation, "result":result, "outputs":outputs}),
        0,
        pretty,
    )
}
pub fn error(error: PdfError, pretty: bool) -> Response {
    let code = exit_code(error.kind);
    let publication = serde_json::from_str::<Value>(&error.message)
        .ok()
        .filter(|v| v.get("publicationMessage").is_some() && v.get("outputs").is_some());
    let message = publication
        .as_ref()
        .and_then(|v| v["publicationMessage"].as_str())
        .unwrap_or(&error.message);
    let mut value = json!({"status":"error", "error":{"kind":kind_name(error.kind),"message":message,"exitCode":code}});
    if let Some(publication) = publication {
        value["outputs"] = publication["outputs"].clone();
        value["restored"] = publication["restored"].clone();
    }
    render(value, code, pretty)
}
pub fn render(value: Value, exit_code: u8, pretty: bool) -> Response {
    let output = if pretty {
        serde_json::to_string_pretty(&value)
    } else {
        serde_json::to_string(&value)
    }
    .unwrap_or_default();
    Response {
        output,
        exit_code,
        suppressed: false,
    }
}
