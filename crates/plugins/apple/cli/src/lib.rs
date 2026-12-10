#![forbid(unsafe_code)]

use base64::{Engine as _, engine::general_purpose::STANDARD};
use noko_plugin_apple_config::AppleConfig;
use noko_plugin_apple_core::{AppleError, AppleRole, Encoder, ErrorCode};
use noko_plugin_apple_filestore::{CacheStore, HmacKeyCodec, KeyCodec};
use noko_plugin_apple_native::{NativeCapabilities, PermissionState};
use noko_tool_kit::EnvMap;
use serde_json::json;

/// Rendered command result, including the process exit code.
pub struct Response {
    pub output: String,
    pub exit_code: u8,
}

/// Re-encode a JSON response while protecting the supplied resolved credentials.
/// Callers must suppress the original response on failure.
pub fn protect_response(
    response: Response,
    secrets: &[String],
) -> Result<Response, noko_plugin_apple_core::EncodeSecretError> {
    let value = serde_json::from_str(&response.output)?;
    let pretty = response.output.contains('\n');
    let output = Encoder::new(pretty).encode_with_secrets(value, secrets)?;
    Ok(Response {
        output,
        exit_code: response.exit_code,
    })
}

/// Dispatch commands using a caller-supplied environment snapshot.
#[must_use]
pub fn dispatch_legacy(role: AppleRole, args: &[String], env: &EnvMap) -> Response {
    dispatch_with_native(
        role,
        args,
        env,
        <dyn NativeCapabilities>::default_platform().as_ref(),
    )
}

/// Dispatch with a caller-provided native adapter.
#[must_use]
pub fn dispatch_with_native(
    role: AppleRole,
    args: &[String],
    env: &EnvMap,
    native: &dyn NativeCapabilities,
) -> Response {
    dispatch_inner(role, args, env, native, None)
}

/// Dispatch against an injected resolver registry.
#[must_use]
pub fn dispatch(
    role: AppleRole,
    args: &[String],
    env: &EnvMap,
    native: &dyn NativeCapabilities,
    registry: &dyn noko_plugin_apple_gql::ResolverRegistry,
) -> Response {
    dispatch_inner(role, args, env, native, Some(registry))
}

/// Handle commands that do not require configured platform dependencies.
#[must_use]
pub fn preflight(role: AppleRole, args: &[String], env: &EnvMap) -> Option<Response> {
    struct NoPlatform;
    impl NativeCapabilities for NoPlatform {
        fn permissions_status(
            &self,
        ) -> Result<Vec<noko_plugin_apple_native::PermissionEntry>, AppleError> {
            Err(AppleError::PlatformUnavailable)
        }
    }
    impl noko_plugin_apple_gql::ResolverRegistry for NoPlatform {
        fn contains(&self, _: noko_plugin_apple_gql::OperationKind, _: &str) -> bool {
            false
        }
        fn resolve(
            &self,
            _: noko_plugin_apple_gql::OperationKind,
            _: &str,
            _: serde_json::Map<String, serde_json::Value>,
        ) -> Result<serde_json::Value, AppleError> {
            Err(AppleError::PlatformUnavailable)
        }
    }
    let mut clean = Vec::new();
    let mut iter = args.iter();
    let mut options = true;
    while let Some(arg) = iter.next() {
        if options {
            match arg.as_str() {
                "--" => {
                    options = false;
                    continue;
                }
                "--config" => {
                    iter.next()?;
                    continue;
                }
                "--pretty" => continue,
                "--help" | "-h" | "--version" | "-V" => {
                    return Some(dispatch(role, args, env, &NoPlatform, &NoPlatform));
                }
                _ => {}
            }
        }
        clean.push(arg.as_str());
    }
    let pure = matches!(
        clean.as_slice(),
        ["version"]
            | ["schema", "print"]
            | ["schema", "search", _]
            | ["cache", "prune"]
            | ["config", "validate"]
            | ["file", "download", _]
    );
    let reader_mutation = role == AppleRole::Reader
        && clean.first() == Some(&"graphql")
        && clean.windows(2).any(|pair| {
            pair[0] == "--query"
                && noko_plugin_apple_gql::parse_document(pair[1], &Default::default())
                    .is_ok_and(|doc| doc.kind == noko_plugin_apple_gql::OperationKind::Mutation)
        });
    let unknown = clean.first().is_none_or(|name| {
        !matches!(
            *name,
            "version"
                | "schema"
                | "cache"
                | "config"
                | "file"
                | "graphql"
                | "permissions"
                | "__phone-audio-player"
                | "__phone-audio-listener"
        )
    });
    let reader_request =
        role == AppleRole::Reader && clean.starts_with(&["permissions", "request"]);
    if pure
        || unknown
        || reader_request
        || reader_mutation
        || (role == AppleRole::Reader
            && clean
                .first()
                .is_some_and(|v| v.starts_with("__phone-audio-")))
    {
        Some(dispatch(role, args, env, &NoPlatform, &NoPlatform))
    } else {
        None
    }
}

