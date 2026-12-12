//! Global help.
#![forbid(unsafe_code)]
pub(crate) fn print() {
    println!(
        "Usage: noko <command> [arguments]\n\nOptions:\n  -h, --help     Show help\n  -V, --version  Show version\n  --skill        Show embedded Agent Skill (SKILL.md) for noko or <command>\n\nCommands:"
    );
    for top in super::toplevel::TopLevel::ALL {
        println!("  {}", top.name());
    }
}
