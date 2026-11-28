//! Authentication bootstrap validation helpers.
#[path = "bootstrap_options.rs"]
mod options;
#[path = "bootstrap_registration.rs"]
mod registration;
#[path = "bootstrap_token.rs"]
mod token;
use crate::{
    env::ProfileName,
    product::{GoogleProduct, is_guarded_revoke_product},
};
pub use token::{GoogleTokenPaths, production_token_provider, select_google_token_provider};

/// Invalid or ambiguous explicit revoke selection.
#[derive(Debug, thiserror::Error)]
pub enum RevokeGuardError {
    #[error("Select one credential/profile")]
    Profile,
    #[error("Authentication revoke requires an exact confirmation")]
    Confirmation,
}

/// Validate the explicit profile and confirmation before starting a revoke process.
pub fn validate_revoke_selection(
    product: GoogleProduct,
    args: &[String],
) -> Result<ProfileName, RevokeGuardError> {
    let mut profile = None;
    let mut confirmation = None;
    let mut i = 0;
    while i < args.len() {
        let arg = &args[i];
        let (key, inline) = arg
            .split_once('=')
            .map_or((arg.as_str(), None), |(key, val)| (key, Some(val)));
        if matches!(
            key,
            "--credential" | "--profile" | "--oauth-profile" | "--confirm-credential"
        ) {
            let value = match inline {
                Some(value) => value,
                None => {
                    i += 1;
                    args.get(i)
                        .map(String::as_str)
                        .filter(|v| !v.starts_with("--"))
                        .ok_or(RevokeGuardError::Profile)?
                }
            };
            if key == "--confirm-credential" {
                if confirmation.replace(value).is_some() {
                    return Err(RevokeGuardError::Confirmation);
                }
            } else if profile.replace(value).is_some() {
                return Err(RevokeGuardError::Profile);
            }
        }
        i += 1;
    }
    let profile = ProfileName::parse(profile.ok_or(RevokeGuardError::Profile)?)
        .map_err(|_| RevokeGuardError::Profile)?;
    if is_guarded_revoke_product(product) && confirmation != Some(profile.as_str()) {
        return Err(RevokeGuardError::Confirmation);
    }
    Ok(profile)
}

