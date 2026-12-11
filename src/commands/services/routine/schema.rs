use crate::{
    cli::exit::ExitStatus,
    composition::{Composition, session_store::LocalSessionStore},
};

pub(super) async fn run(
    ctx: &Composition,
    query: String,
    variables: serde_json::Value,
    store_path: Option<&std::path::Path>,
    event_root: std::path::PathBuf,
    command: &super::Command,
) -> Result<ExitStatus, String> {
    let store = LocalSessionStore::open(store_path, ctx).map_err(|e| e.to_string())?;
    let routine_root =
        store_path.map_or_else(|| "default".into(), |p| p.to_string_lossy().into_owned());
    let schema = crate::commands::services::graphql::schema::build_schema(
        ctx,
        &store,
        true,
        event_root,
        routine_root,
    )
    .await?;
    let response = crate::commands::services::graphql::schema::execute_request(
        &schema, query, None, variables, None,
    )
    .await;
    let data = response
        .data
        .clone()
        .into_json()
        .map_err(|e| e.to_string())?;
    let failed_payload = data.as_object().is_some_and(|fields| {
        fields.values().any(|payload| {
            payload.get("accepted").and_then(serde_json::Value::as_bool) == Some(false)
                || payload
                    .get("errors")
                    .and_then(serde_json::Value::as_array)
                    .is_some_and(|errors| !errors.is_empty())
        })
    });
    let status = if response.errors.is_empty() && !failed_payload {
        ExitStatus::Success
    } else {
        ExitStatus::Failure
    };
    let envelope = command.action == "list" && command.options.contains_key("--output");
    if envelope && matches!(status, ExitStatus::Success) {
        let routines = data
            .get("routines")
            .and_then(|v| v.get("routines"))
            .and_then(serde_json::Value::as_array)
            .ok_or("routine list response missing routines")?;
        let mut output = serde_json::json!({"records": routines});
        output.sort_all_objects();
        println!("{output}");
    } else {
        let mut output = serde_json::to_value(&response).map_err(|e| e.to_string())?;
        if matches!(status, ExitStatus::Success) && command.action != "list" {
            let payload = data.as_object().and_then(|fields| fields.values().next());
            let routine = payload.and_then(|value| value.get("routine"));
            let target = routine
                .and_then(|value| value.get("routineId"))
                .and_then(serde_json::Value::as_str)
                .or(command.id.as_deref());
            if let Some(target) = target {
                output["target"] = target.into();
            }
        }
        println!(
            "{}",
            routine_output_json(output).map_err(|e| e.to_string())?
        );
    }
    Ok(status)
}

fn routine_output_json(mut output: serde_json::Value) -> Result<String, serde_json::Error> {
    output.sort_all_objects();
    serde_json::to_string(&output)
}

#[cfg(test)]
mod tests {
    use super::routine_output_json;

    #[test]
    fn routine_output_sorts_nested_objects() {
        let value = serde_json::from_str(
            r#"{"target":"r","data":{"createRoutine":{"routine":{"routineId":"r","name":"n"},"accepted":true}}}"#,
        )
        .unwrap();
        assert_eq!(
            routine_output_json(value).unwrap(),
            r#"{"data":{"createRoutine":{"accepted":true,"routine":{"name":"n","routineId":"r"}}},"target":"r"}"#
        );
    }
}
