#![forbid(unsafe_code)]
//! Standalone trusted-head broker command line.

/// Uniform failure output for both configuration and request denial.
pub const DENIAL: &str = r#"{"ok":false,"error":"broker configuration or request denied"}"#;

/// Parse the broker's arguments and run it, returning its process exit code.
pub async fn run(args: impl IntoIterator<Item = String>) -> i32 {
    #[cfg(unix)]
    {
        use noko_plugin_meta_trustedhead::server::{Config, serve};
        use std::path::PathBuf;
        let mut state = None;
        let mut socket = None;
        let mut writer = None;
        let mut args = args.into_iter();
        while let Some(arg) = args.next() {
            let Some(value) = args.next() else {
                eprintln!("{DENIAL}");
                return 2;
            };
            match arg.as_str() {
                "--state-dir" if state.is_none() => state = Some(PathBuf::from(value)),
                "--socket" if socket.is_none() => socket = Some(PathBuf::from(value)),
                "--writer-uid" if writer.is_none() => writer = value.parse::<u32>().ok(),
                _ => {
                    eprintln!("{DENIAL}");
                    return 2;
                }
            }
        }
        if let (Some(state_dir), Some(socket), Some(writer_uid)) = (state, socket, writer) {
            let _ = serve(&Config {
                state_dir,
                socket,
                writer_uid,
            })
            .await;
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
}
