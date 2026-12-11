use crate::adapter::{AdapterEntry, AdapterError, AdapterKind};
use serde_json::{Value, json};

pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: "Plugins.Apple.Automation",
        function: "notesScript",
        kind: AdapterKind::Direct { call: notes_script },
    },
    AdapterEntry {
        module: "Plugins.Apple.Automation",
        function: "notesCreateNote",
        kind: AdapterKind::Direct {
            call: notes_create_note,
        },
    },
    AdapterEntry {
        module: "Plugins.Apple.Automation",
        function: "clockEnabled",
        kind: AdapterKind::Direct {
            call: clock_enabled,
        },
    },
    AdapterEntry {
        module: "Plugins.Apple.Automation",
        function: "scriptLiteral",
        kind: AdapterKind::Direct {
            call: script_literal,
        },
    },
    AdapterEntry {
        module: "Plugins.Apple.Automation",
        function: "notesFolders",
        kind: AdapterKind::Direct {
            call: notes_folders,
        },
    },
    AdapterEntry {
        module: "Plugins.Apple.Automation",
        function: "helperCandidates",
        kind: AdapterKind::Direct {
            call: helper_candidates,
        },
    },
    AdapterEntry {
        module: "Plugins.Apple.Automation",
        function: "osaPreDispatch",
        kind: AdapterKind::Direct {
            call: osa_pre_dispatch,
        },
    },
    AdapterEntry {
        module: "Plugins.Apple.Automation",
        function: "frameWriteScript",
        kind: AdapterKind::Direct {
            call: frame_write_script,
        },
    },
    AdapterEntry {
        module: "Plugins.Apple.Automation",
        function: "permissionState",
        kind: AdapterKind::Direct {
            call: permission_state,
        },
    },
    AdapterEntry {
        module: "Plugins.Apple.Automation",
        function: "notifierVersionAccepted",
        kind: AdapterKind::Direct {
            call: notifier_version_accepted,
        },
    },
    AdapterEntry {
        module: "Plugins.Apple.Automation",
        function: "audioDirectoryPrivate",
        kind: AdapterKind::Direct {
            call: audio_directory_private,
        },
    },
    AdapterEntry {
        module: "Plugins.Apple.Automation",
        function: "listenerExistingBytes",
        kind: AdapterKind::Direct {
            call: listener_existing_bytes,
        },
    },
];
fn keys(v: &Value, fields: &[&str]) -> Result<(), AdapterError> {
    crate::canon::exact_keys(v, fields)
        .map(|_| ())
        .map_err(|e| AdapterError::Decode(e.to_string()))
}
fn osa_pre_dispatch(v: &Value) -> Result<Value, AdapterError> {
    keys(v, &["launchTransient", "signaled", "marker", "errorNumber"])?;
    if v["launchTransient"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("launchTransient".into()))?
    {
        return Err(AdapterError::Domain(
            "launch failure fixture unavailable".into(),
        ));
    }
    let signaled = v["signaled"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("signaled".into()))?;
    let marker = v["marker"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("marker".into()))?;
    let number = crate::canon::decode_i64(&v["errorNumber"])
        .map_err(|e| AdapterError::Decode(e.to_string()))?;
    let error = noko_plugin_apple_osa::OsaError::Failed {
        exit_code: 1,
        stdout: vec![],
        stderr: number.to_string().into_bytes(),
        signaled,
    };
    Ok(json!(
        noko_plugin_apple_osa::classify_osa_error(&error, marker)
            .0
            .definitely_not_dispatched
    ))
}
fn frame_write_script(v: &Value) -> Result<Value, AdapterError> {
    keys(v, &["script"])?;
    let s = v["script"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("script".into()))?;
    Ok(json!(noko_plugin_apple_osa::frame_write_script(s)))
}
fn permission_state(v: &Value) -> Result<Value, AdapterError> {
    keys(v, &["code"])?;
    let code =
        crate::canon::decode_i64(&v["code"]).map_err(|e| AdapterError::Decode(e.to_string()))?;
    use noko_plugin_apple_native::PermissionState;
    Ok(json!(
        match noko_plugin_apple_native::formal_hooks::code_state(code) {
            PermissionState::Granted => "granted",
            PermissionState::Denied => "denied",
            PermissionState::Undetermined => "undetermined",
            PermissionState::Unavailable => "unavailable",
        }
    ))
}
fn notifier_version_accepted(v: &Value) -> Result<Value, AdapterError> {
    keys(v, &["jsonValid", "version"])?;
    let valid = v["jsonValid"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("jsonValid".into()))?;
    let version = v["version"]
        .as_u64()
        .filter(|n| u32::try_from(*n).is_ok())
        .ok_or_else(|| AdapterError::Domain("version must fit u32".into()))?;
    let input = if valid {
        json!({"protocolVersion":version,"ok":true}).to_string()
    } else {
        "{".into()
    };
    Ok(json!(
        noko_plugin_apple_notifier_helper::decode_response(input.as_bytes()).is_ok()
    ))
}
fn listener_existing_bytes(v: &Value) -> Result<Value, AdapterError> {
    keys(v, &["events", "chunks"])?;
    let events = v["events"]
        .as_u64()
        .ok_or_else(|| AdapterError::Decode("events".into()))?;
    let chunks = v["chunks"]
        .as_array()
        .ok_or_else(|| AdapterError::Decode("chunks".into()))?;
    if events > 1_000_000_000_000 || chunks.len() > 32 {
        return Err(AdapterError::Domain("fixture too large".into()));
    }
    let dir = tempfile::tempdir().map_err(|e| AdapterError::Rust(e.to_string()))?;
    let chunks_dir = dir.path().join("phone-listener/chunks");
    std::fs::create_dir_all(&chunks_dir).map_err(|e| AdapterError::Rust(e.to_string()))?;
    let make = |path: &std::path::Path, size| -> Result<(), AdapterError> {
        std::fs::File::create(path)
            .and_then(|f| f.set_len(size))
            .map_err(|e| AdapterError::Rust(e.to_string()))
    };
    make(
        &dir.path().join("phone-listener/audio-input-events.jsonl"),
        events,
    )?;
    for (i, value) in chunks.iter().enumerate() {
        let size = value
            .as_u64()
            .filter(|n| *n <= 1_000_000_000_000)
            .ok_or_else(|| AdapterError::Domain("chunk too large".into()))?;
        make(&chunks_dir.join(i.to_string()), size)?;
    }
    Ok(json!(
        noko_plugin_apple_cli_full::formal_hooks::listener_existing_bytes(dir.path()).ok()
    ))
}