/// Apply the global configuration flag to an environment snapshot.
pub fn environment_for_args(args: &[String], env: &EnvMap) -> Result<EnvMap, AppleError> {
    let mut result = env.clone();
    let mut iter = args.iter();
    while let Some(arg) = iter.next() {
        match arg.as_str() {
            "--" => break,
            "--config" => {
                let path = iter
                    .next()
                    .filter(|path| !path.starts_with("--"))
                    .ok_or_else(|| {
                        AppleError::coded(ErrorCode::InvalidArgument, "Missing configuration path")
                    })?;
                result.remove("APPLE_GATEWAY_CONFIG");
                result.insert("NOKO_APPLE_CONFIG".into(), path.clone());
            }
            _ => {}
        }
    }
    Ok(result)
}

fn dispatch_inner(
    role: AppleRole,
    args: &[String],
    env: &EnvMap,
    native: &dyn NativeCapabilities,
    registry: Option<&dyn noko_plugin_apple_gql::ResolverRegistry>,
) -> Response {
    let mut env = env.clone();
    let mut command = Vec::new();
    let mut pretty = false;
    let mut options = true;
    let mut show_version = false;
    let mut iter = args.iter();
    while let Some(arg) = iter.next() {
        if options {
            match arg.as_str() {
                "--" => {
                    options = false;
                    continue;
                }
                "--help" | "-h" => return help(role),
                "--version" | "-V" => {
                    show_version = true;
                    continue;
                }
                "--pretty" => {
                    pretty = true;
                    continue;
                }
                "--config" => {
                    let Some(path) = iter.next().filter(|path| !path.starts_with("--")) else {
                        return error(
                            AppleError::coded(
                                ErrorCode::InvalidArgument,
                                "Missing configuration path",
                            ),
                            pretty,
                        );
                    };
                    env.remove("APPLE_GATEWAY_CONFIG");
                    env.insert("NOKO_APPLE_CONFIG".into(), path.clone());
                    continue;
                }
                _ => {}
            }
        }
        command.push(arg.as_str());
    }
    if show_version {
        return version(pretty);
    }
    match command.as_slice() {
        ["version"] => version(pretty),
        ["schema", "print"] => success(
            json!({"sdl": noko_plugin_apple_schema::print_sdl(role)}),
            pretty,
        ),
        ["schema", "search", query] => {
            let entries = noko_plugin_apple_schema::search_schema(role, query).into_iter().map(|e| json!({"name": e.name, "description": e.description, "kind": format!("{:?}", e.kind)})).collect::<Vec<_>>();
            success(json!(entries), pretty)
        }
        ["graphql", rest @ ..] => match registry {
            Some(registry) => graphql(role, rest, registry, pretty),
            None => error(
                AppleError::coded(ErrorCode::InvalidArgument, "GraphQL unavailable"),
                pretty,
            ),
        },
        ["config", "validate"] => match AppleConfig::load(&env) {
            Ok(_) => success(json!({"valid": true}), pretty),
            Err(err) => error(err, pretty),
        },
        ["permissions", "request", ..] if role == AppleRole::Reader => error(
            AppleError::coded(
                ErrorCode::WriteDisabledInReader,
                "Write operations are disabled in reader",
            ),
            pretty,
        ),
        ["permissions", "status"] | ["file", "download", _] | ["cache", "prune"] => {
            match native_command(&command, &env, native) {
                Ok(value) => success(value, pretty),
                Err(err) => error(err, pretty),
            }
        }
        _ => error(
            AppleError::coded(ErrorCode::InvalidArgument, "Invalid command or arguments"),
            pretty,
        ),
    }
}

