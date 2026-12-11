#![forbid(unsafe_code)]

/// Dependency types shared with the tier-isolated binary dispatchers.
pub use {bytes, http, serde_json, zeroize};

/// The executable's linked capability set.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Executable {
    Reader,
    Writer,
    Deleter,
    Full,
}

/// A parsed command, independent of the available tier implementations.
#[derive(Clone, Debug, Eq, PartialEq)]
pub enum Command {
    Help,
    Version,
    Methods(String),
    Discovery(String),
    Auth(Vec<String>),
    Call {
        tier: Executable,
        method: String,
        options: Vec<String>,
    },
}

/// Parse without accessing credentials or performing network I/O.
pub fn parse_command(args: &[String]) -> Result<Command, &'static str> {
    match args.first().map(String::as_str) {
        None | Some("--help" | "-h") => Ok(Command::Help),
        Some("--version" | "-V") => Ok(Command::Version),
        Some("methods") if args.len() == 1 => Ok(Command::Methods("v1".into())),
        Some("methods")
            if args.len() == 3
                && args[1] == "--api-version"
                && matches!(args[2].as_str(), "v1" | "v1beta3") =>
        {
            Ok(Command::Methods(args[2].clone()))
        }
        Some("discovery") if args.len() == 1 => Ok(Command::Discovery("v1".into())),
        Some("discovery")
            if args.len() == 3
                && args[1] == "--api-version"
                && matches!(args[2].as_str(), "v1" | "v1beta3") =>
        {
            Ok(Command::Discovery(args[2].clone()))
        }
        Some("discovery") if args.len() == 2 && matches!(args[1].as_str(), "v1" | "v1beta3") => {
            Ok(Command::Discovery(args[1].clone()))
        }
        Some("auth")
            if args.len() >= 2
                && matches!(args[1].as_str(), "login" | "logout" | "status" | "revoke") =>
        {
            Ok(Command::Auth(args[1..].to_vec()))
        }
        Some(tier @ ("reader" | "writer" | "deleter")) if args.len() >= 2 => {
            let tier = match tier {
                "reader" => Executable::Reader,
                "writer" => Executable::Writer,
                _ => Executable::Deleter,
            };
            Ok(Command::Call {
                tier,
                method: args[1].clone(),
                options: args[2..].to_vec(),
            })
        }
        _ => Err("unknown or incomplete command"),
    }
}

/// Reject unavailable tiers before credential loading or network access.
pub fn enforce_executable(executable: Executable, command: &Command) -> Result<(), &'static str> {
    if let Command::Call { tier, .. } = command {
        let allowed = match executable {
            Executable::Full => true,
            Executable::Reader => *tier == Executable::Reader,
            Executable::Writer => matches!(tier, Executable::Reader | Executable::Writer),
            Executable::Deleter => matches!(tier, Executable::Reader | Executable::Deleter),
        };
        if !allowed {
            return Err("command is unavailable in this executable");
        }
    }
    Ok(())
}

/// Interface implemented by binaries for their linked operation tiers.
pub trait OcrTierDispatcher {
    fn dispatch(
        &self,
        tier: Executable,
        method: &str,
        options: &[String],
    ) -> Result<String, String>;
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn restricted_executables_deny_unlinked_tiers() {
        for (executable, tier) in [
            (Executable::Reader, "writer"),
            (Executable::Reader, "deleter"),
            (Executable::Writer, "deleter"),
            (Executable::Deleter, "writer"),
        ] {
            let command = parse_command(&[tier.into(), "method".into()]).unwrap();
            assert!(enforce_executable(executable, &command).is_err());
            assert!(enforce_executable(Executable::Full, &command).is_ok());
        }
    }
}

