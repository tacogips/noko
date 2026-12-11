use crate::adapter::{AdapterEntry, AdapterError, AdapterKind, Exemption};
use noko_fsafe::{FileInfo, FileKind, FsafeError, Identity, OwnerCheck};
use serde_json::{Value, json};

pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: "Foundation.Fsafe",
        function: "checkOwnerPolicy",
        kind: AdapterKind::Direct { call: owner },
    },
    AdapterEntry {
        module: "Foundation.Fsafe",
        function: "cleanStep",
        kind: AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "clean",
        }),
    },
    AdapterEntry {
        module: "Foundation.Fsafe",
        function: "cleanComps",
        kind: AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "clean",
        }),
    },
    AdapterEntry {
        module: "Foundation.Fsafe",
        function: "slash",
        kind: AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "validRel",
        }),
    },
    AdapterEntry {
        module: "Foundation.Fsafe",
        function: "dot",
        kind: AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "validRel",
        }),
    },
    AdapterEntry {
        module: "Foundation.Fsafe",
        function: "nul",
        kind: AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "validRel",
        }),
    },
    AdapterEntry {
        module: "Foundation.Fsafe",
        function: "dotC",
        kind: AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "validRel",
        }),
    },
    AdapterEntry {
        module: "Foundation.Fsafe",
        function: "dotdot",
        kind: AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "validRel",
        }),
    },
    AdapterEntry {
        module: "Foundation.Fsafe",
        function: "join",
        kind: AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "clean",
        }),
    },
    AdapterEntry {
        module: "Foundation.Fsafe",
        function: "resolve",
        kind: AdapterKind::Relational {
            call: resolve,
            relation: resolve_relation,
            why: "UTF-8 slash-free components represent an absolute lexical path, independent of the current directory",
        },
    },
    AdapterEntry {
        module: "Foundation.Fsafe",
        function: "resolveStep",
        kind: AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "resolve",
        }),
    },
    AdapterEntry {
        module: "Foundation.Fsafe",
        function: "trimRoot",
        kind: AdapterKind::Direct { call: trim_root },
    },
    AdapterEntry {
        module: "Foundation.Fsafe",
        function: "validComponent",
        kind: AdapterKind::Direct { call: component },
    },
    AdapterEntry {
        module: "Foundation.Fsafe",
        function: "rooted",
        kind: AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "validRel",
        }),
    },
    AdapterEntry {
        module: "Foundation.Fsafe",
        function: "validRel",
        kind: AdapterKind::Direct { call: valid_rel },
    },
    AdapterEntry {
        module: "Foundation.Fsafe",
        function: "hasParentComponent",
        kind: AdapterKind::Direct { call: parent },
    },
    AdapterEntry {
        module: "Foundation.Fsafe",
        function: "split",
        kind: AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "validRel",
        }),
    },
    AdapterEntry {
        module: "Foundation.Fsafe",
        function: "trimSlashes",
        kind: AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "trimRoot",
        }),
    },
    AdapterEntry {
        module: "Foundation.Fsafe",
        function: "absComponents",
        kind: AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "trimRoot",
        }),
    },
    AdapterEntry {
        module: "Foundation.Fsafe",
        function: "clean",
        kind: AdapterKind::Direct { call: clean },
    },
    AdapterEntry {
        module: "Foundation.Fsafe",
        function: "rootWithSlash",
        kind: AdapterKind::Exempt(Exemption::ModelHelper {
            covered_by: "trimRoot",
        }),
    },
    AdapterEntry {
        module: "Foundation.Fsafe",
        function: "splitRel",
        kind: AdapterKind::Direct { call: split_rel },
    },
    AdapterEntry {
        module: "Foundation.Fsafe",
        function: "splitLeaf",
        kind: AdapterKind::Direct { call: split_leaf },
    },
];

