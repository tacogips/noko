use crate::adapter::{AdapterEntry, AdapterError, AdapterKind, Exemption};
use noko_server::Route;
use serde_json::{Value, json};

pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: "Services.HttpAdmission",
        function: "reservedRoot",
        kind: AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "dispatch",
        }),
    },
    AdapterEntry {
        module: "Services.HttpAdmission",
        function: "routeRequest",
        kind: AdapterKind::Direct {
            call: route_request,
        },
    },
    AdapterEntry {
        module: "Services.HttpAdmission",
        function: "dispatch",
        kind: AdapterKind::Direct { call: dispatch },
    },
    AdapterEntry {
        module: "Services.HttpAdmission",
        function: "bodyLimit",
        kind: AdapterKind::Direct { call: body_limit },
    },
    AdapterEntry {
        module: "Services.HttpAdmission",
        function: "noStore",
        kind: AdapterKind::Direct { call: no_store },
    },
];

fn route(args: &Value) -> Result<Route, AdapterError> {
    let dispatch = args
        .get("a")
        .ok_or_else(|| AdapterError::Decode("a".into()))?;
    let kind = dispatch
        .get("kind")
        .and_then(Value::as_str)
        .ok_or_else(|| AdapterError::Decode("dispatch kind".into()))?;
    if kind == "staticAsset" {
        return Ok(Route::Static);
    }
    if kind != "routed" {
        return Err(AdapterError::Decode("dispatch kind".into()));
    }
    match dispatch
        .pointer("/fields/route/kind")
        .and_then(Value::as_str)
    {
        Some("auth") => Ok(Route::Auth),
        Some("health") => Ok(Route::Health),
        Some("overview") => Ok(Route::Overview),
        Some("graphql") => Ok(Route::Graphql),
        Some("api") => Ok(Route::Api),
        _ => Err(AdapterError::Decode("route kind".into())),
    }
}
fn body_limit(args: &Value) -> Result<Value, AdapterError> {
    Ok(json!(route(args)?.body_limit().to_string()))
}
fn no_store(args: &Value) -> Result<Value, AdapterError> {
    Ok(json!(route(args)?.no_store()))
}

fn admitted(args: &Value) -> Result<Option<Route>, AdapterError> {
    let method = match args.pointer("/method/kind").and_then(Value::as_str) {
        Some("get") => "GET",
        Some("head") => "HEAD",
        Some("post") => "POST",
        Some("other") => "PUT",
        _ => return Err(AdapterError::Decode("method".into())),
    }
    .parse()
    .map_err(|_| AdapterError::Decode("method".into()))?;
    let path = args
        .get("path")
        .and_then(Value::as_array)
        .ok_or_else(|| AdapterError::Decode("path".into()))?;
    let mut components = Vec::new();
    for item in path {
        let component = item
            .as_str()
            .ok_or_else(|| AdapterError::Decode("path component".into()))?;
        if component.is_empty()
            || component == "."
            || component == ".."
            || !component
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
        {
            return Err(AdapterError::Domain(
                "path must contain safe components".into(),
            ));
        }
        components.push(component);
    }
    let path = format!("/{}", components.join("/"));
    let mut headers = noko_server::security_headers(None, false);
    let config = noko_server::GateConfig {
        authority: "localhost",
        origin: "http://localhost",
        csrf_token: b"token",
    };
    headers.insert(
        "host",
        "localhost"
            .parse()
            .map_err(|_| AdapterError::Decode("host".into()))?,
    );
    Ok(noko_server::admit(&config, &method, &path, &headers, 0)
        .ok()
        .map(|request| request.route))
}
fn variant(kind: &str) -> Value {
    json!({"kind":kind,"fields":{}})
}
fn route_name(route: Route) -> &'static str {
    match route {
        Route::Auth => "auth",
        Route::Health => "health",
        Route::Overview => "overview",
        Route::Graphql => "graphql",
        Route::Api => "api",
        Route::Static => "staticAsset",
    }
}
fn route_request(args: &Value) -> Result<Value, AdapterError> {
    Ok(match admitted(args)? {
        Some(Route::Static) | None => Value::Null,
        Some(route) => variant(route_name(route)),
    })
}
fn dispatch(args: &Value) -> Result<Value, AdapterError> {
    Ok(match admitted(args)? {
        None => Value::Null,
        Some(Route::Static) => variant("staticAsset"),
        Some(route) => json!({"kind":"routed","fields":{"route":variant(route_name(route))}}),
    })
}
