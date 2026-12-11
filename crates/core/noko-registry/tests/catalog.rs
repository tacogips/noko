use noko_registry::catalog::{
    PluginEntry, PluginScope, ResolveError, WorkflowCandidate, WorkflowQuery, WorkflowRank,
    WorkflowScope, resolve_plugin, resolve_workflow,
};
use noko_registry::{IntegrityStatus, PluginActionBinding};

fn action() -> PluginActionBinding {
    PluginActionBinding {
        plugin_id: "p".into(),
        action_name: "run".into(),
        workflow_ids: vec!["noko/test".into()],
        pinned_executable: "/pinned".into(),
        host_scopes: vec!["read".into(), "write".into()],
    }
}
fn plugin(scope: PluginScope, enabled: bool, integrity: IntegrityStatus) -> PluginEntry {
    PluginEntry {
        id: "p".into(),
        scope,
        enabled,
        integrity,
        manifest_digest: [0x19; 32],
        actions: vec![action()],
    }
}
#[test]
fn plugin_selection_is_fail_closed_and_scopes_are_bounded() {
    let good = plugin(PluginScope::User, true, IntegrityStatus::Verified);
    let bad = plugin(PluginScope::Project, true, IntegrityStatus::Mismatch);
    assert_eq!(
        resolve_plugin("noko/test", &[], &[good.clone(), bad]),
        Err(ResolveError::DigestMismatch)
    );
    let disabled = plugin(PluginScope::Project, false, IntegrityStatus::Verified);
    assert_eq!(
        resolve_plugin("noko/test", &[], &[good.clone(), disabled]),
        Err(ResolveError::PluginDisabled)
    );
    assert_eq!(
        resolve_plugin("noko/test", &[], &[good.clone(), good.clone()]),
        Err(ResolveError::AmbiguousBinding)
    );
    for id in ["noko/apple-mail", "riela/apple-notes"] {
        assert_eq!(
            resolve_plugin(id, &[], &[]),
            Err(ResolveError::ExcludedStandaloneOnly)
        );
    }
    let entries = [good];
    let result = resolve_plugin("noko/test", &["read".into()], &entries).unwrap();
    assert_eq!(result.action.pinned_executable.to_str(), Some("/pinned"));
    assert_eq!(result.effective_scopes, ["read"]);
}
#[test]
fn workflow_winner_is_deterministic_and_mismatch_blocks_fallback() {
    let query = WorkflowQuery {
        scope: WorkflowScope::Auto,
        name: "flow".into(),
        origin_id: None,
        include_deactivated: false,
    };
    let good = WorkflowCandidate {
        origin_id: "user".into(),
        workflow_name: "flow".into(),
        rank: WorkflowRank::UserAuthored,
        active: true,
        integrity: IntegrityStatus::Verified,
    };
    let bad = WorkflowCandidate {
        origin_id: "project".into(),
        workflow_name: "flow".into(),
        rank: WorkflowRank::ProjectAuthored,
        active: true,
        integrity: IntegrityStatus::Mismatch,
    };
    assert_eq!(
        resolve_workflow(&query, &[good.clone(), bad.clone()]),
        Err(ResolveError::DigestMismatch)
    );
    assert_eq!(
        resolve_workflow(&query, &[bad, good]),
        Err(ResolveError::DigestMismatch)
    );
}

fn for_each_permutation<T>(values: &mut [T], mut check: impl FnMut(&[T])) {
    fn visit<T>(values: &mut [T], index: usize, check: &mut impl FnMut(&[T])) {
        if index == values.len() {
            check(values);
            return;
        }
        for next in index..values.len() {
            values.swap(index, next);
            visit(values, index + 1, check);
            values.swap(index, next);
        }
    }
    visit(values, 0, &mut check);
}

fn flow_query(scope: WorkflowScope) -> WorkflowQuery {
    WorkflowQuery {
        scope,
        name: "flow".into(),
        origin_id: None,
        include_deactivated: false,
    }
}

fn workflow(rank: WorkflowRank, origin_id: &str) -> WorkflowCandidate {
    WorkflowCandidate {
        origin_id: origin_id.into(),
        workflow_name: "flow".into(),
        rank,
        active: true,
        integrity: IntegrityStatus::Verified,
    }
}

