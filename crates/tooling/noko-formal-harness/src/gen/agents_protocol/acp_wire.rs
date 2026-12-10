//! Reproducible wire inputs use i64 IDs and JSON objects with unique sorted keys.
use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};
fn v(kind: &str, fields: Value) -> Value {
    json!({"kind":kind,"fields":fields})
}
fn f(kind: &str, value: Option<Value>) -> Value {
    v(
        kind,
        value.map_or_else(|| json!({}), |x| json!({"value":x})),
    )
}
fn json_value(n: u16, mode: u8) -> Value {
    match mode % 7 {
        0 => v("null", json!({})),
        1 => v("boolean", json!({"value": n & 1 != 0})),
        2 => v(
            "number",
            json!({"representation": (i64::from(n) - 32768).to_string()}),
        ),
        3 => v("string", json!({"value": format!("value-{n}")})),
        4 => v(
            "array",
            json!({"values":[v("null",json!({})),v("number",json!({"representation":n.to_string()}))]}),
        ),
        _ => v(
            "object",
            json!({"fields":[["a",v("boolean",json!({"value":true}))],["z",v("string",json!({"value":format!("nested-{n}")}))]]}),
        ),
    }
}
fn params(n: u16, mode: u8) -> Value {
    if mode & 1 == 0 {
        v(
            "object",
            json!({"fields":[["a",json_value(n,mode)],["z",json_value(n,mode.wrapping_add(1))]]}),
        )
    } else {
        v(
            "array",
            json!({"values":[json_value(n,mode),json_value(n,mode.wrapping_add(1))]}),
        )
    }
}
fn error(n: u16, mode: u8) -> Value {
    json!({"code":(i64::from(n)-32768).to_string(),"message":format!("error-{n}"),"data":if n & 1 == 0 { Some(v("string", json!({"value":format!("detail-{n}-{mode}")}))) } else { None }})
}
fn dialect(b: bool) -> Value {
    v(if b { "acp" } else { "codexAppServer" }, json!({}))
}
fn identifier(n: i64, s: bool) -> Value {
    if s {
        v("str", json!({"s":n.to_string()}))
    } else {
        v("int", json!({"n":n.to_string()}))
    }
}
fn generate(function: &str, n: u16, mode: u8) -> Value {
    let d = dialect(mode & 1 == 0);
    let method = format!("method-{n}");
    let id = identifier(i64::from(n) - 32768, mode & 2 != 0);
    match function {
        "ErrorCode.value" => {
            json!({"x":v(["parseError","invalidRequest","methodNotFound","invalidParams","internalError","authRequired","resourceNotFound","unsupportedVersion","requestCancelled"][usize::from(mode)%9],json!({}))})
        }
        "applyMetadata" => {
            let patch = match mode % 3 {
                0 => v("unchanged", json!({})),
                1 => v("clear", json!({})),
                _ => v(
                    "set",
                    json!({"value":[["a",null],["b",format!("new-{n}")],["c",format!("add-{n}")]]}),
                ),
            };
            json!({"old":[["a",format!("a-{n}")],["b",format!("b-{n}")]],"x":patch})
        }
        "feed" => {
            let len = usize::from(n % 8);
            let limit = usize::from((n / 8) % 8);
            let byte = 65 + (mode % 20);
            let buf = vec![byte.to_string(); len.min(limit)];
            let mut input = vec![byte.to_string(); usize::from(n % 12)];
            if mode & 1 != 0 {
                input.insert(0, "10".into());
            }
            if mode & 2 != 0 {
                input.push("10".into());
            }
            json!({"st":{"maxFrameBytes":limit.to_string(),"buf":buf},"bytes":input})
        }
        "encodeMessage" => {
            let message = match mode % 4 {
                0 => v(
                    "request",
                    json!({"id":id,"method":method,"params":params(n,mode)}),
                ),
                1 => v(
                    "notification",
                    json!({"method":method,"params":params(n,mode)}),
                ),
                2 => v(
                    "response",
                    json!({"id":id,"outcome":v("result",json!({"value": if mode & 4 == 0 {Some(json_value(n,mode))} else {None}}))}),
                ),
                _ => v(
                    "response",
                    json!({"id":id,"outcome":v("error",json!({"value":error(n,mode)}))}),
                ),
            };
            json!({"d":d,"msg":message})
        }
        "parseMessage" => {
            let raw = match mode % 12 {
                0 => v("syntaxError", json!({})),
                1 => v("array", json!({})),
                2 => v("scalar", json!({})),
                branch => {
                    let id = match (branch + mode / 12) % 4 {
                        0 => f("null", None),
                        1 => f("invalid", None),
                        2 => f("valid", Some(id)),
                        _ => f("absent", None),
                    };
                    let p = match branch % 4 {
                        0 => f("valid", Some(params(n, mode))),
                        1 => f("invalid", None),
                        2 => f("null", None),
                        _ => f("absent", None),
                    };
                    v(
                        "object",
                        json!({"fields":{
                            "jsonrpc":if mode & 16 == 0 {Some("2.0")} else {None},
                            "method":if branch >= 7 { f("absent",None) } else { f("valid",Some(json!(method))) },
                            "params":p,"id":id,
                            "error":match (branch + mode / 12 + 2) % 4 { 0 => f("valid",Some(error(n,mode))), 1 => f("invalid",None), 2 => f("null",None), _ => f("absent",None) },
                            "result":if mode & 32 != 0 {Some(json_value(n,mode))} else {None}
                        }}),
                    )
                }
            };
            json!({"d":d,"x":raw})
        }
        _ => Value::Null,
    }
}
pub fn boundaries(function: &str) -> Vec<Value> {
    if function == "ErrorCode.value" {
        (0..9).map(|n| generate(function, 0, n)).collect()
    } else {
        [0, 1, 7, 8, 255, 256, u16::MAX]
            .into_iter()
            .flat_map(|n| (0..16).map(move |m| generate(function, n, m)))
            .filter(|v| !v.is_null())
            .collect()
    }
}
// Object fields are generated from a BTreeMap so the Lean association-list
// representation has unique keys in the same order as serde_json's map.
fn arbitrary_json() -> BoxedStrategy<Value> {
    let leaf = prop_oneof![
        Just(v("null", json!({}))),
        any::<bool>().prop_map(|x| v("boolean", json!({"value":x}))),
        any::<i64>().prop_map(|x| v("number", json!({"representation":x.to_string()}))),
        ".{0,24}".prop_map(|x| v("string", json!({"value":x}))),
    ];
    leaf.prop_recursive(3, 32, 6, |inner| {
        prop_oneof![
            proptest::collection::vec(inner.clone(), 0..5)
                .prop_map(|values| v("array", json!({"values":values}))),
            proptest::collection::btree_map(".{0,16}", inner, 0..5).prop_map(|fields| v(
                "object",
                json!({"fields":fields.into_iter().collect::<Vec<_>>()})
            )),
        ]
    })
    .boxed()
}
fn arbitrary_params() -> BoxedStrategy<Value> {
    prop_oneof![
        proptest::collection::vec(arbitrary_json(), 0..5)
            .prop_map(|values| v("array", json!({"values":values}))),
        proptest::collection::btree_map(".{0,16}", arbitrary_json(), 0..5).prop_map(|fields| v(
            "object",
            json!({"fields":fields.into_iter().collect::<Vec<_>>()})
        )),
    ]
    .boxed()
}
fn generated_wire(
    function: &str,
    n: u16,
    mode: u8,
    p: Value,
    data: Value,
    message: String,
    code: i64,
) -> Value {
    let mut input = generate(function, n, mode);
    if function == "encodeMessage" {
        let msg = &mut input["msg"];
        match msg["kind"].as_str() {
            Some("request" | "notification") => msg["fields"]["params"] = p,
            Some("response") => {
                let outcome = &mut msg["fields"]["outcome"];
                match outcome["kind"].as_str() {
                    Some("result") if !outcome["fields"]["value"].is_null() => {
                        outcome["fields"]["value"] = data
                    }
                    Some("error") => {
                        let error = &mut outcome["fields"]["value"];
                        error["code"] = json!(code.to_string());
                        error["message"] = json!(message);
                        if data["kind"] != "null" {
                            error["data"] = data;
                        }
                    }
                    _ => {}
                }
            }
            _ => {}
        }
    } else if input["x"]["kind"] == "object" {
        let fields = &mut input["x"]["fields"]["fields"];
        if fields["params"]["kind"] == "valid" {
            fields["params"]["fields"]["value"] = p;
        }
        if fields["error"]["kind"] == "valid" {
            let error = &mut fields["error"]["fields"]["value"];
            error["code"] = json!(code.to_string());
            error["message"] = json!(message);
            if data["kind"] != "null" {
                error["data"] = data.clone();
            }
        }
        if !fields["result"].is_null() {
            fields["result"] = data;
        }
    }
    input
}
pub fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    if matches!(
        function,
        "ErrorCode.value" | "applyMetadata" | "feed" | "parseMessage" | "encodeMessage"
    ) {
        let f = function.to_owned();
        if matches!(function, "encodeMessage" | "parseMessage") {
            Some(
                (
                    any::<u16>(),
                    any::<u8>(),
                    arbitrary_params(),
                    arbitrary_json(),
                    ".{0,32}",
                    any::<i64>(),
                )
                    .prop_map(move |(n, m, p, data, message, code)| {
                        generated_wire(&f, n, m, p, data, message, code)
                    })
                    .boxed(),
            )
        } else {
            Some(
                (any::<u16>(), any::<u8>())
                    .prop_map(move |(n, m)| generate(&f, n, m))
                    .boxed(),
            )
        }
    } else {
        None
    }
}
pub fn exhaustive_domain_size(function: &str) -> Option<usize> {
    (function == "ErrorCode.value").then_some(9)
}
pub fn exhaustive_domain(function: &str) -> Option<Vec<Value>> {
    (function == "ErrorCode.value").then(|| boundaries(function))
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Protocol.AcpWire",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
