//! Inputs for DB-backed workflow registry admission, ownership, and visibility (`Core.WorkflowRegistryDb`).
use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};

const HEX0: &str = "0000000000000000000000000000000000000000000000000000000000000000";
const HEX1: &str = "1111111111111111111111111111111111111111111111111111111111111111";

const COMPACT_DEMO: &str =
    r#"{"id":"demo","nodes":[{"id":"n","kind":"agent"}],"steps":[{"id":"s","nodeId":"n"}]}"#;
const COMPACT_ALPHA: &str =
    r#"{"id":"alpha","nodes":[{"id":"n","kind":"command"}],"steps":[{"id":"s","nodeId":"n"}]}"#;
const PRETTY_DEMO: &str = "{\n  \"id\": \"demo\",\n  \"nodes\": [{\"id\": \"n\", \"kind\": \"agent\"}],\n  \"steps\": [{\"id\": \"s\", \"nodeId\": \"n\"}]\n}";
const SPACES_PAYLOAD: &str = r#"{"n":{"description":"hello   world","id":"n"}}"#;
const UNKNOWN_NODE_PAYLOAD: &str = r#"{"unknown":{"description":"oops"}}"#;
const PROVIDER_PAYLOAD: &str = r#"{"n":{"provider":"unsupported"}}"#;

fn user_owner() -> Value {
    json!({"kind": "user"})
}

fn pkg_owner(scope: &str, store_root: &str, package: &str) -> Value {
    json!({
        "kind": "package",
        "scope": scope,
        "storeRoot": store_root,
        "package": package,
    })
}

fn make_row(id: &str, owner: Value, active: bool, revision: &str) -> Value {
    json!({
        "id": id,
        "definitionJson": COMPACT_DEMO,
        "payloadsJson": "{}",
        "digest": HEX0,
        "owner": owner,
        "active": active,
        "revision": revision,
    })
}

fn wf_id_strategy() -> BoxedStrategy<String> {
    prop_oneof![
        Just("demo".into()),
        Just("alpha-1_2.3".into()),
        Just("".into()),
        Just("a..b".into()),
        Just("a\0b".into()),
        Just("-leading".into()),
        Just("bad/slash".into()),
        "[a-zA-Z0-9][a-zA-Z0-9_-]{0,16}",
        "[a-z]{1,5}\\.\\.[a-z]{1,5}",
    ]
    .boxed()
}

fn digest_strategy() -> BoxedStrategy<String> {
    prop_oneof![
        Just(HEX0.into()),
        Just(HEX1.into()),
        Just("bad".into()),
        Just("A".repeat(64)),
        "[0-9a-f]{64}",
        "[0-9a-fA-Z]{1,32}",
    ]
    .boxed()
}

