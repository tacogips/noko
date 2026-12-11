#![forbid(unsafe_code)]

#[tokio::main]
async fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    if args
        .last()
        .is_some_and(|arg| matches!(arg.as_str(), "-h" | "--help" | "help"))
    {
        if args.len() > 1 {
            let command = args[..args.len() - 1]
                .iter()
                .take_while(|arg| !arg.starts_with('-'))
                .cloned()
                .collect::<Vec<_>>()
                .join(" ");
            if !command.is_empty() {
                println!("Usage: {} {command} [OPTIONS]", env!("CARGO_PKG_NAME"));
                return;
            }
        }
        println!(
            "Usage: noko-meta-marketing-trusted-head-broker --state-dir PATH --socket PATH --writer-uid UID\n\nCommands: "
        );
        return;
    }
    if args == ["--version"] || args == ["-V"] {
        println!("{}", include_str!("../../../VERSION").trim());
        return;
    }
    std::process::exit(run(args).await);
}

/// Uniform failure output for both configuration and request denial.
const DENIAL: &str = r#"{"ok":false,"error":"broker configuration or request denied"}"#;

#[cfg(unix)]
fn parse_config(
    args: impl IntoIterator<Item = String>,
) -> Option<noko_plugin_meta_trustedhead::server::Config> {
    use noko_plugin_meta_trustedhead::server::Config;
    use std::path::PathBuf;
    let mut state = None;
    let mut socket = None;
    let mut writer = None;
    let mut args = args.into_iter();
    while let Some(arg) = args.next() {
        let value = args.next().filter(|value| !value.starts_with("--"))?;
        match arg.as_str() {
            "--state-dir" if state.is_none() => state = Some(PathBuf::from(value)),
            "--socket" if socket.is_none() => socket = Some(PathBuf::from(value)),
            "--writer-uid" if writer.is_none() => writer = value.parse::<u32>().ok(),
            _ => return None,
        }
    }
    Some(Config {
        state_dir: state?,
        socket: socket?,
        writer_uid: writer?,
    })
}

/// Parse the broker's arguments and run it, returning its process exit code.
async fn run(args: impl IntoIterator<Item = String>) -> i32 {
    #[cfg(unix)]
    {
        if let Some(config) = parse_config(args) {
            let _ = noko_plugin_meta_trustedhead::server::serve(&config).await;
        }
    }
    #[cfg(not(unix))]
    let _ = args;
    eprintln!("{DENIAL}");
    2
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn malformed_configuration_is_denied() {
        assert_eq!(
            DENIAL,
            r#"{"ok":false,"error":"broker configuration or request denied"}"#
        );
        assert_eq!(run(Vec::<String>::new()).await, 2);
        assert_eq!(run(["--writer-uid".into(), "invalid".into()]).await, 2);
        assert_eq!(
            run(["--socket".into(), "a".into(), "--socket".into(), "b".into()]).await,
            2
        );
    }

    #[cfg(unix)]
    #[test]
    fn flag_shaped_option_values_are_rejected() {
        let valid = [
            "--state-dir",
            "state",
            "--socket",
            "socket",
            "--writer-uid",
            "123",
        ];
        assert!(parse_config(valid.map(str::to_owned)).is_some());
        for index in [1, 3, 5] {
            let mut args = valid.map(str::to_owned);
            args[index] = "--other".to_owned();
            assert!(parse_config(args).is_none());
        }
    }
}
