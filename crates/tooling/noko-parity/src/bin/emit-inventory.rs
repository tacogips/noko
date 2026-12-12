//! Emit an unreviewed inventory draft for subsequent human reconciliation.
use noko_parity::inventory::{draft, emit, required_ids};
use std::path::PathBuf;

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let mut args = std::env::args_os().skip(1);
    let root = PathBuf::from(args.next().ok_or("expected workspace root")?);
    let ledger = args.next().ok_or("expected features or plugins")?;
    if args.next().is_some() || (ledger != "features" && ledger != "plugins") {
        return Err("usage: emit-inventory ROOT features|plugins".into());
    }
    let ids = required_ids(&root)?;
    let plugin_ledger = ledger == "plugins";
    let selected = ids.into_iter().filter(|id| {
        let plugin = ["addon:", "plugin:", "tool:"]
            .iter()
            .any(|p| id.starts_with(p));
        plugin == plugin_ledger
    });
    print!("{}", emit(&draft(selected))?);
    Ok(())
}
