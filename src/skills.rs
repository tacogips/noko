//! Compile-time embedded command skills.
#![forbid(unsafe_code)]

use crate::cli::toplevel::TopLevel;

pub const ROOT_SKILL_NAME: &str = "noko";
pub const ROOT_SKILL_PATH: &str = "skills/noko/SKILL.md";
pub const ROOT_SKILL: &str = include_str!("../skills/noko/SKILL.md");

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SkillEntry {
    pub name: &'static str,
    pub command: Option<TopLevel>,
    pub rel_path: &'static str,
    pub content: &'static str,
}

pub const ALL: &[SkillEntry] = &[
    SkillEntry {
        name: ROOT_SKILL_NAME,
        command: None,
        rel_path: ROOT_SKILL_PATH,
        content: ROOT_SKILL,
    },
    SkillEntry {
        name: "noko-run",
        command: Some(TopLevel::Run),
        rel_path: "skills/noko-run/SKILL.md",
        content: include_str!("../skills/noko-run/SKILL.md"),
    },
    SkillEntry {
        name: "noko-workflow",
        command: Some(TopLevel::Workflow),
        rel_path: "skills/noko-workflow/SKILL.md",
        content: include_str!("../skills/noko-workflow/SKILL.md"),
    },
    SkillEntry {
        name: "noko-package",
        command: Some(TopLevel::Package),
        rel_path: "skills/noko-package/SKILL.md",
        content: include_str!("../skills/noko-package/SKILL.md"),
    },
    SkillEntry {
        name: "noko-node",
        command: Some(TopLevel::Node),
        rel_path: "skills/noko-node/SKILL.md",
        content: include_str!("../skills/noko-node/SKILL.md"),
    },
    SkillEntry {
        name: "noko-rrun",
        command: Some(TopLevel::Rrun),
        rel_path: "skills/noko-rrun/SKILL.md",
        content: include_str!("../skills/noko-rrun/SKILL.md"),
    },
    SkillEntry {
        name: "noko-session",
        command: Some(TopLevel::Session),
        rel_path: "skills/noko-session/SKILL.md",
        content: include_str!("../skills/noko-session/SKILL.md"),
    },
    SkillEntry {
        name: "noko-loop",
        command: Some(TopLevel::Loop),
        rel_path: "skills/noko-loop/SKILL.md",
        content: include_str!("../skills/noko-loop/SKILL.md"),
    },
    SkillEntry {
        name: "noko-task",
        command: Some(TopLevel::Task),
        rel_path: "skills/noko-task/SKILL.md",
        content: include_str!("../skills/noko-task/SKILL.md"),
    },
    SkillEntry {
        name: "noko-specialist",
        command: Some(TopLevel::Specialist),
        rel_path: "skills/noko-specialist/SKILL.md",
        content: include_str!("../skills/noko-specialist/SKILL.md"),
    },
    SkillEntry {
        name: "noko-call-step",
        command: Some(TopLevel::CallStep),
        rel_path: "skills/noko-call-step/SKILL.md",
        content: include_str!("../skills/noko-call-step/SKILL.md"),
    },
    SkillEntry {
        name: "noko-workflow-call",
        command: Some(TopLevel::WorkflowCall),
        rel_path: "skills/noko-workflow-call/SKILL.md",
        content: include_str!("../skills/noko-workflow-call/SKILL.md"),
    },
    SkillEntry {
        name: "noko-plugin",
        command: Some(TopLevel::Plugin),
        rel_path: "skills/noko-plugin/SKILL.md",
        content: include_str!("../skills/noko-plugin/SKILL.md"),
    },
    SkillEntry {
        name: "noko-serve",
        command: Some(TopLevel::Serve),
        rel_path: "skills/noko-serve/SKILL.md",
        content: include_str!("../skills/noko-serve/SKILL.md"),
    },
    SkillEntry {
        name: "noko-tui",
        command: Some(TopLevel::Tui),
        rel_path: "skills/noko-tui/SKILL.md",
        content: include_str!("../skills/noko-tui/SKILL.md"),
    },
    SkillEntry {
        name: "noko-graphql",
        command: Some(TopLevel::Graphql),
        rel_path: "skills/noko-graphql/SKILL.md",
        content: include_str!("../skills/noko-graphql/SKILL.md"),
    },
    SkillEntry {
        name: "noko-gql",
        command: Some(TopLevel::Gql),
        rel_path: "skills/noko-gql/SKILL.md",
        content: include_str!("../skills/noko-gql/SKILL.md"),
    },
    SkillEntry {
        name: "noko-events",
        command: Some(TopLevel::Events),
        rel_path: "skills/noko-events/SKILL.md",
        content: include_str!("../skills/noko-events/SKILL.md"),
    },
    SkillEntry {
        name: "noko-routine",
        command: Some(TopLevel::Routine),
        rel_path: "skills/noko-routine/SKILL.md",
        content: include_str!("../skills/noko-routine/SKILL.md"),
    },
    SkillEntry {
        name: "noko-hook",
        command: Some(TopLevel::Hook),
        rel_path: "skills/noko-hook/SKILL.md",
        content: include_str!("../skills/noko-hook/SKILL.md"),
    },
    SkillEntry {
        name: "noko-instance",
        command: Some(TopLevel::Instance),
        rel_path: "skills/noko-instance/SKILL.md",
        content: include_str!("../skills/noko-instance/SKILL.md"),
    },
    SkillEntry {
        name: "noko-environment",
        command: Some(TopLevel::Environment),
        rel_path: "skills/noko-environment/SKILL.md",
        content: include_str!("../skills/noko-environment/SKILL.md"),
    },
    SkillEntry {
        name: "noko-model",
        command: Some(TopLevel::Model),
        rel_path: "skills/noko-model/SKILL.md",
        content: include_str!("../skills/noko-model/SKILL.md"),
    },
    SkillEntry {
        name: "noko-provider",
        command: Some(TopLevel::Provider),
        rel_path: "skills/noko-provider/SKILL.md",
        content: include_str!("../skills/noko-provider/SKILL.md"),
    },
    SkillEntry {
        name: "noko-memory",
        command: Some(TopLevel::Memory),
        rel_path: "skills/noko-memory/SKILL.md",
        content: include_str!("../skills/noko-memory/SKILL.md"),
    },
    SkillEntry {
        name: "noko-cache",
        command: Some(TopLevel::Cache),
        rel_path: "skills/noko-cache/SKILL.md",
        content: include_str!("../skills/noko-cache/SKILL.md"),
    },
    SkillEntry {
        name: "noko-doctor",
        command: Some(TopLevel::Doctor),
        rel_path: "skills/noko-doctor/SKILL.md",
        content: include_str!("../skills/noko-doctor/SKILL.md"),
    },
    SkillEntry {
        name: "noko-storage",
        command: Some(TopLevel::Storage),
        rel_path: "skills/noko-storage/SKILL.md",
        content: include_str!("../skills/noko-storage/SKILL.md"),
    },
    SkillEntry {
        name: "noko-gc",
        command: Some(TopLevel::Gc),
        rel_path: "skills/noko-gc/SKILL.md",
        content: include_str!("../skills/noko-gc/SKILL.md"),
    },
    SkillEntry {
        name: "noko-setup",
        command: Some(TopLevel::Setup),
        rel_path: "skills/noko-setup/SKILL.md",
        content: include_str!("../skills/noko-setup/SKILL.md"),
    },
    SkillEntry {
        name: "noko-voice",
        command: Some(TopLevel::Voice),
        rel_path: "skills/noko-voice/SKILL.md",
        content: include_str!("../skills/noko-voice/SKILL.md"),
    },
    SkillEntry {
        name: "noko-auth",
        command: Some(TopLevel::Auth),
        rel_path: "skills/noko-auth/SKILL.md",
        content: include_str!("../skills/noko-auth/SKILL.md"),
    },
    SkillEntry {
        name: "noko-sandbox",
        command: Some(TopLevel::Sandbox),
        rel_path: "skills/noko-sandbox/SKILL.md",
        content: include_str!("../skills/noko-sandbox/SKILL.md"),
    },
    SkillEntry {
        name: "noko-version",
        command: Some(TopLevel::Version),
        rel_path: "skills/noko-version/SKILL.md",
        content: include_str!("../skills/noko-version/SKILL.md"),
    },
    SkillEntry {
        name: "noko-send",
        command: Some(TopLevel::Send),
        rel_path: "skills/noko-send/SKILL.md",
        content: include_str!("../skills/noko-send/SKILL.md"),
    },
    SkillEntry {
        name: "noko-research",
        command: Some(TopLevel::Research),
        rel_path: "skills/noko-research/SKILL.md",
        content: include_str!("../skills/noko-research/SKILL.md"),
    },
    SkillEntry {
        name: "noko-topic",
        command: Some(TopLevel::Topic),
        rel_path: "skills/noko-topic/SKILL.md",
        content: include_str!("../skills/noko-topic/SKILL.md"),
    },
    SkillEntry {
        name: "noko-drone",
        command: Some(TopLevel::Drone),
        rel_path: "skills/noko-drone/SKILL.md",
        content: include_str!("../skills/noko-drone/SKILL.md"),
    },
    SkillEntry {
        name: "noko-mesh",
        command: Some(TopLevel::Mesh),
        rel_path: "skills/noko-mesh/SKILL.md",
        content: include_str!("../skills/noko-mesh/SKILL.md"),
    },
    SkillEntry {
        name: "noko-board",
        command: Some(TopLevel::Board),
        rel_path: "skills/noko-board/SKILL.md",
        content: include_str!("../skills/noko-board/SKILL.md"),
    },
    SkillEntry {
        name: "noko-knowledge",
        command: Some(TopLevel::Knowledge),
        rel_path: "skills/noko-knowledge/SKILL.md",
        content: include_str!("../skills/noko-knowledge/SKILL.md"),
    },
    SkillEntry {
        name: "noko-search",
        command: Some(TopLevel::Search),
        rel_path: "skills/noko-search/SKILL.md",
        content: include_str!("../skills/noko-search/SKILL.md"),
    },
    SkillEntry {
        name: "noko-config",
        command: Some(TopLevel::Config),
        rel_path: "skills/noko-config/SKILL.md",
        content: include_str!("../skills/noko-config/SKILL.md"),
    },
];

