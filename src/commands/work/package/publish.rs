use super::*;
use crate::composition::parents::InstalledParentResolver;
use noko_pkg::publish::{
    self, PublishError, PublishMode, PublishRequest, PullRequestRequest, PullRequestTransport,
};

struct NoPullRequest;
impl PullRequestTransport for NoPullRequest {
    fn create<'a>(
        &'a self,
        _request: &'a PullRequestRequest,
    ) -> Pin<Box<dyn Future<Output = Result<String, PublishError>> + Send + 'a>> {
        Box::pin(async {
            Err(PublishError::BeforeAdd(noko_pkg::github::GitHubError::Git(
                "live pull request creation is deferred; see p7-decisions.md".into(),
            )))
        })
    }
}
impl Command {
    pub(super) async fn publish(&self, ctx: &Composition, cwd: &Path) -> Result<(), String> {
        if self.option("pr-base").is_some() && !self.flag("create-pr") {
            return Err("--pr-base requires --create-pr".into());
        }
        let source = typed_path(cwd, self.one()?)?;
        if self.flag("create-pr") && !self.flag("dry-run") {
            return Err("live pull request creation is deferred; see p7-decisions.md".into());
        }
        if let Some(id) = self.option("package-id") {
            let manifest = noko_pkg::manifest::read_root(&source)
                .map_err(|e| e.to_string())?
                .ok_or("--package-id requires a package manifest")?;
            if manifest.1.name != id {
                return Err("package ID does not match the manifest".into());
            }
        }
        let selector = self.option("registry").unwrap_or("local");
        let config = registries::read_registry_config(cwd).map_err(|e| e.to_string())?;
        let configured = if selector.contains("://") {
            registries::select_registries(
                &config,
                &registries::RegistrySelection {
                    registry: Some(selector.to_owned()),
                    ..Default::default()
                },
            )
            .map_err(|e| e.to_string())?
            .into_iter()
            .next()
        } else {
            config
                .registries
                .iter()
                .find(|entry| entry.id == selector)
                .cloned()
        };
        let registry_id = configured
            .as_ref()
            .map_or_else(|| selector.to_owned(), |entry| entry.id.clone());
        let registry_url = configured.as_ref().map(|entry| entry.url.clone());
        let root = match self.option("registry-local-path") {
            Some(path) => typed_path(cwd, path)?,
            None => cwd.join(configured.and_then(|entry| entry.local_path).ok_or(
                "registry has no local path; use --registry-local-path or configure localPath",
            )?),
        };
        let request = PublishRequest {
            source,
            working_directory: cwd.to_path_buf(),
            registry_root: root,
            registry_id,
            registry_url,
            dry_run: self.flag("dry-run"),
            yes: self.flag("yes"),
            force: false,
            mode: if self.flag("create-pr") {
                PublishMode::PullRequest
            } else {
                PublishMode::Direct
            },
            branch: if self.flag("create-pr") {
                self.option("pr-base").unwrap_or("main")
            } else {
                self.option("branch").unwrap_or("main")
            }
            .to_owned(),
            trusted_digest: None,
            source_revision: None,
        };
        let environment = noko_pkg::github::GitEnvironment {
            noko_git_executable: ctx.env.get("NOKO_GIT_EXECUTABLE").map(Into::into),
            riela_git_executable: ctx.env.get("RIELA_GIT_EXECUTABLE").map(Into::into),
            path: ctx.env.get("PATH").map(Into::into),
        };
        let parents = InstalledParentResolver::new(&ctx.app_root, cwd);
        let result = publish::publish_local_registry_with_resolver(
            &request,
            &noko_clock::SystemClock,
            &noko_procrun::SystemProcessRunner,
            &environment,
            &NoPullRequest,
            Some(&parents),
        )
        .await
        .map_err(|e| e.to_string())?;
        println!(
            "{}",
            serde_json::to_string(&result.publication).map_err(|e| e.to_string())?
        );
        Ok(())
    }
}