#[cfg(unix)]
fn audio_directory_private(v: &Value) -> Result<Value, AdapterError> {
    use std::os::unix::fs::{PermissionsExt, symlink};
    keys(v, &["symlinkFixture"])?;
    let linked = v["symlinkFixture"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("symlinkFixture".into()))?;
    let dir = tempfile::tempdir().map_err(|e| AdapterError::Rust(e.to_string()))?;
    let path = dir
        .path()
        .canonicalize()
        .map_err(|e| AdapterError::Rust(e.to_string()))?
        .join("phone-listener");
    if linked {
        let target = dir.path().join("link-target");
        std::fs::create_dir(&target).map_err(|e| AdapterError::Rust(e.to_string()))?;
        symlink(target, &path).map_err(|e| AdapterError::Rust(e.to_string()))?;
    }
    if let Err(error) = noko_plugin_apple_cli_full::formal_hooks::create_audio_dir(&path) {
        return if linked {
            Ok(json!(true))
        } else {
            Err(AdapterError::Rust(format!(
                "audio directory creation failed: {error:?}"
            )))
        };
    }
    let link_metadata =
        std::fs::symlink_metadata(&path).map_err(|e| AdapterError::Rust(e.to_string()))?;
    let metadata = std::fs::metadata(&path).map_err(|e| AdapterError::Rust(e.to_string()))?;
    Ok(json!(
        !link_metadata.file_type().is_symlink() && metadata.permissions().mode() & 0o777 == 0o700
    ))
}
#[cfg(not(unix))]
fn audio_directory_private(_: &Value) -> Result<Value, AdapterError> {
    Err(AdapterError::Domain(
        "audio privacy fixture requires Unix".into(),
    ))
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;

    #[test]
    fn literal_encoders_and_notes_builders_handle_hostile_strings() {
        for value in [
            "",
            "quote \" & do shell script",
            "slash \\ newline\n",
            "\u{2028}\u{2029}",
        ] {
            let notes_literal = noko_plugin_apple_notes::formal_hooks::literal(value);
            let clock_literal = noko_plugin_apple_clock::formal_hooks::literal(value).unwrap();
            assert_eq!(clock_literal, notes_literal);
            assert_eq!(
                serde_json::from_str::<String>(&notes_literal).unwrap(),
                value
            );
            let folders = noko_plugin_apple_notes::templates::folders(value);
            assert!(
                folders
                    .as_str()
                    .contains(&format!("app.accounts.byId({notes_literal})"))
            );
            let created = noko_plugin_apple_notes::templates::create_note(value, value, value);
            assert!(
                created
                    .as_str()
                    .contains(&format!("name: {notes_literal}, body: {notes_literal}"))
            );
            assert!(
                created
                    .as_str()
                    .contains(&format!("app.folders.byId({notes_literal})"))
            );
        }
    }

    #[test]
    fn negative_existing_bytes_are_rejected() {
        assert!(listener_existing_bytes(&json!({"events": -1, "chunks": []})).is_err());
    }

    #[test]
    fn audio_directory_policy_rejects_symlinks_and_creates_private_directories() {
        for linked in [false, true] {
            assert_eq!(
                audio_directory_private(&json!({"symlinkFixture": linked})),
                Ok(json!(true))
            );
        }
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn legacy_notifier_candidate_does_not_leak_in_observed_responses() {
        use noko_plugin_apple_notifications::{HelperTransport, NotifierTransport};
        use std::os::unix::fs::PermissionsExt;

        let dir = tempfile::tempdir().unwrap();
        let prefix = dir.path().join("prefix");
        let candidates =
            noko_plugin_apple_notifier_helper::helper_candidates(None, &prefix, dir.path());
        let legacy = candidates
            .iter()
            .find(|path| {
                path.file_name()
                    .is_some_and(|name| name == "AppleGatewayNotifier.app")
            })
            .unwrap();
        let executable = legacy.join("Contents/MacOS/NokoAppleNotifier");
        std::fs::create_dir_all(executable.parent().unwrap()).unwrap();
        std::fs::write(
            &executable,
            "#!/bin/sh\nprintf '%s' '{\"protocolVersion\":1,\"ok\":true}'\n",
        )
        .unwrap();
        std::fs::set_permissions(&executable, std::fs::Permissions::from_mode(0o700)).unwrap();
        let transport = HelperTransport::discover(None, &prefix, dir.path()).unwrap();
        let request = noko_plugin_apple_notifier_helper::Request {
            protocol_version: 1,
            operation: noko_plugin_apple_notifier_helper::Operation::List,
            arguments: serde_json::Map::new(),
        };
        let response = transport.call(&request).unwrap();
        let encoded = noko_plugin_apple_core::Encoder::new(false)
            .encode_ok(serde_json::to_value(response).unwrap())
            .unwrap();
        assert!(!encoded.to_ascii_lowercase().contains("gateway"));

        std::fs::write(&executable, "#!/bin/sh\nprintf '%s' invalid\n").unwrap();
        let error = transport.call(&request).unwrap_err();
        let encoded = noko_plugin_apple_core::Encoder::new(false)
            .encode_error(&error)
            .unwrap();
        assert!(!encoded.to_ascii_lowercase().contains("gateway"));
    }
}

fn helper_candidates(v: &Value) -> Result<Value, AdapterError> {
    keys(v, &[])?;
    let paths = noko_plugin_apple_notifier_helper::helper_candidates(
        None,
        std::path::Path::new("/prefix"),
        std::path::Path::new("/home"),
    );
    let names: Result<Vec<_>, _> = paths
        .iter()
        .map(|path| {
            path.file_name()
                .and_then(|s| s.to_str())
                .ok_or_else(|| AdapterError::Rust("invalid helper candidate".into()))
        })
        .collect();
    Ok(json!(names?))
}

fn script_literal(v: &Value) -> Result<Value, AdapterError> {
    keys(v, &["value"])?;
    let value = v["value"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("value".into()))?;
    let notes = noko_plugin_apple_notes::formal_hooks::literal(value);
    let clock = noko_plugin_apple_clock::formal_hooks::literal(value)
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    if notes != clock {
        return Err(AdapterError::Rust("literal hooks disagree".into()));
    }
    Ok(json!(notes))
}
fn notes_folders(v: &Value) -> Result<Value, AdapterError> {
    keys(v, &["value"])?;
    let value = v["value"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("value".into()))?;
    Ok(json!(
        noko_plugin_apple_notes::templates::folders(value).as_str()
    ))
}

fn clock_enabled(v: &Value) -> Result<Value, AdapterError> {
    keys(v, &["configured"])?;
    let configured = v["configured"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("configured".into()))?;
    let mut config = noko_plugin_apple_config::AppleConfig::default();
    config.domains.clock = configured;
    let runner = noko_plugin_apple_osa::SystemOsaRunner;
    let clock = noko_plugin_apple_clock::Clock::new(&config, &runner);
    Ok(json!(
        noko_plugin_apple_clock::formal_hooks::enabled(&clock).is_ok()
    ))
}

fn notes_create_note(v: &Value) -> Result<Value, AdapterError> {
    keys(v, &["folder", "name", "body"])?;
    let get = |key: &str| {
        v[key]
            .as_str()
            .ok_or_else(|| AdapterError::Decode(key.into()))
    };
    Ok(json!(
        noko_plugin_apple_notes::templates::create_note(get("folder")?, get("name")?, get("body")?)
            .as_str()
    ))
}

fn notes_script(v: &Value) -> Result<Value, AdapterError> {
    keys(v, &["operation", "a", "b", "c"])?;
    let get = |key: &str| {
        v[key]
            .as_str()
            .ok_or_else(|| AdapterError::Decode(key.into()))
    };
    let operation = get("operation")?;
    let (a, b, c) = (get("a")?, get("b")?, get("c")?);
    use noko_plugin_apple_notes::templates;
    let result = match operation {
        "accounts" => Some(templates::accounts().as_str().to_owned()),
        "folders" => Some(templates::folders(a).as_str().to_owned()),
        "hydrate_metadata" => Some(templates::hydrate_metadata(a).as_str().to_owned()),
        "note_get" => Some(templates::note_get(a).as_str().to_owned()),
        "body_search" => Some(templates::body_search(a).as_str().to_owned()),
        "attachment_export" => Some(templates::attachment_export(a, b).as_str().to_owned()),
        "create_folder" => Some(templates::create_folder(a, b).as_str().to_owned()),
        "replace_folder" => Some(templates::replace_folder(a, b).as_str().to_owned()),
        "move_folder" => Some(templates::move_folder(a, b).as_str().to_owned()),
        "delete_folder" => Some(templates::delete_folder(a).as_str().to_owned()),
        "create_note" => Some(templates::create_note(a, b, c).as_str().to_owned()),
        "replace_note" => Some(templates::replace_note(a, b).as_str().to_owned()),
        "move_note" => Some(templates::move_note(a, b).as_str().to_owned()),
        "delete_note" => Some(templates::delete_note(a).as_str().to_owned()),
        "add_attachment" => Some(templates::add_attachment(a, b).as_str().to_owned()),
        "delete_attachment" => Some(templates::delete_attachment(a).as_str().to_owned()),
        _ => None,
    };
    Ok(json!(result))
}
