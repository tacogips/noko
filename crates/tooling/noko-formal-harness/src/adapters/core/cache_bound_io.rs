use crate::adapter::{AdapterEntry, AdapterError, AdapterKind, Exemption};
use serde_json::{Value, json};
macro_rules! hook {
    ($function:literal, $item:literal, $why:literal) => {
        AdapterEntry {
            module: "Core.CacheBoundIO",
            function: $function,
            kind: AdapterKind::Exempt(Exemption::NeedsHook {
                crate_name: "noko-memory",
                item: $item,
                why: $why,
            }),
        }
    };
}
pub const ENTRIES: &[AdapterEntry] = &[
    hook!(
        "release",
        "noko_memory::cache::bound_vfs::Reservation::drop",
        "noko_memory::cache::bound_vfs::Reservation::drop mutates a process-global reservation map tied to inode identity and live VFS handles; a model-controlled release requires separating reservation state from runtime descriptor ownership."
    ),
    hook!(
        "openRole",
        "noko_memory::cache::bound_vfs::CacheVfsRuntime::open",
        "noko_memory::cache::bound_vfs::CacheVfsRuntime::open and checked_open verify and open live file descriptors and filesystem identities; a modeled interleaving requires refactoring admission to inject operations between inspection and open."
    ),
    AdapterEntry {
        module: "Core.CacheBoundIO",
        function: "publishSeed",
        kind: AdapterKind::Relational {
            call: publish,
            relation: published_file,
            why: "The exhaustive two-case CacheStore-observable subdomain has a committed seed and an absent or foreign destination, not all nine Lean states; the model stage is inferred from the observed file",
        },
    },
    hook!(
        "rollbackSeed",
        "noko_memory::cache::admission::seed::publish",
        "noko_memory::cache::admission::seed::publish creates and publishes a SQLite seed through filesystem operations, and SeedGuard holds the file and reservation. Modeling arbitrary failure points requires separating the state transition from filesystem operations and injecting failures."
    ),
];

fn publish(args: &Value) -> Result<Value, AdapterError> {
    let expected = json!({"state":{"stage":{"kind":"committed","fields":{}},"destination":{"kind":"absent","fields":{}}}});
    let foreign = json!({"state":{"stage":{"kind":"committed","fields":{}},"destination":{"kind":"foreign","fields":{}}}});
    if args != &expected && args != &foreign {
        return Err(AdapterError::Domain(
            "only fresh committed seed publication is observable through CacheStore".into(),
        ));
    }
    let scratch = tempfile::tempdir().map_err(|e| AdapterError::Rust(e.to_string()))?;
    let root = scratch
        .path()
        .canonicalize()
        .map_err(|e| AdapterError::Rust(e.to_string()))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700))
            .map_err(|e| AdapterError::Rust(e.to_string()))?;
    }
    let store = noko_memory::cache::CacheStore::new(&root);
    let entries = [noko_memory::cache::CachePut {
        key: "key".into(),
        fetched_at: "2023-11-14T22:13:20.000Z".into(),
        payload: json!({"value": 1}),
        protect_from_eviction: false,
    }];
    let path = root.join("formal.cache.sqlite");
    if args == &foreign {
        std::fs::write(&path, b"foreign").map_err(|e| AdapterError::Rust(e.to_string()))?;
        let rejected = store
            .put("formal", "scope", &entries, 1_700_000_000_000)
            .is_err();
        let unchanged =
            std::fs::read(&path).map_err(|e| AdapterError::Rust(e.to_string()))? == b"foreign";
        Ok(json!({"rejected":rejected,"unchanged":unchanged}))
    } else {
        store
            .put("formal", "scope", &entries, 1_700_000_000_000)
            .map_err(|e| AdapterError::Rust(e.to_string()))?;
        Ok(json!({"published":path.is_file()}))
    }
}
fn published_file(_: &Value, actual: &Value, expected: &Value) -> bool {
    (actual == &json!({"rejected":true,"unchanged":true})
        && expected
            == &json!({"stage":{"kind":"committed","fields":{}},"destination":{"kind":"foreign","fields":{}}}))
        || actual == &json!({"published":true})
            && expected
                == &json!({"stage":{"kind":"absent","fields":{}},"destination":{"kind":"published","fields":{}}})
}
