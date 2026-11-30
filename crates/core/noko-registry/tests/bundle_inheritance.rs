use std::{collections::BTreeMap, path::PathBuf};

use noko_registry::bundle::{
    extends::{BundleLayer, resolve_workflow},
    loader::{AuthoredOverlay, BundleReader, LoadError},
};

fn layer(directory: &str, json: &str) -> BundleLayer {
    BundleLayer {
        reader: BundleReader::Overlay(
            AuthoredOverlay::new(BTreeMap::from([(
                "workflow.json".into(),
                json.as_bytes().to_vec(),
            )]))
            .unwrap(),
        ),
        canonical_dir: PathBuf::from(directory),
    }
}

#[test]
fn bundle_inheritance_merges_and_rejects_invalid_graphs() {
    let child = || {
        layer(
            "/child",
            r#"{"id":"child","extends":"base","nodes":[{"id":"child-node","kind":"agent"}]}"#,
        )
    };
    let merged = resolve_workflow(child(), None, 4096, |_| {
        Ok(layer(
            "/base",
            r#"{"id":"base","nodes":[{"id":"base-node","kind":"agent"}]}"#,
        ))
    })
    .unwrap();
    assert_eq!(merged.id.as_str(), "child");
    assert_eq!(merged.nodes.len(), 2);
    assert!(merged.extends.is_none());

    assert!(
        resolve_workflow(child(), None, 4096, |_| {
            Ok(layer("/base", r#"{"id":"wrong"}"#))
        })
        .is_err()
    );
    assert!(
        resolve_workflow(child(), None, 4096, |_| Err(
            LoadError::MissingOverlayFile.into()
        ))
        .is_err()
    );
    assert!(
        resolve_workflow(child(), None, 4096, |id| {
            if id.as_str() == "base" {
                Ok(layer("/base", r#"{"id":"base","extends":"child"}"#))
            } else {
                Ok(child())
            }
        })
        .is_err()
    );
}