// Lean paths are byte lists; the adapter domain is their UTF-8 subset, represented by Rust strings.
fn decode_path(v: &Value) -> Result<String, AdapterError> {
    let values = v
        .as_array()
        .ok_or_else(|| AdapterError::Decode("path array".into()))?;
    let bytes = values
        .iter()
        .map(|v| {
            crate::canon::decode_u64(v)
                .ok()
                .and_then(|n| u8::try_from(n).ok())
                .ok_or_else(|| AdapterError::Decode("byte".into()))
        })
        .collect::<Result<Vec<_>, _>>()?;
    String::from_utf8(bytes).map_err(|_| AdapterError::Domain("path must be UTF-8".into()))
}
fn field_path(args: &Value, key: &str) -> Result<String, AdapterError> {
    decode_path(
        args.get(key)
            .ok_or_else(|| AdapterError::Decode(key.into()))?,
    )
}
fn encoded(s: &str) -> Value {
    json!(s.as_bytes().iter().map(u8::to_string).collect::<Vec<_>>())
}
fn component(args: &Value) -> Result<Value, AdapterError> {
    Ok(json!(noko_fsafe::valid_component(
        field_path(args, "path")?.as_bytes()
    )))
}
fn valid_rel(args: &Value) -> Result<Value, AdapterError> {
    Ok(json!(noko_fsafe::valid_rel(&field_path(args, "path")?)))
}
fn parent(args: &Value) -> Result<Value, AdapterError> {
    Ok(json!(noko_fsafe::has_parent_component(&field_path(
        args, "path"
    )?)))
}
fn clean(args: &Value) -> Result<Value, AdapterError> {
    Ok(encoded(&noko_fsafe::clean_lexical(&field_path(
        args, "path",
    )?)))
}
fn trim_root(args: &Value) -> Result<Value, AdapterError> {
    Ok(
        noko_fsafe::trim_root(&field_path(args, "a")?, &field_path(args, "b")?)
            .map_or(Value::Null, |s| encoded(&s)),
    )
}
fn split_rel(args: &Value) -> Result<Value, AdapterError> {
    Ok(
        noko_fsafe::split_rel(&field_path(args, "path")?).map_or(Value::Null, |parts| {
            json!(parts.iter().map(|s| encoded(s)).collect::<Vec<_>>())
        }),
    )
}
fn split_leaf(args: &Value) -> Result<Value, AdapterError> {
    Ok(noko_fsafe::split_leaf(&field_path(args, "path")?)
        .map_or(Value::Null, |(a, b)| json!([encoded(&a), encoded(&b)])))
}
fn resolve(args: &Value) -> Result<Value, AdapterError> {
    let parts = |key: &str| -> Result<Vec<String>, AdapterError> {
        args.get(key)
            .and_then(Value::as_array)
            .ok_or_else(|| AdapterError::Decode(key.into()))?
            .iter()
            .map(decode_path)
            .collect()
    };
    let a = parts("a")?;
    let b = parts("b")?;
    if a.iter().any(|c| !noko_fsafe::valid_component(c.as_bytes()))
        || b.iter().any(|c| c.contains('/') || c.contains('\0'))
    {
        return Err(AdapterError::Domain("absolute lexical components".into()));
    }
    let input = format!(
        "/{}",
        a.iter().chain(&b).cloned().collect::<Vec<_>>().join("/")
    );
    let result = noko_fsafe::standardize_path(std::path::Path::new(&input))
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    let text = result
        .to_str()
        .ok_or_else(|| AdapterError::Domain("UTF-8 result".into()))?;
    Ok(json!(
        text.trim_matches('/')
            .split('/')
            .filter(|s| !s.is_empty())
            .map(encoded)
            .collect::<Vec<_>>()
    ))
}
fn resolve_relation(_: &Value, actual: &Value, expected: &Value) -> bool {
    actual == expected
}
fn natural(v: &Value, key: &str) -> Result<u64, AdapterError> {
    crate::canon::decode_u64(v.get(key).ok_or_else(|| AdapterError::Decode(key.into()))?)
        .map_err(|_| AdapterError::Decode(key.into()))
}
fn flag(v: &Value, key: &str) -> Result<bool, AdapterError> {
    v.get(key)
        .and_then(Value::as_bool)
        .ok_or_else(|| AdapterError::Decode(key.into()))
}
fn u32_field(v: &Value, key: &str) -> Result<u32, AdapterError> {
    u32::try_from(natural(v, key)?).map_err(|_| AdapterError::Domain(key.into()))
}
fn owner(args: &Value) -> Result<Value, AdapterError> {
    let i = args
        .get("info")
        .ok_or_else(|| AdapterError::Decode("info".into()))?;
    let c = args
        .get("check")
        .ok_or_else(|| AdapterError::Decode("check".into()))?;
    let kind = match i.get("kind").and_then(Value::as_str) {
        Some("regular") => FileKind::Regular,
        Some("directory") => FileKind::Directory,
        Some("symlink") => FileKind::Symlink,
        Some("special") => FileKind::Special,
        _ => return Err(AdapterError::Decode("kind".into())),
    };
    let info = FileInfo {
        kind,
        size: 0,
        mode: u32_field(i, "mode")?,
        uid: u32_field(i, "uid")?,
        nlink: natural(i, "nlink")?,
        identity: Identity { dev: 0, ino: 0 },
    };
    let allowed_perm = match c.get("allowedPerm") {
        Some(Value::Null) => None,
        Some(_) => Some(u32_field(c, "allowedPerm")?),
        None => return Err(AdapterError::Decode("allowedPerm".into())),
    };
    let check = OwnerCheck {
        want_dir: flag(c, "wantDir")?,
        require_single_link: flag(c, "requireSingleLink")?,
        allowed_perm,
    };
    let error = match noko_fsafe::check_owner_policy(&info, &check, u32_field(args, "euid")?) {
        Ok(()) => return Ok(json!({"ok":null})),
        Err(FsafeError::Symlink) => "symlink",
        Err(FsafeError::NotDirectory | FsafeError::NotRegular | FsafeError::SpecialFile) => {
            "wrongKind"
        }
        Err(FsafeError::NotOwner) => "notOwner",
        Err(FsafeError::PermissiveMode) => "permissiveMode",
        Err(FsafeError::HardLinked) => "hardLinked",
        Err(e) => return Err(AdapterError::Rust(e.to_string())),
    };
    Ok(json!({"error":error}))
}
