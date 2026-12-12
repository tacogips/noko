use noko_tool_kit::{
    builders::{OperationRequest, Selection, build_document},
    catalog::Catalog,
    graphql::runtime::{ResolverMap, Runtime},
};
use serde_json::Value;
use std::collections::BTreeMap;

pub fn execute(
    action: &str,
    argument: &str,
    options: &BTreeMap<String, String>,
    catalog: Catalog,
    resolvers: &ResolverMap,
) -> Result<i32, String> {
    let variables: Value = if let Some(value) = options.get("--variables") {
        serde_json::from_str(value).map_err(|_| "Invalid variables JSON")?
    } else if let Some(path) = options.get("--variables-file") {
        let bytes = read(path)?;
        serde_json::from_str(&bytes).map_err(|_| "Invalid variables JSON")?
    } else {
        serde_json::json!({})
    };
    let vars = variables.as_object().ok_or("Variables must be an object")?;
    let document = match action {
        "query-file" => read(argument)?,
        "operation" => {
            let selection = options.get("--select").map_or(Selection::Default, |value| {
                Selection::Fields(value.split(',').map(|s| s.trim().to_owned()).collect())
            });
            let request = OperationRequest {
                operation: argument.to_owned(),
                variables: vars.clone().into_iter().collect(),
                selection,
            };
            build_document(&catalog, &request).map_err(|_| "Invalid operation or variables")?
        }
        _ => argument.to_owned(),
    };
    noko_plugin_wrike_core::graphql::parse(&document).map_err(|_| "Invalid GraphQL document")?;
    let runtime = Runtime::new(catalog.clone(), catalog, resolvers.clone())
        .map_err(|_| "Authentication or resolver configuration is missing")?;
    let tokio = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|_| "Unable to start runtime")?;
    let mut result = tokio.block_on(runtime.execute(&document, vars));
    if result
        .errors
        .iter()
        .any(|error| error.message == noko_plugin_wrike_core::REDACTION_FAILURE_MARKER)
    {
        eprintln!("response redaction failed");
        return Ok(2);
    }
    let output = serialize_result(&mut result, options.contains_key("--pretty"))?;
    println!("{output}");
    Ok(result.exit_code)
}

fn serialize_result(
    result: &mut noko_tool_kit::envelope::Envelope,
    pretty: bool,
) -> Result<String, String> {
    if let Some(data) = &mut result.data {
        data.sort_all_objects();
    }
    if pretty {
        serde_json::to_string_pretty(&*result)
    } else {
        serde_json::to_string(&*result)
    }
    .map_err(|_| "Unable to serialize result".to_string())
}
fn read(path: &str) -> Result<String, String> {
    use std::io::Read;
    let mut text = String::new();
    std::fs::File::open(path)
        .map_err(|_| "Unable to open file")?
        .take((noko_plugin_wrike_core::graphql::MAX_DOCUMENT_BYTES + 1) as u64)
        .read_to_string(&mut text)
        .map_err(|_| "Unable to read file")?;
    if text.len() > noko_plugin_wrike_core::graphql::MAX_DOCUMENT_BYTES {
        return Err("File exceeds size limit".into());
    }
    Ok(text)
}

#[cfg(test)]
mod tests {
    use super::serialize_result;
    use noko_tool_kit::envelope::Envelope;

    #[test]
    fn result_serialization_sorts_nested_data_and_keeps_envelope_order() {
        let mut result = Envelope {
            data: Some(serde_json::from_str(r#"{"z":{"z":1,"a":2},"a":3}"#).unwrap()),
            errors: Vec::new(),
            request_id: None,
            exit_code: 0,
            raw_output: String::new(),
        };
        assert_eq!(
            serialize_result(&mut result, false).unwrap(),
            r#"{"data":{"a":3,"z":{"a":2,"z":1}},"errors":[],"request_id":null,"exit_code":0,"raw_output":""}"#
        );
        assert_eq!(
            serialize_result(&mut result, true).unwrap(),
            "{\n  \"data\": {\n    \"a\": 3,\n    \"z\": {\n      \"a\": 2,\n      \"z\": 1\n    }\n  },\n  \"errors\": [],\n  \"request_id\": null,\n  \"exit_code\": 0,\n  \"raw_output\": \"\"\n}"
        );
    }
}
