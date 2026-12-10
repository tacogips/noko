use crate::adapter::{AdapterEntry, AdapterError, AdapterKind};
use serde_json::{Value, json};

pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: "Plugins.Social.XReadGuards",
        function: "cacheDeltaAllowed",
        kind: AdapterKind::Relational {
            call: cache_delta,
            relation: cache_delta_relation,
            why: "Public AuthorCache::merge validates delta rows and JSON byte size before filesystem access; non-InvalidDelta results indicate admission.",
        },
    },
    AdapterEntry {
        module: "Plugins.Social.XReadGuards",
        function: "relativePathAllowed",
        kind: AdapterKind::Relational {
            call: digest_path,
            relation: digest_path_relation,
            why: "Lexical path admission is strengthened by descriptor-based symlink rejection; the fixture checks the outside file as well as persistence.",
        },
    },
    AdapterEntry {
        module: "Plugins.Social.XReadGuards",
        function: "lookupSelectionAllowed",
        kind: AdapterKind::Direct {
            call: lookup_selection,
        },
    },
    AdapterEntry {
        module: "Plugins.Social.XReadGuards",
        function: "sdkValidate",
        kind: AdapterKind::Direct { call: sdk_validate },
    },
];

fn cache_delta(input: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_x_core::memory::UserMetadata;
    use noko_plugin_x_read::author_cache::{AuthorCache, AuthorCacheError};
    let number = |key: &str| {
        input[key]
            .as_str()
            .and_then(|s| s.parse::<usize>().ok())
            .ok_or_else(|| AdapterError::Decode(key.into()))
    };
    let rows = number("rows")?;
    let bytes = number("bytes")?;
    if number("maxRows")? != 10_000 || number("maxBytes")? != 800_000 || rows > 10_001 {
        return Err(AdapterError::Domain("cache fixture limits".into()));
    }
    let mut users = (0..rows)
        .map(|i| {
            UserMetadata::new((i + 1).to_string(), "u".into(), None)
                .map_err(|e| AdapterError::Rust(e.to_string()))
        })
        .collect::<Result<Vec<_>, _>>()?;
    let base = serde_json::to_vec(&users)
        .map_err(|e| AdapterError::Rust(e.to_string()))?
        .len();
    if bytes < base {
        return Err(AdapterError::Domain(
            "cache bytes below fixture minimum".into(),
        ));
    }
    let mut extra = bytes - base;
    for (i, user) in users.iter_mut().enumerate() {
        if extra < 10 {
            break;
        }
        let mut name_len = (extra - 10).min(512);
        let remainder = extra - 10 - name_len;
        if (1..10).contains(&remainder) {
            name_len -= 10 - remainder;
        }
        *user = UserMetadata::new((i + 1).to_string(), "u".into(), Some("x".repeat(name_len)))
            .map_err(|e| AdapterError::Rust(e.to_string()))?;
        extra -= 10 + name_len;
    }
    if extra != 0 {
        return Err(AdapterError::Domain(
            "unrepresentable cache fixture size".into(),
        ));
    }
    let temp = tempfile::tempdir().map_err(|e| AdapterError::Rust(e.to_string()))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(temp.path(), std::fs::Permissions::from_mode(0o700))
            .map_err(|e| AdapterError::Rust(e.to_string()))?;
    }
    let root = temp
        .path()
        .canonicalize()
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let cache = AuthorCache::open(&root).map_err(|e| AdapterError::Rust(e.to_string()))?;
    let now = "2026-10-23T00:00:00Z"
        .parse::<noko_clock::InstantUtc>()
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let result = cache.merge(&users, now);
    Ok(json!(!matches!(
        result,
        Err(AuthorCacheError::InvalidDelta)
    )))
}

fn cache_delta_relation(_: &Value, actual: &Value, expected: &Value) -> bool {
    actual == expected
}

fn digest_path(input: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_x_core::env::EnvMap;
    use noko_plugin_x_read::digest::state::{DigestStateContext, persist_state_checked};
    use tokio_util::sync::CancellationToken;

    let parts: Vec<String> = serde_json::from_value(input["parts"].clone())
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let filename = parts.last().map(String::as_str).unwrap_or("");
    let generated_name = filename
        .strip_prefix("state-")
        .and_then(|name| name.strip_suffix(".json"))
        .is_some_and(|digits| !digits.is_empty() && digits.bytes().all(|b| b.is_ascii_digit()));
    let shape = matches!(parts.as_slice(), [_])
        || matches!(parts.as_slice(), [link, _] if link == "link")
        || matches!(parts.as_slice(), [parent, _] if parent == "..")
        || matches!(parts.as_slice(), [parent, outside, _] if parent == ".." && outside == "outside");
    if input["allowRoot"] != false || !shape || !(filename == "state.json" || generated_name) {
        return Err(AdapterError::Domain(
            "unsupported digest path fixture".into(),
        ));
    }
    let temp = tempfile::tempdir().map_err(|e| AdapterError::Rust(e.to_string()))?;
    let base = temp
        .path()
        .canonicalize()
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let root = base.join("root");
    let outside = base.join("outside");
    std::fs::create_dir(&root).map_err(|e| AdapterError::Rust(e.to_string()))?;
    std::fs::create_dir(&outside).map_err(|e| AdapterError::Rust(e.to_string()))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::{PermissionsExt, symlink};
        std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700))
            .map_err(|e| AdapterError::Rust(e.to_string()))?;
        std::fs::set_permissions(&outside, std::fs::Permissions::from_mode(0o700))
            .map_err(|e| AdapterError::Rust(e.to_string()))?;
        symlink(&outside, root.join("link")).map_err(|e| AdapterError::Rust(e.to_string()))?;
    }
    #[cfg(not(unix))]
    return Err(AdapterError::Domain(
        "digest path fixture requires Unix".into(),
    ));
    let config = json!({});
    let workflow_input = json!({"accountUsername":"fixture", "stateFile":parts.join("/")});
    let env = EnvMap::new();
    let context = DigestStateContext {
        state_root: Some(&root),
        working_directory: None,
        artifact_directory: None,
        config: &config,
        workflow_input: &workflow_input,
        workflow_id: Some("fixture"),
        env: &env,
    };
    let payload = json!({"upstream":[{"output":{"payload":{"maxFetchedPostId":"123"}}}]});
    let accepted = persist_state_checked(
        &context,
        &payload,
        chrono::Utc::now(),
        &CancellationToken::new(),
        |_| true,
    )
    .is_ok();
    Ok(
        json!({"accepted":accepted,"outsideWritten":outside.join(filename).exists() || base.join(filename).exists()}),
    )
}

