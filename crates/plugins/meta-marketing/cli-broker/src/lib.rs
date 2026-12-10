#![forbid(unsafe_code)]
//! Standalone trusted-head broker command line.

/// Uniform failure output for both configuration and request denial.
pub const DENIAL: &str = r#"{"ok":false,"error":"broker configuration or request denied"}"#;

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
pub async fn run(args: impl IntoIterator<Item = String>) -> i32 {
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
