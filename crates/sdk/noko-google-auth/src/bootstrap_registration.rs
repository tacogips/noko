//! Service client registration.
use super::{Bootstrap, BootstrapError, GoogleProduct, Preparation, config_directory};
impl<S, P> Bootstrap<S, P>
where
    S: crate::storage::PrivateStorage + Send + Sync,
    P: crate::gcloud::ProcessRunner,
{
    pub(super) fn register_client(
        &self,
        args: &[String],
        env: &noko_tool_kit::EnvMap,
    ) -> Result<Preparation, BootstrapError> {
        use crate::client_config::{OAuthClientConfig, ValidatedRedirectUri};
        if args.iter().any(|a| a == "--help" || a == "-h") {
            return Ok(Preparation::Handled(noko_tool_kit::RunResult {
                stdout: b"clients register --file <path> [--product <product>] [--replace]\n"
                    .to_vec(),
                stderr: vec![],
                exit_code: 0,
            }));
        }
        let mut options = std::collections::BTreeMap::new();
        let mut replace = false;
        let mut i = 2;
        while i < args.len() {
            let key = args[i].as_str();
            if key == "--replace" {
                if replace {
                    return Err(BootstrapError);
                }
                replace = true;
                i += 1;
                continue;
            }
            if !matches!(
                key,
                "--file" | "--product" | "--redirect-uri" | "--listen-host" | "--listen-port"
            ) {
                return Err(BootstrapError);
            }
            i += 1;
            let value = args
                .get(i)
                .filter(|v| !v.starts_with("--"))
                .ok_or(BootstrapError)?;
            if options.insert(key, value.as_str()).is_some() {
                return Err(BootstrapError);
            }
            i += 1;
        }
        let product = match options.get("--product").copied().unwrap_or("service") {
            "calendar" => GoogleProduct::Calendar,
            "gmail" => GoogleProduct::Gmail,
            "docs" => GoogleProduct::Docs,
            "sheets" => GoogleProduct::Sheets,
            "drive" => GoogleProduct::Drive,
            "analytics" => GoogleProduct::Analytics,
            "marketing" => GoogleProduct::Marketing,
            "ocr" => GoogleProduct::Ocr,
            "service" => GoogleProduct::Service,
            "youtube" => GoogleProduct::Youtube,
            _ => return Err(BootstrapError),
        };
        let source = std::path::Path::new(options.get("--file").ok_or(BootstrapError)?);
        if !source.is_absolute() {
            return Err(BootstrapError);
        }
        let data = self.storage.read(source).map_err(|_| BootstrapError)?;
        let client =
            crate::client_config::validate_full_client(&data).map_err(|_| BootstrapError)?;
        let mut callback = serde_json::Map::new();
        if let Some(uri) = options.get("--redirect-uri") {
            let redirect = ValidatedRedirectUri::parse(uri).map_err(|_| BootstrapError)?;
            let allowed = match &client {
                OAuthClientConfig::Installed { redirects, .. } => {
                    matches!(redirect, ValidatedRedirectUri::HttpLoopback(_))
                        && redirects.contains(&redirect)
                }
                OAuthClientConfig::Web { redirects, .. } => redirects.contains(&redirect),
            };
            if !allowed {
                return Err(BootstrapError);
            }
            callback.insert("OAUTH_REDIRECT_URI".into(), (*uri).into());
        }
        if !callback.contains_key("OAUTH_REDIRECT_URI")
            && let OAuthClientConfig::Web { redirects, .. } = &client
            && let Some(redirect) = redirects.first()
        {
            let url = match redirect {
                ValidatedRedirectUri::Https(url) | ValidatedRedirectUri::HttpLoopback(url) => url,
            };
            callback.insert("OAUTH_REDIRECT_URI".into(), url.as_str().into());
        }
        if let Some(host) = options.get("--listen-host") {
            if !host
                .parse::<std::net::IpAddr>()
                .is_ok_and(|ip| ip.is_loopback())
            {
                return Err(BootstrapError);
            }
            callback.insert("OAUTH_LISTEN_HOST".into(), (*host).into());
        }
        if let Some(port) = options.get("--listen-port") {
            if port.parse::<u16>().map_err(|_| BootstrapError)? == 0 {
                return Err(BootstrapError);
            }
            callback.insert("OAUTH_LISTEN_PORT".into(), (*port).into());
        }
        let dir = config_directory(env, product)?;
        let client_path = dir.join("oauth-client.json");
        let callback_path = dir.join("oauth-callback.json");
        if !replace
            && self
                .storage
                .exists(&client_path)
                .map_err(|_| BootstrapError)?
        {
            return Err(BootstrapError);
        }
        self.storage
            .write(&client_path, &data)
            .map_err(|_| BootstrapError)?;
        let data = serde_json::to_vec(&callback).map_err(|_| BootstrapError)?;
        self.storage
            .write(&callback_path, &data)
            .map_err(|_| BootstrapError)?;
        let kind = match client {
            OAuthClientConfig::Installed { .. } => "installed",
            OAuthClientConfig::Web { .. } => "web",
        };
        let mut output = serde_json::json!({"ok": true, "registrationScope":"LOCAL_EXISTING_CLIENT", "product":format!("{product:?}").to_ascii_lowercase(), "clientKind":kind, "clientPath":client_path, "callbackConfigurationPath":callback_path});
        output.sort_all_objects();
        Ok(Preparation::Handled(noko_tool_kit::RunResult {
            stdout: format!("{output}\n").into_bytes(),
            stderr: vec![],
            exit_code: 0,
        }))
    }
}
