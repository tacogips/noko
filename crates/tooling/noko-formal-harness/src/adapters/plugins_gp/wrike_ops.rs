//! Filesystem relation for Wrike's exclusive publication.
use crate::adapter::{AdapterEntry, AdapterError, AdapterKind};
use serde_json::{Value, json};

pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: "Plugins.Productivity.WrikeOps",
        function: "resolverFieldAdmission",
        kind: AdapterKind::Relational {
            call: resolver_field_admission,
            relation: same_result,
            why: "A synthetic identifier field compares required and unknown-key admission across all three production validator hooks.",
        },
    },
    AdapterEntry {
        module: "Plugins.Productivity.WrikeOps",
        function: "bodyLimitTerminalSpec",
        kind: AdapterKind::Direct {
            call: body_limit_terminal,
        },
    },
    AdapterEntry {
        module: "Plugins.Productivity.WrikeOps",
        function: "oauthDeniedSpec",
        kind: AdapterKind::Direct {
            call: oauth_access_denied,
        },
    },
    AdapterEntry {
        module: "Plugins.Productivity.WrikeOps",
        function: "requestPathAccepted",
        kind: AdapterKind::Direct {
            call: request_path_accepted,
        },
    },
    AdapterEntry {
        module: "Plugins.Productivity.WrikeOps",
        function: "exactConfirmation",
        kind: AdapterKind::Direct {
            call: exact_confirmation,
        },
    },
    AdapterEntry {
        module: "Plugins.Productivity.WrikeOps",
        function: "correlationMarker",
        kind: AdapterKind::Direct { call: marker },
    },
    AdapterEntry {
        module: "Plugins.Productivity.WrikeOps",
        function: "hasCorrelation",
        kind: AdapterKind::Direct {
            call: has_correlation,
        },
    },
    AdapterEntry {
        module: "Plugins.Productivity.WrikeOps",
        function: "writeExclusive",
        kind: AdapterKind::Relational {
            call: write_exclusive,
            relation: same_result,
            why: "An isolated temporary directory represents an absent destination or an existing file and symlink, checking preservation of both.",
        },
    },
    AdapterEntry {
        module: "Plugins.Productivity.WrikeOps",
        function: "graphqlLimits",
        kind: AdapterKind::Relational {
            call: graphql_limits,
            relation: same_result,
            why: "A synthetic query with the requested root and nested-field counts exercises the production parser.",
        },
    },
];

fn resolver_field_admission(args: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(args, &["required", "present", "unknown"])
        .map_err(|err| AdapterError::Decode(err.to_string()))?;
    let boolean = |key: &str| {
        args[key]
            .as_bool()
            .ok_or_else(|| AdapterError::Decode(key.into()))
    };
    let required = boolean("required")?;
    let mut values = serde_json::Map::new();
    if boolean("present")? {
        values.insert("id".into(), json!("synthetic"));
    }
    if boolean("unknown")? {
        values.insert("unknown".into(), json!("synthetic"));
    }
    let field = json!({"name":"id", "required":required, "type":{"kind":"identifier"}});
    let fields = [field];
    let definition = json!({"arguments": fields});
    let object = Value::Object(values.clone());
    let admin = noko_plugin_wrike_admin::formal_hooks::validate_fields(&fields, &object).is_ok();
    let write = noko_plugin_wrike_write::formal_hooks::validate_fields(&fields, &object).is_ok();
    let read =
        noko_plugin_wrike_read::formal_hooks::validate_arguments(&definition, &values).is_ok();
    if admin != write || admin != read {
        return Err(AdapterError::Rust("resolver validator disagreement".into()));
    }
    Ok(json!(admin))
}

fn request_path_accepted(args: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(args, &["id"]).map_err(|err| AdapterError::Decode(err.to_string()))?;
    let id = string(args, "id")?;
    let base = url::Url::parse("https://example.invalid/api/v4")
        .map_err(|err| AdapterError::Rust(err.to_string()))?;
    let request = noko_plugin_wrike_core::formal_hooks::build_request(
        &base,
        &noko_plugin_wrike_core::Secret::new("synthetic-token".into()),
        noko_plugin_wrike_core::Tier::Reader,
        "tasks.get",
        &json!({"id": id}),
    );
    if let Ok(request) = &request {
        let suffix = request
            .uri()
            .path()
            .strip_prefix("/api/v4/tasks/")
            .ok_or_else(|| AdapterError::Rust("request escaped its path prefix".into()))?;
        if suffix.is_empty() || suffix.contains('/') || !request.body().is_empty() {
            return Err(AdapterError::Rust("invalid request path or body".into()));
        }
    }
    Ok(json!(request.is_ok()))
}