fn compact_json_strategy() -> BoxedStrategy<String> {
    prop_oneof![
        Just(COMPACT_DEMO.into()),
        Just(COMPACT_ALPHA.into()),
        Just(PRETTY_DEMO.into()),
        Just("x".into()),
        Just("{bad}".into()),
        Just(SPACES_PAYLOAD.into()),
        "[a-z]{1,10}".prop_map(|v| format!(r#"{{"msg":"hello   {v}"}}"#)),
        "[a-z]{1,10}".prop_map(|v| format!(r#"{{ "msg": "hello   {v}" }}"#)),
        "[a-z]{1,10}".prop_map(|v| format!(r#"{{"a":"{v}","b":true}}"#)),
    ]
    .boxed()
}

fn raw_def_strategy() -> BoxedStrategy<String> {
    prop_oneof![
        Just(COMPACT_DEMO.into()),
        Just(COMPACT_ALPHA.into()),
        Just(PRETTY_DEMO.into()),
        Just("x".into()),
        Just("{bad}".into()),
        Just(r#"{"id":"a\u0000b","nodes":[{"id":"n","kind":"agent"}],"steps":[{"id":"s","nodeId":"n"}]}"#.into()),
        "[a-z][a-z0-9_-]{1,8}".prop_map(|id| {
            format!(
                r#"{{"id":"{id}","nodes":[{{"id":"n","kind":"agent"}}],"steps":[{{"id":"s","nodeId":"n"}}]}}"#
            )
        }),
    ]
    .boxed()
}

fn raw_payloads_strategy() -> BoxedStrategy<String> {
    prop_oneof![
        Just("{}".into()),
        Just(SPACES_PAYLOAD.into()),
        Just(UNKNOWN_NODE_PAYLOAD.into()),
        Just(PROVIDER_PAYLOAD.into()),
        Just("{bad}".into()),
        Just("[]".into()),
        "[a-z]{1,8}".prop_map(|v| format!(r#"{{"n":{{"description":"hello   {v}","id":"n"}}}}"#)),
    ]
    .boxed()
}

fn scope_strategy() -> BoxedStrategy<&'static str> {
    prop_oneof![Just("user"), Just("project")].boxed()
}

fn store_root_strategy() -> BoxedStrategy<String> {
    prop_oneof![
        Just("/proj/a".into()),
        Just("/proj/b".into()),
        Just("/user/store".into()),
        Just("relative".into()),
        Just("/proj/../escape".into()),
        "/proj/[a-z]{1,8}",
    ]
    .boxed()
}

fn owner_strategy() -> BoxedStrategy<Value> {
    prop_oneof![
        Just(user_owner()),
        (
            scope_strategy(),
            store_root_strategy(),
            prop_oneof![
                Just("demo".into()),
                Just("other".into()),
                Just("".into()),
                "[a-z]{2,8}"
            ]
        )
            .prop_map(|(s, r, p)| pkg_owner(s, &r, &p)),
    ]
    .boxed()
}

fn row_strategy() -> BoxedStrategy<Value> {
    (
        prop_oneof![Just("demo"), Just("alpha"), Just("a"), Just("b")],
        owner_strategy(),
        any::<bool>(),
        prop_oneof![Just("1"), Just("2")],
    )
        .prop_map(|(id, owner, active, rev)| make_row(id, owner, active, rev))
        .boxed()
}

fn db_strategy() -> BoxedStrategy<Value> {
    prop::collection::vec(row_strategy(), 0..4)
        .prop_map(Value::Array)
        .boxed()
}

pub fn boundaries(f: &str) -> Vec<Value> {
    let row_proj_a = make_row("a", pkg_owner("project", "/proj/a", "demo"), true, "1");
    let row_proj_b = make_row("b", pkg_owner("project", "/proj/b", "demo"), true, "1");
    let row_user = make_row("demo", user_owner(), true, "1");
    let row_pkg_demo = make_row("demo", pkg_owner("user", "/user/store", "demo"), true, "1");

    match f {
        "validWorkflowId" => [
            "demo",
            "good-name_1.0",
            "a..b",
            "a\0b", // Contract case 6: embedded-NUL workflow ID
            "",
            "-bad",
            "bad/id",
        ]
        .iter()
        .map(|id| json!({"id": id}))
        .collect(),
        "isHex64" => [HEX0, HEX1, "bad", &"A".repeat(64), &"0".repeat(63)]
            .iter()
            .map(|d| json!({"digest": d}))
            .collect(),
        "isCompactJson" => [
            // Contract case 1: malformed compact-looking text
            "x",
            "{bad}",
            // Contract case 2: pretty-printed valid JSON rejected by isCompactJson
            PRETTY_DEMO,
            // Contract case 3: inner string spaces preserved verbatim in compact JSON
            r#"{"msg":"hello   world"}"#,
            r#"{ "msg": "hello   world" }"#,
            COMPACT_DEMO,
            "{}",
        ]
        .iter()
        .map(|raw| json!({"raw": raw}))
        .collect(),
        "admitWorkflow" => vec![
            // Contract case 1: malformed text
            json!({"rawDef": "x", "rawPayloads": "{}", "digest": HEX0}),
            json!({"rawDef": "{bad}", "rawPayloads": "{}", "digest": HEX0}),
            // Contract case 2: valid pretty-printed JSON admitted & compacted
            json!({"rawDef": PRETTY_DEMO, "rawPayloads": "{}", "digest": HEX0}),
            // Contract case 3: inner string spaces preserved verbatim
            json!({"rawDef": COMPACT_DEMO, "rawPayloads": SPACES_PAYLOAD, "digest": HEX0}),
            // Contract case 4: unknown node ID in payloads rejected
            json!({"rawDef": COMPACT_DEMO, "rawPayloads": UNKNOWN_NODE_PAYLOAD, "digest": HEX0}),
            // Contract case 5: unsupported "provider" field rejected
            json!({"rawDef": COMPACT_DEMO, "rawPayloads": PROVIDER_PAYLOAD, "digest": HEX0}),
            // Contract case 6: embedded-NUL workflow ID rejected
            json!({"rawDef": r#"{"id":"a\u0000b","nodes":[{"id":"n","kind":"agent"}],"steps":[{"id":"s","nodeId":"n"}]}"#, "rawPayloads": "{}", "digest": HEX0}),
            // Bad digest rejected
            json!({"rawDef": COMPACT_DEMO, "rawPayloads": "{}", "digest": "bad"}),
        ],
        "ownerValid" => vec![
            json!({"owner": user_owner()}),
            json!({"owner": pkg_owner("project", "/proj/a", "demo")}),
            json!({"owner": pkg_owner("project", "relative", "demo")}),
            json!({"owner": pkg_owner("project", "/proj/../bad", "demo")}),
            json!({"owner": pkg_owner("user", "/user/store", "")}),
        ],
        "isVisibleTo" => vec![
            // Contract case 7: project A row visible to A, hidden from B
            json!({"callerProjectStore": "/proj/a", "requestedScope": null, "row": row_proj_a}),
            json!({"callerProjectStore": "/proj/b", "requestedScope": null, "row": row_proj_a}),
            json!({"callerProjectStore": "/proj/b", "requestedScope": null, "row": row_user}),
            json!({"callerProjectStore": "/proj/b", "requestedScope": "user", "row": row_pkg_demo}),
            json!({"callerProjectStore": "/proj/b", "requestedScope": "user", "row": row_user}),
        ],
        "lookupActiveWorkflow" => vec![
            // Contract case 7: looking up project A's workflow `a` from project B returns null
            json!({"db": [row_proj_a, row_proj_b], "id": "a", "callerProjectStore": "/proj/b", "requestedScope": null}),
            json!({"db": [row_proj_a, row_proj_b], "id": "a", "callerProjectStore": "/proj/a", "requestedScope": null}),
            json!({"db": [row_user], "id": "demo", "callerProjectStore": "/proj/b", "requestedScope": null}),
        ],
        "registerUserWorkflow" => vec![
            // Contract case 1, 2, 3, 4, 5 via registerUserWorkflow
            json!({"db": [], "rawDef": "x", "rawPayloads": "{}", "overwrite": false, "digest": HEX0}),
            json!({"db": [], "rawDef": PRETTY_DEMO, "rawPayloads": SPACES_PAYLOAD, "overwrite": false, "digest": HEX0}),
            json!({"db": [row_user], "rawDef": COMPACT_DEMO, "rawPayloads": UNKNOWN_NODE_PAYLOAD, "overwrite": true, "digest": HEX1}),
            json!({"db": [row_user], "rawDef": COMPACT_DEMO, "rawPayloads": PROVIDER_PAYLOAD, "overwrite": true, "digest": HEX1}),
            json!({"db": [row_user], "rawDef": COMPACT_DEMO, "rawPayloads": "{}", "overwrite": true, "digest": HEX1}),
            json!({"db": [row_pkg_demo], "rawDef": COMPACT_DEMO, "rawPayloads": "{}", "overwrite": true, "digest": HEX1}),
        ],
        "updateUserWorkflow" => vec![
            json!({"db": [row_user], "rawDef": COMPACT_DEMO, "rawPayloads": SPACES_PAYLOAD, "digest": HEX1}),
            json!({"db": [], "rawDef": COMPACT_DEMO, "rawPayloads": "{}", "digest": HEX1}),
            json!({"db": [row_pkg_demo], "rawDef": COMPACT_DEMO, "rawPayloads": "{}", "digest": HEX1}),
            json!({"db": [row_user], "rawDef": COMPACT_DEMO, "rawPayloads": PROVIDER_PAYLOAD, "digest": HEX1}),
        ],
        "deleteUserWorkflow" => vec![
            json!({"db": [row_user], "id": "demo"}),
            json!({"db": [row_pkg_demo], "id": "demo"}),
            json!({"db": [], "id": "missing"}),
        ],
        "syncPackageInstall" => vec![
            json!({
                "db": [],
                "scope": "project",
                "storeRoot": "/proj/a",
                "package": "demo",
                "batch": [{"rawDef": PRETTY_DEMO, "rawPayloads": SPACES_PAYLOAD}],
                "overwrite": false,
                "digest": HEX0,
            }),
            // All-or-nothing rejection when second item has unknown payload node or provider
            json!({
                "db": [],
                "scope": "project",
                "storeRoot": "/proj/a",
                "package": "demo",
                "batch": [
                    {"rawDef": COMPACT_ALPHA, "rawPayloads": "{}"},
                    {"rawDef": COMPACT_DEMO, "rawPayloads": UNKNOWN_NODE_PAYLOAD},
                ],
                "overwrite": false,
                "digest": HEX0,
            }),
            json!({
                "db": [],
                "scope": "project",
                "storeRoot": "/proj/a",
                "package": "demo",
                "batch": [{"rawDef": COMPACT_DEMO, "rawPayloads": PROVIDER_PAYLOAD}],
                "overwrite": false,
                "digest": HEX0,
            }),
            json!({
                "db": [row_user],
                "scope": "project",
                "storeRoot": "/proj/a",
                "package": "demo",
                "batch": [{"rawDef": COMPACT_DEMO, "rawPayloads": "{}"}],
                "overwrite": true,
                "digest": HEX0,
            }),
        ],
        "syncPackageUpdate" => vec![
            // Contract case 7: updating demo in project B does not touch project A's row `a`
            json!({
                "db": [row_proj_a, row_proj_b],
                "scope": "project",
                "storeRoot": "/proj/b",
                "package": "demo",
                "batch": [{"rawDef": COMPACT_ALPHA, "rawPayloads": "{}"}],
                "digest": HEX1,
            }),
            json!({
                "db": [row_proj_a, row_proj_b],
                "scope": "project",
                "storeRoot": "/proj/b",
                "package": "demo",
                "batch": [],
                "digest": HEX1,
            }),
        ],
        "syncPackageRemove" => vec![
            // Contract case 7: removing demo in project B deletes only `b`, leaving `a` in project A
            json!({
                "db": [row_proj_a, row_proj_b],
                "scope": "project",
                "storeRoot": "/proj/b",
                "package": "demo",
            }),
            json!({
                "db": [row_user, row_pkg_demo],
                "scope": "user",
                "storeRoot": "/user/store",
                "package": "demo",
            }),
        ],
        _ => vec![],
    }
}

pub fn strategy(f: &str) -> Option<BoxedStrategy<Value>> {
    let opt_store = prop::option::of(store_root_strategy());
    let opt_scope = prop::option::of(scope_strategy());
    let batch_strat = prop::collection::vec(
        (raw_def_strategy(), raw_payloads_strategy())
            .prop_map(|(d, p)| json!({"rawDef": d, "rawPayloads": p})),
        0..3,
    )
    .prop_map(Value::Array);

    match f {
        "validWorkflowId" => Some(wf_id_strategy().prop_map(|id| json!({"id": id})).boxed()),
        "isHex64" => Some(
            digest_strategy()
                .prop_map(|digest| json!({"digest": digest}))
                .boxed(),
        ),
        "isCompactJson" => Some(
            compact_json_strategy()
                .prop_map(|raw| json!({"raw": raw}))
                .boxed(),
        ),
        "admitWorkflow" => Some(
            (raw_def_strategy(), raw_payloads_strategy(), digest_strategy())
                .prop_map(|(d, p, dig)| json!({"rawDef": d, "rawPayloads": p, "digest": dig}))
                .boxed(),
        ),
        "ownerValid" => Some(
            owner_strategy()
                .prop_map(|owner| json!({"owner": owner}))
                .boxed(),
        ),
        "isVisibleTo" => Some(
            (opt_store, opt_scope, row_strategy())
                .prop_map(|(c, s, r)| {
                    json!({"callerProjectStore": c, "requestedScope": s, "row": r})
                })
                .boxed(),
        ),
        "lookupActiveWorkflow" => Some(
            (
                db_strategy(),
                prop_oneof![Just("demo"), Just("alpha"), Just("a"), Just("b")],
                opt_store,
                opt_scope,
            )
                .prop_map(|(db, id, c, s)| {
                    json!({"db": db, "id": id, "callerProjectStore": c, "requestedScope": s})
                })
                .boxed(),
        ),
        "registerUserWorkflow" => Some(
            (
                db_strategy(),
                raw_def_strategy(),
                raw_payloads_strategy(),
                any::<bool>(),
                digest_strategy(),
            )
                .prop_map(|(db, d, p, ow, dig)| {
                    json!({"db": db, "rawDef": d, "rawPayloads": p, "overwrite": ow, "digest": dig})
                })
                .boxed(),
        ),
        "updateUserWorkflow" => Some(
            (
                db_strategy(),
                raw_def_strategy(),
                raw_payloads_strategy(),
                digest_strategy(),
            )
                .prop_map(|(db, d, p, dig)| {
                    json!({"db": db, "rawDef": d, "rawPayloads": p, "digest": dig})
                })
                .boxed(),
        ),
        "deleteUserWorkflow" => Some(
            (
                db_strategy(),
                prop_oneof![Just("demo"), Just("alpha"), Just("a"), Just("missing")],
            )
                .prop_map(|(db, id)| json!({"db": db, "id": id}))
                .boxed(),
        ),
        "syncPackageInstall" => Some(
            (
                db_strategy(),
                scope_strategy(),
                store_root_strategy(),
                prop_oneof![Just("demo"), Just("other"), Just("")],
                batch_strat,
                any::<bool>(),
                digest_strategy(),
            )
                .prop_map(|(db, sc, sr, pkg, batch, ow, dig)| {
                    json!({
                        "db": db,
                        "scope": sc,
                        "storeRoot": sr,
                        "package": pkg,
                        "batch": batch,
                        "overwrite": ow,
                        "digest": dig,
                    })
                })
                .boxed(),
        ),
        "syncPackageUpdate" => Some(
            (
                db_strategy(),
                scope_strategy(),
                store_root_strategy(),
                prop_oneof![Just("demo"), Just("other"), Just("")],
                batch_strat,
                digest_strategy(),
            )
                .prop_map(|(db, sc, sr, pkg, batch, dig)| {
                    json!({
                        "db": db,
                        "scope": sc,
                        "storeRoot": sr,
                        "package": pkg,
                        "batch": batch,
                        "digest": dig,
                    })
                })
                .boxed(),
        ),
        "syncPackageRemove" => Some(
            (
                db_strategy(),
                scope_strategy(),
                store_root_strategy(),
                prop_oneof![Just("demo"), Just("other")],
            )
                .prop_map(|(db, sc, sr, pkg)| {
                    json!({"db": db, "scope": sc, "storeRoot": sr, "package": pkg})
                })
                .boxed(),
        ),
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
    module: "Core.WorkflowRegistryDb",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