/// Execute metadata commands or dispatch an operation after capability checks.
pub fn run(
    args: &[String],
    executable: Executable,
    name: &str,
    dispatcher: &impl OcrTierDispatcher,
) -> Result<String, String> {
    use noko_plugin_gocr_core::{OcrCapability, catalog, discovery::DiscoveryVersion, find_method};
    let command = parse_command(args).map_err(str::to_owned)?;
    enforce_executable(executable, &command).map_err(str::to_owned)?;
    match command {
        Command::Help => Ok(format!(
            "Usage: {name} methods | discovery | auth login|logout|status|revoke | reader|writer|deleter METHOD\n"
        )),
        Command::Version => Ok(format!("{name} {}\n", env!("CARGO_PKG_VERSION"))),
        Command::Discovery(version) => {
            let version = if version == "v1" {
                DiscoveryVersion::V1
            } else {
                DiscoveryVersion::V1beta3
            };
            let raw = version.raw();
            if !version.verify(raw.as_bytes()) {
                return Err("discovery integrity check failed".into());
            }
            Ok(raw.to_owned())
        }
        Command::Methods(version) => {
            let version = if version == "v1" {
                DiscoveryVersion::V1
            } else {
                DiscoveryVersion::V1beta3
            };
            let methods = catalog(version)?;
            let mut entries: Vec<_> = methods.iter().map(|m| serde_json::json!({"id": m.id, "httpMethod": m.http_method, "path": m.path, "capability": format!("{:?}", m.capability).to_lowercase()})).collect();
            for entry in &mut entries {
                entry.sort_all_objects();
            }
            serde_json::to_string(&entries).map_err(|_| "cannot serialize methods".into())
        }
        Command::Auth(options) => dispatcher.dispatch(Executable::Full, "auth", &options),
        Command::Call {
            tier,
            method,
            options,
        } => {
            let mut version = DiscoveryVersion::V1;
            for pair in options.windows(2) {
                if pair[0] == "--api-version" {
                    version = match pair[1].as_str() {
                        "v1" => DiscoveryVersion::V1,
                        "v1beta3" => DiscoveryVersion::V1beta3,
                        _ => return Err("invalid API version".into()),
                    };
                }
            }
            let spec = find_method(version, &method)?.ok_or("unknown method")?;
            let required = match spec.capability {
                OcrCapability::Reader => Executable::Reader,
                OcrCapability::Writer => Executable::Writer,
                OcrCapability::Deleter => Executable::Deleter,
            };
            if tier != required {
                return Err("method is unavailable in requested tier".into());
            }
            dispatcher.dispatch(tier, &method, &options)
        }
    }
}

#[cfg(test)]
mod runner_tests {
    use super::*;
    use std::cell::Cell;

    struct Recorder(Cell<usize>);
    impl OcrTierDispatcher for Recorder {
        fn dispatch(&self, _: Executable, _: &str, _: &[String]) -> Result<String, String> {
            self.0.set(self.0.get() + 1);
            Ok(String::new())
        }
    }

    #[test]
    fn discovery_is_verbatim_and_verified() {
        let dispatch = Recorder(Cell::new(0));
        for (name, version) in [
            ("v1", noko_plugin_gocr_core::discovery::DiscoveryVersion::V1),
            (
                "v1beta3",
                noko_plugin_gocr_core::discovery::DiscoveryVersion::V1beta3,
            ),
        ] {
            let output = run(
                &["discovery".into(), "--api-version".into(), name.into()],
                Executable::Reader,
                "ocr",
                &dispatch,
            )
            .unwrap();
            assert_eq!(output, version.raw());
        }
        assert_eq!(dispatch.0.get(), 0);
    }

    #[test]
    fn delete_methods_denied_before_dispatch() {
        use noko_plugin_gocr_core::{OcrCapability, catalog, discovery::DiscoveryVersion};
        let dispatch = Recorder(Cell::new(0));
        let methods = catalog(DiscoveryVersion::V1).unwrap();
        for method in methods
            .iter()
            .filter(|m| m.capability == OcrCapability::Deleter)
        {
            for (exec, tier) in [
                (Executable::Reader, "reader"),
                (Executable::Writer, "writer"),
            ] {
                assert!(run(&[tier.into(), method.id.clone()], exec, "ocr", &dispatch).is_err());
            }
        }
        assert_eq!(dispatch.0.get(), 0);
    }
    #[test]
    fn each_discovery_catalog_has_delete_and_batch_delete_denied() {
        use noko_plugin_gocr_core::{catalog, discovery::DiscoveryVersion};
        let recorder = Recorder(Cell::new(0));
        for (version, text) in [
            (DiscoveryVersion::V1, "v1"),
            (DiscoveryVersion::V1beta3, "v1beta3"),
        ] {
            let methods = catalog(version).unwrap();
            for predicate in if text == "v1beta3" {
                &[0, 1][..]
            } else {
                &[0][..]
            } {
                let method = methods
                    .iter()
                    .find(|m| {
                        if *predicate == 0 {
                            m.http_method == "DELETE"
                        } else {
                            m.id.ends_with(".batchDeleteDocuments")
                        }
                    })
                    .expect("required delete method");
                for (exe, tier) in [
                    (Executable::Reader, "reader"),
                    (Executable::Writer, "writer"),
                ] {
                    assert!(
                        run(
                            &[
                                tier.into(),
                                method.id.clone(),
                                "--api-version".into(),
                                text.into()
                            ],
                            exe,
                            "ocr",
                            &recorder
                        )
                        .is_err()
                    );
                }
            }
        }
        assert_eq!(recorder.0.get(), 0);
    }
    #[test]
    fn methods_selects_version() {
        let recorder = Recorder(Cell::new(0));
        for (version, expected) in [("v1", 42), ("v1beta3", 48)] {
            let output = run(
                &["methods".into(), "--api-version".into(), version.into()],
                Executable::Reader,
                "ocr",
                &recorder,
            )
            .unwrap();
            let methods: serde_json::Value = serde_json::from_str(&output).unwrap();
            assert_eq!(methods.as_array().unwrap().len(), expected);
        }
        assert_eq!(recorder.0.get(), 0);
    }
}
