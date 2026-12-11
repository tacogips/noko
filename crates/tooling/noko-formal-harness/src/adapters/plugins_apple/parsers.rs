use crate::adapter::{AdapterEntry, AdapterError, AdapterKind};
use serde_json::{Value, json};

pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: "Plugins.Apple.Parsers",
        function: "bplistDataWithinBytes",
        kind: AdapterKind::Direct {
            call: bplist_data_within_bytes,
        },
    },
    AdapterEntry {
        module: "Plugins.Apple.Parsers",
        function: "mimeMultipartBody",
        kind: AdapterKind::Direct {
            call: mime_multipart_body,
        },
    },
    AdapterEntry {
        module: "Plugins.Apple.Parsers",
        function: "filesystemPathText",
        kind: AdapterKind::Direct {
            call: filesystem_path,
        },
    },
    AdapterEntry {
        module: "Plugins.Apple.Parsers",
        function: "mimeAdjacentWords",
        kind: AdapterKind::Direct {
            call: mime_encoded_words,
        },
    },
    AdapterEntry {
        module: "Plugins.Apple.Parsers",
        function: "mimeBody",
        kind: AdapterKind::Direct { call: mime_body },
    },
    AdapterEntry {
        module: "Plugins.Apple.Parsers",
        function: "keyAccepts",
        kind: AdapterKind::Direct { call: key_accepts },
    },
    AdapterEntry {
        module: "Plugins.Apple.Parsers",
        function: "percentDecodeAscii",
        kind: AdapterKind::Direct {
            call: percent_decode_ascii,
        },
    },
    AdapterEntry {
        module: "Plugins.Apple.Parsers",
        function: "aliasesCompatible",
        kind: AdapterKind::Direct {
            call: aliases_compatible,
        },
    },
    AdapterEntry {
        module: "Plugins.Apple.Parsers",
        function: "defaultConfigPathText",
        kind: AdapterKind::Direct {
            call: default_config_path,
        },
    },
    AdapterEntry {
        module: "Plugins.Apple.Parsers",
        function: "defaultCachePathText",
        kind: AdapterKind::Direct {
            call: default_cache_path,
        },
    },
];

fn bplist_data_within_bytes(input: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(input, &["byteCount", "budget"])
        .map_err(|error| AdapterError::Decode(error.to_string()))?;
    let count = input["byteCount"]
        .as_u64()
        .filter(|n| *n <= 14)
        .ok_or_else(|| AdapterError::Domain("byteCount must be between 0 and 14".into()))?
        as u8;
    let budget = usize::try_from(
        input["budget"]
            .as_u64()
            .ok_or_else(|| AdapterError::Decode("budget".into()))?,
    )
    .map_err(|_| AdapterError::Domain("budget".into()))?;
    let mut bytes = b"bplist00".to_vec();
    bytes.push(0x40 | count);
    bytes.extend(std::iter::repeat_n(0x61, usize::from(count)));
    let table = bytes.len() as u64;
    bytes.push(8);
    bytes.extend([0; 6]);
    bytes.extend([1, 1]);
    bytes.extend(1_u64.to_be_bytes());
    bytes.extend(0_u64.to_be_bytes());
    bytes.extend(table.to_be_bytes());
    Ok(json!(
        noko_plugin_apple_notifications::bplist::decode_with_byte_budget(&bytes, budget).is_ok()
    ))
}

fn mime_multipart_body(input: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(input, &["body"])
        .map_err(|error| AdapterError::Decode(error.to_string()))?;
    let body = input["body"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("body".into()))?;
    if !body
        .bytes()
        .all(|b| b.is_ascii_alphabetic() || matches!(b, b'\r' | b'\n'))
    {
        return Err(AdapterError::Domain(
            "multipart body must contain ASCII letters or line breaks".into(),
        ));
    }
    let source = format!(
        "Content-Type: multipart/mixed; boundary=b\r\n\r\n--b\r\nX: y\r\n\r\n{body}\r\n--b--"
    );
    let message = noko_plugin_apple_mail::parse_mime(source.as_bytes())
        .map_err(|error| AdapterError::Rust(format!("{error:?}")))?;
    let part = message
        .parts
        .first()
        .ok_or_else(|| AdapterError::Rust("missing MIME part".into()))?;
    let text =
        std::str::from_utf8(&part.body).map_err(|error| AdapterError::Rust(error.to_string()))?;
    Ok(json!(text))
}