#[must_use]
pub const fn root() -> &'static str {
    ROOT_SKILL
}

#[must_use]
pub const fn for_command(top: TopLevel) -> &'static str {
    match top {
        TopLevel::Run => include_str!("../skills/noko-run/SKILL.md"),
        TopLevel::Workflow => include_str!("../skills/noko-workflow/SKILL.md"),
        TopLevel::Package => include_str!("../skills/noko-package/SKILL.md"),
        TopLevel::Node => include_str!("../skills/noko-node/SKILL.md"),
        TopLevel::Rrun => include_str!("../skills/noko-rrun/SKILL.md"),
        TopLevel::Session => include_str!("../skills/noko-session/SKILL.md"),
        TopLevel::Loop => include_str!("../skills/noko-loop/SKILL.md"),
        TopLevel::Task => include_str!("../skills/noko-task/SKILL.md"),
        TopLevel::Specialist => include_str!("../skills/noko-specialist/SKILL.md"),
        TopLevel::CallStep => include_str!("../skills/noko-call-step/SKILL.md"),
        TopLevel::WorkflowCall => include_str!("../skills/noko-workflow-call/SKILL.md"),
        TopLevel::Plugin => include_str!("../skills/noko-plugin/SKILL.md"),
        TopLevel::Serve => include_str!("../skills/noko-serve/SKILL.md"),
        TopLevel::Tui => include_str!("../skills/noko-tui/SKILL.md"),
        TopLevel::Graphql => include_str!("../skills/noko-graphql/SKILL.md"),
        TopLevel::Gql => include_str!("../skills/noko-gql/SKILL.md"),
        TopLevel::Events => include_str!("../skills/noko-events/SKILL.md"),
        TopLevel::Routine => include_str!("../skills/noko-routine/SKILL.md"),
        TopLevel::Hook => include_str!("../skills/noko-hook/SKILL.md"),
        TopLevel::Instance => include_str!("../skills/noko-instance/SKILL.md"),
        TopLevel::Environment => include_str!("../skills/noko-environment/SKILL.md"),
        TopLevel::Model => include_str!("../skills/noko-model/SKILL.md"),
        TopLevel::Provider => include_str!("../skills/noko-provider/SKILL.md"),
        TopLevel::Memory => include_str!("../skills/noko-memory/SKILL.md"),
        TopLevel::Cache => include_str!("../skills/noko-cache/SKILL.md"),
        TopLevel::Doctor => include_str!("../skills/noko-doctor/SKILL.md"),
        TopLevel::Storage => include_str!("../skills/noko-storage/SKILL.md"),
        TopLevel::Gc => include_str!("../skills/noko-gc/SKILL.md"),
        TopLevel::Setup => include_str!("../skills/noko-setup/SKILL.md"),
        TopLevel::Voice => include_str!("../skills/noko-voice/SKILL.md"),
        TopLevel::Auth => include_str!("../skills/noko-auth/SKILL.md"),
        TopLevel::Sandbox => include_str!("../skills/noko-sandbox/SKILL.md"),
        TopLevel::Version => include_str!("../skills/noko-version/SKILL.md"),
        TopLevel::Send => include_str!("../skills/noko-send/SKILL.md"),
        TopLevel::Research => include_str!("../skills/noko-research/SKILL.md"),
        TopLevel::Topic => include_str!("../skills/noko-topic/SKILL.md"),
        TopLevel::Drone => include_str!("../skills/noko-drone/SKILL.md"),
        TopLevel::Mesh => include_str!("../skills/noko-mesh/SKILL.md"),
        TopLevel::Board => include_str!("../skills/noko-board/SKILL.md"),
        TopLevel::Knowledge => include_str!("../skills/noko-knowledge/SKILL.md"),
        TopLevel::Search => include_str!("../skills/noko-search/SKILL.md"),
        TopLevel::Config => include_str!("../skills/noko-config/SKILL.md"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn catalog_covers_every_command() {
        assert_eq!(ALL.len(), 1 + TopLevel::ALL.len());
        assert_eq!(root(), ROOT_SKILL);
        for top in TopLevel::ALL {
            let entry = ALL.iter().find(|entry| entry.command == Some(top)).unwrap();
            assert_eq!(entry.name, format!("noko-{}", top.name()));
            assert_eq!(
                entry.rel_path,
                format!("skills/noko-{}/SKILL.md", top.name())
            );
            assert_eq!(entry.content, for_command(top));
        }
    }
}
