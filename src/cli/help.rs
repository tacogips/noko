//! Global help.
pub(crate) fn print() {
    println!("Usage: noko <command> [arguments]\n\nCommands:");
    for top in super::toplevel::TopLevel::ALL {
        println!("  {}", top.name());
    }
}
