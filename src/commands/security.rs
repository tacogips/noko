//! Version and local passkey administration commands.
use super::{Invocation, Parsed, Stub, UsageError};
use crate::{
    cli::{exit::ExitStatus, toplevel::TopLevel},
    composition::Composition,
};
use noko_server::passkeys::{PasskeyError, PasskeyService};
use std::{future::Future, pin::Pin};
use tokio_util::sync::CancellationToken;

struct Auth {
    action: String,
    argument: Option<String>,
    json: Option<bool>,
    help: bool,
}

pub(crate) fn parse(top: TopLevel, argv: &[String]) -> Parsed {
    if top == TopLevel::Version {
        return Ok(Box::new(Stub(top)));
    }
    let action = argv.first().cloned().unwrap_or_default();
    let mut command = Auth {
        action,
        argument: None,
        json: None,
        help: false,
    };
    if command.action.is_empty() || matches!(command.action.as_str(), "--help" | "-h") {
        command.help = true;
        return Ok(Box::new(command));
    }
    if !matches!(
        command.action.as_str(),
        "invite" | "users" | "revoke-user" | "revoke-key"
    ) {
        return Err(UsageError("unknown auth command".into()));
    }
    let mut args = argv[1..].iter();
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--help" | "-h" => command.help = true,
            "--output" if command.action == "users" => {
                command.json = match args.next().map(String::as_str) {
                    Some("json") => Some(true),
                    Some("text") => Some(false),
                    _ => return Err(UsageError("output must be text or json".into())),
                };
            }
            _ if arg.starts_with('-') => return Err(UsageError(format!("unknown option: {arg}"))),
            _ if command.argument.is_none() => command.argument = Some(arg.clone()),
            _ => return Err(UsageError("too many arguments".into())),
        }
    }
    if !command.help && (command.argument.is_some() == (command.action == "users")) {
        return Err(UsageError("invalid arguments".into()));
    }
    Ok(Box::new(command))
}

pub(crate) fn help(top: TopLevel) -> &'static str {
    match top {
        TopLevel::Auth => "Usage: noko auth <invite|users|revoke-user|revoke-key>",
        TopLevel::Version => "Usage: noko version [arguments]",
        _ => unreachable!("incorrect command module"),
    }
}

impl Invocation for Auth {
    fn execute<'a>(
        self: Box<Self>,
        ctx: &'a Composition,
        _cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = ExitStatus> + Send + 'a>> {
        Box::pin(async move {
            if self.help {
                println!("{}", help(TopLevel::Auth));
                if self.action == "users" {
                    println!("Options: --output <text|json>");
                }
                return ExitStatus::Success;
            }
            let Some(origin) = ctx.env.get("NOKO_WEB_ORIGIN").filter(|v| !v.is_empty()) else {
                eprintln!("NOKO_WEB_ORIGIN is required");
                return ExitStatus::Usage;
            };
            let web_auth_root = match ctx.runtime_config() {
                Ok(cfg) => cfg.paths.web_auth_root.clone(),
                Err(error) => {
                    eprintln!("{error}");
                    return ExitStatus::Usage;
                }
            };
            let result = PasskeyService::at_root(&web_auth_root, origin)
                .and_then(|service| self.run(&service, origin));
            match result {
                Ok(()) => ExitStatus::Success,
                Err(error) => {
                    eprintln!("{error}");
                    ExitStatus::Failure
                }
            }
        })
    }
}

impl Auth {
    fn run(&self, service: &PasskeyService, origin: &str) -> Result<(), PasskeyError> {
        let argument = self.argument.as_deref().unwrap_or_default();
        match self.action.as_str() {
            "invite" => {
                let invitation = service.issue_invitation(argument, chrono::Utc::now())?;
                println!(
                    "{}/#invitation={}\nExpires: {}",
                    origin.trim_end_matches('/'),
                    invitation.token.as_str(),
                    invitation.expires_at.to_rfc3339()
                );
            }
            "users" => {
                let users = service.users()?;
                if self.json != Some(false) {
                    let users: Vec<_> = users.iter().map(|user| {
                        let mut value = serde_json::json!({"id": user.id.to_string(), "name": user.name, "enabled": user.enabled});
                        value.sort_all_objects();
                        value
                    }).collect();
                    if self.json == Some(true) {
                        println!("{}", serde_json::json!({"users": users}));
                    } else if users.is_empty() {
                        println!("[\n\n]");
                    } else {
                        println!("{:#}", serde_json::json!(users));
                    }
                } else {
                    for user in users {
                        println!(
                            "{}\t{}\t{}",
                            user.id,
                            user.name,
                            if user.enabled { "enabled" } else { "disabled" }
                        );
                    }
                }
            }
            "revoke-user" => {
                let user = service
                    .user_by_name(argument)?
                    .ok_or(PasskeyError::NotFound)?;
                service.revoke_user(user.id)?;
            }
            "revoke-key" => service.revoke_credential(argument)?,
            _ => return Err(PasskeyError::InvalidRequest),
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use noko_fsafe::{PrivateDirOptions, ensure_private_dir, write_private};
    use noko_sandbox::EnvMap;

    #[tokio::test]
    async fn auth_uses_configured_web_auth_root_and_ignores_env_var() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path().canonicalize().unwrap();
        let xdg = root.join("xdg");
        let configured_auth = root.join("configured-auth");
        let ignored_auth = root.join("ignored-env-auth");
        let config_path = xdg.join("noko/config.toml");
        ensure_private_dir(config_path.parent().unwrap(), &PrivateDirOptions::default()).unwrap();
        let toml = format!(
            "[paths]\nweb_auth_root = {}\n",
            toml::Value::String(configured_auth.display().to_string())
        );
        write_private(&config_path, toml.as_bytes()).unwrap();

        let mut env = EnvMap::new();
        env.insert("XDG_CONFIG_HOME".into(), xdg.display().to_string());
        env.insert("NOKO_WEB_ORIGIN".into(), "https://noko.example.test".into());
        env.insert(
            "NOKO_WEB_AUTH_ROOT".into(),
            ignored_auth.display().to_string(),
        );

        let ctx = Composition::from_parts(
            Default::default(),
            env,
            root.clone(),
            root.clone(),
            root.join("app"),
            root.join("noko"),
        );

        let cmd = parse(TopLevel::Auth, &["invite".into(), "alice".into()]).unwrap();
        let status = cmd.execute(&ctx, CancellationToken::new()).await;
        assert_eq!(status, ExitStatus::Success);
        assert!(configured_auth.join("credentials.json").exists());
        assert!(!configured_auth.join(".noko/web-auth").exists());
        assert!(!ignored_auth.exists());
    }
}
