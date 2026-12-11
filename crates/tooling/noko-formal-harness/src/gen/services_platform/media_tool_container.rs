//! Inputs for public media tool profiles.
use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};
fn profile(n: u32, podman: bool) -> Value {
    let digest = format!("sha256:{n:064x}");
    json!({"profile":{"runtime":{"kind":if podman {"podman"} else {"docker"},"fields":{}},"runner":format!("/usr/bin/runtime{n}"),"image":{"imageId":digest,"tagged":false},"runnerTrusted":true,"program":"/bin/tool","inputMounts":[]}})
}
pub fn boundaries(function: &str) -> Vec<Value> {
    if function == "profileKey" {
        let mut relative_runner = profile(1, false);
        relative_runner["profile"]["runner"] = json!("runner");
        let mut unpinned_image = profile(2, true);
        unpinned_image["profile"]["image"]["imageId"] = json!("latest");
        vec![
            profile(0, false),
            profile(u32::MAX, true),
            relative_runner,
            unpinned_image,
        ]
    } else {
        vec![]
    }
}
pub fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    (function == "profileKey").then(|| {
        (any::<u32>(), any::<bool>())
            .prop_map(|(n, p)| profile(n, p))
            .boxed()
    })
}
pub fn exhaustive_domain_size(_: &str) -> Option<usize> {
    None
}
pub fn exhaustive_domain(_: &str) -> Option<Vec<Value>> {
    None
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Services.MediaToolContainer",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
