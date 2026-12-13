use noko_registry::{
    bundle::{
        noderef::{NodeRefError, SharedNodeSource},
        resolved::{BundleSource, load_bundle},
    },
    definition::{Document, DocumentError},
};
use serde_json::{Value, json};
use std::{collections::BTreeMap, fs, path::PathBuf};

struct NoShared;

impl SharedNodeSource for NoShared {
    fn check_activation(&self, _: &str) -> Result<(), NodeRefError> {
        Err(NodeRefError::Source("unexpected reference".into()))
    }

    fn load_node(&self, _: &str, _: &str) -> Result<Value, NodeRefError> {
        Err(NodeRefError::Source("unexpected reference".into()))
    }
}

const SOURCE: &str =
    "{\n  \"id\" : \"demo\", \"nodeRegistry\": [{\"id\":\"run\", \"nodeFile\":\"node.json\"}]\n}\n";
const NODE: &str = "{\"nodeType\": \"agent\", \"promptTemplateFile\":\"prompt.md\", \"promptVariants\":{\"short\":{\"systemPromptTemplateFile\":\"variant.md\"}}}\n ";
const PROMPT: &str = "the original prompt\r\n";
const VARIANT: &str = "variant prompt";

fn files() -> BTreeMap<String, String> {
    [
        ("workflow.json", SOURCE),
        ("node.json", NODE),
        ("prompt.md", PROMPT),
        ("variant.md", VARIANT),
    ]
    .into_iter()
    .map(|(path, text)| (path.into(), text.into()))
    .collect()
}

