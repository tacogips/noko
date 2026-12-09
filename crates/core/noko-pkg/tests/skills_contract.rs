#![cfg(unix)]

use noko_fsafe::Root;
use noko_pkg::{
    manifest::{INTEGRITY_FORMAT, SkillVendor, WorkflowManifest},
    skills::{
        ProjectionKind, SkillError, SkillScope, plan_skill_projections,
        preflight_skill_projections, stage_skill_projection,
    },
};
use serde_json::{Value, json};
use std::{
    fs,
    os::unix::fs::{PermissionsExt, symlink},
    path::Path,
};

fn manifest(mut value: Value) -> WorkflowManifest {
    value["version"] = json!("1.0.0");
    value["integrity"] = json!({"algorithm": "sha256", "format": INTEGRITY_FORMAT,
        "digest": format!("sha256:{}", "0".repeat(64))});
    WorkflowManifest::decode(&serde_json::to_vec(&value).unwrap()).unwrap()
}

fn write(root: &Path, leaf: &str, bytes: &[u8]) {
    let target = root.join(leaf);
    fs::create_dir_all(target.parent().unwrap()).unwrap();
    fs::write(target, bytes).unwrap();
}

fn open(root: &Path) -> Root {
    Root::open(root, true, None).unwrap()
}

fn private_stage(root: &Path) -> Root {
    fs::create_dir(root).unwrap();
    fs::set_permissions(root, fs::Permissions::from_mode(0o700)).unwrap();
    open(root)
}

#[test]
fn skills_plan_all_five_vendors_and_only_stage_the_chosen_targets() {
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let source = base.join("package");
    let project = base.join("project");
    let stage_path = base.join(".noko-skill-stage-fixture");
    fs::create_dir(&project).unwrap();
    fs::write(project.join("unrelated"), b"unrelated").unwrap();

    for leaf in [
        "skills/codex/sample/SKILL.md",
        "skills/claude/review/SKILL.md",
        "skills/cursor/lint.mdc",
        "skills/agents/AGENTS.md",
        "skills/gemini/GEMINI.md",
        "explicit/SKILL.md",
        "explicit/examples/one.md",
        "explicit/.git/skipped",
        "skills/unknown/data.txt",
        "skills/claude/no-marker/ignored.md",
    ] {
        write(&source, leaf, leaf.as_bytes());
    }
    let manifest = manifest(json!({
        "name":"fixture", "skillDirectory":"skills",
        "skills":[{"vendor":"codex","name":"sample","sourcePath":"explicit/SKILL.md"}]
    }));
    let package = open(&source);
    let plans = plan_skill_projections(
        &package,
        &manifest,
        SkillScope::Project {
            working_directory: &project,
        },
    )
    .unwrap();
    assert_eq!(
        plans
            .iter()
            .map(|plan| (
                plan.vendor(),
                plan.kind(),
                plan.destination()
                    .strip_prefix(&project)
                    .unwrap()
                    .to_str()
                    .unwrap(),
                plan.source(),
            ))
            .collect::<Vec<_>>(),
        [
            (
                SkillVendor::Agents,
                ProjectionKind::File,
                ".agents/skills/agents/AGENTS.md",
                "skills/agents/AGENTS.md"
            ),
            (
                SkillVendor::Claude,
                ProjectionKind::Directory,
                ".claude/skills/review",
                "skills/claude/review"
            ),
            (
                SkillVendor::Codex,
                ProjectionKind::Directory,
                ".codex/skills/sample",
                "explicit"
            ),
            (
                SkillVendor::Cursor,
                ProjectionKind::File,
                ".cursor/rules/lint.mdc",
                "skills/cursor/lint.mdc"
            ),
            (
                SkillVendor::Gemini,
                ProjectionKind::File,
                ".gemini/skills/gemini/GEMINI.md",
                "skills/gemini/GEMINI.md"
            ),
        ]
    );
    let targets = preflight_skill_projections(&plans, false).unwrap();
    assert!(targets.iter().all(|target| target.entry().is_none()));
    let stage = private_stage(&stage_path);
    for (index, plan) in plans.iter().enumerate() {
        let stage_rel =
            stage_skill_projection(plan, &package, &stage, &format!("slot-{index}")).unwrap();
        let staged = stage_path.join(&stage_rel);
        let marker = match plan.kind() {
            ProjectionKind::Directory => staged.join("SKILL.md"),
            ProjectionKind::File => staged,
        };
        let expected = if plan.kind() == ProjectionKind::Directory {
            format!("{}/SKILL.md", plan.source())
        } else {
            plan.source().to_owned()
        };
        assert_eq!(fs::read(&marker).unwrap(), expected.as_bytes());
        assert!(!plan.destination().exists());
        assert!(stage_skill_projection(plan, &package, &stage, &format!("slot-{index}")).is_err());
        assert_eq!(fs::read(marker).unwrap(), expected.as_bytes());
    }
    assert_eq!(
        fs::read(stage_path.join("slot-2/projection/examples/one.md")).unwrap(),
        b"explicit/examples/one.md"
    );
    assert!(!stage_path.join("slot-2/projection/.git").exists());
    for target in &targets {
        target.require_unchanged().unwrap();
    }
    assert_eq!(fs::read(project.join("unrelated")).unwrap(), b"unrelated");
    assert_eq!(fs::read_dir(&project).unwrap().count(), 1);

    let home = base.join("home");
    fs::create_dir(&home).unwrap();
    let codex_home = home.join("configured-codex");
    let user_plans = plan_skill_projections(
        &package,
        &manifest,
        SkillScope::User {
            home_directory: &home,
            codex_home: Some(&codex_home),
        },
    )
    .unwrap();
    assert_eq!(
        user_plans
            .iter()
            .map(|plan| plan
                .destination()
                .strip_prefix(&home)
                .unwrap()
                .to_str()
                .unwrap())
            .collect::<Vec<_>>(),
        [".claude/skills/review", "configured-codex/skills/sample"]
    );
    assert!(
        preflight_skill_projections(&user_plans, false)
            .unwrap()
            .iter()
            .all(|target| target.entry().is_none())
    );
    assert!(!codex_home.exists());
}