fn graphql(
    role: AppleRole,
    args: &[&str],
    registry: &dyn noko_plugin_apple_gql::ResolverRegistry,
    pretty: bool,
) -> Response {
    let invalid = || AppleError::coded(ErrorCode::InvalidArgument, "Invalid GraphQL arguments");
    let mut variables = serde_json::Map::new();
    let mut source = None;
    let mut operation = None;
    let mut pos = 0;
    if args.first() == Some(&"operation") {
        operation = args.get(1).copied();
        if operation.is_none() {
            return error(invalid(), pretty);
        }
        pos = 2;
    }
    while pos < args.len() {
        let Some(value) = args.get(pos + 1) else {
            return error(invalid(), pretty);
        };
        match args[pos] {
            "--variables" => {
                match serde_json::from_str::<serde_json::Map<String, serde_json::Value>>(value) {
                    Ok(v) => variables = v,
                    Err(_) => return error(invalid(), pretty),
                }
            }
            "--query" if source.is_none() && operation.is_none() => {
                source = Some((*value).to_owned())
            }
            "--query-file" if source.is_none() && operation.is_none() => {
                let path = std::path::Path::new(value);
                let base = match std::fs::canonicalize(".") {
                    Ok(v) => v,
                    Err(_) => return error(invalid(), pretty),
                };
                let path = match std::fs::canonicalize(path) {
                    Ok(v) if v.starts_with(base) => v,
                    _ => return error(invalid(), pretty),
                };
                source = match std::fs::File::open(path)
                    .map_err(|_| invalid())
                    .and_then(read_query)
                {
                    Ok(v) => Some(v),
                    Err(e) => return error(e, pretty),
                };
            }
            _ => return error(invalid(), pretty),
        }
        pos += 2;
    }
    if let Some(name) = operation {
        let entry = match noko_plugin_apple_schema::describe_operation(role, name) {
            Ok(v) => v,
            Err(e) => return error(e, pretty),
        };
        let definitions = entry
            .arguments
            .iter()
            .filter(|a| variables.contains_key(&a.name))
            .map(|a| format!("${}: {}", a.name, a.ty))
            .collect::<Vec<_>>();
        let arguments = entry
            .arguments
            .iter()
            .filter(|a| variables.contains_key(&a.name))
            .map(|a| format!("{}: ${}", a.name, a.name))
            .collect::<Vec<_>>();
        let kind = if entry.kind == noko_plugin_apple_gql::OperationKind::Mutation {
            "mutation"
        } else {
            "query"
        };
        let defs = if definitions.is_empty() {
            String::new()
        } else {
            format!("({})", definitions.join(", "))
        };
        let fields = if arguments.is_empty() {
            String::new()
        } else {
            format!("({})", arguments.join(", "))
        };
        source = Some(format!("{kind}{defs} {{ {name}{fields} }}"));
    }
    let source = match source {
        Some(s) => s,
        None => match read_query(std::io::stdin()) {
            Ok(s) => s,
            Err(e) => return error(e, pretty),
        },
    };
    let schema = noko_plugin_apple_schema::AppleSchema::for_role(role);
    let response = noko_plugin_apple_gql::execute(role, &source, &variables, &schema, registry);
    if let Some(err) = response.errors.into_iter().next() {
        return error(err, pretty);
    }
    success(response.data.unwrap_or(serde_json::Value::Null), pretty)
}

fn read_query(reader: impl std::io::Read) -> Result<String, AppleError> {
    use std::io::Read;
    let invalid = || AppleError::coded(ErrorCode::InvalidArgument, "Invalid GraphQL arguments");
    let limit = noko_plugin_apple_gql::MAX_DOCUMENT_BYTES;
    let mut bytes = Vec::new();
    reader
        .take((limit + 1) as u64)
        .read_to_end(&mut bytes)
        .map_err(|_| invalid())?;
    if bytes.len() > limit {
        return Err(AppleError::coded(
            ErrorCode::GraphqlSyntaxError,
            "query size exceeds limit",
        ));
    }
    String::from_utf8(bytes).map_err(|_| invalid())
}

fn help(role: AppleRole) -> Response {
    let (name, request) = if role == AppleRole::Reader {
        ("noko-apple-reader", "")
    } else {
        ("noko-apple", ", permissions request")
    };
    Response {
        output: format!(
            "Usage: {name} [--config PATH] [--pretty] <command>\nCommands: version, config validate, permissions status{request}, file download, cache prune, graphql, schema print, schema search"
        ),
        exit_code: 0,
    }
}

