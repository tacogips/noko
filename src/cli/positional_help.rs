#![forbid(unsafe_code)]
//! Positional operands for catalogued CLI commands whose parsers require them.
//!
//! Keep these aligned with the corresponding command parsers.
pub(super) fn operands(path: &str) -> Option<&'static str> {
    Some(match path {
        "noko auth invite" => "<name>",
        "noko config path" => "[--output text|json]",
        "noko config show" => "[--effective] [--output toml|json]",
        "noko config init" => "[--force] [--output text|json]",
        "noko config validate" => "[--output text|json]",
        "noko config set" => "<key> <value> [--output text|json]",
        "noko auth users" => "[--output text|json]",
        "noko auth revoke-user" => "<name>",
        "noko auth revoke-key" => "<credential-id>",
        "noko workflow run" => "<workflow> [options]",
        "noko workflow validate"
        | "noko workflow inspect"
        | "noko workflow usage"
        | "noko workflow status"
        | "noko workflow self-improve" => "<workflow> [options]",
        "noko workflow register" => "<path> --mutable [options]",
        "noko workflow update" => "<workflow> <source> [options]",
        "noko workflow delete"
        | "noko workflow show"
        | "noko workflow export"
        | "noko workflow activate"
        | "noko workflow deactivate"
        | "noko workflow checkout"
        | "noko workflow create"
        | "noko workflow versions" => "<workflow> [options]",
        "noko workflow version show" | "noko workflow restore" => "<workflow> <version> [options]",
        "noko workflow version diff" => "<workflow> <version> <version> [options]",
        "noko workflow manifest validate" => "<path> [options]",
        "noko board create" => "--title <title> (--parent <id> | --topic <slug>) [options]",
        "noko drone status" | "noko drone cancel" => "<id> [options]",
        "noko drone answer" => "<id> --request <id> (--option <id> | --text <text>)",
        "noko drone approve" => "<proposal-id> [--reject]",
        "noko topic show" => "<slug>",
        "noko topic create" | "noko topic set-policy" => "<slug> [options]",
        "noko plugin search" => "[query]",
        "noko plugin download" => "<plugin> [--dry-run]",
        "noko plugin install" | "noko plugin link" => "<plugin> [--trust write|emit] [--yes]",
        "noko plugin trust" => "<id> --tier read|write|emit",
        "noko plugin uninstall"
        | "noko plugin unlink"
        | "noko plugin enable"
        | "noko plugin disable"
        | "noko plugin config-dir"
        | "noko plugin log" => "<plugin>",
        "noko plugin update" => "<plugin> <version>",
        "noko plugin action" => "<plugin> <action> [options]",
        "noko plugin exec" => "(<command> [-- <arguments>...] | --list) [options]",
        "noko node install" | "noko node run" => "<plugin> [options]",
        "noko node list" | "noko node search" => "[query] [options]",
        "noko provider show" | "noko provider remove" => "<id> [options]",
        "noko provider add" => {
            "--id <id> --driver <driver> [--api-key-env <name>] [--label <label>] [--custom-model <id>]"
        }
        "noko provider update" => {
            "<id> (--api-key-env <name> | --label <label> | --custom-model <id> | --clear-custom-models) [options]"
        }
        "noko provider refresh" => "[id] [options]",
        "noko specialist submit" => {
            "<id> --workflow <workflow> --specialist-config <path> [options]"
        }
        "noko specialist status" | "noko specialist cancel" | "noko specialist execute" => {
            "<id> [options]"
        }
        "noko sandbox container register" => "<name> --runtime <runtime> --image <image> [options]",
        "noko sandbox container remove" => "<name> [--force]",
        "noko sandbox container default" => {
            "(<name> | --clear | --runtime <runtime> --image <image>) [options]"
        }
        "noko sandbox container show" => "[name] [options]",
        "noko voice listen" => "--inbox <dir> [options]",
        "noko workflow consolidate" => {
            "--source <workflow> --source <workflow> --replacement <path> --retire <delete|deactivate> [options]"
        }
        "noko events emit"
        | "noko events replay"
        | "noko events schedules inspect"
        | "noko events schedules cancel" => "<id> [options]",
        "noko instance cancel"
        | "noko instance create"
        | "noko instance executions"
        | "noko instance reload"
        | "noko instance remove"
        | "noko instance run"
        | "noko instance show"
        | "noko instance update" => "<instance> [options]",
        "noko routine complete"
        | "noko routine delete"
        | "noko routine disable"
        | "noko routine enable"
        | "noko routine inspect"
        | "noko routine set-overlap-policy" => "<routine-id> [options]",
        "noko routine create" => {
            "--name <name> --task <task> --workflow <workflow> (--schedule <schedule> | --every <duration>) [options]"
        }
        "noko task show" | "noko task run" | "noko task decide" | "noko task handover"
        | "noko task answer" => "<task-id> [options]",
        "noko task takeover" => "<task-id> --endpoint <url> --auth-token-env <name> [options]",
        "noko task serve" => "--takeover --endpoint <url> --auth-token-env <name> [options]",
        "noko task reconcile" => "--expired-leases [options]",
        "noko knowledge add" => {
            "--library <name> --notebook <name> (--file <path> | --stdin) [options]"
        }
        "noko knowledge show" => "<note-id> [options]",
        "noko knowledge attach" => "<note-id> --file <path> [options]",
        "noko knowledge update" => {
            "<note-id> (--file <path> | --stdin) --expected-revision <revision> [options]"
        }
        "noko knowledge search" => "<query> [options]",
        "noko search index" | "noko search status" => "[--output text|json]",
        "noko search reindex" => "[--allow-omitted-sources] [--output text|json]",
        "noko knowledge link" => "<source-id> <target-id>",
        "noko graphql execute"
        | "noko graphql document"
        | "noko gql execute"
        | "noko gql document" => {
            "(--query <query> | --document <document> | --query-file <path> | --document-file <path>) [options]"
        }
        "noko research ask" => "<question> [options]",
        "noko research show" | "noko research close" | "noko research promote" => {
            "<thread> [options]"
        }
        "noko mesh peer add" | "noko mesh peer remove" => "<environment> [options]",
        "noko mesh init" => "--env-id <id> [options]",
        "noko mesh delegate-policy set" | "noko mesh delegate-policy show" => "<node> [options]",
        "noko mesh telemetry" => "[node] [options]",
        "noko hook claude" | "noko hook codex" | "noko hook cursor" => "[--dry-run | FILE]",
        "noko session rerun" => "<session-id> <step-id> [options]",
        "noko session continue"
        | "noko session resume"
        | "noko session handover"
        | "noko session export"
        | "noko session health"
        | "noko session logs"
        | "noko session progress"
        | "noko session status"
        | "noko session step-runs" => "<session-id> [options]",
        "noko loop start" | "noko loop promote" => "<workflow> [options]",
        "noko loop status" | "noko loop evidence" | "noko loop gates" | "noko loop findings"
        | "noko loop recover" | "noko loop diff" => "<session-id> [options]",
        "noko loop baseline set" => "--session <session-id> [options]",
        "noko loop baseline show"
        | "noko loop baseline clear"
        | "noko loop history"
        | "noko loop regress" => "[options]",
        "noko cache maintain" => "--cache-ids-file <path> [options]",
        _ if path.starts_with("noko cache ") => "<cache-id> [options]",
        _ if path.starts_with("noko memory ") => "<memory-id> [options]",
        "noko package init"
        | "noko package pack"
        | "noko package validate"
        | "noko package publish" => "<path> [options]",
        "noko package remove"
        | "noko package update"
        | "noko package run"
        | "noko package temp-run" => "<package> [options]",
        "noko package checkout" => "<source> [options]",
        "noko package install" => "(<source> | --source <source> | --locked) [options]",
        "noko package search" => "[query] [options]",
        "noko package registry add" => {
            "(<id> | --registry <id>) (<url> | --registry-url <url>) [options]"
        }
        "noko package registry remove" => "[id] [options]",
        "noko graphql manager-session" => "<manager-session-id> [options]",
        "noko graphql send-manager-message" => {
            "--workflow <id> --execution <id> (--message <text> | --message-file <path>) [options]"
        }
        "noko graphql replay-communication"
        | "noko graphql retry-communication"
        | "noko graphql retry-communication-delivery" => {
            "--workflow <id> --execution <id> (<communication-id> | --communication-id <id>) [options]"
        }
        "noko graphql session"
        | "noko graphql inspect-session"
        | "noko graphql workflow-session"
        | "noko graphql session-health"
        | "noko graphql session-progress"
        | "noko gql session"
        | "noko gql inspect-session"
        | "noko gql workflow-session"
        | "noko gql session-health"
        | "noko gql session-progress" => "<session-id> [options]",
        "noko workflow definition prune" | "noko workflow definition purge-history" => {
            "(<workflow> | --all-workflows) [options]"
        }
        _ if path.starts_with("noko workflow definition ") => "<workflow> [options]",
        _ => return None,
    })
}