#[test]
fn definition_document_captures_exact_authored_text_from_the_loaded_source() {
    let temp = tempfile::tempdir().unwrap();
    let directory = temp.path().canonicalize().unwrap();
    for (path, text) in files() {
        fs::write(directory.join(path), text).unwrap();
    }
    let bundle = load_bundle(
        BundleSource::direct(&directory)
            .unwrap()
            .with_definition_capture(),
        None,
        None,
        4096,
        &NoShared,
        |_| unreachable!(),
    )
    .unwrap();
    fs::write(directory.join("workflow.json"), r#"{"id":"after"}"#).unwrap();
    fs::write(directory.join("prompt.md"), "after").unwrap();

    let document = Document::from_bundle(&bundle).unwrap();
    assert_eq!(document.authored_files, files());
    assert_eq!(document.runtime.workflow.id.as_str(), "demo");
    let payload = document.runtime.node_payloads.values().next().unwrap();
    assert_eq!(payload["promptTemplate"], PROMPT);
    assert_eq!(
        payload["promptVariants"]["short"]["systemPromptTemplate"],
        VARIANT
    );

    let bytes = document.canonical_bytes().unwrap();
    assert!(bytes.starts_with(b"{\"authoredFiles\":"));
    let wire: Value = serde_json::from_slice(&bytes).unwrap();
    assert_eq!(wire["formatVersion"], 1);
    assert_eq!(wire["authoredFiles"]["workflow.json"], SOURCE);
    assert_eq!(Document::decode(&bytes).unwrap(), document);
    assert_eq!(document.digest().unwrap().len(), 64);
}

#[test]
fn definition_document_preserves_unchanged_json_and_prettifies_changed_json() {
    let bundle = load_bundle(
        BundleSource::overlay(
            PathBuf::from("/overlay"),
            Document::overlay(files()).unwrap(),
        )
        .unwrap()
        .with_definition_capture(),
        None,
        None,
        4096,
        &NoShared,
        |_| unreachable!(),
    )
    .unwrap();
    let document = Document::from_bundle(&bundle).unwrap();
    let mut view = document.authored_view().unwrap();
    assert_eq!(
        Document::files_from_view(&view, &document.authored_files).unwrap(),
        files()
    );
    view["node.json"]["promptTemplate"] = json!("updated");
    view["prompt.md"] = json!("new text without newline");
    let changed = Document::files_from_view(&view, &document.authored_files).unwrap();
    assert_eq!(changed["workflow.json"], SOURCE);
    assert_eq!(changed["variant.md"], VARIANT);
    assert_eq!(changed["prompt.md"], "new text without newline");
    assert!(changed["node.json"].starts_with("{\n  \"nodeType\":"));
    assert!(changed["node.json"].ends_with("}\n"));
    assert_eq!(
        serde_json::from_str::<Value>(&changed["node.json"]).unwrap(),
        view["node.json"]
    );
}

#[test]
fn definition_document_overlay_is_exact_and_cannot_fall_through_to_disk() {
    let temp = tempfile::tempdir().unwrap();
    let directory = temp.path().canonicalize().unwrap();
    fs::write(directory.join("prompt.md"), "disk prompt").unwrap();
    let mut missing = files();
    missing.remove("prompt.md");
    let load = |files| {
        load_bundle(
            BundleSource::overlay(directory.clone(), Document::overlay(files).unwrap())
                .unwrap()
                .with_definition_capture(),
            None,
            None,
            4096,
            &NoShared,
            |_| unreachable!(),
        )
    };
    assert!(load(missing).is_err());

    let mut extra = files();
    extra.insert("unused.txt".into(), "extra".into());
    assert!(matches!(
        Document::from_bundle(&load(extra).unwrap()),
        Err(DocumentError::IncompleteOverlay)
    ));
    for invalid in ["../escape", "/absolute", "a//b", "a/./b", r"a\b"] {
        assert!(matches!(
            Document::overlay(BTreeMap::from([(invalid.into(), "text".into())])),
            Err(DocumentError::InvalidPath(_))
        ));
    }
}

#[test]
fn definition_document_keeps_inherited_payloads_but_not_inherited_authored_files() {
    let authored = r#"{"id":"derived","extends":"demo"}"#;
    let root = BundleSource::overlay(
        PathBuf::from("/root"),
        Document::overlay(BTreeMap::from([("workflow.json".into(), authored.into())])).unwrap(),
    )
    .unwrap();
    let bundle = load_bundle(
        root.with_definition_capture(),
        None,
        None,
        4096,
        &NoShared,
        |_| {
            Ok(
                BundleSource::overlay(PathBuf::from("/base"), Document::overlay(files()).unwrap())
                    .unwrap(),
            )
        },
    )
    .unwrap();
    let document = Document::from_bundle(&bundle).unwrap();
    assert_eq!(
        document.authored_files,
        BTreeMap::from([("workflow.json".into(), authored.into())])
    );
    assert_eq!(document.runtime.workflow.id.as_str(), "derived");
    assert_eq!(
        document.runtime.node_payloads.values().next().unwrap()["promptTemplate"],
        PROMPT
    );
}

#[test]
fn derived_definition_authors_only_its_declaration() {
    const DECLARATION: &str = r#"{"workflowId":"child","extends":{"workflowId":"base"}}"#;
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let (child, base) = (root.join("child"), root.join("base"));
    fs::create_dir_all(&child).unwrap();
    fs::create_dir_all(&base).unwrap();
    fs::write(child.join("workflow.json"), DECLARATION).unwrap();
    fs::write(
        base.join("workflow.json"),
        r#"{"id":"base","nodeRegistry":[{"id":"run","nodeFile":"node.json"}]}"#,
    )
    .unwrap();
    fs::write(base.join("node.json"), NODE).unwrap();
    fs::write(base.join("prompt.md"), PROMPT).unwrap();
    fs::write(base.join("variant.md"), VARIANT).unwrap();
    let bundle = load_bundle(
        BundleSource::direct(&child)
            .unwrap()
            .with_definition_capture(),
        None,
        None,
        4096,
        &NoShared,
        |_| Ok(BundleSource::direct(&base)?),
    )
    .unwrap();

    let document = Document::from_bundle(&bundle).unwrap();
    assert!(document.is_derived());
    assert_eq!(
        document.authored_files,
        BTreeMap::from([("workflow.json".to_owned(), DECLARATION.to_owned())])
    );
    assert_eq!(document.runtime.workflow.id.as_str(), "child");
    let payload = document.runtime.node_payloads.values().next().unwrap();
    assert_eq!(payload["promptTemplate"], PROMPT);
    let bytes = document.canonical_bytes().unwrap();
    assert_eq!(Document::decode(&bytes).unwrap(), document);

    // The declaration must name the runtime workflow, and stands alone.
    let mut other: Value = serde_json::from_slice(&bytes).unwrap();
    other["authoredFiles"]["workflow.json"] =
        json!(r#"{"workflowId":"other","extends":{"workflowId":"base"}}"#);
    assert!(Document::decode(&serde_json::to_vec(&other).unwrap()).is_err());
    let mut extra: Value = serde_json::from_slice(&bytes).unwrap();
    extra["authoredFiles"]["node.json"] = json!(NODE);
    assert!(Document::decode(&serde_json::to_vec(&extra).unwrap()).is_err());
}