#[test]
fn skill_overwrite_is_explicit_exact_and_leaves_live_changes_for_the_transaction() {
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let source = base.join("package");
    let project = base.join("project");
    let stage_base = base.join(".noko-skill-stage-fixture");
    write(&source, "rules/AGENTS.md", b"new rules");
    write(&project, ".agents/skills/rules/AGENTS.md", b"existing");
    write(&project, "AGENTS.md", b"untouched");
    let manifest = manifest(json!({
        "name":"fixture","skills":[{"vendor":"agents","name":"rules","sourcePath":"rules"}]
    }));
    let package = open(&source);
    let plans = plan_skill_projections(
        &package,
        &manifest,
        SkillScope::Project {
            working_directory: &project,
        },
    )
    .unwrap();
    let target = project.join(".agents/skills/rules/AGENTS.md");
    assert!(
        matches!(preflight_skill_projections(&plans, false), Err(SkillError::DestinationExists(path)) if path == target)
    );
    let snapshots = preflight_skill_projections(&plans, true).unwrap();
    assert_eq!(snapshots[0].destination(), target);
    assert!(snapshots[0].entry().is_some());

    let stage = private_stage(&stage_base);
    let slot = stage_skill_projection(&plans[0], &package, &stage, "agents").unwrap();
    assert_eq!(fs::read(stage_base.join(slot)).unwrap(), b"new rules");
    assert_eq!(fs::read(&target).unwrap(), b"existing");
    assert_eq!(fs::read(project.join("AGENTS.md")).unwrap(), b"untouched");
    snapshots[0].require_unchanged().unwrap();
    fs::write(&target, b"new unrelated editor change").unwrap();
    assert!(
        matches!(snapshots[0].require_unchanged(), Err(SkillError::TargetChanged(path)) if path == target)
    );

    write(&source, "rules/AGENTS.md", b"changed source after planning");
    assert!(stage_skill_projection(&plans[0], &package, &stage, "drifted").is_err());
    assert!(!stage_base.join("drifted").exists());
}

#[test]
fn skills_fail_closed_on_bad_sources_aliased_targets_and_symlinked_live_parents() {
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let source = base.join("package");
    let project = base.join("project");
    let outside = base.join("outside");
    fs::create_dir(&project).unwrap();
    fs::create_dir(&outside).unwrap();
    write(&source, "rules/good.mdc", b"rule");
    write(&source, ".git/ignored.mdc", b"ignored");
    write(&outside, "outside.mdc", b"unrelated");
    symlink(outside.join("outside.mdc"), source.join("rules/alias.mdc")).unwrap();
    let package = open(&source);
    let scope = SkillScope::Project {
        working_directory: &project,
    };

    for (name, source) in [
        ("../bad", "rules/good.mdc"),
        ("hidden", ".git/ignored.mdc"),
        ("case", ".GIT/ignored.mdc"),
        ("alias", "rules/alias.mdc"),
        ("missing", "rules/missing.mdc"),
    ] {
        let crafted = manifest(
            json!({"name":"fixture","skills":[{"vendor":"cursor","name":name,"sourcePath":source}]}),
        );
        assert!(
            plan_skill_projections(&package, &crafted, scope).is_err(),
            "{name}"
        );
    }
    let duplicate = manifest(json!({
        "name":"fixture","skills":[
            {"vendor":"cursor","name":"Example","sourcePath":"rules/good.mdc"},
            {"vendor":"cursor","name":"example","sourcePath":"rules/good.mdc"}
        ]
    }));
    assert!(matches!(
        plan_skill_projections(&package, &duplicate, scope),
        Err(SkillError::ConflictingTarget(_))
    ));

    let valid = manifest(
        json!({"name":"fixture","skills":[{"vendor":"cursor","name":"good","sourcePath":"rules/good.mdc"}]}),
    );
    let plans = plan_skill_projections(&package, &valid, scope).unwrap();
    assert!(matches!(
        preflight_skill_projections([&plans[0], &plans[0]], true),
        Err(SkillError::ConflictingTarget(_))
    ));
    let before = preflight_skill_projections(&plans, true).unwrap();
    symlink(&outside, project.join(".cursor")).unwrap();
    assert!(preflight_skill_projections(&plans, true).is_err());
    assert!(before[0].require_unchanged().is_err());
    assert!(!outside.join("rules").exists());
    assert_eq!(fs::read(outside.join("outside.mdc")).unwrap(), b"unrelated");

    fs::remove_file(project.join(".cursor")).unwrap();
    write(
        &project,
        ".cursor/rules/GOOD.mdc",
        b"independent authored rule",
    );
    if project.join(".cursor/rules/good.mdc").exists() {
        assert!(matches!(
            preflight_skill_projections(&plans, true),
            Err(SkillError::InvalidDestination(_))
        ));
    } else {
        assert!(
            preflight_skill_projections(&plans, true).unwrap()[0]
                .entry()
                .is_none()
        );
    }
    assert_eq!(
        fs::read(project.join(".cursor/rules/GOOD.mdc")).unwrap(),
        b"independent authored rule"
    );
}

