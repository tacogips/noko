//! Push-time admission of the transport, following Riela's `transportPolicy`.
//!
//! HTTPS needs a credential helper, and every helper that applies to the URL
//! must be admitted. SSH runs the system client with its configuration files,
//! local commands and proxy commands switched off.
use super::{
    LocalGitGrant, git_command,
    user_config::{Helper, config_environment, trusted_executable},
};
use std::path::Path;
use tokio_util::sync::CancellationToken;

const SSH: &str = "/usr/bin/ssh";

/// How the commands that reach the remote are run.
pub(super) struct Transport {
    /// Git arguments that precede the subcommand.
    pub(super) arguments: Vec<String>,
    pub(super) environment: Vec<(String, String)>,
}

/// Riela's SSH command line, used for `core.sshCommand` and `GIT_SSH_COMMAND`.
fn ssh_command(ssh: &str) -> String {
    format!("{ssh} -F /dev/null -oBatchMode=yes -oPermitLocalCommand=no -oProxyCommand=none")
}

fn refusal(detail: impl std::fmt::Display) -> String {
    format!(
        "git push refused: {detail} (fix the global or system git config: an empty \
         credential.helper entry resets the list before a trusted helper; on macOS the keychain \
         helper needs the Command Line Tools, `xcode-select --install`)"
    )
}

/// Whether a helper entry applies to the URL being pushed.
enum Applies {
    Yes,
    No,
    /// A partial or user-qualified pattern that `git config` cannot match.
    Unknown,
}

impl LocalGitGrant {
    /// Admit the transport for `url`, or say why nothing may be sent.
    pub(super) async fn admit_transport(
        &self,
        url: &str,
        cancel: &CancellationToken,
    ) -> Result<Transport, String> {
        let mut environment = self.push_environment();
        let mut arguments = Vec::new();
        if let Some(rest) = url.strip_prefix("https://") {
            if let Some(gh) = self.admit_https_helpers(url, rest, cancel).await? {
                environment = self.environment.clone();
                environment.extend(self.transport.with_only_helper(&gh).environment());
            }
        } else if url.starts_with("ssh://") || (!url.contains("://") && !url.starts_with('/')) {
            let ssh = trusted_executable(Path::new(SSH))
                .map_err(|reason| format!("git push refused: {SSH} {reason}"))?;
            let ssh = ssh.to_str().ok_or("git push refused: invalid SSH path")?;
            let command = ssh_command(ssh);
            arguments = vec!["-c".into(), format!("core.sshCommand={command}")];
            environment.push(("GIT_SSH".into(), ssh.into()));
            environment.push(("GIT_SSH_COMMAND".into(), command));
        }
        Ok(Transport {
            arguments,
            environment,
        })
    }

    /// Require at least one applicable helper and refuse any that is not
    /// admitted. On github.com a selected GitHub CLI helper is used alone, and
    /// is returned.
    async fn admit_https_helpers(
        &self,
        url: &str,
        authority_and_path: &str,
        cancel: &CancellationToken,
    ) -> Result<Option<String>, String> {
        let helpers = &self.transport.helpers;
        let host = authority_and_path
            .split(['/', ':'])
            .next()
            .unwrap_or_default();
        if host.eq_ignore_ascii_case("github.com") {
            let entries: Vec<_> = helpers
                .iter()
                .map(|helper| (helper.key.clone(), helper.value.clone()))
                .collect();
            if let Some(selected) = self.url_match(&entries, url, cancel).await?
                && selected.starts_with('!')
            {
                let rejected = helpers
                    .iter()
                    .rfind(|helper| helper.value == selected)
                    .and_then(|helper| helper.rejected.as_ref());
                return match rejected {
                    Some(rejected) => Err(refusal(format!("credential helper {rejected}"))),
                    None => Ok(Some(selected)),
                };
            }
        }
        let mut effective: Vec<&Helper> = Vec::new();
        for helper in helpers {
            match self.applies(helper, url, cancel).await? {
                Applies::Yes if helper.value.is_empty() => effective.clear(),
                Applies::Yes => effective.push(helper),
                // Refuse rather than guess about a rejected helper.
                Applies::Unknown if helper.rejected.is_some() => effective.push(helper),
                Applies::Unknown | Applies::No => {}
            }
        }
        if let Some(rejected) = effective.iter().find_map(|h| h.rejected.as_ref()) {
            return Err(refusal(format!("credential helper {rejected}")));
        }
        if effective.iter().any(|helper| helper.value.starts_with('!')) {
            return Err(refusal(
                "the GitHub CLI credential helper is only used for github.com",
            ));
        }
        if effective.is_empty() {
            return Err(refusal(
                "an HTTPS push requires a trusted credential helper",
            ));
        }
        Ok(None)
    }

    async fn applies(
        &self,
        helper: &Helper,
        url: &str,
        cancel: &CancellationToken,
    ) -> Result<Applies, String> {
        if helper.key == "credential.helper" {
            return Ok(Applies::Yes);
        }
        let pattern = helper
            .key
            .strip_prefix("credential.")
            .and_then(|key| key.strip_suffix(".helper"))
            .unwrap_or_default();
        let qualified = pattern.split_once("://").is_some_and(|(_, rest)| {
            !rest
                .split('/')
                .next()
                .is_some_and(|authority| authority.contains('@'))
        });
        if !qualified {
            return Ok(Applies::Unknown);
        }
        let entry = [(helper.key.clone(), "matched".to_owned())];
        Ok(match self.url_match(&entry, url, cancel).await? {
            Some(_) => Applies::Yes,
            None => Applies::No,
        })
    }

    /// The `credential.helper` value git selects for `url` among `entries`.
    async fn url_match(
        &self,
        entries: &[(String, String)],
        url: &str,
        cancel: &CancellationToken,
    ) -> Result<Option<String>, String> {
        let failed = || "git push refused: credential helpers could not be matched".to_owned();
        let mut spec = git_command(
            &self.git_path,
            &self.repository,
            &["config", "--get-urlmatch", "credential.helper", url],
        );
        spec.env.extend(config_environment(entries));
        let result = self
            .live
            .run(spec, cancel.clone())
            .await
            .ok_or_else(failed)?;
        if result.signaled || result.truncated {
            return Err(failed());
        }
        match result.exit_code {
            0 => String::from_utf8(result.stdout)
                .map(|value| Some(value.trim_end_matches('\n').to_owned()))
                .map_err(|_| failed()),
            // Exit status 1 means that no entry matched.
            1 => Ok(None),
            _ => Err(failed()),
        }
    }
}

#[cfg(test)]
#[path = "transport_admission_tests.rs"]
mod tests;
