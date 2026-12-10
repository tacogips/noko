use crate::adapter::{AdapterEntry, AdapterKind, Exemption};

pub const ENTRIES: &[AdapterEntry] = &[AdapterEntry {
    module: "Agents.TypeSafeDecision",
    function: "accepts",
    kind: AdapterKind::Exempt(Exemption::NeedsHook {
        crate_name: "noko-ai-agents",
        item: "noko_ai_agents::utilities::typesafe::validate_response",
        why: "noko_ai_agents::utilities::typesafe::validate_response checks model name, probabilities and values in addition to ID and kind; isolating the modeled gate requires extracting it, and noko-ai-agents is outside the authorized crate set.",
    }),
}];
