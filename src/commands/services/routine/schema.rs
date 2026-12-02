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
    println!(
        "{}",
        serde_json::to_string(&response).map_err(|e| e.to_string())?
    );
    Ok(status)
}
