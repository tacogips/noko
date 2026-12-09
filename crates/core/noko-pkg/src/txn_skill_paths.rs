//! Logical skill targets for a cross-root package transaction journal.
//!
//! The journal path constrains where a target may be placed. The coordinator
//! still authorizes each exact logical name from its verified plan or durable
//! recovery authority and opens the resolved parents without following links.

use crate::skills::{ProjectionKind, SkillScope};
use icu_normalizer::ComposingNormalizer;
use std::path::{Path, PathBuf};

const PREFIX: &str = ".txn-skill";

#[derive(Debug, thiserror::Error)]
pub(crate) enum SkillPathError {
    #[error("invalid or ambiguous configured skill scope")]
    Scope,
    #[error("invalid configured skill destination")]
    Destination,
    #[error("invalid logical skill journal path")]
    Logical,
}

#[derive(Clone, Copy)]
enum Layout {
    Directory,
    CursorRule,
    /// A fixed file name inside a directory named after the skill.
    NamedFile(&'static str),
}

struct Family {
    vendor: &'static str,
    base: PathBuf,
    layout: Layout,
}

impl Layout {
    fn leaf(self, name: &str) -> Option<String> {
        match self {
            Self::Directory if valid_name(name) => Some(name.into()),
            Self::CursorRule if valid_name(name) => Some(format!("{name}.mdc")),
            Self::NamedFile(file) if valid_name(name) => Some(format!("{name}/{file}")),
            _ => None,
        }
    }

    fn name(self, leaf: &str) -> Option<&str> {
        match self {
            Self::Directory if valid_name(leaf) => Some(leaf),
            Self::CursorRule => leaf.strip_suffix(".mdc").filter(|name| valid_name(name)),
            Self::NamedFile(expected) => leaf
                .split_once('/')
                .filter(|(name, file)| *file == expected && valid_name(name))
                .map(|(name, _)| name),
            _ => None,
        }
    }

