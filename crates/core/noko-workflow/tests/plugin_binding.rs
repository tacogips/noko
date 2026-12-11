use noko_workflow::{
    model::PluginId,
    plugin::{
        AuthorizedPluginTarget, PluginBindingError, PluginCatalog, ResolvedPluginAction,
        ValidationContext, bind_plugin,
    },
};
use std::path::PathBuf;

fn action(package: &str, version: &str, digest: &str) -> ResolvedPluginAction {
    ResolvedPluginAction {
        canonical_id: PluginId::new("publisher/custom").unwrap(),
        package_id: package.into(),
        action_name: "execute".into(),
        version: version.into(),
        integrity_digest: digest.into(),
        manifest_root: PathBuf::new(),
        entrypoint: PathBuf::new(),
        enabled: true,
    }
}

#[test]
fn custom_canonical_id_binds_exactly_and_filters_commitments_before_ambiguity() {
    let catalog = PluginCatalog::default();
    let actions = [action("first", "1", "a"), action("second", "2", "b")];
    let context = ValidationContext {
        catalog: &catalog,
        actions: &actions,
    };
    let id = PluginId::new("publisher/custom").unwrap();
    assert_eq!(
        bind_plugin(&id, None, None, &context),
        Err(PluginBindingError::Ambiguous)
    );
    assert!(matches!(bind_plugin(&id, Some("1"), Some("a"), &context),
        Ok(AuthorizedPluginTarget::ManifestAction { package_id, .. }) if package_id == "first"));
    assert_eq!(
        bind_plugin(&id, Some("1"), Some("b"), &context),
        Err(PluginBindingError::Missing)
    );
    assert_eq!(
        bind_plugin(
            &PluginId::new("publisher/other").unwrap(),
            None,
            None,
            &context
        ),
        Err(PluginBindingError::Missing)
    );
}