fn digest_path_relation(input: &Value, actual: &Value, expected: &Value) -> bool {
    let symlink = input["parts"][0] == "link";
    actual["outsideWritten"] == false
        && actual["accepted"] == (expected == &json!(true) && !symlink)
}

#[cfg(all(test, unix))]
mod tests {
    use super::{cache_delta, digest_path, digest_path_relation};
    use serde_json::json;

    #[test]
    fn lookup_hook_rejects_invalid_child() {
        use noko_tool_kit::graphql::ast::Field;
        let field = |name: &str, selection| Field {
            name: name.into(),
            alias: None,
            arguments: vec![],
            selection,
        };
        let valid = vec![field("posts", vec![field("id", vec![])])];
        let invalid = vec![field("posts", vec![field("notAField", vec![])])];
        assert!(noko_plugin_x_read::formal_hooks::validate_lookup_selection(&valid).is_ok());
        assert!(noko_plugin_x_read::formal_hooks::validate_lookup_selection(&invalid).is_err());
    }

    #[test]
    fn cache_delta_checks_row_and_byte_limits() {
        for (rows, bytes, expected) in [
            (0, 2, true),
            (10000, 288895, true),
            (10001, 288925, false),
            (2000, 799999, true),
            (2000, 800000, true),
            (2000, 800001, false),
        ] {
            let input = json!({"rows":rows.to_string(), "bytes":bytes.to_string(),
                "maxRows":"10000", "maxBytes":"800000"});
            assert_eq!(
                cache_delta(&input).expect("fixture executes"),
                json!(expected)
            );
        }
    }

    #[test]
    fn digest_paths_reject_parent_and_symlink_escapes() {
        for (parts, lexical) in [
            (vec!["state.json"], true),
            (vec!["..", "state.json"], false),
            (vec!["..", "outside", "state.json"], false),
            (vec!["link", "state.json"], true),
        ] {
            let input = json!({"parts":parts, "allowRoot":false});
            let actual = digest_path(&input).expect("fixture executes");
            assert!(digest_path_relation(&input, &actual, &json!(lexical)));
        }
    }
}

fn lookup_selection(input: &Value) -> Result<Value, AdapterError> {
    let fields: Vec<String> = serde_json::from_value(input["fields"].clone())
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    use noko_tool_kit::graphql::ast::Field;
    let fields = fields
        .into_iter()
        .map(|name| {
            let child = match name.as_str() {
                "posts" => "id",
                "pageInfo" => "resultCount",
                "lookupAvailability" => "postId",
                _ => "id",
            };
            Field {
                name,
                alias: None,
                arguments: Vec::new(),
                selection: vec![Field {
                    name: child.into(),
                    alias: None,
                    arguments: Vec::new(),
                    selection: Vec::new(),
                }],
            }
        })
        .collect::<Vec<_>>();
    Ok(json!(
        noko_plugin_x_read::formal_hooks::validate_lookup_selection(&fields).is_ok()
    ))
}

fn sdk_validate(input: &Value) -> Result<Value, AdapterError> {
    let flag = |name: &str| {
        input[name]
            .as_bool()
            .ok_or_else(|| AdapterError::Decode(format!("invalid {name}")))
    };
    let duration = |name: &str| {
        input[name]
            .as_str()
            .and_then(|value| value.parse::<u64>().ok())
            .map(std::time::Duration::from_millis)
            .ok_or_else(|| AdapterError::Decode(format!("invalid {name}")))
    };
    let mut config = serde_json::Map::new();
    if flag("operation")? {
        config.insert("operation".into(), json!("accountMe"));
    }
    if flag("template")? {
        config.insert("queryTemplate".into(), json!("query { accountMe { id } }"));
    }
    Ok(json!(
        noko_plugin_x_read::sdk_reader::validate(
            &Value::Object(config),
            duration("timeout")?,
            duration("remaining")?
        )
        .is_ok()
    ))
}
