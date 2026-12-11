//! Migration diagnostics for retired command shapes.
pub struct Superseded {
    pub shape: &'static [&'static str],
    pub replacement: &'static str,
}
pub const SUPERSEDED: &[Superseded] = &[
    Superseded {
        shape: &["ask", "tool-server"],
        replacement: "Use supported plugin commands.",
    },
    Superseded {
        shape: &["ask"],
        replacement: "Use supported workflow commands.",
    },
    Superseded {
        shape: &["remote"],
        replacement: "Use local execution.",
    },
    Superseded {
        shape: &["bot"],
        replacement: "Use supported workflow commands.",
    },
    Superseded {
        shape: &["worker"],
        replacement: "Use supported workflow commands.",
    },
    Superseded {
        shape: &["serve", "pairing"],
        replacement: "Use supported service commands.",
    },
];
pub(crate) fn diagnostic(args: &[String]) -> Option<String> {
    let args = &args[..args
        .iter()
        .position(|arg| arg == "--")
        .unwrap_or(args.len())];
    if let Some(retired) = SUPERSEDED.iter().find(|entry| {
        args.len() >= entry.shape.len()
            && entry
                .shape
                .iter()
                .zip(args)
                .all(|(expected, actual)| *expected == actual)
    }) {
        return Some(format!(
            "{} is retired. {}",
            retired.shape.join(" "),
            retired.replacement
        ));
    }
    for arg in args {
        for flag in ["--remote", "--bot"] {
            if arg == flag
                || arg
                    .strip_prefix(flag)
                    .is_some_and(|suffix| suffix.starts_with('='))
            {
                return Some(format!("{flag} is retired; use local execution."));
            }
        }
    }
    None
}