fn filesystem_path(input: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(input, &["darwin", "path"])
        .map_err(|error| AdapterError::Decode(error.to_string()))?;
    let darwin = input["darwin"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("darwin".into()))?;
    let path = input["path"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("path".into()))?;
    if darwin != cfg!(target_os = "macos")
        && (path == "/tmp"
            || path.starts_with("/tmp/")
            || path == "/var"
            || path.starts_with("/var/"))
    {
        return Err(AdapterError::Domain(
            "filesystem path platform differs from host".into(),
        ));
    }
    let translated =
        noko_plugin_apple_filestore::formal_hooks::filesystem_path(std::path::Path::new(path));
    Ok(json!(translated.to_string_lossy()))
}

fn aliases_compatible(input: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(input, &["primary", "legacy"])
        .map_err(|error| AdapterError::Decode(error.to_string()))?;
    let mut env = std::collections::BTreeMap::new();
    for (field, name) in [("primary", "primary"), ("legacy", "legacy")] {
        match &input[field] {
            Value::Null => {}
            Value::String(value) => {
                env.insert(name.to_owned(), value.clone());
            }
            _ => return Err(AdapterError::Decode(field.into())),
        }
    }
    let compatible = noko_plugin_apple_config::env_value(&env, "primary", "legacy").is_ok();
    // Exercise the real resolver alias names as well as the generic env helper.
    // Both resolvers must reject the same conflicting pair before using HOME.
    type PathResolver = fn(
        &std::collections::BTreeMap<String, String>,
    ) -> Result<std::path::PathBuf, noko_plugin_apple_core::AppleError>;
    for (primary, legacy, resolve) in [
        (
            "NOKO_APPLE_CONFIG",
            "APPLE_GATEWAY_CONFIG",
            noko_plugin_apple_config::config_path as PathResolver,
        ),
        (
            "NOKO_APPLE_CACHE_DIR",
            "APPLE_GATEWAY_CACHE_DIR",
            noko_plugin_apple_config::cache_path as PathResolver,
        ),
    ] {
        let mut actual_env =
            std::collections::BTreeMap::from([("HOME".into(), "/home/user".into())]);
        for (field, name) in [("primary", primary), ("legacy", legacy)] {
            if let Some(value) = env.get(field) {
                actual_env.insert(name.into(), value.clone());
            }
        }
        if resolve(&actual_env).is_ok() != compatible {
            return Err(AdapterError::Rust(format!(
                "{primary} alias resolution differs from env_value"
            )));
        }
    }
    Ok(json!(compatible))
}

fn default_config_path(input: &Value) -> Result<Value, AdapterError> {
    default_path(input, noko_plugin_apple_config::config_path)
}
fn default_cache_path(input: &Value) -> Result<Value, AdapterError> {
    default_path(input, noko_plugin_apple_config::cache_path)
}
fn default_path(
    input: &Value,
    path: fn(
        &std::collections::BTreeMap<String, String>,
    ) -> Result<std::path::PathBuf, noko_plugin_apple_core::AppleError>,
) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(input, &["home"])
        .map_err(|error| AdapterError::Decode(error.to_string()))?;
    let home = input["home"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("home".into()))?;
    let env = std::collections::BTreeMap::from([("HOME".into(), home.into())]);
    let result = path(&env).map_err(|error| AdapterError::Rust(format!("{error:?}")))?;
    Ok(json!(result.to_string_lossy()))
}

fn percent_decode_ascii(input: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(input, &["source"])
        .map_err(|error| AdapterError::Decode(error.to_string()))?;
    let source = input["source"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("source".into()))?;
    if !source.is_ascii() {
        return Ok(Value::Null);
    }
    let bytes = source.as_bytes();
    let mut index = 0;
    while index < bytes.len() {
        if bytes[index] == b'%' && index + 2 < bytes.len() {
            let digits = &source[index + 1..index + 3];
            if let Ok(byte) = u8::from_str_radix(digits, 16) {
                if !byte.is_ascii() {
                    return Ok(Value::Null);
                }
                index += 3;
                continue;
            }
        }
        index += 1;
    }
    Ok(json!(noko_plugin_apple_mail::formal_hooks::percent_decode(
        source
    )))
}