/// A guarded revoke failed without exposing process output.
#[derive(Debug, thiserror::Error)]
pub enum RevokeError {
    #[error(transparent)]
    Guard(#[from] RevokeGuardError),
    #[error("Authentication revoke failed")]
    Process(#[from] crate::gcloud::ProcessError),
    #[error("Authentication revoke failed")]
    Rejected,
    #[error("Authentication storage failed")]
    Storage(#[from] crate::storage::StorageError),
}

/// Revoke the selected isolated gcloud profile, marking it revoked before removing its binding.
/// The caller must establish that the selected profile matches `profile_dir` and has a valid binding.
pub async fn revoke_bound_profile(
    product: GoogleProduct,
    args: &[String],
    profile_dir: &std::path::Path,
    env: &noko_tool_kit::EnvMap,
    storage: &(dyn crate::storage::PrivateStorage + Sync),
    runner: &dyn crate::gcloud::ProcessRunner,
    cancel: tokio_util::sync::CancellationToken,
) -> Result<(), RevokeError> {
    validate_revoke_selection(product, args)?;
    let command: Vec<String> = ["auth", "application-default", "revoke", "--quiet"]
        .into_iter()
        .map(str::to_owned)
        .collect();
    let result = runner
        .run(&command, env, profile_dir, false, cancel)
        .await?;
    if result.exit_code != 0 {
        return Err(RevokeError::Rejected);
    }
    storage.write(&profile_dir.join(".migration-complete"), b"revoked\n")?;
    storage.delete(&profile_dir.join("provider.json"))?;
    Ok(())
}

/// A prepared invocation or a response produced by the authentication layer.
pub enum Preparation {
    Handled(noko_tool_kit::RunResult),
    Invoke {
        env: noko_tool_kit::EnvMap,
        cleanup: Vec<std::path::PathBuf>,
        revoke_sentinel: Option<std::path::PathBuf>,
    },
}

/// Bootstrap configuration and isolated dependencies for one product and profile.
pub struct Bootstrap<S, P> {
    pub product: GoogleProduct,
    pub role: String,
    pub profile: ProfileName,
    pub profile_dir: std::path::PathBuf,
    pub storage: S,
    pub process: P,
}

/// A bootstrap operation could not be performed safely.
#[derive(Debug, thiserror::Error)]
#[error("Authentication configuration failed")]
pub struct BootstrapError;

impl<S, P> Bootstrap<S, P>
where
    S: crate::storage::PrivateStorage + Send + Sync,
    P: crate::gcloud::ProcessRunner,
{
    /// Resolve an isolated state directory without consulting the process environment.
    pub fn resolve(
        product: GoogleProduct,
        role: &str,
        selected_profile: Option<&str>,
        marketing_product: Option<&str>,
        env: &noko_tool_kit::EnvMap,
        storage: S,
        process: P,
    ) -> Result<Self, BootstrapError> {
        ProfileName::parse(role).map_err(|_| BootstrapError)?;
        let fallback = match product {
            GoogleProduct::Gmail => "gmail-personal".to_owned(),
            GoogleProduct::Calendar | GoogleProduct::Ocr | GoogleProduct::Service => {
                "google-personal".to_owned()
            }
            GoogleProduct::Docs => format!("docs-{role}"),
            GoogleProduct::Sheets => format!("sheets-{role}"),
            GoogleProduct::Drive => format!("drive-{role}"),
            GoogleProduct::Analytics => "default-env".to_owned(),
            GoogleProduct::Marketing => {
                format!("{}-{role}", marketing_product.unwrap_or("google-ads"))
            }
            GoogleProduct::Youtube => format!("youtube-{role}"),
        };
        let profile = ProfileName::parse(selected_profile.unwrap_or(&fallback))
            .map_err(|_| BootstrapError)?;
        let mut profile_dir = crate::env::xdg_root(env, "XDG_STATE_HOME", ".local/state")
            .map_err(|_| BootstrapError)?;
        profile_dir.push(product_directory(product));
        profile_dir.push("providers");
        profile_dir.push(if product == GoogleProduct::Service {
            "cloud"
        } else {
            role
        });
        profile_dir.push(profile.as_str());
        Ok(Self {
            product,
            role: role.to_owned(),
            profile,
            profile_dir,
            storage,
            process,
        })
    }
    fn validate_callback(
        &self,
        env: &noko_tool_kit::EnvMap,
        explicit_profile: Option<&ProfileName>,
    ) -> Result<(), BootstrapError> {
        let names = crate::env::product_names(self.product);
        let stored = self.stored_callback(env, explicit_profile)?;
        let lookup = |suffix: &str| -> Result<Option<&str>, BootstrapError> {
            let canonical = format!("{}{}", names.canonical_prefix, suffix);
            let legacy = format!("{}{}", names.legacy_prefix, suffix);
            Ok(
                crate::env::resolve_alias(env, &canonical, &[legacy.as_str()])
                    .map_err(|_| BootstrapError)?
                    .or_else(|| stored.get(suffix).map(String::as_str)),
            )
        };
        if let Some(uri) = lookup("OAUTH_REDIRECT_URI")? {
            crate::client_config::ValidatedRedirectUri::parse(uri).map_err(|_| BootstrapError)?;
        }
        if let Some(host) = lookup("OAUTH_LISTEN_HOST")?
            && !host
                .parse::<std::net::IpAddr>()
                .is_ok_and(|ip| ip.is_loopback())
        {
            return Err(BootstrapError);
        }
        if let Some(port) = lookup("OAUTH_LISTEN_PORT")?
            && port.parse::<u16>().map_err(|_| BootstrapError)? == 0
        {
            return Err(BootstrapError);
        }
        Ok(())
    }
    fn stored_callback(
        &self,
        env: &noko_tool_kit::EnvMap,
        explicit_profile: Option<&ProfileName>,
    ) -> Result<std::collections::BTreeMap<String, String>, BootstrapError> {
        if !env.contains_key("HOME") && !env.contains_key("XDG_CONFIG_HOME") {
            return Ok(Default::default());
        }
        let product_dir = config_directory(env, self.product)?;
        let legacy_product = crate::env::legacy_xdg_directory(env, self.product, false)
            .map_err(|_| BootstrapError)?;
        let env_client = crate::env::oauth_client_source(env, self.product, explicit_profile)
            .map_err(|_| BootstrapError)?
            .is_some();
        let canonical_client = self
            .storage
            .exists(&product_dir.join("oauth-client.json"))
            .map_err(|_| BootstrapError)?;
        let legacy_client = if canonical_client {
            false
        } else {
            self.storage
                .exists(&legacy_product.join("oauth-client.json"))
                .map_err(|_| BootstrapError)?
        };
        let paths = if canonical_client || env_client {
            vec![product_dir.join("oauth-callback.json")]
        } else if legacy_client {
            vec![legacy_product.join("oauth-callback.json")]
        } else if self.product != GoogleProduct::Service {
            vec![
                config_directory(env, GoogleProduct::Service)?.join("oauth-callback.json"),
                crate::env::legacy_xdg_directory(env, GoogleProduct::Service, false)
                    .map_err(|_| BootstrapError)?
                    .join("oauth-callback.json"),
            ]
        } else {
            vec![
                product_dir.join("oauth-callback.json"),
                legacy_product.join("oauth-callback.json"),
            ]
        };
        for path in paths {
            match self.storage.read(&path) {
                Ok(data) => return serde_json::from_slice(&data).map_err(|_| BootstrapError),
                Err(crate::storage::StorageError::NotFound) => {}
                Err(_) => return Err(BootstrapError),
            }
        }
        Ok(Default::default())
    }
    fn default_client_environment(
        &self,
        env: &noko_tool_kit::EnvMap,
        explicit_profile: bool,
    ) -> Result<noko_tool_kit::EnvMap, BootstrapError> {
        let mut out = env.clone();
        if crate::env::oauth_client_source(
            env,
            self.product,
            explicit_profile.then_some(&self.profile),
        )
        .map_err(|_| BootstrapError)?
        .is_some()
        {
            return Ok(out);
        }
        if !env.contains_key("HOME") && !env.contains_key("XDG_CONFIG_HOME") {
            return Ok(out);
        }
        let mut candidates = vec![
            config_directory(env, self.product)?.join("oauth-client.json"),
            crate::env::legacy_xdg_directory(env, self.product, false)
                .map_err(|_| BootstrapError)?
                .join("oauth-client.json"),
        ];
        if self.product != GoogleProduct::Service {
            candidates
                .push(config_directory(env, GoogleProduct::Service)?.join("oauth-client.json"));
            candidates.push(
                crate::env::legacy_xdg_directory(env, GoogleProduct::Service, false)
                    .map_err(|_| BootstrapError)?
                    .join("oauth-client.json"),
            );
        }
        for path in candidates {
            match self.storage.read(&path) {
                Ok(_) => {
                    let infix = if explicit_profile {
                        format!(
                            "CREDENTIAL_{}_",
                            self.profile.as_str().to_ascii_uppercase().replace('-', "_")
                        )
                    } else {
                        String::new()
                    };
                    out.insert(
                        format!(
                            "{}{infix}OAUTH_CLIENT_PATH",
                            crate::env::product_names(self.product).canonical_prefix
                        ),
                        path.to_string_lossy().into_owned(),
                    );
                    break;
                }
                Err(crate::storage::StorageError::NotFound) => {}
                Err(_) => return Err(BootstrapError),
            }
        }
        Ok(out)
    }
    async fn gcloud_login(
        &self,
        args: &[String],
        env: &noko_tool_kit::EnvMap,
        explicit_profile: bool,
        cancel: tokio_util::sync::CancellationToken,
    ) -> Result<Preparation, BootstrapError> {
        use crate::product::{
            GoogleRole, add_cloud_platform_scope, requires_custom_gcloud_client, scopes_for,
        };
        let mut index = 2;
        let mut account = None;
        let mut specified_scopes = Vec::new();
        let mut sub_product = None;
        let mut timeout = 300u64;
        while index < args.len() {
            let (key, inline) = args[index]
                .split_once('=')
                .map_or((args[index].as_str(), None), |(key, value)| {
                    (key, Some(value))
                });
            if key == "--no-open" && inline.is_none() {
                index += 1;
                continue;
            }
            if !matches!(
                key,
                "--provider"
                    | "--credential"
                    | "--profile"
                    | "--oauth-profile"
                    | "--account"
                    | "--scope"
                    | "--product"
                    | "--timeout"
            ) {
                return Err(BootstrapError);
            }
            let value = match inline {
                Some(v) => v,
                None => {
                    index += 1;
                    args.get(index)
                        .map(String::as_str)
                        .filter(|v| !v.starts_with("--"))
                        .ok_or(BootstrapError)?
                }
            };
            match key {
                "--account" => {
                    if account.replace(value).is_some()
                        || !value.contains('@')
                        || value.starts_with('-')
                        || !value.bytes().all(|b| (33..=126).contains(&b))
                    {
                        return Err(BootstrapError);
                    }
                }
                "--scope" => {
                    if !(value.starts_with("https://")
                        || matches!(value, "openid" | "email" | "profile"))
                        || !value.bytes().all(|b| (33..=126).contains(&b))
                    {
                        return Err(BootstrapError);
                    }
                    specified_scopes.push(value.to_owned());
                }
                "--product" => {
                    if sub_product.is_some() {
                        return Err(BootstrapError);
                    }
                    sub_product = Some(match value {
                        "google-ads" => crate::product::MarketingSubProduct::GoogleAds,
                        "adsense" => crate::product::MarketingSubProduct::AdSense,
                        "admob" => crate::product::MarketingSubProduct::AdMob,
                        "analytics-data" => crate::product::MarketingSubProduct::AnalyticsData,
                        "search-console" => crate::product::MarketingSubProduct::SearchConsole,
                        _ => return Err(BootstrapError),
                    });
                }
                "--timeout" => {
                    timeout = value.parse().map_err(|_| BootstrapError)?;
                    if !(1..=600).contains(&timeout) {
                        return Err(BootstrapError);
                    }
                }
                _ => {}
            }
            index += 1;
        }
        let role = match self.role.as_str() {
            "reader" => GoogleRole::Reader,
            "draft" => GoogleRole::Draft,
            "sender" => GoogleRole::Sender,
            "threads" => GoogleRole::Threads,
            "message-box" | "messagebox" => GoogleRole::MessageBox,
            "writer" => GoogleRole::Writer,
            "deleter" => GoogleRole::Deleter,
            "admin" => GoogleRole::Admin,
            "auth" => GoogleRole::Auth,
            _ => return Err(BootstrapError),
        };
        let sub_product = if self.product == GoogleProduct::Marketing && sub_product.is_none() {
            Some(crate::product::MarketingSubProduct::GoogleAds)
        } else {
            sub_product
        };
        let default_scopes = scopes_for(self.product, role, sub_product).ok_or(BootstrapError)?;
        let mut scopes = if specified_scopes.is_empty() {
            default_scopes
        } else {
            specified_scopes
        };
        add_cloud_platform_scope(&mut scopes);
        let mut command: Vec<String> = ["auth", "application-default", "login"]
            .into_iter()
            .map(str::to_owned)
            .collect();
        if let Some(account) = account {
            command.push(account.to_owned());
        }
        command.push(format!("--scopes={}", scopes.join(",")));
        command.push("--disable-quota-project".into());
        if args.iter().any(|a| a == "--no-open") {
            command.push("--no-launch-browser".into());
        }
        if requires_custom_gcloud_client(self.product) {
            let source = crate::env::oauth_client_source(
                env,
                self.product,
                explicit_profile.then_some(&self.profile),
            )
            .map_err(|_| BootstrapError)?
            .ok_or(BootstrapError)?;
            let data = match source {
                crate::env::ClientSource::Json(s) => s.as_bytes().to_vec(),
                crate::env::ClientSource::Path(p) => self
                    .storage
                    .read(std::path::Path::new(p))
                    .map_err(|_| BootstrapError)?,
            };
            crate::client_config::validate_desktop_gcloud_client(&data)
                .map_err(|_| BootstrapError)?;
            let path = self.profile_dir.join("oauth-client.json");
            self.storage
                .write(&path, &data)
                .map_err(|_| BootstrapError)?;
            command.push(format!("--client-id-file={}", path.display()));
        }
        let marker = self
            .profile_dir
            .join("gcloud")
            .join(format!(".noko-init-{}", uuid::Uuid::new_v4().simple()));
        self.storage
            .write(&marker, b"")
            .map_err(|_| BootstrapError)?;
        self.storage.delete(&marker).map_err(|_| BootstrapError)?;
        let child_cancel = cancel.child_token();
        let pending =
            self.process
                .run(&command, env, &self.profile_dir, true, child_cancel.clone());
        tokio::pin!(pending);
        let result = tokio::select! {
            result = &mut pending => result.map_err(|_| BootstrapError)?,
            () = tokio::time::sleep(std::time::Duration::from_secs(timeout)) => { child_cancel.cancel(); let _ = pending.await; return Err(BootstrapError); }
        };
        if result.exit_code != 0 {
            return Err(BootstrapError);
        }
        let command: Vec<String> = ["auth", "application-default", "print-access-token"]
            .into_iter()
            .map(str::to_owned)
            .collect();
        let result = self
            .process
            .run(&command, env, &self.profile_dir, false, cancel)
            .await
            .map_err(|_| BootstrapError)?;
        let token = std::str::from_utf8(&result.stdout)
            .map_err(|_| BootstrapError)?
            .trim();
        if result.exit_code != 0
            || token.is_empty()
            || token.len() > 8192
            || !token.bytes().all(|b| (33..=126).contains(&b))
        {
            return Err(BootstrapError);
        }
        let binding =
            serde_json::to_vec(&serde_json::json!({"provider":"gcloud", "scopes":scopes}))
                .map_err(|_| BootstrapError)?;
        self.storage
            .write(&self.profile_dir.join("provider.json"), &binding)
            .map_err(|_| BootstrapError)?;
        Ok(Preparation::Handled(metadata(
            self.product,
            &self.role,
            self.profile.as_str(),
            "READY",
        )))
    }
    /// Prepare a command, resolving any explicitly selected profile for this invocation.
    pub async fn prepare(
        &self,
        args: &[String],
        env: &noko_tool_kit::EnvMap,
        cancel: tokio_util::sync::CancellationToken,
    ) -> Result<Preparation, BootstrapError> {
        if (args.len() >= 2
            && self.product == GoogleProduct::Service
            && args[0] == "clients"
            && args[1] == "register")
            || args
                .iter()
                .any(|a| matches!(a.as_str(), "--help" | "-h" | "--version"))
        {
            return self.prepare_selected(args, env, cancel).await;
        }
        let selected = match options::selected_profile(args, self.product, &self.role) {
            Ok(selected) => selected,
            Err(error) => {
                let callback_profile = options::check_profile_syntax(args)?;
                if args.len() >= 2
                    && matches!(args[0].as_str(), "auth" | "oauth")
                    && args[1] == "login"
                {
                    self.validate_callback(env, callback_profile.as_ref())?;
                }
                return Err(error);
            }
        };
        if let Some(profile) = selected {
            let parent = self.profile_dir.parent().ok_or(BootstrapError)?;
            let scoped = Bootstrap {
                product: self.product,
                role: self.role.clone(),
                profile_dir: parent.join(profile.as_str()),
                profile,
                storage: BorrowedStorage(&self.storage),
                process: BorrowedProcess(&self.process),
            };
            return scoped.prepare_selected(args, env, cancel).await;
        }
        self.prepare_selected(args, env, cancel).await
    }
    async fn prepare_selected(
        &self,
        args: &[String],
        env: &noko_tool_kit::EnvMap,
        cancel: tokio_util::sync::CancellationToken,
    ) -> Result<Preparation, BootstrapError> {
        use crate::storage::StorageError;
        if !self.profile_dir.is_absolute() || self.role.is_empty() {
            return Err(BootstrapError);
        }
        let pass = || Preparation::Invoke {
            env: env.clone(),
            cleanup: vec![],
            revoke_sentinel: None,
        };
        if args.len() >= 2
            && self.product == GoogleProduct::Service
            && args[0] == "clients"
            && args[1] == "register"
        {
            return self.register_client(args, env);
        }
        let auth = args.len() >= 2 && matches!(args[0].as_str(), "auth" | "oauth");
        if args
            .iter()
            .any(|a| a == "--provider" || a.starts_with("--provider="))
            && args.iter().any(|a| a == "--help" || a == "-h")
        {
            return Ok(Preparation::Handled(noko_tool_kit::RunResult { stdout: b"auth login --provider gcloud [--profile <profile>] [--scope <scope>] [--no-open]\n".to_vec(), stderr: vec![], exit_code: 0 }));
        }
        if args.is_empty()
            || (args.len() == 1 && matches!(args[0].as_str(), "auth" | "oauth"))
            || args
                .iter()
                .any(|a| matches!(a.as_str(), "--help" | "-h" | "--version"))
        {
            return Ok(pass());
        }
        let mut explicit_profile: Option<&str> = None;
        let mut provider = None;
        let mut idx = 0;
        while idx < args.len() {
            let (key, inline) = args[idx]
                .split_once('=')
                .map_or((args[idx].as_str(), None), |(k, v)| (k, Some(v)));
            if matches!(
                key,
                "--profile" | "--credential" | "--oauth-profile" | "--provider"
            ) {
                let value = match inline {
                    Some(v) => v,
                    None => {
                        idx += 1;
                        args.get(idx)
                            .map(String::as_str)
                            .filter(|v| !v.starts_with("--"))
                            .ok_or(BootstrapError)?
                    }
                };
                if key == "--provider" {
                    if provider.replace(value).is_some() {
                        return Err(BootstrapError);
                    }
                } else if explicit_profile.replace(value).is_some() {
                    return Err(BootstrapError);
                }
            }
            idx += 1;
        }
        if let Some(profile) = explicit_profile
            && ProfileName::parse(profile).map_err(|_| BootstrapError)? != self.profile
        {
            return Err(BootstrapError);
        }
        if auth && args[1] == "login" {
            self.validate_callback(env, explicit_profile.map(|_| &self.profile))?;
        }
        let prepared = self.default_client_environment(env, explicit_profile.is_some())?;
        if let Some(provider) = provider {
            if !auth || args[1] != "login" || provider != "gcloud" {
                return Err(BootstrapError);
            }
            return self
                .gcloud_login(args, &prepared, explicit_profile.is_some(), cancel)
                .await;
        }
        let binding_path = self.profile_dir.join("provider.json");
        if auth && args[1] == "logout" {
            return Ok(Preparation::Invoke {
                env: crate::gcloud::isolated_environment(&prepared, &self.profile_dir),
                cleanup: vec![
                    self.profile_dir
                        .join("gcloud/application_default_credentials.json"),
                    binding_path,
                ],
                revoke_sentinel: Some(self.profile_dir.join(".migration-complete")),
            });
        }
        let explicit =
            crate::env::external_source(env, self.product, explicit_profile.map(|_| &self.profile))
                .map_err(|_| BootstrapError)?;
        if explicit.is_some() {
            return Ok(Preparation::Invoke {
                env: prepared,
                cleanup: vec![],
                revoke_sentinel: None,
            });
        }
        let mut active_dir = self.profile_dir.clone();
        let mut active_binding = binding_path;
        let binding = match self.storage.read(&active_binding) {
            Ok(bytes) => bytes,
            Err(StorageError::NotFound) => {
                if self
                    .storage
                    .exists(&self.profile_dir.join(".migration-complete"))
                    .map_err(|_| BootstrapError)?
                {
                    return Ok(Preparation::Invoke {
                        env: prepared,
                        cleanup: vec![],
                        revoke_sentinel: None,
                    });
                }
                if !env.contains_key("HOME") && !env.contains_key("XDG_STATE_HOME") {
                    return Ok(Preparation::Invoke {
                        env: prepared,
                        cleanup: vec![],
                        revoke_sentinel: None,
                    });
                }
                active_dir = crate::env::legacy_xdg_directory(env, self.product, true)
                    .map_err(|_| BootstrapError)?
                    .join("providers")
                    .join(if self.product == GoogleProduct::Service {
                        "cloud"
                    } else {
                        &self.role
                    })
                    .join(self.profile.as_str());
                active_binding = active_dir.join("provider.json");
                match self.storage.read(&active_binding) {
                    Ok(bytes) => bytes,
                    Err(StorageError::NotFound) => {
                        return Ok(Preparation::Invoke {
                            env: prepared,
                            cleanup: vec![],
                            revoke_sentinel: None,
                        });
                    }
                    Err(_) => return Err(BootstrapError),
                }
            }
            Err(_) => return Err(BootstrapError),
        };
        let doc: serde_json::Value =
            serde_json::from_slice(&binding).map_err(|_| BootstrapError)?;
        if doc.get("provider").and_then(|v| v.as_str()) != Some("gcloud")
            || !doc
                .get("scopes")
                .and_then(|v| v.as_array())
                .is_some_and(|a| a.iter().all(|v| v.is_string()))
        {
            return Err(BootstrapError);
        }
        if auth && args[1] == "revoke" {
            validate_revoke_selection(self.product, args).map_err(|_| BootstrapError)?;
            let command: Vec<String> = ["auth", "application-default", "revoke", "--quiet"]
                .into_iter()
                .map(str::to_owned)
                .collect();
            let result = self
                .process
                .run(&command, env, &active_dir, false, cancel)
                .await
                .map_err(|_| BootstrapError)?;
            if result.exit_code != 0 {
                return Err(BootstrapError);
            }
            self.storage
                .write(&self.profile_dir.join(".migration-complete"), b"revoked\n")
                .map_err(|_| BootstrapError)?;
            self.storage
                .delete(&active_binding)
                .map_err(|_| BootstrapError)?;
            return Ok(Preparation::Handled(metadata(
                self.product,
                &self.role,
                self.profile.as_str(),
                "REVOKED",
            )));
        }
        if auth && args[1] == "login" {
            return Ok(Preparation::Invoke {
                env: prepared.clone(),
                cleanup: vec![active_binding],
                revoke_sentinel: Some(self.profile_dir.join(".migration-complete")),
            });
        }
        let command: Vec<String> = ["auth", "application-default", "print-access-token"]
            .into_iter()
            .map(str::to_owned)
            .collect();
        let result = self
            .process
            .run(&command, env, &active_dir, false, cancel)
            .await
            .map_err(|_| BootstrapError)?;
        let token = std::str::from_utf8(&result.stdout)
            .map_err(|_| BootstrapError)?
            .trim();
        if result.exit_code != 0
            || token.is_empty()
            || token.len() > 8192
            || !token.bytes().all(|b| (33..=126).contains(&b))
        {
            return Err(BootstrapError);
        }
        if auth && matches!(args[1].as_str(), "status" | "refresh") {
            return Ok(Preparation::Handled(metadata(
                self.product,
                &self.role,
                self.profile.as_str(),
                "READY",
            )));
        }
        let mut prepared = prepared;
        let infix = explicit_profile
            .map(|p| format!("CREDENTIAL_{}_", p.to_ascii_uppercase().replace('-', "_")))
            .unwrap_or_default();
        prepared.insert(
            format!(
                "{}{infix}ACCESS_TOKEN",
                crate::env::product_names(self.product).canonical_prefix
            ),
            token.to_owned(),
        );
        Ok(Preparation::Invoke {
            env: prepared,
            cleanup: vec![],
            revoke_sentinel: None,
        })
    }
}
fn metadata(
    product: GoogleProduct,
    role: &str,
    profile: &str,
    state: &str,
) -> noko_tool_kit::RunResult {
    let product_name = format!("{product:?}").to_ascii_lowercase();
    let output = serde_json::json!({"provider":"gcloud", "product":product_name, "role":role, "profile":profile, "state":state});
    noko_tool_kit::RunResult {
        stdout: format!("{output}\n").into_bytes(),
        stderr: vec![],
        exit_code: 0,
    }
}

/// Wraps a downstream runner with authentication preparation and deferred cleanup.
pub struct BootstrapMiddleware<S, P, R> {
    pub bootstrap: Bootstrap<S, P>,
    pub next: R,
}
impl<S, P, R> noko_tool_kit::Runner for BootstrapMiddleware<S, P, R>
where
    S: crate::storage::PrivateStorage + Send + Sync,
    P: crate::gcloud::ProcessRunner,
    R: noko_tool_kit::Runner,
{
    fn run<'a>(
        &'a self,
        cancel: tokio_util::sync::CancellationToken,
        args: &'a [String],
        env: &'a noko_tool_kit::EnvMap,
        mut stdin: Option<&'a mut (dyn tokio::io::AsyncRead + Unpin + Send)>,
    ) -> std::pin::Pin<Box<dyn std::future::Future<Output = noko_tool_kit::RunResult> + Send + 'a>>
    {
        Box::pin(async move {
            match self.bootstrap.prepare(args, env, cancel.clone()).await {
                Ok(Preparation::Handled(result)) => result,
                Ok(Preparation::Invoke {
                    env,
                    cleanup,
                    revoke_sentinel,
                }) => {
                    let result = self
                        .next
                        .run(
                            cancel,
                            args,
                            &env,
                            stdin.as_mut().map(|reader| {
                                &mut **reader as &mut (dyn tokio::io::AsyncRead + Unpin + Send)
                            }),
                        )
                        .await;
                    if result.exit_code == 0 {
                        if let Some(sentinel) = revoke_sentinel
                            && self
                                .bootstrap
                                .storage
                                .write(&sentinel, b"revoked\n")
                                .is_err()
                        {
                            return bootstrap_failure();
                        }
                        for path in cleanup {
                            match self.bootstrap.storage.delete(&path) {
                                Ok(()) | Err(crate::storage::StorageError::NotFound) => {}
                                Err(_) => return bootstrap_failure(),
                            }
                        }
                    }
                    result
                }
                Err(_) => bootstrap_failure(),
            }
        })
    }
}
fn bootstrap_failure() -> noko_tool_kit::RunResult {
    noko_tool_kit::RunResult { stdout: vec![], stderr: b"{\"error\":{\"code\":\"AUTH_REQUIRED\",\"message\":\"Authentication configuration failed\"}}\n".to_vec(), exit_code: 4 }
}

fn config_directory(
    env: &noko_tool_kit::EnvMap,
    product: GoogleProduct,
) -> Result<std::path::PathBuf, BootstrapError> {
    Ok(crate::env::xdg_root(env, "XDG_CONFIG_HOME", ".config")
        .map_err(|_| BootstrapError)?
        .join(product_directory(product)))
}
fn product_directory(product: GoogleProduct) -> &'static str {
    match product {
        GoogleProduct::Calendar => "noko-google-calendar",
        GoogleProduct::Gmail => "noko-gmail",
        GoogleProduct::Docs => "noko-google-docs",
        GoogleProduct::Sheets => "noko-google-sheets",
        GoogleProduct::Drive => "noko-google-drive",
        GoogleProduct::Analytics => "noko-google-analytics",
        GoogleProduct::Marketing => "noko-google-marketing",
        GoogleProduct::Ocr => "noko-google-document-ocr",
        GoogleProduct::Service => "noko-google-service",
        GoogleProduct::Youtube => "noko-youtube",
    }
}

struct BorrowedStorage<'a, S>(&'a S);
impl<S: crate::storage::PrivateStorage> crate::storage::PrivateStorage for BorrowedStorage<'_, S> {
    fn read(&self, path: &std::path::Path) -> Result<Vec<u8>, crate::storage::StorageError> {
        self.0.read(path)
    }
    fn write(
        &self,
        path: &std::path::Path,
        data: &[u8],
    ) -> Result<(), crate::storage::StorageError> {
        self.0.write(path, data)
    }
    fn delete(&self, path: &std::path::Path) -> Result<(), crate::storage::StorageError> {
        self.0.delete(path)
    }
}
struct BorrowedProcess<'a, P>(&'a P);
impl<P: crate::gcloud::ProcessRunner> crate::gcloud::ProcessRunner for BorrowedProcess<'_, P> {
    fn run<'a>(
        &'a self,
        args: &'a [String],
        env: &'a noko_tool_kit::EnvMap,
        dir: &'a std::path::Path,
        interactive: bool,
        cancel: tokio_util::sync::CancellationToken,
    ) -> std::pin::Pin<
        Box<
            dyn std::future::Future<
                    Output = Result<crate::gcloud::ProcessOutput, crate::gcloud::ProcessError>,
                > + Send
                + 'a,
        >,
    > {
        self.0.run(args, env, dir, interactive, cancel)
    }
}