#[cfg(test)]
mod tests {
    use super::super::{additional_help, inventory, toplevel::TopLevel};

    #[test]
    fn missing_operand_errors_have_specific_help() {
        let inventory = inventory::cli_inventory();
        let mut missing = Vec::new();
        for (path, _) in &inventory {
            if inventory.iter().any(|(other, _)| {
                other
                    .strip_prefix(path)
                    .is_some_and(|rest| rest.starts_with(' '))
            }) {
                continue;
            }
            let words: Vec<_> = path.split_whitespace().skip(1).collect();
            // Top-level help is supplied by the command itself, and an
            // option-bearing binding is not a command leaf.
            if words.len() < 2 || words.iter().any(|word| word.starts_with('-')) {
                continue;
            }
            let Some(top) = words.first().and_then(|word| TopLevel::from_word(word)) else {
                continue;
            };
            let args: Vec<String> = words[1..].iter().map(|s| (*s).to_owned()).collect();
            if let Err(error) = crate::commands::parse(top, &args) {
                let message = error.to_string().to_lowercase();
                if (message.contains("missing")
                    || message.contains("required")
                    || message == "incorrect task identifier arguments"
                    || message == "invalid arguments"
                    || message == "invalid event command arguments"
                    || message == "invalid routine arguments"
                    || message == "invalid topic arguments"
                    || message == "invalid knowledge arguments"
                    || message.contains("incorrect specialist identifier"))
                    && super::operands(path).is_none()
                    && additional_help(path).is_none()
                {
                    missing.push(format!("{path}: {message}"));
                }
            }
        }
        assert!(missing.is_empty(), "missing positional help: {missing:#?}");
    }
}
