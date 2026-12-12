//! `noko config {path, show, init, validate, set}` command family (D39 §2.2, §3).
#![forbid(unsafe_code)]

use std::{future::Future, pin::Pin};

use noko_fsafe::{OwnerCheck, read_private};
use tokio_util::sync::CancellationToken;

use crate::{
    cli::{exit::ExitStatus, toplevel::TopLevel},
    commands::{Invocation, Parsed, UsageError},
    composition::{
        Composition,
        config::{
            ConfigAdmission, ConfigSetError, ConfigWriteError, default_config_template,
            set_config_key, write_config_atomic,
        },
    },
};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum TextJson {
    Text,
    Json,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum TomlJson {
    Toml,
    Json,
}

#[derive(Debug, Clone, PartialEq, Eq)]
enum ConfigCommand {
    Path {
        output: TextJson,
    },
    Show {
        effective: bool,
        output: TomlJson,
    },
    Init {
        force: bool,
        output: TextJson,
    },
    Validate {
        output: TextJson,
    },
    Set {
        key: String,
        value: String,
        output: TextJson,
    },
}

pub(crate) fn help(_top: TopLevel) -> &'static str {
    "Usage: noko config <path|show|init|validate|set> [options]\n\
     Subcommands:\n  \
       path [--output text|json]                Show resolved config.toml path\n  \
       show [--effective] [--output toml|json]  Show persisted or effective configuration\n  \
       init [--force] [--output text|json]      Create a default 0600 config.toml\n  \
       validate [--output text|json]            Validate config.toml permissions and schema\n  \
       set <key> <value> [--output text|json]   Set a single allowlisted dotted key"
}

fn parse_text_json(value: &str) -> Result<TextJson, UsageError> {
    match value {
        "text" => Ok(TextJson::Text),
        "json" => Ok(TextJson::Json),
        _ => Err(UsageError(format!(
            "invalid --output value '{value}' (expected text or json)"
        ))),
    }
}

fn parse_toml_json(value: &str) -> Result<TomlJson, UsageError> {
    match value {
        "toml" => Ok(TomlJson::Toml),
        "json" => Ok(TomlJson::Json),
        _ => Err(UsageError(format!(
            "invalid --output value '{value}' (expected toml or json)"
        ))),
    }
}

