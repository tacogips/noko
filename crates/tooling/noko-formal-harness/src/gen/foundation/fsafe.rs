//! UTF-8 paths and bounded metadata for Foundation.Fsafe.
use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};

fn bytes(s: &str) -> Value {
    json!(s.as_bytes().iter().map(u8::to_string).collect::<Vec<_>>())
}
fn path(s: &str) -> Value {
    json!({"path":bytes(s)})
}
#[allow(clippy::too_many_arguments)]
fn owner(
    kind: &str,
    uid: u8,
    mode: u16,
    nlink: u8,
    want: bool,
    single: bool,
    perm: Option<u16>,
    euid: u8,
) -> Value {
    json!({"info":{"kind":kind,"uid":uid.to_string(),"mode":mode.to_string(),"nlink":nlink.to_string()},"check":{"wantDir":want,"requireSingleLink":single,"allowedPerm":perm.map(|p|p.to_string())},"euid":euid.to_string()})
}
fn path_strategy() -> BoxedStrategy<String> {
    proptest::collection::vec(
        prop::sample::select(vec!["a", "b", "/", ".", "\0", "é", "中"]),
        0..16,
    )
    .prop_map(|parts| parts.concat())
    .boxed()
}
pub fn boundaries(function: &str) -> Vec<Value> {
    match function {
        "validComponent" | "validRel" | "hasParentComponent" | "clean" | "splitRel"
        | "splitLeaf" => [
            "", ".", "..", "/", "a", "a/b", "a//b", "/a/../b", "a\0b", "é/中",
        ]
        .into_iter()
        .map(path)
        .collect(),
        "trimRoot" => ["", "/", "a", "a/b", "/a/b"]
            .into_iter()
            .flat_map(|a| {
                ["", "/", "a", "a/b"]
                    .into_iter()
                    .map(move |b| json!({"a":bytes(a),"b":bytes(b)}))
            })
            .collect(),
        "resolve" => vec![
            json!({"a":[],"b":[]}),
            json!({"a":[bytes("a")],"b":[bytes(".."),bytes("b")]}),
        ],
        "checkOwnerPolicy" => vec![
            owner("symlink", 1, 384, 1, false, true, None, 1),
            owner("regular", 1, 420, 1, false, true, None, 1),
            owner("regular", 1, 384, 2, false, true, None, 1),
            owner("special", 1, 384, 1, false, true, None, 1),
            owner("regular", 1, 384, 1, true, true, None, 1),
            owner("regular", 1, 384, 1, false, true, None, 2),
            owner("regular", 1, 384, 1, false, true, None, 1),
            owner("directory", 1, 493, 2, true, true, Some(493), 1),
            owner("regular", 1, 420, 1, false, true, Some(384), 1),
            owner("regular", 1, 420, 2, false, false, Some(420), 1),
        ],
        _ => vec![],
    }
}
pub fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    match function {
        "validComponent" | "validRel" | "hasParentComponent" | "clean" | "splitRel" | "splitLeaf" => Some(path_strategy().prop_map(|s| path(&s)).boxed()),
        "trimRoot" => Some((path_strategy(),path_strategy()).prop_map(|(a,b)| json!({"a":bytes(&a),"b":bytes(&b)})).boxed()),
        "resolve" => Some((proptest::collection::vec(prop::sample::select(vec!["a", "b", "é"]),0..5),proptest::collection::vec(prop::sample::select(vec!["", ".", "..", "a", "b", "é"]),0..8)).prop_map(|(a,b)| json!({"a":a.iter().map(|s| bytes(s)).collect::<Vec<_>>(),"b":b.iter().map(|s| bytes(s)).collect::<Vec<_>>() })).boxed()),
        "checkOwnerPolicy" => Some((0u8..10, any::<u8>(), any::<bool>(), any::<bool>(), any::<bool>(), any::<u16>()).prop_map(|(case, uid, want, single, some_perm, bits)| {
            let want = if case == 1 { false } else { want };
            let kind = match case { 0 => "symlink", 2 => "special", _ if want => "directory", _ => "regular" };
            let euid = if case == 3 { uid.wrapping_add(1) } else { uid };
            let mode = if some_perm { bits } else { (bits / 64) * 64 };
            let perm = some_perm.then_some(if case == 4 { mode.wrapping_add(1) } else { mode });
            let mode = if case == 4 && !some_perm { mode | 1 } else { mode };
            let nlink = if case == 1 { 2 } else { 1 };
            owner(kind, uid, mode, nlink, want, single || case == 1, perm, euid)
        }).boxed()),
        _ => None,
    }
}
pub fn exhaustive_domain_size(_: &str) -> Option<usize> {
    None
}
pub fn exhaustive_domain(_: &str) -> Option<Vec<Value>> {
    None
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Foundation.Fsafe",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