fn exact_confirmation(args: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(args, &["responseId", "requestId"])
        .map_err(|err| AdapterError::Decode(err.to_string()))?;
    let response = string(args, "responseId")?;
    let request = string(args, "requestId")?;
    let data = [json!({"id": response})];
    Ok(json!(
        noko_plugin_wrike_admin::confirmed_identifier(
            noko_plugin_wrike_admin::DeletionConfirmation::ResponseIdentifier,
            &data,
            request,
        )
        .is_some()
    ))
}

fn write_exclusive(args: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(args, &["existing"])
        .map_err(|err| AdapterError::Decode(err.to_string()))?;
    let existing = args["existing"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("existing".into()))?;
    let dir = tempfile::tempdir().map_err(|err| AdapterError::Rust(err.to_string()))?;
    let target = dir.path().join("download");
    if existing {
        std::fs::write(&target, b"original").map_err(|err| AdapterError::Rust(err.to_string()))?;
    }
    let success =
        noko_plugin_wrike_core::file_sink::write_exclusive(&target, b"replacement").is_ok();
    if existing && std::fs::read(&target).ok().as_deref() != Some(b"original") {
        return Err(AdapterError::Rust("existing file was changed".into()));
    }
    if existing {
        check_existing_symlink(dir.path())?;
    }
    Ok(json!(success))
}

#[cfg(unix)]
fn check_existing_symlink(dir: &std::path::Path) -> Result<(), AdapterError> {
    let original = dir.join("symlink-source");
    let link = dir.join("symlink-target");
    std::fs::write(&original, b"original").map_err(|err| AdapterError::Rust(err.to_string()))?;
    std::os::unix::fs::symlink(&original, &link)
        .map_err(|err| AdapterError::Rust(err.to_string()))?;
    if noko_plugin_wrike_core::file_sink::write_exclusive(&link, b"replacement").is_ok()
        || !std::fs::symlink_metadata(&link)
            .map_err(|err| AdapterError::Rust(err.to_string()))?
            .file_type()
            .is_symlink()
        || std::fs::read(&original).ok().as_deref() != Some(b"original")
    {
        return Err(AdapterError::Rust(
            "existing symlink or its target was changed".into(),
        ));
    }
    Ok(())
}

#[cfg(not(unix))]
fn check_existing_symlink(_: &std::path::Path) -> Result<(), AdapterError> {
    Err(AdapterError::Domain("symlink fixture requires Unix".into()))
}

fn same_result(_: &Value, lean: &Value, rust: &Value) -> bool {
    lean == rust
}

fn graphql_limits(args: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(args, &["roots", "depth"])
        .map_err(|err| AdapterError::Decode(err.to_string()))?;
    let roots = crate::canon::decode_u64(&args["roots"])
        .map_err(|_| AdapterError::Decode("roots".into()))?;
    let depth = crate::canon::decode_u64(&args["depth"])
        .map_err(|_| AdapterError::Decode("depth".into()))?;
    if !(1..=12).contains(&roots) || !(1..=10).contains(&depth) {
        return Err(AdapterError::Domain("query shape".into()));
    }
    let field = format!(
        "{}a{}",
        "a { ".repeat(depth as usize - 1),
        " }".repeat(depth as usize - 1)
    );
    let query = format!("query {{ {} }}", vec![field; roots as usize].join(" "));
    Ok(json!(
        noko_plugin_wrike_core::graphql::parse(&query).is_ok()
    ))
}