fn state_name(state: &PermissionState) -> &'static str {
    match state {
        PermissionState::Granted => "granted",
        PermissionState::Denied => "denied",
        PermissionState::Undetermined => "undetermined",
        PermissionState::Unavailable => "unavailable",
    }
}

fn native_command(
    command: &[&str],
    env: &EnvMap,
    native: &dyn NativeCapabilities,
) -> Result<serde_json::Value, AppleError> {
    match command {
        ["permissions", "status"] => Ok(
            json!({"permissions": native.permissions_status()?.iter().map(|entry| json!({"domain": entry.domain.0, "state": state_name(&entry.state)})).collect::<Vec<_>>() }),
        ),
        ["cache", "prune"] => {
            CacheStore::open(&noko_plugin_apple_config::cache_path(env)?)?.prune()?;
            Ok(json!({"pruned": true}))
        }
        ["file", "download", token] => {
            let config = AppleConfig::load(env)?;
            let codec = HmacKeyCodec::new(config.storage.download_secret.as_bytes())?;
            let key = codec.verify(token, chrono::Utc::now().timestamp())?;
            let data = CacheStore::open(&config.storage.cache_dir)?
                .read(&key.filename, config.limits.max_attachment_bytes)?;
            Ok(json!({"filename": key.filename, "content_base64": STANDARD.encode(data)}))
        }
        _ => Err(AppleError::coded(
            ErrorCode::InvalidArgument,
            "Invalid command or arguments",
        )),
    }
}

fn version(pretty: bool) -> Response {
    success(json!({"version": env!("CARGO_PKG_VERSION")}), pretty)
}

pub fn success(value: serde_json::Value, pretty: bool) -> Response {
    Response {
        output: Encoder::new(pretty)
            .encode_ok(value)
            .unwrap_or_else(|_| "{}".into()),
        exit_code: 0,
    }
}

pub fn error(err: AppleError, pretty: bool) -> Response {
    let exit_code = u8::try_from(err.exit_code()).unwrap_or(1);
    Response {
        output: Encoder::new(pretty)
            .encode_error(&err)
            .unwrap_or_else(|_| "{}".into()),
        exit_code,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use noko_plugin_apple_native::PermissionEntry;
    struct Fake;
    impl NativeCapabilities for Fake {
        fn permissions_status(&self) -> Result<Vec<PermissionEntry>, AppleError> {
            Ok(vec![PermissionEntry {
                domain: noko_plugin_apple_native::PermissionDomain("calendar".into()),
                state: PermissionState::Granted,
            }])
        }
    }
    #[test]
    fn bounded_query_reader_stops_after_limit_plus_one() {
        let limit = noko_plugin_apple_gql::MAX_DOCUMENT_BYTES;
        let mut input = std::io::Cursor::new(vec![b'x'; limit + 4096]);
        let error = read_query(&mut input).unwrap_err();
        assert_eq!(input.position(), (limit + 1) as u64);
        assert!(error.to_string().contains("size"));
    }
    #[test]
    fn final_response_scrubs_resolved_secret_and_reports_failure() {
        let response = success(
            json!({"value":"prefix credential-valuecredential-value suffix"}),
            false,
        );
        let output = protect_response(response, &["credential-value".into()]).unwrap();
        assert!(!output.output.contains("credential-value"));
        let response = success(json!({"value":null}), false);
        assert!(matches!(
            protect_response(response, &["null".into()]),
            Err(noko_plugin_apple_core::EncodeSecretError::Redaction(_))
        ));
    }
    #[cfg(target_os = "macos")]
    #[test]
    fn dispatch_status_uses_injected_adapter() {
        let response = dispatch_with_native(
            AppleRole::Reader,
            &["permissions".into(), "status".into()],
            &EnvMap::default(),
            &Fake,
        );
        assert_eq!(response.exit_code, 0);
        assert!(response.output.contains("granted"));
    }
    #[test]
    fn permissions_status_uses_injected_adapter() {
        let value = native_command(&["permissions", "status"], &EnvMap::default(), &Fake).unwrap();
        assert_eq!(value["permissions"][0]["state"], "granted");
    }
}
