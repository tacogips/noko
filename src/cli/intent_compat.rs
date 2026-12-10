//! Compatibility errors for upstream intent invocations, which are unavailable.
use super::exit::ExitStatus;
use serde_json::{Map, Value, json};

pub(super) fn reject(args: &[String]) -> ExitStatus {
    // Do not echo retired terminology from untrusted arguments (D12).
    if args
        .iter()
        .any(|arg| arg.to_ascii_lowercase().contains("gateway"))
    {
        eprintln!("unknown command\n{}", super::USAGE_HINT);
        return ExitStatus::Usage;
    }
    if args
        .iter()
        .skip(1)
        .any(|arg| matches!(arg.as_str(), "--help" | "-h"))
    {
        super::help::print();
        return ExitStatus::Success;
    }
    let mut positionals = Vec::new();
    let mut unknown = None;
    let mut end_options = false;
    for arg in args {
        if arg == "--" && !end_options {
            end_options = true;
        } else if !end_options && arg.starts_with('-') {
            unknown = Some(arg.split('=').next().unwrap_or(arg));
            break;
        } else {
            positionals.push(arg.as_str());
        }
    }
    let mut output = Map::new();
    output.insert("scope".into(), json!("intent"));
    output.insert("exitCode".into(), json!(2));
    if let Some(command) = positionals.get(1) {
        output.insert("command".into(), json!(command));
        if *command == "show"
            && let Some(target) = positionals.get(2)
        {
            output.insert("target".into(), json!(target));
        }
    }
    let error = if let Some(option) = unknown {
        format!("Unknown option '{option}'")
    } else if positionals.len() == 1 {
        format!("Unexpected argument '{}'", positionals[0])
    } else {
        let quoted = positionals
            .iter()
            .map(|arg| format!("'{arg}'"))
            .collect::<Vec<_>>()
            .join(", ");
        format!("{} unexpected arguments: {quoted}", positionals.len())
    };
    output.insert("error".into(), Value::String(error));
    println!("{}", Value::Object(output));
    ExitStatus::Usage
}