    fn kind(self) -> ProjectionKind {
        match self {
            Self::Directory => ProjectionKind::Directory,
            Self::CursorRule | Self::NamedFile(_) => ProjectionKind::File,
        }
    }
}

/// Encode an already authorized, absolute projection destination.
pub(crate) fn logical_skill_path(
    scope: SkillScope<'_>,
    destination: &Path,
) -> Result<(String, ProjectionKind), SkillPathError> {
    if !canonical_absolute(destination) {
        return Err(SkillPathError::Destination);
    }
    let mut matched = None;
    for family in families(scope)? {
        let Ok(relative) = destination.strip_prefix(&family.base) else {
            continue;
        };
        let Some(name) = relative.to_str().and_then(|leaf| family.layout.name(leaf)) else {
            continue;
        };
        if matched.is_some() {
            return Err(SkillPathError::Destination);
        }
        matched = Some((
            format!("{PREFIX}/{}/{name}", family.vendor),
            family.layout.kind(),
        ));
    }
    matched.ok_or(SkillPathError::Destination)
}

/// Decode a canonical logical path using the separately configured scope.
pub(crate) fn resolve_skill_path(
    scope: SkillScope<'_>,
    logical: &str,
) -> Result<(PathBuf, ProjectionKind), SkillPathError> {
    let mut components = logical.split('/');
    let (Some(PREFIX), Some(vendor), Some(name), None) = (
        components.next(),
        components.next(),
        components.next(),
        components.next(),
    ) else {
        return Err(SkillPathError::Logical);
    };
    let family = families(scope)?
        .into_iter()
        .find(|family| family.vendor == vendor)
        .ok_or(SkillPathError::Logical)?;
    let leaf = family.layout.leaf(name).ok_or(SkillPathError::Logical)?;
    Ok((family.base.join(leaf), family.layout.kind()))
}

fn families(scope: SkillScope<'_>) -> Result<Vec<Family>, SkillPathError> {
    let (base, codex_home, project) = match scope {
        SkillScope::Project { working_directory } => (working_directory, None, true),
        SkillScope::User {
            home_directory,
            codex_home,
        } => (home_directory, codex_home, false),
    };
    if !canonical_absolute(base) || codex_home.is_some_and(|home| !canonical_absolute(home)) {
        return Err(SkillPathError::Scope);
    }
    let codex = codex_home
        .map_or_else(|| base.join(".codex"), Path::to_path_buf)
        .join("skills");
    let claude = base.join(".claude/skills");
    let nfc = ComposingNormalizer::new_nfc();
    // The two named directory families cannot be assigned the same root,
    // including volume aliases. Distinct nested overrides stay valid.
    let folded = |path: &Path| {
        nfc.normalize(path.to_str().expect("validated UTF-8 skill root"))
            .to_lowercase()
    };
    if folded(&codex) == folded(&claude) {
        return Err(SkillPathError::Scope);
    }
    let mut families = vec![
        Family {
            vendor: "codex",
            base: codex,
            layout: Layout::Directory,
        },
        Family {
            vendor: "claude",
            base: claude,
            layout: Layout::Directory,
        },
    ];
    if project {
        families.extend([
            Family {
                vendor: "cursor",
                base: base.join(".cursor/rules"),
                layout: Layout::CursorRule,
            },
            Family {
                vendor: "agents",
                base: base.join(".agents/skills"),
                layout: Layout::NamedFile("AGENTS.md"),
            },
            Family {
                vendor: "gemini",
                base: base.join(".gemini/skills"),
                layout: Layout::NamedFile("GEMINI.md"),
            },
        ]);
    }
    Ok(families)
}

fn canonical_absolute(path: &Path) -> bool {
    path.to_str().is_some_and(|path| {
        path.strip_prefix('/').is_some_and(|relative| {
            relative.is_empty()
                || relative.split('/').all(|part| {
                    !matches!(part, "" | "." | "..")
                        && !part.contains(['\\', ':'])
                        && !part.chars().any(char::is_control)
                })
        })
    })
}

fn valid_name(name: &str) -> bool {
    name.len() <= 80
        && name
            .bytes()
            .next()
            .is_some_and(|byte| byte.is_ascii_alphanumeric())
        && name
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'.' | b'_' | b'-'))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn project_skill_paths_preserve_each_exact_vendor_layout() {
        let root = Path::new("/projects/Example");
        let scope = SkillScope::Project {
            working_directory: root,
        };
        for (path, logical, kind) in [
            (
                ".codex/skills/One",
                ".txn-skill/codex/One",
                ProjectionKind::Directory,
            ),
            (
                ".claude/skills/my_rule",
                ".txn-skill/claude/my_rule",
                ProjectionKind::Directory,
            ),
            (
                ".cursor/rules/foo.mdc.mdc",
                ".txn-skill/cursor/foo.mdc",
                ProjectionKind::File,
            ),
            (
                ".agents/skills/rules/AGENTS.md",
                ".txn-skill/agents/rules",
                ProjectionKind::File,
            ),
            (
                ".gemini/skills/rules/GEMINI.md",
                ".txn-skill/gemini/rules",
                ProjectionKind::File,
            ),
        ] {
            let destination = root.join(path);
            assert_eq!(
                logical_skill_path(scope, &destination).unwrap(),
                (logical.into(), kind)
            );
            assert_eq!(
                resolve_skill_path(scope, logical).unwrap(),
                (destination, kind)
            );
        }
    }

    #[test]
    fn user_skill_paths_support_external_and_nested_codex_configuration() {
        let home = Path::new("/home/user");
        let default_scope = SkillScope::User {
            home_directory: home,
            codex_home: None,
        };
        assert_eq!(
            resolve_skill_path(default_scope, ".txn-skill/codex/one")
                .unwrap()
                .0,
            home.join(".codex/skills/one")
        );
        for codex_home in [
            Path::new("/external/codex"),
            Path::new("/home/user/.claude/alternate"),
        ] {
            let scope = SkillScope::User {
                home_directory: home,
                codex_home: Some(codex_home),
            };
            let codex = codex_home.join("skills/one");
            let claude = home.join(".claude/skills/one");
            for (destination, name) in [
                (codex, ".txn-skill/codex/one"),
                (claude, ".txn-skill/claude/one"),
            ] {
                assert_eq!(logical_skill_path(scope, &destination).unwrap().0, name);
                assert_eq!(resolve_skill_path(scope, name).unwrap().0, destination);
            }
            for (path, logical) in [
                (".agents/skills/one/AGENTS.md", ".txn-skill/agents/one"),
                (".gemini/skills/one/GEMINI.md", ".txn-skill/gemini/one"),
                (".cursor/rules/one.mdc", ".txn-skill/cursor/one"),
            ] {
                assert!(logical_skill_path(scope, &home.join(path)).is_err());
                assert!(resolve_skill_path(scope, logical).is_err());
            }
        }
    }

    #[cfg(unix)]
    #[test]
    fn actual_skill_projections_match_both_journal_mappings() {
        use crate::{manifest::WorkflowManifest, skills::plan_skill_projections};
        use std::fs;

        let temp = tempfile::tempdir().unwrap();
        let base = temp.path().canonicalize().unwrap();
        let source = base.join("source");
        let project = base.join("project");
        for leaf in [
            "skills/codex/one/SKILL.md",
            "skills/claude/two/SKILL.md",
            "skills/cursor/three.mdc",
            "skills/agents/AGENTS.md",
            "skills/gemini/GEMINI.md",
        ] {
            let file = source.join(leaf);
            fs::create_dir_all(file.parent().unwrap()).unwrap();
            fs::write(file, b"inert skill").unwrap();
        }
        let root = noko_fsafe::Root::open(&source, true, None).unwrap();
        let manifest = WorkflowManifest::decode(
            br#"{"name":"example","version":"1.0.0","skillDirectory":"skills",
                "integrity":{"algorithm":"sha256","format":"noko-pkg-sha256-v1",
                "digest":"sha256:0000000000000000000000000000000000000000000000000000000000000000"}}"#,
        )
        .unwrap();
        let scope = SkillScope::Project {
            working_directory: &project,
        };
        let plans = plan_skill_projections(&root, &manifest, scope).unwrap();
        assert_eq!(plans.len(), 5);
        for plan in &plans {
            let (logical, kind) = logical_skill_path(scope, plan.destination()).unwrap();
            assert_eq!(kind, plan.kind());
            assert_eq!(
                resolve_skill_path(scope, &logical).unwrap(),
                (plan.destination().into(), kind)
            );
        }
        assert!(!project.exists());
    }

    #[test]
    fn paths_reject_aliases_traversal_and_invalid_configuration() {
        let home = Path::new("/home/user");
        let scope = SkillScope::Project {
            working_directory: home,
        };
        for logical in [
            ".txn-skill/Codex/one",
            ".txn-skill/unknown/one",
            ".txn-skill/codex/../one",
            ".txn-skill/codex/one/",
            ".txn-skill/codex/.hidden",
            ".txn-skill/codex/café",
            ".txn-skill/codex/C:one",
            ".txn-skill/codex/one\\x",
            ".txn-skill/codex/a\0b",
            ".txn-skill/agents/.hidden",
            ".txn-skill/gemini/rules/GEMINI.md",
            "/.txn-skill/codex/one",
        ] {
            assert!(resolve_skill_path(scope, logical).is_err(), "{logical:?}");
        }
        let long = format!(".txn-skill/codex/{}", "a".repeat(81));
        assert!(resolve_skill_path(scope, &long).is_err());
        for path in [
            "/home/user//.codex/skills/one",
            "/home/user/.codex/skills/one/",
            "/home/user/.codex/skills/./one",
            "/home/user/.CODEX/skills/one",
            "/home/user/.cursor/rules/one.MDC",
            "/home/user/AGENTS.md",
            "/home/user/GEMINI.md",
            "/home/user/.agents/skills/AGENTS.md",
            "/home/user/.agents/skills/one/agents.md",
            "/home/user/.agents/skills/one/two/AGENTS.md",
            "/home/user/.codex/skills/nested/one",
            "/other/.codex/skills/one",
        ] {
            assert!(
                logical_skill_path(scope, Path::new(path)).is_err(),
                "{path}"
            );
        }
        for home_override in [
            "relative",
            "",
            "/tmp/../home",
            "/tmp//home",
            "/tmp/home/",
            "/tmp:home",
            "/tmp/x\n",
            "/home/user/.CLAUDE",
        ] {
            let invalid = SkillScope::User {
                home_directory: home,
                codex_home: Some(Path::new(home_override)),
            };
            assert!(matches!(
                resolve_skill_path(invalid, ".txn-skill/codex/one"),
                Err(SkillPathError::Scope)
            ));
        }
        let invalid = SkillScope::Project {
            working_directory: Path::new("/tmp/./alias"),
        };
        assert!(matches!(
            resolve_skill_path(invalid, ".txn-skill/codex/one"),
            Err(SkillPathError::Scope)
        ));
    }
}