fn key_accepts(input: &Value) -> Result<Value, AdapterError> {
    use noko_plugin_apple_filestore::{DownloadKey, HmacKeyCodec, KeyCodec};
    crate::canon::exact_keys(input, &["now", "expiry", "macOk", "formatOk"])
        .map_err(|error| AdapterError::Decode(error.to_string()))?;
    let now = crate::canon::decode_i64(&input["now"])
        .map_err(|error| AdapterError::Decode(error.to_string()))?;
    let expiry = crate::canon::decode_i64(&input["expiry"])
        .map_err(|error| AdapterError::Decode(error.to_string()))?;
    let mac_ok = input["macOk"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("macOk".into()))?;
    let format_ok = input["formatOk"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("formatOk".into()))?;
    let codec =
        HmacKeyCodec::new(&[1; 32]).map_err(|error| AdapterError::Rust(format!("{error:?}")))?;
    let signer = HmacKeyCodec::new(&[if mac_ok { 1 } else { 2 }; 32])
        .map_err(|error| AdapterError::Rust(format!("{error:?}")))?;
    let key = DownloadKey {
        domain: "mail".into(),
        item_id: "item".into(),
        filename: "attachment".into(),
        expires_at: expiry,
    };
    let token = if format_ok {
        signer
            .sign(&key)
            .map_err(|error| AdapterError::Rust(format!("{error:?}")))?
    } else {
        "invalid-format".into()
    };
    // Changing the scope while retaining a valid signature must invalidate a key.
    // Use a future expiry so this checks authentication rather than expiry.
    let scope_key = DownloadKey {
        domain: "mail".into(),
        item_id: "item".into(),
        filename: "attachment".into(),
        expires_at: i64::MAX,
    };
    let original = codec
        .sign(&scope_key)
        .map_err(|error| AdapterError::Rust(format!("{error:?}")))?;
    let changed = codec
        .sign(&DownloadKey {
            domain: "other".into(),
            ..scope_key
        })
        .map_err(|error| AdapterError::Rust(format!("{error:?}")))?;
    let (payload, _) = changed
        .split_once('.')
        .ok_or_else(|| AdapterError::Rust("signed key missing separator".into()))?;
    let (_, tag) = original
        .split_once('.')
        .ok_or_else(|| AdapterError::Rust("signed key missing separator".into()))?;
    if codec.verify(&format!("{payload}.{tag}"), 0).is_ok() {
        return Err(AdapterError::Rust("tampered key scope accepted".into()));
    }
    Ok(json!(codec.verify(&token, now).is_ok()))
}

fn mime_body(input: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(input, &["source"])
        .map_err(|error| AdapterError::Decode(error.to_string()))?;
    let source = input["source"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("source".into()))?;
    if !source.is_ascii() || source.to_ascii_lowercase().contains("content-") {
        return Err(AdapterError::Domain(
            "plain ASCII MIME without content headers".into(),
        ));
    }
    let part = noko_plugin_apple_mail::parse_mime(source.as_bytes())
        .map_err(|error| AdapterError::Rust(format!("{error:?}")))?;
    Ok(json!(
        String::from_utf8(part.body).map_err(|error| AdapterError::Rust(error.to_string()))?
    ))
}

fn mime_encoded_words(input: &Value) -> Result<Value, AdapterError> {
    crate::canon::exact_keys(input, &["first", "second", "unknownCharset"])
        .map_err(|error| AdapterError::Decode(error.to_string()))?;
    let first = input["first"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("first".into()))?;
    let second = input["second"]
        .as_str()
        .ok_or_else(|| AdapterError::Decode("second".into()))?;
    let unknown = input["unknownCharset"]
        .as_bool()
        .ok_or_else(|| AdapterError::Decode("unknownCharset".into()))?;
    if first.is_empty()
        || second.is_empty()
        || !first
            .bytes()
            .chain(second.bytes())
            .all(|b| b.is_ascii_alphabetic() || matches!(b, b'\r' | b'\n' | b':'))
    {
        return Err(AdapterError::Domain(
            "nonempty ASCII words or encoded header control characters".into(),
        ));
    }
    let charset = if unknown { "unknown" } else { "utf-8" };
    let encode = |word: &str| {
        word.replace('\r', "=0D")
            .replace('\n', "=0A")
            .replace(':', "=3A")
    };
    let source = format!(
        "Subject: =?{charset}?Q?{}?= =?utf-8?Q?{}?=\r\n\r\n",
        encode(first),
        encode(second)
    );
    let part = noko_plugin_apple_mail::parse_mime(source.as_bytes())
        .map_err(|error| AdapterError::Rust(format!("{error:?}")))?;
    Ok(json!({"subject": part.headers.get("subject"), "charsetFallback": part.charset_fallback}))
}

#[cfg(test)]
mod filesystem_path_tests {
    #[test]
    fn translates_platform_paths_without_hiding_traversal() {
        use std::path::Path;
        let actual =
            noko_plugin_apple_filestore::formal_hooks::filesystem_path(Path::new("/tmp/../escape"));
        let expected = if cfg!(target_os = "macos") {
            "/private/tmp/../escape"
        } else {
            "/tmp/../escape"
        };
        assert_eq!(actual, Path::new(expected));
    }
}
