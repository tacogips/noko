//! Authorization stays bound to the store that supplied the resolution.

use super::*;
use crate::{
    manifest::{MANIFEST_FILE, Platform},
    registry::PluginRecord,
};
use std::{fs, os::unix::fs::PermissionsExt};

fn source(root: &Path, version: &str, workflow: &str) {
    fs::create_dir_all(root.join("bin")).unwrap();
    let executable = root.join("bin/run");
    fs::write(&executable, "#!/bin/sh\nexit 0\n").unwrap();
    fs::set_permissions(&executable, fs::Permissions::from_mode(0o700)).unwrap();
    fs::write(
        root.join(MANIFEST_FILE),
        format!(
            "id = \"fixture\"\nname = \"Fixture\"\nversion = \"{version}\"\n[[actions]]\nname = \"run\"\nexecutable = \"bin/run\"\nworkflow_ids = [\"{workflow}\"]\n"
        ),
    )
    .unwrap();
}

fn admission() -> PluginAdmission {
    PluginAdmission::new(Platform::DarwinArm64, "1.0.0".parse().unwrap(), None).unwrap()
}

fn link(store: &PluginStore, admission: &PluginAdmission, root: &Path) -> PluginRecord {
    PluginLifecycle::new(store, admission)
        .link(root, "2025-01-02T03:04:05Z".parse().unwrap())
        .unwrap()
}

fn host(base: &Path) -> PluginLaunchHost {
    PluginLaunchHost {
        app_root: base.join("app"),
        owner_home: base.join("owner"),
        worker_executable: base.join("noko"),
        api_url: None,
        build_runtime_parent: None,
        build_tools: Default::default(),
    }
}

fn resolve(stores: &[&PluginStore], admission: &PluginAdmission) -> Box<ResolvedAction> {
    match PluginResolver::new(stores, admission)
        .resolve("noko/fixture-run")
        .unwrap()
    {
        ResolvedWorkflowAction::External(action) => action,
        ResolvedWorkflowAction::Builtin(_) => panic!("expected external action"),
    }
}

fn authorization<'a>(resolved: &'a ResolvedAction, digest: &'a str) -> AuthorizedAction<'a> {
    AuthorizedAction {
        workflow: resolved.workflow_id(),
        plugin: resolved.plugin_id(),
        action: resolved.action_name(),
        version: "1.0.0",
        manifest_digest: digest,
        executable: resolved.pinned_executable(),
        resolved,
    }
}

#[test]
fn authorization_does_not_carry_over_to_another_store() {
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let root = base.join("source");
    source(&root, "1.0.0", "noko/fixture-run");
    let first = PluginStore::create(&base.join("first")).unwrap();
    let second = PluginStore::create(&base.join("second")).unwrap();
    let admission = admission();
    let record = link(&first, &admission, &root);
    let stores = [&first, &second];
    let authorized_resolution = resolve(&stores, &admission);

    // The same source and manifest now resolve from a different store.
    first
        .update(|snapshot| {
            snapshot.remove(record.id());
            Ok(())
        })
        .unwrap();
    link(&second, &admission, &root);
    let current = resolve(&stores, &admission);

    let registry = PluginInvocationRegistry::new();
    let host = host(&base);
    let launcher = PluginLauncher::new(&registry, &stores, &admission, &host, &|_| {
        Ok(Box::new(()) as Box<dyn Send>)
    });
    let digest = record.manifest_digest().to_string();
    assert_eq!(
        launcher.check_authorized(&current, &authorization(&authorized_resolution, &digest)),
        Err(PluginLaunchError::EntryUnavailable)
    );
    assert_eq!(
        launcher.check_authorized(&current, &authorization(&current, &digest)),
        Ok(())
    );
}