fn string<'a>(args: &'a Value, key: &str) -> Result<&'a str, AdapterError> {
    args[key]
        .as_str()
        .ok_or_else(|| AdapterError::Decode(key.into()))
}
fn marker(args: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(args, &["eventId"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let id = string(args, "eventId")?;
    Ok(json!(noko_plugin_wrike_write::correlation_marker(id)))
}
fn has_correlation(args: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(args, &["description", "eventId"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let id = string(args, "eventId")?;
    Ok(json!(noko_plugin_wrike_write::has_correlation(
        string(args, "description")?,
        id
    )))
}

fn oauth_access_denied(args: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_wrike_core::auth::{
        AuthConfig, FileTokenStore,
        oauth::{self, OAuthError, Opener},
    };
    use std::io::{Read, Write};
    use std::sync::Mutex;

    struct DeniedOpener(Mutex<Option<std::thread::JoinHandle<std::io::Result<()>>>>);
    impl Opener for DeniedOpener {
        fn open(&self, url: &url::Url) -> Result<(), OAuthError> {
            let pairs = url
                .query_pairs()
                .collect::<std::collections::HashMap<_, _>>();
            let state = pairs.get("state").ok_or(OAuthError::Browser)?.to_string();
            let callback = url::Url::parse(pairs.get("redirect_uri").ok_or(OAuthError::Browser)?)
                .map_err(|_| OAuthError::Browser)?;
            let port = callback.port().ok_or(OAuthError::Browser)?;
            let handle = std::thread::spawn(move || {
                let mut stream =
                    std::net::TcpStream::connect((std::net::Ipv4Addr::LOCALHOST, port))?;
                stream.set_read_timeout(Some(std::time::Duration::from_secs(5)))?;
                write!(
                    stream,
                    "GET /callback?error=access_denied&state={state} HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"
                )?;
                let mut response = [0; 256];
                let _ = stream.read(&mut response)?;
                Ok(())
            });
            *self.0.lock().map_err(|_| OAuthError::Browser)? = Some(handle);
            Ok(())
        }
    }
    crate::canon::exact_keys(args, &[]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    let dir = tempfile::tempdir().map_err(|e| AdapterError::Rust(e.to_string()))?;
    let mut config =
        AuthConfig::from_env(&Default::default()).map_err(|e| AdapterError::Rust(e.to_string()))?;
    config.client_id = Some("synthetic-client".into());
    let store = FileTokenStore::new(dir.path(), &config.api_base_url, "synthetic-client")
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let opener = DeniedOpener(Mutex::new(None));
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let result = runtime.block_on(oauth::authorize(&config, &store, &opener));
    let handle = opener
        .0
        .into_inner()
        .map_err(|e| AdapterError::Rust(e.to_string()))?
        .ok_or_else(|| AdapterError::Rust("callback was not started".into()))?;
    handle
        .join()
        .map_err(|_| AdapterError::Rust("callback thread panicked".into()))?
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    match result {
        Err(OAuthError::Denied) => Ok(json!(true)),
        other => Err(AdapterError::Rust(format!(
            "unexpected OAuth result: {other:?}"
        ))),
    }
}
#[cfg(debug_assertions)]
fn body_limit_terminal(args: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_wrike_core::{Executor, HttpExecutor, Secret, Tier, executor::ExecutorError};
    use wiremock::{
        Mock, MockServer, ResponseTemplate,
        matchers::{method, path},
    };
    crate::canon::exact_keys(args, &[]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    static OBSERVED: std::sync::OnceLock<Result<bool, String>> = std::sync::OnceLock::new();
    let observed = OBSERVED.get_or_init(|| {
        let runtime = tokio::runtime::Builder::new_multi_thread()
            .enable_all()
            .build()
            .map_err(|e| e.to_string())?;
        runtime.block_on(async {
            let server = MockServer::start().await;
            Mock::given(method("GET"))
                .and(path("/api/v4/tasks/synthetic"))
                .respond_with(
                    ResponseTemplate::new(200).set_body_bytes(vec![b'x'; 16 * 1024 * 1024 + 1]),
                )
                .mount(&server)
                .await;
            let origin = url::Url::parse(&server.uri()).map_err(|e| e.to_string())?;
            let executor = HttpExecutor::new_for_test(
                origin,
                Secret::new("synthetic-token".into()),
                Tier::Reader,
            )
            .map_err(|e| e.to_string())?;
            let result = tokio::task::spawn_blocking(move || {
                executor.execute("tasks.get", json!({"id":"synthetic"}))
            })
            .await
            .map_err(|e| e.to_string())?;
            let count = server
                .received_requests()
                .await
                .ok_or("missing request log")?
                .len();
            if !matches!(result, Err(ExecutorError::InvalidResponse)) || count != 1 {
                return Err(format!(
                    "unexpected executor result {result:?}, request count {count}"
                ));
            }
            Ok(true)
        })
    });
    observed
        .as_ref()
        .map(|value| json!(value))
        .map_err(|e| AdapterError::Rust(e.clone()))
}

#[cfg(not(debug_assertions))]
fn body_limit_terminal(_: &Value) -> Result<Value, AdapterError> {
    Err(AdapterError::Domain(
        "loopback executor fixture requires debug assertions".into(),
    ))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    #[cfg(debug_assertions)]
    fn oversized_get_is_terminal_after_one_request() {
        assert_eq!(body_limit_terminal(&json!({})).unwrap(), json!(true));
    }

    #[test]
    fn confirmation_rejects_different_identifier() {
        assert_eq!(
            exact_confirmation(&json!({"responseId":"different", "requestId":"requested"}))
                .unwrap(),
            json!(false)
        );
    }
}