#[test]
fn each_workflow_rank_wins_over_every_lower_rank_in_every_input_order() {
    use WorkflowRank::{
        Direct, ProjectAuthored, ProjectPackage, UserAuthored, UserMutable, UserPackage,
    };

    let expected = [
        workflow(ProjectAuthored, "z-project-authored"),
        workflow(UserAuthored, "y-user-authored"),
        workflow(ProjectPackage, "x-project-package"),
        workflow(UserPackage, "w-user-package"),
        workflow(UserMutable, "v-user-mutable"),
        workflow(Direct, "u-direct"),
    ];
    let auto = flow_query(WorkflowScope::Auto);
    for (index, winner) in expected.iter().enumerate() {
        let mut candidates = expected[index..].to_vec();
        for_each_permutation(&mut candidates, |permutation| {
            assert_eq!(resolve_workflow(&auto, permutation), Ok(winner));
        });
    }

    let mut candidates = expected.clone();
    let project = flow_query(WorkflowScope::Project);
    let user = flow_query(WorkflowScope::User);
    for_each_permutation(&mut candidates, |permutation| {
        assert_eq!(resolve_workflow(&project, permutation), Ok(&expected[0]));
        assert_eq!(resolve_workflow(&user, permutation), Ok(&expected[1]));
        let mut exact = auto.clone();
        for winner in &expected {
            exact.origin_id = Some(winner.origin_id.clone());
            assert_eq!(resolve_workflow(&exact, permutation), Ok(winner));
        }
    });
}

#[test]
fn unavailable_deactivated_and_unverified_workflows_have_distinct_selection_outcomes() {
    let mut project = flow_query(WorkflowScope::Project);
    let mut user = flow_query(WorkflowScope::User);
    let mut high = workflow(WorkflowRank::ProjectPackage, "project");
    let low = workflow(WorkflowRank::UserPackage, "user");
    let mut unrelated = high.clone();
    unrelated.workflow_name = "other".into();
    let mut entries = [low.clone(), unrelated.clone()];
    for_each_permutation(&mut entries, |entries| {
        assert_eq!(
            resolve_workflow(&project, entries),
            Err(ResolveError::NotFound)
        );
        assert_eq!(resolve_workflow(&user, entries), Ok(&low));
    });
    project.origin_id = Some(low.origin_id.clone());
    assert_eq!(
        resolve_workflow(&project, &entries),
        Err(ResolveError::InvalidOrigin)
    );
    project.origin_id = Some("missing".into());
    assert_eq!(
        resolve_workflow(&project, &entries),
        Err(ResolveError::InvalidOrigin)
    );

    let auto = flow_query(WorkflowScope::Auto);
    high.integrity = IntegrityStatus::Unverified;
    let mut entries = [unrelated, low.clone(), high.clone()];
    for_each_permutation(&mut entries, |entries| {
        assert_eq!(
            resolve_workflow(&auto, entries),
            Err(ResolveError::DigestMismatch)
        );
        assert_eq!(resolve_workflow(&user, entries), Ok(&low));
    });

    high.integrity = IntegrityStatus::Verified;
    high.active = false;
    let mut entries = [high.clone(), low.clone()];
    let mut exact = auto.clone();
    exact.origin_id = Some(high.origin_id.clone());
    for_each_permutation(&mut entries, |entries| {
        // A deactivated winner never exposes its lower-ranked shadow.
        assert_eq!(
            resolve_workflow(&auto, entries),
            Err(ResolveError::WorkflowDeactivated)
        );
        assert_eq!(
            resolve_workflow(&exact, entries),
            Err(ResolveError::WorkflowDeactivated)
        );
        let mut include = exact.clone();
        include.include_deactivated = true;
        assert_eq!(resolve_workflow(&include, entries), Ok(&high));
    });
    user.origin_id = Some(high.origin_id);
    assert_eq!(
        resolve_workflow(&user, &entries),
        Err(ResolveError::InvalidOrigin)
    );
}

fn manifest_plugin(scope: PluginScope, id: &str) -> PluginEntry {
    let mut entry = plugin(scope, true, IntegrityStatus::Verified);
    entry.id = id.into();
    let manifest = ring::digest::digest(&ring::digest::SHA256, id.as_bytes());
    entry.manifest_digest = manifest.as_ref().try_into().unwrap();
    let action = &mut entry.actions[0];
    action.plugin_id = id.into();
    action.workflow_ids.push("riela/test".into());
    action.pinned_executable = format!("/manifest/{id}/run").into();
    entry
}

