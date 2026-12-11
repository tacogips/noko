//! Reproducible replay identity cases.
use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};
fn replay_case(n: u64) -> Value {
    let identity = json!({"owner":format!("owner{}", n / 16), "session":"session", "execution":"execution", "gate":"gate", "workflowDigest":"workflow", "outputDigest":"output"});
    let mut expected = identity.clone();
    let keys = [
        "owner",
        "session",
        "execution",
        "gate",
        "workflowDigest",
        "outputDigest",
    ];
    if (n % 8) < 6 {
        expected[keys[(n % 8) as usize]] = json!("different");
    }
    json!({"stored": if n % 16 == 15 { Value::Null } else { identity }, "expected":expected})
}
fn case(function: &str, n: u64) -> Value {
    if function == "mayReplay" {
        return replay_case(n);
    }
    let witness =
        |digest: String| json!({"session":"source", "owner":"owner", "snapshotDigest":digest});
    let digest = format!("digest{}", n / 4);
    let expected_reviews = if n & 4 == 0 {
        vec![witness(digest.clone())]
    } else {
        vec![]
    };
    let live_reviews = if n & 8 == 0 {
        vec![witness(if n & 2 == 0 {
            digest.clone()
        } else {
            "different".into()
        })]
    } else {
        vec![]
    };
    json!({"expectedPrefix":[witness(digest.clone())], "livePrefix":[witness(if n & 1 == 0 {digest} else {"different".into()})], "expectedReviews":expected_reviews, "liveReviews":live_reviews})
}
pub fn boundaries(function: &str) -> Vec<Value> {
    if matches!(function, "mayReplay" | "mayCommit") {
        (0..16).map(|n| case(function, n)).collect()
    } else {
        vec![]
    }
}
pub fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    if matches!(function, "mayReplay" | "mayCommit") {
        let function = function.to_owned();
        Some(any::<u64>().prop_map(move |n| case(&function, n)).boxed())
    } else {
        None
    }
}
pub fn exhaustive_domain_size(_: &str) -> Option<usize> {
    None
}
pub fn exhaustive_domain(_: &str) -> Option<Vec<Value>> {
    None
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Runtime.RerunReview",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