#[test]
fn digest_recorded_in_another_store_does_not_authorize() {
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let winning_root = base.join("winning-source");
    let other_root = base.join("other-source");
    source(&winning_root, "1.0.0", "noko/fixture-run");
    source(&other_root, "1.0.0", "noko/fixture-other");
    let winning = PluginStore::create(&base.join("winning")).unwrap();
    let other = PluginStore::create(&base.join("other")).unwrap();
    let admission = admission();
    let winning_digest = link(&winning, &admission, &winning_root)
        .manifest_digest()
        .to_string();
    let other_digest = link(&other, &admission, &other_root)
        .manifest_digest()
        .to_string();
    assert_ne!(winning_digest, other_digest);

    let registry = PluginInvocationRegistry::new();
    let host = host(&base);
    for stores in [[&winning, &other], [&other, &winning]] {
        let resolved = resolve(&stores, &admission);
        let launcher = PluginLauncher::new(&registry, &stores, &admission, &host, &|_| {
            Ok(Box::new(()) as Box<dyn Send>)
        });
        assert_eq!(
            launcher.check_authorized(&resolved, &authorization(&resolved, &other_digest)),
            Err(PluginLaunchError::EntryUnavailable)
        );
        assert_eq!(
            launcher.check_authorized(&resolved, &authorization(&resolved, &winning_digest)),
            Ok(())
        );
    }
}

fn current_authorization(
    stores: &[&PluginStore],
    admission: &PluginAdmission,
    base: &Path,
) -> Result<(), PluginLaunchError> {
    let resolved = resolve(stores, admission);
    let digest = resolved.manifest_digest();
    let registry = PluginInvocationRegistry::new();
    let host = host(base);
    PluginLauncher::new(&registry, stores, admission, &host, &|_| {
        Ok(Box::new(()) as Box<dyn Send>)
    })
    .check_authorized(&resolved, &authorization(&resolved, &digest))
}

fn disable(store: &PluginStore, admission: &PluginAdmission, record: &PluginRecord) {
    PluginLifecycle::new(store, admission)
        .disable(record.id(), "2025-01-03T03:04:05Z".parse().unwrap())
        .unwrap();
}

#[test]
fn disabled_link_of_the_same_root_in_another_store_is_ignored() {
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let root = base.join("source");
    source(&root, "1.0.0", "noko/fixture-run");
    let winning = PluginStore::create(&base.join("winning")).unwrap();
    let other = PluginStore::create(&base.join("other")).unwrap();
    let admission = admission();
    link(&winning, &admission, &root);
    let record = link(&other, &admission, &root);
    disable(&other, &admission, &record);

    for stores in [[&winning, &other], [&other, &winning]] {
        assert_eq!(current_authorization(&stores, &admission, &base), Ok(()));
    }
}

#[test]
fn stale_disabled_link_in_another_store_is_ignored() {
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let root = base.join("source");
    source(&root, "1.0.0", "noko/fixture-run");
    let winning = PluginStore::create(&base.join("winning")).unwrap();
    let other = PluginStore::create(&base.join("other")).unwrap();
    let admission = admission();
    let stale = link(&other, &admission, &root);
    disable(&other, &admission, &stale);
    let manifest = root.join(MANIFEST_FILE);
    let changed = format!("{}# changed\n", fs::read_to_string(&manifest).unwrap());
    fs::write(&manifest, changed).unwrap();
    let current = link(&winning, &admission, &root);
    assert_ne!(stale.manifest_digest(), current.manifest_digest());

    for stores in [[&winning, &other], [&other, &winning]] {
        assert_eq!(current_authorization(&stores, &admission, &base), Ok(()));
    }
}

#[test]
fn winning_store_listed_twice_still_authorizes() {
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let root = base.join("source");
    source(&root, "1.0.0", "noko/fixture-run");
    let winning = PluginStore::create(&base.join("winning")).unwrap();
    let admission = admission();
    link(&winning, &admission, &root);
    let reopened = PluginStore::open(&base.join("winning")).unwrap();

    for stores in [[&winning, &winning], [&winning, &reopened]] {
        assert_eq!(current_authorization(&stores, &admission, &base), Ok(()));
    }
}
