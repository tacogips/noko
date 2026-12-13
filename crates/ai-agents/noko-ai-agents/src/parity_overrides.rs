//! Validation of host-supplied, test-only parity configuration.
//!
//! This module does not acquire process environment variables. A binary may
//! collect its own inputs and pass them to [`ParityOverrides::validate`].

use std::path::PathBuf;

/// A confined agent launcher and its working directory.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct LauncherOverride {
    pub launcher: PathBuf,
    pub working_dir: PathBuf,
}

/// Raw values supplied by the host, before the parity-mode gate.
#[derive(Clone, Debug, Default)]
pub struct ParityOverrideInputs {
    pub openrouter_base_url: Option<String>,
    pub cursor: Option<LauncherOverride>,
    pub kiro: Option<LauncherOverride>,
    pub opencode: Option<LauncherOverride>,
    pub muse: Option<LauncherOverride>,
    pub pi: Option<LauncherOverride>,
}

/// Test-only overrides validated for use by a host.
#[derive(Clone, Debug, Default)]
pub struct ParityOverrides {
    openrouter_base_url: Option<url::Url>,
    cursor: Option<LauncherOverride>,
    kiro: Option<LauncherOverride>,
    opencode: Option<LauncherOverride>,
    muse: Option<LauncherOverride>,
    pi: Option<LauncherOverride>,
}

/// Why a host override was rejected.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ParityOverrideError {
    /// Overrides require an explicit test or parity mode.
    ModeRequired,
    /// The OpenRouter endpoint must be an HTTP loopback URL.
    InvalidLoopbackUrl,
    /// Launcher and working directory paths must be absolute.
    InvalidLauncherPath,
}

impl ParityOverrides {
    /// Return the validated loopback endpoint, if one was supplied.
    pub fn openrouter_base_url(&self) -> Option<&url::Url> {
        self.openrouter_base_url.as_ref()
    }
    /// Return the validated Cursor launcher paths.
    pub fn cursor(&self) -> Option<&LauncherOverride> {
        self.cursor.as_ref()
    }
    /// Return the validated Kiro launcher paths.
    pub fn kiro(&self) -> Option<&LauncherOverride> {
        self.kiro.as_ref()
    }
    /// Return the validated OpenCode launcher paths.
    pub fn opencode(&self) -> Option<&LauncherOverride> {
        self.opencode.as_ref()
    }
    /// Return the validated Muse launcher paths.
    pub fn muse(&self) -> Option<&LauncherOverride> {
        self.muse.as_ref()
    }
    /// Return the validated pi launcher paths.
    pub fn pi(&self) -> Option<&LauncherOverride> {
        self.pi.as_ref()
    }
    /// Validate overrides without consulting the process environment.
    pub fn validate(
        inputs: ParityOverrideInputs,
        enabled: bool,
    ) -> Result<Self, ParityOverrideError> {
        let has_overrides = inputs.openrouter_base_url.is_some()
            || inputs.cursor.is_some()
            || inputs.kiro.is_some()
            || inputs.opencode.is_some()
            || inputs.muse.is_some()
            || inputs.pi.is_some();
        if has_overrides && !enabled {
            return Err(ParityOverrideError::ModeRequired);
        }
        let openrouter_base_url = inputs
            .openrouter_base_url
            .map(|base| {
                let url =
                    url::Url::parse(&base).map_err(|_| ParityOverrideError::InvalidLoopbackUrl)?;
                let loopback = match url.host() {
                    Some(url::Host::Domain(host)) => host == "localhost",
                    Some(url::Host::Ipv4(ip)) => ip.is_loopback(),
                    Some(url::Host::Ipv6(ip)) => ip.is_loopback(),
                    None => false,
                };
                if url.scheme() != "http"
                    || !loopback
                    || !url.username().is_empty()
                    || url.password().is_some()
                    || url.query().is_some()
                    || url.fragment().is_some()
                {
                    return Err(ParityOverrideError::InvalidLoopbackUrl);
                }
                Ok(url)
            })
            .transpose()?;
        for launcher in [
            &inputs.cursor,
            &inputs.kiro,
            &inputs.opencode,
            &inputs.muse,
            &inputs.pi,
        ]
        .into_iter()
        .flatten()
        {
            if !launcher.launcher.is_absolute() || !launcher.working_dir.is_absolute() {
                return Err(ParityOverrideError::InvalidLauncherPath);
            }
        }
        Ok(Self {
            openrouter_base_url,
            cursor: inputs.cursor,
            kiro: inputs.kiro,
            opencode: inputs.opencode,
            muse: inputs.muse,
            pi: inputs.pi,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn override_requires_mode_and_valid_loopback() {
        for base in [
            "http://127.0.0.1:1234/api",
            "http://localhost/api",
            "http://[::1]/api",
        ] {
            let input = ParityOverrideInputs {
                openrouter_base_url: Some(base.into()),
                ..Default::default()
            };
            assert_eq!(
                ParityOverrides::validate(input.clone(), false).unwrap_err(),
                ParityOverrideError::ModeRequired
            );
            assert!(ParityOverrides::validate(input, true).is_ok());
        }
        for base in [
            "http://example.com",
            "http:///x",
            "http://0.0.0.0",
            "http://192.0.2.1",
            "http://localhost.:1234",
            "https://localhost",
            "http://localhost.example.com",
            "http://user@localhost",
            "http://localhost/?x=1",
            "not a url",
        ] {
            let input = ParityOverrideInputs {
                openrouter_base_url: Some(base.into()),
                ..Default::default()
            };
            assert_eq!(
                ParityOverrides::validate(input, true).unwrap_err(),
                ParityOverrideError::InvalidLoopbackUrl
            );
        }
    }

    #[test]
    fn launcher_overrides_require_mode_and_absolute_paths() {
        let launcher = LauncherOverride {
            launcher: "/tmp/agent".into(),
            working_dir: "/tmp".into(),
        };
        let input = ParityOverrideInputs {
            opencode: Some(launcher),
            ..Default::default()
        };
        assert_eq!(
            ParityOverrides::validate(input.clone(), false).unwrap_err(),
            ParityOverrideError::ModeRequired
        );
        assert!(ParityOverrides::validate(input, true).is_ok());
        let input = ParityOverrideInputs {
            pi: Some(LauncherOverride {
                launcher: "relative".into(),
                working_dir: "/tmp".into(),
            }),
            ..Default::default()
        };
        assert_eq!(
            ParityOverrides::validate(input, true).unwrap_err(),
            ParityOverrideError::InvalidLauncherPath
        );
        let input = ParityOverrideInputs {
            pi: Some(LauncherOverride {
                launcher: "/tmp/agent".into(),
                working_dir: "relative".into(),
            }),
            ..Default::default()
        };
        assert_eq!(
            ParityOverrides::validate(input, true).unwrap_err(),
            ParityOverrideError::InvalidLauncherPath
        );
        assert!(ParityOverrides::validate(ParityOverrideInputs::default(), false).is_ok());
    }
}