pub(crate) fn parse(_top: TopLevel, argv: &[String]) -> Parsed {
    let Some((sub, rest)) = argv.split_first() else {
        return Err(UsageError(help(TopLevel::Config).into()));
    };
    let cmd = match sub.as_str() {
        "path" => {
            let mut output = TextJson::Text;
            let mut idx = 0;
            while idx < rest.len() {
                match rest[idx].as_str() {
                    "--output" => {
                        idx += 1;
                        let val = rest
                            .get(idx)
                            .ok_or_else(|| UsageError("--output requires a value".into()))?;
                        output = parse_text_json(val)?;
                    }
                    arg if arg.starts_with("--output=") => {
                        output = parse_text_json(&arg["--output=".len()..])?;
                    }
                    other => {
                        return Err(UsageError(format!(
                            "unexpected argument for `noko config path`: {other}"
                        )));
                    }
                }
                idx += 1;
            }
            ConfigCommand::Path { output }
        }
        "show" => {
            let mut effective = false;
            let mut output = TomlJson::Toml;
            let mut idx = 0;
            while idx < rest.len() {
                match rest[idx].as_str() {
                    "--effective" => effective = true,
                    "--output" => {
                        idx += 1;
                        let val = rest
                            .get(idx)
                            .ok_or_else(|| UsageError("--output requires a value".into()))?;
                        output = parse_toml_json(val)?;
                    }
                    arg if arg.starts_with("--output=") => {
                        output = parse_toml_json(&arg["--output=".len()..])?;
                    }
                    other => {
                        return Err(UsageError(format!(
                            "unexpected argument for `noko config show`: {other}"
                        )));
                    }
                }
                idx += 1;
            }
            ConfigCommand::Show { effective, output }
        }
        "init" => {
            let mut force = false;
            let mut output = TextJson::Text;
            let mut idx = 0;
            while idx < rest.len() {
                match rest[idx].as_str() {
                    "--force" => force = true,
                    "--output" => {
                        idx += 1;
                        let val = rest
                            .get(idx)
                            .ok_or_else(|| UsageError("--output requires a value".into()))?;
                        output = parse_text_json(val)?;
                    }
                    arg if arg.starts_with("--output=") => {
                        output = parse_text_json(&arg["--output=".len()..])?;
                    }
                    other => {
                        return Err(UsageError(format!(
                            "unexpected argument for `noko config init`: {other}"
                        )));
                    }
                }
                idx += 1;
            }
            ConfigCommand::Init { force, output }
        }
        "validate" => {
            let mut output = TextJson::Text;
            let mut idx = 0;
            while idx < rest.len() {
                match rest[idx].as_str() {
                    "--output" => {
                        idx += 1;
                        let val = rest
                            .get(idx)
                            .ok_or_else(|| UsageError("--output requires a value".into()))?;
                        output = parse_text_json(val)?;
                    }
                    arg if arg.starts_with("--output=") => {
                        output = parse_text_json(&arg["--output=".len()..])?;
                    }
                    other => {
                        return Err(UsageError(format!(
                            "unexpected argument for `noko config validate`: {other}"
                        )));
                    }
                }
                idx += 1;
            }
            ConfigCommand::Validate { output }
        }
        "set" => {
            let mut output = TextJson::Text;
            let mut positional = Vec::new();
            let mut idx = 0;
            while idx < rest.len() {
                match rest[idx].as_str() {
                    "--output" => {
                        idx += 1;
                        let val = rest
                            .get(idx)
                            .ok_or_else(|| UsageError("--output requires a value".into()))?;
                        output = parse_text_json(val)?;
                    }
                    arg if arg.starts_with("--output=") => {
                        output = parse_text_json(&arg["--output=".len()..])?;
                    }
                    arg if arg.starts_with('-') && positional.is_empty() => {
                        return Err(UsageError(format!(
                            "unknown option for `noko config set`: {arg}"
                        )));
                    }
                    other => positional.push(other.to_owned()),
                }
                idx += 1;
            }
            if positional.len() != 2 {
                return Err(UsageError(
                    "usage: noko config set <key> <value> [--output text|json]".into(),
                ));
            }
            ConfigCommand::Set {
                key: positional.remove(0),
                value: positional.remove(0),
                output,
            }
        }
        other => {
            return Err(UsageError(format!(
                "unknown config subcommand '{other}'\n{}",
                help(TopLevel::Config)
            )));
        }
    };
    Ok(Box::new(cmd))
}

impl Invocation for ConfigCommand {
    fn execute<'a>(
        self: Box<Self>,
        ctx: &'a Composition,
        _cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ExitStatus> + Send + 'a>> {
        Box::pin(async move { execute_sync(*self, ctx) })
    }
}