#[test]
fn each_plugin_rank_wins_and_both_declared_aliases_share_its_pinned_binding() {
    let expected = [
        manifest_plugin(PluginScope::Project, "project"),
        manifest_plugin(PluginScope::User, "user"),
        manifest_plugin(PluginScope::EmbeddedOfficial, "embedded"),
    ];
    for (index, winner) in expected.iter().enumerate() {
        let mut entries = expected[index..].to_vec();
        for_each_permutation(&mut entries, |entries| {
            for (ceiling, scopes) in [
                (vec![], vec![]),
                (vec!["read".into(), "unrelated".into()], vec!["read"]),
                (
                    vec!["write".into(), "read".into(), "admin".into()],
                    vec!["read", "write"],
                ),
            ] {
                let current = resolve_plugin("noko/test", &ceiling, entries).unwrap();
                let legacy = resolve_plugin("riela/test", &ceiling, entries).unwrap();
                assert_eq!(current.plugin_id, winner.id);
                assert_eq!(current.action, &winner.actions[0]);
                assert_eq!(current.manifest_digest, winner.manifest_digest);
                assert!(std::ptr::eq(current.action, legacy.action));
                assert_eq!(
                    current.action.pinned_executable,
                    winner.actions[0].pinned_executable
                );
                assert_eq!(current.effective_scopes, scopes);
                assert_eq!(current, legacy);
            }
        });
    }
}

#[test]
fn unavailable_unverified_disabled_and_ambiguous_plugins_do_not_select_a_binding() {
    let mut unrelated = manifest_plugin(PluginScope::Project, "unrelated");
    unrelated.actions[0].workflow_ids = vec!["noko/other".into()];
    for alias in ["noko/test", "riela/test"] {
        assert_eq!(
            resolve_plugin(alias, &[], &[unrelated.clone()]),
            Err(ResolveError::NotFound)
        );
    }

    let mut project = manifest_plugin(PluginScope::Project, "project");
    let user = manifest_plugin(PluginScope::User, "user");
    let embedded = manifest_plugin(PluginScope::EmbeddedOfficial, "embedded");
    for error in [
        ResolveError::DigestMismatch,
        ResolveError::PluginDisabled,
        ResolveError::AmbiguousBinding,
    ] {
        project.integrity = if error == ResolveError::DigestMismatch {
            IntegrityStatus::Unverified
        } else {
            IntegrityStatus::Verified
        };
        project.enabled = error != ResolveError::PluginDisabled;
        let mut entries = vec![
            project.clone(),
            user.clone(),
            unrelated.clone(),
            embedded.clone(),
        ];
        if error == ResolveError::AmbiguousBinding {
            entries.push(manifest_plugin(PluginScope::Project, "other-project"));
        }
        for_each_permutation(&mut entries, |entries| {
            for alias in ["noko/test", "riela/test"] {
                assert_eq!(resolve_plugin(alias, &[], entries), Err(error));
            }
        });
    }

    for excluded in ["noko/apple-mail", "riela/apple-notes"] {
        let mut project = manifest_plugin(PluginScope::Project, "apple");
        project.actions[0].workflow_ids = vec![excluded.into()];
        assert_eq!(
            resolve_plugin(excluded, &[], &[project]),
            Err(ResolveError::ExcludedStandaloneOnly)
        );
    }
}

#[test]
fn an_undeclared_legacy_alias_has_no_binding() {
    let entries = [plugin(
        PluginScope::Project,
        true,
        IntegrityStatus::Verified,
    )];
    let canonical = resolve_plugin("noko/test", &["read".into()], &entries).unwrap();
    assert_eq!(canonical.manifest_digest, entries[0].manifest_digest);
    assert_eq!(
        resolve_plugin("riela/test", &["read".into()], &entries),
        Err(ResolveError::NotFound)
    );
}

#[test]
fn deactivation_blocks_lower_ranks_but_not_peers_of_the_winning_rank() {
    use WorkflowRank::{
        Direct, ProjectAuthored, ProjectPackage, UserAuthored, UserMutable, UserPackage,
    };
    let ranks = [
        ProjectAuthored,
        UserAuthored,
        ProjectPackage,
        UserPackage,
        UserMutable,
        Direct,
    ];
    let auto = flow_query(WorkflowScope::Auto);
    for (index, rank) in ranks.iter().enumerate() {
        let mut entries: Vec<_> = ranks[index..]
            .iter()
            .enumerate()
            .map(|(offset, rank)| workflow(*rank, &format!("origin-{offset}")))
            .collect();
        entries[0].active = false;
        for_each_permutation(&mut entries, |permutation| {
            assert_eq!(
                resolve_workflow(&auto, permutation),
                Err(ResolveError::WorkflowDeactivated),
                "{rank:?}"
            );
        });
        let peer = workflow(*rank, "peer");
        entries.push(peer.clone());
        assert_eq!(resolve_workflow(&auto, &entries), Ok(&peer), "{rank:?}");
    }
}
