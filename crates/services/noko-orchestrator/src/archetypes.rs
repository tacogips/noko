//! Embedded drone and structured-turn workflow definitions.
use crate::ids::DroneId;
use serde::{Deserialize, Deserializer, Serialize, de::Error};
use serde_json::{Value, json};
use std::collections::BTreeMap;
use std::sync::OnceLock;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum ArchetypeKind {
    ReadonlyQa,
    WebResearch,
    ShellCheck,
    CodeTask,
}
/// Structured turn workflows available for execution.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TurnKind {
    Route,
    GenerateWorkflow,
    ResearchAnswer,
    Distill,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum RouteKind {
    Task,
    Question,
}

fn bounded_vec<'de, D, T, const N: usize>(d: D) -> Result<Vec<T>, D::Error>
where
    D: Deserializer<'de>,
    T: Deserialize<'de>,
{
    let value = Vec::<T>::deserialize(d)?;
    if value.len() > N {
        return Err(D::Error::custom("too many entries"));
    }
    Ok(value)
}
fn bounded_string<'de, D, const N: usize>(d: D) -> Result<String, D::Error>
where
    D: Deserializer<'de>,
{
    let value = String::deserialize(d)?;
    if value.len() > N {
        return Err(D::Error::custom("string exceeds byte limit"));
    }
    Ok(value)
}
fn bounded_hint<'de, D: Deserializer<'de>>(d: D) -> Result<Option<String>, D::Error> {
    let value = Option::<String>::deserialize(d)?;
    if value.as_ref().is_some_and(|s| s.len() > 128) {
        return Err(D::Error::custom("hint exceeds byte limit"));
    }
    Ok(value)
}
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RouteDecision {
    pub kind: RouteKind,
    pub archetype: Option<ArchetypeKind>,
    #[serde(default, deserialize_with = "bounded_hint")]
    pub workflow_hint: Option<String>,
    pub generate: bool,
    #[serde(deserialize_with = "bounded_vec::<_, _, 8>")]
    pub followup_of: Vec<DroneId>,
    pub needs_mutation: bool,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ResearchAnswer {
    #[serde(deserialize_with = "bounded_string::<_, 65536>")]
    pub answer_markdown: String,
    #[serde(deserialize_with = "bounded_vec::<_, _, 20>")]
    pub cited_doc_keys: Vec<String>,
    pub needs_research_drone: bool,
    #[serde(deserialize_with = "bounded_string::<_, 2048>")]
    pub research_plan: String,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ProposalTag {
    pub class: noko_knowledge::TagClass,
    pub value: String,
}
fn valid_tags<'de, D: Deserializer<'de>>(d: D) -> Result<Vec<ProposalTag>, D::Error> {
    let tags = bounded_vec::<D, ProposalTag, 16>(d)?;
    for tag in &tags {
        // Bound and reject control characters in proposed tag values before storage.
        if tag.value.trim().is_empty()
            || tag.value.len() > 256
            || tag.value.chars().any(char::is_control)
        {
            return Err(D::Error::custom("invalid tag value"));
        }
        if let noko_knowledge::TagClass::Custom(s) = &tag.class
            && (s.is_empty()
                || s.len() > 64
                || !s
                    .bytes()
                    .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-'))
        {
            return Err(D::Error::custom("invalid tag class"));
        }
    }
    Ok(tags)
}
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct DistillProposal {
    #[serde(deserialize_with = "bounded_string::<_, 200>")]
    pub title: String,
    #[serde(deserialize_with = "bounded_string::<_, 16384>")]
    pub body_markdown: String,
    #[serde(deserialize_with = "bounded_string::<_, 64>")]
    pub notebook: String,
    #[serde(deserialize_with = "valid_tags")]
    pub tags: Vec<ProposalTag>,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct DistillProposals {
    #[serde(deserialize_with = "bounded_vec::<_, _, 8>")]
    pub proposals: Vec<DistillProposal>,
}
pub type GeneratedWorkflow = Value;

/// Definitions are parsed and validated when the collection is constructed.
#[derive(Debug, Clone)]
pub struct Archetypes {
    definitions: Vec<Value>,
}
/// A validated authored definition and the execution payload that must accompany it.
#[derive(Debug, Clone)]
pub struct BoundArchetype {
    pub definition: Value,
    pub payloads: noko_workflow::validate::NodePayloads,
}

const SOURCES: [&str; 8] = [
    include_str!("../archetypes/readonly-qa.json"),
    include_str!("../archetypes/web-research.json"),
    include_str!("../archetypes/shell-check.json"),
    include_str!("../archetypes/code-task.json"),
    include_str!("../archetypes/turn-route.json"),
    include_str!("../archetypes/turn-generate-workflow.json"),
    include_str!("../archetypes/turn-research-answer.json"),
    include_str!("../archetypes/turn-distill.json"),
];
impl Archetypes {
    /// Return the process-wide validated archetype collection. The embedded
    /// definitions are parsed and validated once; later calls reuse the result
    /// (including a validation failure, which is reported identically each time).
    pub fn load() -> Result<&'static Self, String> {
        static LOADED: OnceLock<Result<Archetypes, String>> = OnceLock::new();
        LOADED
            .get_or_init(Self::load_uncached)
            .as_ref()
            .map_err(Clone::clone)
    }
    fn load_uncached() -> Result<Self, String> {
        let mut definitions = Vec::with_capacity(SOURCES.len());
        for source in SOURCES {
            validate_definition(source.as_bytes())?;
            definitions.push(serde_json::from_str(source).map_err(|e| format!("{e}"))?);
        }
        Ok(Self { definitions })
    }
    pub fn get(&self, kind: ArchetypeKind) -> &Value {
        &self.definitions[match kind {
            ArchetypeKind::ReadonlyQa => 0,
            ArchetypeKind::WebResearch => 1,
            ArchetypeKind::ShellCheck => 2,
            ArchetypeKind::CodeTask => 3,
        }]
    }
    /// Bind the execution backend and model through the workflow node-patch API.
    /// The returned payloads must be passed along with the definition at launch.
    pub fn bind(
        &self,
        kind: ArchetypeKind,
        vendor: noko_workflow::instance::Backend,
        model: &str,
    ) -> Result<BoundArchetype, String> {
        self.bind_definition(self.get(kind), vendor, model)
    }

    /// Bind a structured turn workflow to its execution backend and model.
    pub fn bind_turn(
        &self,
        kind: TurnKind,
        vendor: noko_workflow::instance::Backend,
        model: &str,
    ) -> Result<BoundArchetype, String> {
        let index = match kind {
            TurnKind::Route => 4,
            TurnKind::GenerateWorkflow => 5,
            TurnKind::ResearchAnswer => 6,
            TurnKind::Distill => 7,
        };
        self.bind_definition(&self.definitions[index], vendor, model)
    }

    fn bind_definition(
        &self,
        definition: &Value,
        vendor: noko_workflow::instance::Backend,
        model: &str,
    ) -> Result<BoundArchetype, String> {
        if let Some(value) = definition["nodes"][0]["agentToolPolicy"]["preset"].as_str() {
            let preset: noko_workflow::model::ToolPreset =
                serde_json::from_value(Value::String(value.to_owned()))
                    .map_err(|e| format!("invalid archetype tool preset: {e}"))?;
            if !noko_workflow::validate::supports_tool_preset(&preset, &vendor) {
                let name = definition["id"].as_str().unwrap_or("unknown");
                return Err(format!(
                    "archetype {name} preset {value} is unsupported by {vendor:?}"
                ));
            }
        }
        let definition = definition.clone();
        let prompt = definition["nodes"][0]["prompt"]
            .as_str()
            .ok_or("archetype prompt is missing")?;
        let patch = noko_workflow::instance::NodePatch::decode(json!({
            "executionBackend": vendor,
            "model": model,
        }))
        .map_err(|e| e.to_string())?;
        let patches = BTreeMap::from([("agent".to_owned(), patch)]);
        let initial = BTreeMap::from([(
            "agent".to_owned(),
            json!({
                "id": "agent", "nodeType": "agent", "promptTemplate": prompt,
            }),
        )]);
        let patched = noko_workflow::instance::apply_node_patches(&patches, &initial)
            .map_err(|e| e.to_string())?;
        let payloads = patched
            .into_iter()
            .map(|(id, value)| {
                noko_workflow::model::NodeId::new(&id)
                    .map(|id| (id, value))
                    .map_err(|e| e.to_string())
            })
            .collect::<Result<noko_workflow::validate::NodePayloads, _>>()?;
        let bytes = serde_json::to_vec(&definition).map_err(|e| e.to_string())?;
        let authored = noko_workflow::validate::validate_authored_bytes(&bytes)
            .map_err(|e| format!("{e:?}"))?;
        let materialized = noko_workflow::model::WorkflowDefinition::materialize(authored)
            .map_err(|e| e.to_string())?;
        let catalog = noko_workflow::validate::PluginCatalog::default();
        let context = noko_workflow::validate::ValidationContext {
            catalog: &catalog,
            actions: &[],
        };
        noko_workflow::validate::DefaultValidator
            .validate_with_payloads(materialized, &payloads, &context)
            .map_err(|e| format!("{e:?}"))?;
        Ok(BoundArchetype {
            definition,
            payloads,
        })
    }
    pub fn all(&self) -> &[Value] {
        &self.definitions
    }
}

/// Apply the workflow crate's authored and execution validators.
pub(crate) fn validate_definition(bytes: &[u8]) -> Result<(), String> {
    let authored =
        noko_workflow::validate::validate_authored_bytes(bytes).map_err(|e| format!("{e:?}"))?;
    let definition = noko_workflow::model::WorkflowDefinition::materialize(authored)
        .map_err(|e| e.to_string())?;
    let catalog = noko_workflow::validate::PluginCatalog::default();
    let context = noko_workflow::validate::ValidationContext {
        catalog: &catalog,
        actions: &[],
    };
    noko_workflow::validate::DefaultValidator
        .validate(definition, &context)
        .map_err(|e| format!("{e:?}"))?;
    Ok(())
}