fn execute_sync(cmd: ConfigCommand, ctx: &Composition) -> ExitStatus {
    let loc = ctx.config_location();
    let admission = ctx.config_admission();
    let exists = admission.file_exists(&loc.path);

    match cmd {
        ConfigCommand::Path { output } => {
            match output {
                TextJson::Text => println!("{}", loc.path.display()),
                TextJson::Json => println!(
                    "{}",
                    serde_json::json!({
                        "path": loc.path.display().to_string(),
                        "source": loc.source,
                        "exists": exists,
                    })
                ),
            }
            ExitStatus::Success
        }
        ConfigCommand::Validate { output } => match admission {
            ConfigAdmission::AbsentDefaults(_) | ConfigAdmission::Valid(_) => {
                match output {
                    TextJson::Text => {
                        if exists {
                            println!("valid: {}", loc.path.display());
                        } else {
                            println!(
                                "valid (using defaults; {} does not exist)",
                                loc.path.display()
                            );
                        }
                    }
                    TextJson::Json => println!(
                        "{}",
                        serde_json::json!({
                            "valid": true,
                            "path": loc.path.display().to_string(),
                            "source": loc.source,
                            "exists": exists,
                            "errors": [],
                        })
                    ),
                }
                ExitStatus::Success
            }
            ConfigAdmission::Invalid(err) => {
                match output {
                    TextJson::Text => eprintln!("{err}"),
                    TextJson::Json => println!(
                        "{}",
                        serde_json::json!({
                            "valid": false,
                            "path": loc.path.display().to_string(),
                            "source": loc.source,
                            "exists": exists,
                            "errors": [err],
                        })
                    ),
                }
                ExitStatus::Failure
            }
        },
        ConfigCommand::Show { effective, output } => {
            let cfg = match admission.runtime_config() {
                Ok(cfg) => cfg,
                Err(err) => {
                    eprintln!("{err}");
                    return ExitStatus::Failure;
                }
            };
            if effective {
                match output {
                    TomlJson::Json => {
                        println!(
                            "{}",
                            serde_json::to_string_pretty(cfg).unwrap_or_else(|_| "{}".to_owned())
                        );
                    }
                    TomlJson::Toml => {
                        println!("{}", toml::to_string_pretty(cfg).unwrap_or_default());
                    }
                }
                return ExitStatus::Success;
            }

            if !exists {
                match output {
                    TomlJson::Toml => {
                        println!("# {} does not exist; using defaults", loc.path.display());
                    }
                    TomlJson::Json => println!(
                        "{}",
                        serde_json::json!({
                            "path": loc.path.display().to_string(),
                            "exists": false,
                            "config": {},
                        })
                    ),
                }
                return ExitStatus::Success;
            }

            let check = OwnerCheck {
                want_dir: false,
                require_single_link: true,
                allowed_perm: Some(0o600),
            };
            let bytes = match read_private(&loc.path, 1024 * 1024, &check) {
                Ok(b) => b,
                Err(err) => {
                    eprintln!("cannot read {}: {err}", loc.path.display());
                    return ExitStatus::Failure;
                }
            };
            let text = match String::from_utf8(bytes) {
                Ok(t) => t,
                Err(err) => {
                    eprintln!("invalid UTF-8 in {}: {err}", loc.path.display());
                    return ExitStatus::Failure;
                }
            };
            match output {
                TomlJson::Toml => print!("{text}"),
                TomlJson::Json => {
                    let parsed: toml::Value = match toml::from_str(&text) {
                        Ok(v) => v,
                        Err(err) => {
                            eprintln!("invalid TOML in {}: {err}", loc.path.display());
                            return ExitStatus::Failure;
                        }
                    };
                    println!(
                        "{}",
                        serde_json::to_string_pretty(&parsed).unwrap_or_else(|_| "{}".to_owned())
                    );
                }
            }
            ExitStatus::Success
        }
        ConfigCommand::Init { force, output } => {
            let template = default_config_template(&ctx.home);
            match write_config_atomic(loc, &template, force) {
                Ok(()) => {
                    match output {
                        TextJson::Text => println!("initialized {}", loc.path.display()),
                        TextJson::Json => println!(
                            "{}",
                            serde_json::json!({
                                "initialized": true,
                                "path": loc.path.display().to_string(),
                                "source": loc.source,
                                "forced": force,
                            })
                        ),
                    }
                    ExitStatus::Success
                }
                Err(err) => {
                    let code = match &err {
                        ConfigWriteError::AlreadyExists(_) => "already_exists",
                        ConfigWriteError::InadmissibleTarget { .. } => "inadmissible_target",
                        ConfigWriteError::Io { .. } => "io_error",
                    };
                    match output {
                        TextJson::Text => eprintln!("{err}"),
                        TextJson::Json => println!(
                            "{}",
                            serde_json::json!({
                                "initialized": false,
                                "path": loc.path.display().to_string(),
                                "error": code,
                                "message": err.to_string(),
                            })
                        ),
                    }
                    ExitStatus::Failure
                }
            }
        }
        ConfigCommand::Set { key, value, output } => {
            match set_config_key(loc, &ctx.home, &key, &value) {
                Ok(updated) => {
                    match output {
                        TextJson::Text => println!("updated {key} in {}", loc.path.display()),
                        TextJson::Json => println!(
                            "{}",
                            serde_json::json!({
                                "updated": true,
                                "key": key,
                                "path": loc.path.display().to_string(),
                                "effective": updated,
                            })
                        ),
                    }
                    ExitStatus::Success
                }
                Err(ConfigSetError::Usage(msg)) => {
                    match output {
                        TextJson::Text => eprintln!("{msg}"),
                        TextJson::Json => println!(
                            "{}",
                            serde_json::json!({
                                "updated": false,
                                "key": key,
                                "error": "invalid_value",
                                "message": msg,
                            })
                        ),
                    }
                    ExitStatus::Usage
                }
                Err(err @ (ConfigSetError::CorruptExisting(_) | ConfigSetError::Write(_))) => {
                    match output {
                        TextJson::Text => eprintln!("{err}"),
                        TextJson::Json => println!(
                            "{}",
                            serde_json::json!({
                                "updated": false,
                                "key": key,
                                "error": "config_error",
                                "message": err.to_string(),
                            })
                        ),
                    }
                    ExitStatus::Failure
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::{PermissionsExt, symlink};

    fn ctx_with_xdg(home: &std::path::Path, xdg: &std::path::Path) -> Composition {
        let env = noko_sandbox::EnvMap::from([
            ("HOME".into(), home.display().to_string()),
            ("XDG_CONFIG_HOME".into(), xdg.display().to_string()),
        ]);
        crate::composition::env::capture_from_env(env, home.to_path_buf(), home.join("noko"))
            .unwrap()
    }

    #[test]
    fn config_path_validate_init_and_set_exit_codes() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path().canonicalize().unwrap();
        let home = root.join("home");
        let xdg = root.join("xdg");
        std::fs::create_dir_all(&home).unwrap();
        std::fs::create_dir_all(&xdg).unwrap();

        // Absent -> path=0, validate=0
        let ctx = ctx_with_xdg(&home, &xdg);
        assert_eq!(
            execute_sync(
                ConfigCommand::Path {
                    output: TextJson::Json
                },
                &ctx
            ),
            ExitStatus::Success
        );
        assert_eq!(
            execute_sync(
                ConfigCommand::Validate {
                    output: TextJson::Json
                },
                &ctx
            ),
            ExitStatus::Success
        );

        // Corrupt + 0644 -> path=0, validate=1, show=1, set=1, init without --force=1
        let cfg_path = xdg.join("noko/config.toml");
        noko_fsafe::ensure_private_dir(cfg_path.parent().unwrap(), &Default::default()).unwrap();
        std::fs::write(&cfg_path, b"[paths\nbad").unwrap();
        std::fs::set_permissions(&cfg_path, std::fs::Permissions::from_mode(0o644)).unwrap();
        let ctx = ctx_with_xdg(&home, &xdg);
        assert_eq!(
            execute_sync(
                ConfigCommand::Path {
                    output: TextJson::Json
                },
                &ctx
            ),
            ExitStatus::Success
        );
        assert_eq!(
            execute_sync(
                ConfigCommand::Validate {
                    output: TextJson::Json
                },
                &ctx
            ),
            ExitStatus::Failure
        );
        assert_eq!(
            execute_sync(
                ConfigCommand::Show {
                    effective: true,
                    output: TomlJson::Json
                },
                &ctx
            ),
            ExitStatus::Failure
        );
        assert_eq!(
            execute_sync(
                ConfigCommand::Set {
                    key: "paths.database".into(),
                    value: "/tmp/x/noko.sqlite".into(),
                    output: TextJson::Json,
                },
                &ctx
            ),
            ExitStatus::Failure
        );
        assert_eq!(
            execute_sync(
                ConfigCommand::Init {
                    force: false,
                    output: TextJson::Json,
                },
                &ctx
            ),
            ExitStatus::Failure
        );

        // init --force replaces corrupt 0644 regular file -> exit 0, now validate=0
        assert_eq!(
            execute_sync(
                ConfigCommand::Init {
                    force: true,
                    output: TextJson::Json,
                },
                &ctx
            ),
            ExitStatus::Success
        );
        let ctx = ctx_with_xdg(&home, &xdg);
        assert_eq!(
            execute_sync(
                ConfigCommand::Validate {
                    output: TextJson::Json
                },
                &ctx
            ),
            ExitStatus::Success
        );

        // set valid key -> exit 0; relative path -> exit 2
        assert_eq!(
            execute_sync(
                ConfigCommand::Set {
                    key: "paths.database".into(),
                    value: "/tmp/x/noko.sqlite".into(),
                    output: TextJson::Json,
                },
                &ctx
            ),
            ExitStatus::Success
        );
        assert_eq!(
            execute_sync(
                ConfigCommand::Set {
                    key: "paths.database".into(),
                    value: "relative.db".into(),
                    output: TextJson::Json,
                },
                &ctx
            ),
            ExitStatus::Usage
        );

        // Symlink refused even with init --force -> exit 1, target untouched
        std::fs::remove_file(&cfg_path).unwrap();
        let target = root.join("target.toml");
        std::fs::write(&target, b"keep-me").unwrap();
        symlink(&target, &cfg_path).unwrap();
        let ctx = ctx_with_xdg(&home, &xdg);
        assert_eq!(
            execute_sync(
                ConfigCommand::Init {
                    force: true,
                    output: TextJson::Json,
                },
                &ctx
            ),
            ExitStatus::Failure
        );
        assert_eq!(std::fs::read(&target).unwrap(), b"keep-me");
    }
}