#[test]
fn skill_targets_cannot_nest_through_a_configured_vendor_home() {
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let source = base.join("package");
    let home = base.join("home");
    let codex = home.join(".claude/skills/review");
    fs::create_dir(&home).unwrap();
    write(&source, "first/SKILL.md", b"first");
    write(&source, "second/SKILL.md", b"second");
    let package = open(&source);
    let declared = manifest(json!({
       "name":"fixture", "skills":[
           {"vendor":"codex","name":"generate","sourcePath":"first"},
           {"vendor":"claude","name":"review","sourcePath":"second"}
       ]
    }));
    assert!(matches!(
        plan_skill_projections(
            &package, &declared, SkillScope::User {home_directory: &home, codex_home: Some(&codex)}
        ),
        Err(SkillError::ConflictingTarget(path)) if path == codex
    ));
    assert!(!codex.exists());
}

#[test]
fn instruction_file_skills_never_target_the_project_root_documents() {
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let source = base.join("package");
    let project = base.join("project");
    write(&source, "a/AGENTS.md", b"package agents");
    write(&source, "g/GEMINI.md", b"package gemini");
    write(&project, "AGENTS.md", b"user agents");
    write(&project, "GEMINI.md", b"user gemini");
    // Names chosen to look like the root documents must still be namespaced.
    let manifest = manifest(json!({
        "name":"fixture","skills":[
            {"vendor":"agents","name":"AGENTS.md","sourcePath":"a"},
            {"vendor":"agents","name":"review","sourcePath":"a"},
            {"vendor":"gemini","name":"review","sourcePath":"g"}
        ]
    }));
    let plans = plan_skill_projections(
        &open(&source),
        &manifest,
        SkillScope::Project {
            working_directory: &project,
        },
    )
    .unwrap();
    let mut destinations: Vec<_> = plans
        .iter()
        .map(|plan| plan.destination().strip_prefix(&project).unwrap())
        .collect();
    destinations.sort();
    assert_eq!(
        destinations,
        [
            Path::new(".agents/skills/AGENTS.md/AGENTS.md"),
            Path::new(".agents/skills/review/AGENTS.md"),
            Path::new(".gemini/skills/review/GEMINI.md"),
        ]
    );
    // No overwrite authority is needed because the root documents are not targets.
    assert!(
        preflight_skill_projections(&plans, false)
            .unwrap()
            .iter()
            .all(|target| target.entry().is_none())
    );
}

#[test]
fn repeated_explicit_vendor_and_name_declarations_are_rejected() {
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let source = base.join("package");
    let project = base.join("project");
    fs::create_dir(&project).unwrap();
    write(&source, "first.mdc", b"first");
    write(&source, "second.mdc", b"second");
    let package = open(&source);
    for second in ["first.mdc", "second.mdc"] {
        let declared = manifest(json!({
            "name":"fixture","skills":[
                {"vendor":"cursor","name":"lint","sourcePath":"first.mdc"},
                {"vendor":"cursor","name":"lint","sourcePath":second}
            ]
        }));
        // User scope projects no cursor rules, but the manifest is still invalid.
        for scope in [
            SkillScope::Project {
                working_directory: &project,
            },
            SkillScope::User {
                home_directory: &project,
                codex_home: None,
            },
        ] {
            assert!(matches!(
                plan_skill_projections(&package, &declared, scope),
                Err(SkillError::DuplicateDeclaration { vendor: SkillVendor::Cursor, name })
                    if name == "lint"
            ));
        }
    }
}
