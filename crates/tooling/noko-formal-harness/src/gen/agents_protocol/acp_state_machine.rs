//! Inputs restricted to representable ACP versions and reachable client tracker states.
use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};
fn status(n: usize) -> Value {
    json!({"kind":(["pending","inProgress","paused","completed","failed","cancelled"][n]),"fields":{}})
}
fn queue_case(
    function: &str,
    n: usize,
    suffix: &str,
    idle: bool,
    choice: u64,
    inserts: usize,
    interrupt: bool,
) -> Value {
    let idle = idle || inserts == 0;
    let n = if idle { 0 } else { n };
    let inserted = (0..inserts).map(|i| i.to_string()).collect::<Vec<_>>();
    let idempotency = (0..inserts)
        .rev()
        .map(|i| json!([format!("inserted{i}-{suffix}"), i.to_string()]))
        .collect::<Vec<_>>();
    let held = (0..n)
        .map(|i| json!([format!("held{i}-{suffix}"), (inserts + i).to_string()]))
        .collect::<Vec<_>>();
    let s = json!({"phase":{"kind":if idle {"idle"} else {"running"},"fields":{}},"heldPrompts":held,"interruptRequested":interrupt && !idle,"inserted":inserted,"idempotency":idempotency,"nextId":(inserts+n).to_string()});
    match function {
        "submitPrompt" => {
            json!({"s":s,"key":match choice % 3 { 0 if inserts > 0 => format!("inserted{}-{suffix}", choice as usize % inserts), 1 if n > 0 => format!("held{}-{suffix}", choice as usize % n), _ => format!("new-{suffix}") }})
        }
        "cancelBeforeInsert" => {
            json!({"s":s,"id":if n > 0 && choice.is_multiple_of(2) { (inserts + (choice as usize / 2) % n).to_string() } else { (inserts as u64 + n as u64 + choice % 100).to_string() }})
        }
        "cancelAfterInsert" => {
            json!({"s":s,"settled":{"kind":"inserted","fields":{"msgId":choice.to_string()}}})
        }
        _ => json!({"s":s}),
    }
}
pub fn boundaries(function: &str) -> Vec<Value> {
    match function {
        "submitPrompt"
        | "cancelBeforeInsert"
        | "cancelAfterInsert"
        | "handleSessionCancel"
        | "dequeueAtIdle" => vec![
            queue_case(function, 0, "a", true, 0, 0, false),
            queue_case(function, 3, "b", false, 2, 3, true),
        ],
        "selectVersion" => vec![
            json!({"hosted":[],"requested":"0"}),
            json!({"hosted":["0","65535"],"requested":"65535"}),
        ],
        "advanceToolCall" => (0..6)
            .flat_map(|a| (0..6).map(move |b| json!({"old":status(a),"next":status(b)})))
            .collect(),
        "settleOpenToolCalls" => vec![
            json!({"success":true,"calls":[]}),
            json!({"success":false,"calls":(0..6).map(status).collect::<Vec<_>>()}),
        ],
        "isFinished" => vec![
            json!({"t":{"accepted":false,"sawActive":false,"finalIdle":null}}),
            json!({"t":{"accepted":true,"sawActive":false,"finalIdle":"done"}}),
        ],
        "validatePermissionChoice" => {
            vec![json!({"p":{"offered":[],"selected":null,"isCancelled":false}})]
        }
        _ => vec![],
    }
}
pub fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    if matches!(
        function,
        "submitPrompt"
            | "cancelBeforeInsert"
            | "cancelAfterInsert"
            | "handleSessionCancel"
            | "dequeueAtIdle"
    ) {
        let function = function.to_owned();
        return Some(
            (
                0usize..8,
                "[a-z]{1,12}",
                any::<bool>(),
                any::<u64>(),
                0usize..4,
                any::<bool>(),
            )
                .prop_map(move |(n, s, phase, choice, inserts, interrupt)| {
                    queue_case(&function, n, &s, phase, choice, inserts, interrupt)
                })
                .boxed(),
        );
    }
    if function == "handleServerRequest" {
        return Some((prop::collection::vec(any::<u16>(),0..6), any::<u16>(), any::<u16>(), 0usize..3, 0usize..3).prop_map(|(hosted,version,requested,phase,input)| json!({"hosted":hosted.into_iter().map(|v|v.to_string()).collect::<Vec<_>>(), "phase":{"kind":(["uninitialized","initialized","locked"][phase]),"fields":if phase==0 {json!({})} else {json!({"v":version.to_string()})}},"input":{"kind":(["request","notification","initialize"][input]),"fields":if input==2 {json!({"requested":requested.to_string()})} else {json!({})}}})).boxed());
    }
    match function {
    "selectVersion" => Some((prop::collection::vec(any::<u16>(),0..12),any::<u16>()).prop_map(|(h,r)| json!({"hosted":h.into_iter().map(|x| x.to_string()).collect::<Vec<_>>(),"requested":r.to_string()})).boxed()),
    "advanceToolCall" => Some((0usize..6,0usize..6).prop_map(|(a,b)| json!({"old":status(a),"next":status(b)})).boxed()),
    "settleOpenToolCalls" => Some((any::<bool>(),prop::collection::vec(0usize..6,0..12)).prop_map(|(success,calls)| json!({"success":success,"calls":calls.into_iter().map(status).collect::<Vec<_>>()})).boxed()),
    "isFinished" => Some((any::<bool>(),any::<bool>(),any::<bool>(),"[a-z]{0,12}").prop_map(|(accepted,active,idle,s)| json!({"t":{"accepted":accepted,"sawActive":active,"finalIdle":if idle && (accepted || active) { Some(s) } else { None }}})).boxed()),
    "validatePermissionChoice" => Some((prop::collection::vec("[a-z]{0,8}",0..5),prop::option::of("[a-z]{0,8}"),any::<bool>()).prop_map(|(offered,selected,cancelled)| json!({"p":{"offered":offered,"selected":selected,"isCancelled":cancelled}})).boxed()), _ => None }
}
pub fn exhaustive_domain_size(function: &str) -> Option<usize> {
    match function {
        "advanceToolCall" => Some(36),
        _ => None,
    }
}
pub fn exhaustive_domain(function: &str) -> Option<Vec<Value>> {
    exhaustive_domain_size(function).map(|_| boundaries(function))
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Protocol.AcpStateMachine",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
