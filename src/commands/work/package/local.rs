use super::*;
use noko_pkg::{manifest, registries::RegistrySelection, search};

// Scoped to a single in-process test task; production builds always use the
// public-IP-guarded HTTPS transport and never accept an alternate origin.
#[cfg(test)]
tokio::task_local! {
    static TEST_ARCHIVE_ORIGIN: url::Url;
}

impl Command {
    pub(super) fn init(&self, cwd: &Path) -> Result<(), String> {
        if !matches!(self.option("output").unwrap_or("text"), "text" | "json") {
            return Err("invalid output format".into());
        }
        let directory = typed_path(cwd, self.one()?)?;
        let name = self
            .option("package-name")
            .or_else(|| directory.file_name().and_then(|s| s.to_str()))
            .ok_or("missing package name")?;
        if !manifest::valid_package_name(name) {
            return Err("invalid package name".into());
        }
        let workflow = ".";
        std::fs::create_dir_all(&directory).map_err(|e| e.to_string())?;
        let path = directory.join("noko-package.json");
        if path.exists() && !self.flag("overwrite") {
            return Err("manifest exists; use --overwrite".into());
        }
        let parent = directory.parent().ok_or("invalid package directory")?;
        let staging = tempfile::Builder::new()
            .prefix(".noko-init-")
            .tempdir_in(parent)
            .map_err(|e| e.to_string())?;
        copy_init_tree(&directory, staging.path())?;
        let mut value = serde_json::json!({"name":name,"version":"0.1.0","workflowDirectory":workflow,
            "integrity":{"algorithm":"sha256","format":"noko-pkg-sha256-v1","digest":format!("sha256:{}", "0".repeat(64))}});
        value.sort_all_objects();
        std::fs::write(
            staging.path().join("noko-package.json"),
            serde_json::to_vec_pretty(&value).map_err(|e| e.to_string())?,
        )
        .map_err(|e| e.to_string())?;
        let inspection = integrity::inspect_package(staging.path()).map_err(|e| e.to_string())?;
        value["integrity"]["digest"] = inspection.digest().into();
        let mut temp = tempfile::NamedTempFile::new_in(&directory).map_err(|e| e.to_string())?;
        serde_json::to_writer_pretty(&mut temp, &value).map_err(|e| e.to_string())?;
        if self.flag("overwrite") {
            temp.persist(&path).map_err(|e| e.to_string())?;
        } else {
            temp.persist_noclobber(&path).map_err(|e| e.to_string())?;
        }
        match self.option("output").unwrap_or("text") {
            "text" => println!("{}", directory.display()),
            "json" => println!(
                "{}",
                super::sorted(serde_json::json!({"directory":directory,"name":name}))
            ),
            _ => return Err("invalid output format".into()),
        }
        Ok(())
    }
    pub(super) fn registry_add(&self, cwd: &Path) -> Result<(), String> {
        let id = self
            .option("registry")
            .or_else(|| self.args.get(1).map(String::as_str))
            .ok_or("expected registry ID")?;
        let url = self
            .option("registry-url")
            .or_else(|| self.args.get(2).map(String::as_str))
            .ok_or("expected registry URL")?;
        let base = self.registry_base(cwd)?;
        let mut config = registries::read_registry_config(&base).map_err(|e| e.to_string())?;
        let now = chrono::Utc::now().to_rfc3339_opts(chrono::SecondsFormat::Secs, true);
        config.registries.push(registries::RegistryEntry {
            id: id.to_owned(),
            url: url.to_owned(),
            default_branch: "main".into(),
            local_path: None,
            registered_at: Some(now.clone()),
            updated_at: Some(now),
        });
        registries::select_registries(&config, &RegistrySelection::default())
            .map_err(|e| e.to_string())?;
        if self.flag("check") {
            return Ok(());
        }
        let dir = base.join(".noko/workflow-packages");
        std::fs::create_dir_all(&dir).map_err(|e| e.to_string())?;
        let mut tmp = tempfile::NamedTempFile::new_in(&dir).map_err(|e| e.to_string())?;
        serde_json::to_writer_pretty(&mut tmp, &config).map_err(|e| e.to_string())?;
        tmp.persist(dir.join("registries.json"))
            .map_err(|e| e.to_string())?;
        Ok(())
    }
    pub(super) fn registry_remove(&self, cwd: &Path) -> Result<(), String> {
        let id = self
            .option("registry")
            .or_else(|| self.args.get(1).map(String::as_str))
            .ok_or("expected registry ID")?;
        let base = self.registry_base(cwd)?;
        let mut config = registries::read_registry_config(&base).map_err(|e| e.to_string())?;
        let before = config.registries.len();
        config
            .registries
            .retain(|r| r.id != id || self.option("registry-url").is_some_and(|url| url != r.url));
        if before == config.registries.len() {
            return Err(format!("registry not found: {id}"));
        }
        if !self.flag("check") {
            let dir = base.join(".noko/workflow-packages");
            std::fs::create_dir_all(&dir).map_err(|e| e.to_string())?;
            let mut tmp = tempfile::NamedTempFile::new_in(&dir).map_err(|e| e.to_string())?;
            serde_json::to_writer_pretty(&mut tmp, &config).map_err(|e| e.to_string())?;
            tmp.persist(dir.join("registries.json"))
                .map_err(|e| e.to_string())?;
        }
        Ok(())
    }
    pub(super) async fn search(
        &self,
        ctx: &Composition,
        cwd: &Path,
        cancel: &CancellationToken,
    ) -> Result<(), String> {
        if self.args.len() > 1 {
            return Err("expected at most one query".into());
        }
        let search_cwd = match self.option("scope").unwrap_or("project") {
            "project" => cwd,
            "user" => ctx.home.as_path(),
            _ => return Err("scope must be project or user".into()),
        };
        let http = search::registry_http_client();
        let selection = RegistrySelection {
            registry: self.option("registry").map(str::to_owned),
            ..Default::default()
        };
        let filter = search::SearchFilter {
            query: self.args.first().cloned(),
            tags: self.values("tag"),
            backends: self.values("backend"),
            limit: self
                .option("limit")
                .map(|s| s.parse::<usize>().map_err(|e| e.to_string()))
                .transpose()?,
        };
        let mut records = search::RegistryDiscovery::new(search_cwd, &ctx.home, &http)
            .discover(
                search::DiscoveryCommand::Search,
                &selection,
                &filter,
                self.flag("refresh"),
                cancel,
            )
            .await
            .map_err(|e| e.to_string())?;
        if self.flag("all") {
            let other = if search_cwd == cwd {
                ctx.home.as_path()
            } else {
                cwd
            };
            let extra = search::RegistryDiscovery::new(other, &ctx.home, &http)
                .discover(
                    search::DiscoveryCommand::List,
                    &selection,
                    &Default::default(),
                    self.flag("refresh"),
                    cancel,
                )
                .await
                .map_err(|e| e.to_string())?;
            records.extend(extra);
            records = search::filter_packages(records, search::DiscoveryCommand::Search, &filter);
            records.sort_by(|a, b| {
                (&a.package.name, &a.registry_id, &a.root.path).cmp(&(
                    &b.package.name,
                    &b.registry_id,
                    &b.root.path,
                ))
            });
            records.dedup_by(|a, b| {
                a.package.name == b.package.name
                    && a.registry_id == b.registry_id
                    && a.root.path == b.root.path
            });
        }
        match self.option("output").unwrap_or("text") {
            "text" | "table" => println!(
                "{}",
                search::render_packages(
                    &records,
                    search::DiscoveryCommand::Search,
                    if self.option("output") == Some("table") {
                        search::DiscoveryOutput::Table
                    } else {
                        search::DiscoveryOutput::Text
                    }
                )
            ),
            "json" => {
                let rows: Vec<_> = records.iter().map(|r| &r.package).collect();
                println!("{}", super::sorted(serde_json::json!({"packages": rows})));
            }
            _ => return Err("invalid output format".into()),
        }
        Ok(())
    }
    pub(super) async fn list_status(
        &self,
        ctx: &Composition,
        cwd: &Path,
        cancel: &CancellationToken,
    ) -> Result<(), String> {
        if self.args.len() > usize::from(self.operation == "status") {
            return Err("unexpected package argument".into());
        }
        let http = search::registry_http_client();
        let selection = RegistrySelection {
            registry: self.option("registry").map(str::to_owned),
            ..Default::default()
        };
        let filter = search::SearchFilter {
            query: self.args.first().cloned(),
            tags: self.values("tag"),
            backends: self.values("backend"),
            limit: None,
        };
        let mut entries = Vec::new();
        let mut sync_hints = Vec::new();
        let scopes: &[&str] = if self.flag("all") {
            &["project", "user"]
        } else {
            &[self.option("scope").unwrap_or("project")]
        };
        for selected_scope in scopes {
            let target = scope(ctx, cwd, Some(selected_scope))?;
            // A scope that never installed anything is empty, not an error.
            if matches!(
                std::fs::symlink_metadata(target.root.join("packages")),
                Err(error) if error.kind() == std::io::ErrorKind::NotFound
            ) {
                continue;
            }
            let store = target.store();
            let (lock, lock_digest) = store
                .read(false, |_, _, _, snap| {
                    let digest = snap.selected_bytes.as_deref().map(sync::sha256_hex);
                    Ok((snap.decoded_or_default()?, digest))
                })
                .map_err(|e| e.to_string())?;
            if let Some(hint) = sync::check_store_sync_hint(
                ctx,
                target.db_scope(),
                &target.root,
                lock_digest.as_deref(),
            ) {
                sync_hints.push(hint);
            }
            let config_root = if *selected_scope == "user" {
                &ctx.home
            } else {
                cwd
            };
            let found = search::RegistryDiscovery::new(config_root, &ctx.home, &http)
                .discover(
                    if self.operation == "status" {
                        search::DiscoveryCommand::Status
                    } else {
                        search::DiscoveryCommand::List
                    },
                    &selection,
                    &filter,
                    self.flag("refresh"),
                    cancel,
                )
                .await
                .map_err(|e| e.to_string())?;
            for (name, entry) in lock.packages {
                if !self.args.is_empty() && self.args[0] != name {
                    continue;
                }
                let matches = found.iter().any(|record| record.package.name == name);
                if (self.flag("tag") || self.flag("backend") || self.flag("registry")) && !matches {
                    continue;
                }
                entries.push((name, entry));
            }
        }
        let limit = self
            .option("limit")
            .map(|v| v.parse::<usize>().map_err(|e| e.to_string()))
            .transpose()?
            .unwrap_or(usize::MAX);
        entries.truncate(limit);
        let empty_list = self.operation == "list" && entries.is_empty();
        match self.option("output").unwrap_or("text") {
            "json" if empty_list => {
                let mut value = serde_json::json!({"command": "list", "dryRun": false, "message": "no packages found", "packages": [], "scope": self.group});
                if !sync_hints.is_empty() {
                    value["syncWarnings"] = serde_json::json!(sync_hints);
                }
                println!("{}", super::sorted(value));
            }
            "text" if empty_list => {
                println!("no packages found");
                for hint in &sync_hints {
                    eprintln!("package: warning ({}): {}", hint.scope, hint.hint);
                }
            }
            "json" => {
                let packages: Vec<_> = entries.iter().map(|(_, entry)| entry).collect();
                let mut value = serde_json::json!({"packages": packages});
                if !sync_hints.is_empty() {
                    value["syncWarnings"] = serde_json::json!(sync_hints);
                }
                let value = super::sorted(value);
                println!(
                    "{}",
                    serde_json::to_string(&value).map_err(|e| e.to_string())?
                );
            }
            "text" | "table" => {
                if self.option("output") == Some("table") {
                    println!("PACKAGE\tVERSION");
                }
                for (name, entry) in entries {
                    println!("{name}\t{}", entry.version.unwrap_or_default());
                }
                for hint in &sync_hints {
                    eprintln!("package: warning ({}): {}", hint.scope, hint.hint);
                }
            }
            _ => return Err("invalid output format".into()),
        }
        Ok(())
    }
    pub(super) async fn ci(&self, ctx: &Composition, cwd: &Path) -> Result<(), String> {
        if self.args.len() > 1 {
            return Err("expected at most one package name".into());
        }
        let target = scope(ctx, cwd, self.option("scope"))?;
        let packages_root = target.root.join("packages");
        let hook = sync::build_sync_hook(ctx, target.db_scope())?;
        let store = target.store().with_db_sync_hook(&hook);
        let base = target.lock_root.as_path();
        // A typed path is relative to the working directory; a recorded local
        // reference is relative to the lockfile root.
        let canonical = |path: PathBuf| path.canonicalize().unwrap_or(path);
        let names_source = |entry: &noko_pkg::lockfile::LockEntry, typed: &str| {
            entry.source.reference.as_deref().is_some_and(|reference| {
                match entry.source.kind.as_str() {
                    "Source" | "Archive" => {
                        canonical(base.join(reference)) == canonical(cwd.join(typed))
                    }
                    _ => reference == typed,
                }
            })
        };
        let requests = store.replay_requests(true).map_err(|e| e.to_string())?;
        let selected = if let Some(name) = self.args.first() {
            if self.operation == "install"
                && !requests.entries().iter().any(|entry| entry.name == *name)
            {
                let matches: Vec<_> = requests
                    .entries()
                    .iter()
                    .filter(|entry| names_source(entry, name))
                    .collect();
                if matches.len() != 1 {
                    return Err("locked source does not uniquely match the lockfile".into());
                }
                Some(matches[0].name.clone())
            } else {
                Some(name.clone())
            }
        } else if let Some(source) = self.option("source") {
            let matches: Vec<_> = requests
                .entries()
                .iter()
                .filter(|entry| names_source(entry, source))
                .collect();
            if matches.len() != 1 {
                return Err("locked source does not uniquely match the lockfile".into());
            }
            Some(matches[0].name.clone())
        } else {
            None
        };
        let selected_name = selected.clone();
        let requests = if let Some(name) = selected {
            if self.operation == "install" && !self.flag("no-dependencies") {
                requests.select_with_dependencies(&name)
            } else {
                requests.select(&name)
            }
            .map_err(|e| e.to_string())?
        } else {
            requests
        };
        for entry in requests.entries() {
            if selected_name
                .as_deref()
                .is_some_and(|name| name != entry.name)
            {
                continue;
            }
            if let Some(source) = self.option("source")
                && !names_source(entry, source)
            {
                return Err(format!("package ci lock mismatch for {}", entry.name));
            }
            if self
                .option("registry")
                .is_some_and(|id| entry.registry.as_deref() != Some(id))
            {
                return Err(format!("package ci lock mismatch for {}", entry.name));
            }
            if self.option("registry-url").is_some_and(|url| {
                entry
                    .source
                    .reference
                    .as_deref()
                    .is_none_or(|r| !r.starts_with(url))
            }) {
                return Err(format!("package ci lock mismatch for {}", entry.name));
            }
            if entry.source.kind != "Registry"
                && let Some(local) = self
                    .option("local-path")
                    .or_else(|| self.option("registry-local-path"))
                && entry.source.reference.as_deref().is_none_or(|r| {
                    !canonical(target.lock_root.join(r)).starts_with(canonical(cwd.join(local)))
                })
            {
                return Err(format!("package ci lock mismatch for {}", entry.name));
            }
        }
        let mut sources = Vec::new();
        for entry in requests.entries() {
            let reference = entry.source.reference.as_deref().unwrap_or("");
            let path = recorded_path(base, &entry.source)?;
            let source = match entry.source.kind.as_str() {
                "Source" if entry.registry.is_some() && Path::new(reference).is_absolute() => return Err("legacy registry directory lock source is not portable; reinstall the package".into()),
                "Source" => materialize::source(&path, base, Some(entry)),
                "Archive" => materialize::archive(&path, base, None, Some(entry)),
                "Installed" => materialize::installed(&packages_root, base, reference, base),
                "Registry" if entry.source.archive_digest.is_none() => {
                    let record = self.registry_record(ctx, cwd, entry, &CancellationToken::new()).await?;
                    let source_path = record.root.path.join(reference);
                    materialize::registry_directory(&source_path, &record.root.path, base, &record.registry_id, Some(entry))
                }
                "Registry" => {
                    let digest = entry.source.archive_digest.as_deref().ok_or("locked archive digest is missing")?;
                    let bytes = serde_json::to_vec(&super::sorted(serde_json::json!({"packages":[{"name":entry.name,"directory":".","archiveURL":reference,"archiveSHA256":digest}]}))).map_err(|e| e.to_string())?;
                    let http = search::registry_http_client();
                    let downloader = materialize::registry::HttpArchiveDownloader::new(&http);
                    materialize::registry(&bytes, &entry.name, base, &downloader, &CancellationToken::new(), Some(entry)).await
                }
                "GitHub" => {
                    let github = noko_pkg::github::GitHubSource::parse(reference)
                        .map_err(|e| e.to_string())?;
                    let configured_git = ctx.git_executable().map_err(|e| e.to_string())?;
                    let git = noko_pkg::github::git_executable(
                        configured_git.as_deref(),
                        ctx.env.get("PATH").map(Into::into),
                        cwd,
                    )
                    .map_err(|e| e.to_string())?;
                    materialize::github(
                        &github,
                        base,
                        entry.source.git_revision.as_deref(),
                        &noko_procrun::SystemProcessRunner,
                        &git,
                        Some(entry),
                    )
                    .await
                }
                _ => return Err(format!("unsupported locked source: {}", entry.source.kind)),
            }
            .map_err(|e| e.to_string())?;
            sources.push(source);
        }
        let refs: Vec<_> = sources.iter().collect();
        let scan_mode = match self.option("pre-install-check").unwrap_or("off") {
            "off" => Mode::Off,
            "warn" => Mode::Warn,
            "reject" => Mode::Reject,
            _ => return Err("invalid pre-install-check".into()),
        };
        let container = match self.option("pre-install-check-container").unwrap_or("off") {
            "off" => ContainerRequest::Off,
            "docker" => ContainerRequest::Docker,
            "podman" => ContainerRequest::Podman,
            "auto" => ContainerRequest::Auto,
            _ => return Err("invalid pre-install-check-container".into()),
        };
        store
            .ci(
                &requests,
                &refs,
                OperationOptions {
                    overwrite: self.flag("overwrite"),
                    scan_mode,
                    container,
                },
                |_| false,
            )
            .map_err(|e| e.to_string())?;
        Ok(())
    }
}

impl Command {
    pub(super) async fn update(&self, ctx: &Composition, cwd: &Path) -> Result<(), String> {
        let name = self.one()?;
        let target = scope(ctx, cwd, self.option("scope"))?;
        let hook = sync::build_sync_hook(ctx, target.db_scope())?;
        let store = target.store().with_db_sync_hook(&hook);
        let base = target.lock_root.as_path();
        let lock = store
            .read(false, |_, _, _, snapshot| snapshot.decoded_or_default())
            .map_err(|e| e.to_string())?;
        let entry = if name.starts_with("https://github.com/") {
            let wanted = noko_pkg::github::GitHubSource::parse(name).map_err(|e| e.to_string())?;
            lock.packages.values().find(|entry| {
                entry.source.kind == "GitHub"
                    && entry
                        .source
                        .reference
                        .as_deref()
                        .and_then(|r| noko_pkg::github::GitHubSource::parse(r).ok())
                        .as_ref()
                        == Some(&wanted)
            })
        } else {
            lock.packages.get(name)
        }
        .ok_or_else(|| format!("package {name} is not installed"))?;
        let reference = entry
            .source
            .reference
            .as_deref()
            .ok_or("locked source is missing")?;
        let path = recorded_path(base, &entry.source)?;
        let source = match entry.source.kind.as_str() {
            "Source" if entry.registry.is_some() && Path::new(reference).is_absolute() => {
                return Err(
                    "legacy registry directory lock source is not portable; reinstall the package"
                        .into(),
                );
            }
            "Registry" => {
                let record = self
                    .registry_record(ctx, cwd, entry, &CancellationToken::new())
                    .await?;
                Ok(acquire_registry(&record, base, &CancellationToken::new()).await?)
            }
            "Source" => materialize::source(&path, base, None),
            "Archive" => materialize::archive(&path, base, None, None),
            "GitHub" => {
                let github =
                    noko_pkg::github::GitHubSource::parse(reference).map_err(|e| e.to_string())?;
                let configured_git = ctx.git_executable().map_err(|e| e.to_string())?;
                let git = noko_pkg::github::git_executable(
                    configured_git.as_deref(),
                    ctx.env.get("PATH").map(Into::into),
                    cwd,
                )
                .map_err(|e| e.to_string())?;
                materialize::github(
                    &github,
                    base,
                    None,
                    &noko_procrun::SystemProcessRunner,
                    &git,
                    None,
                )
                .await
            }
            _ => return Err(format!("unsupported update source: {}", entry.source.kind)),
        }
        .map_err(|e| e.to_string())?;
        let input = InstallSource {
            materialized: &source,
            expected_digest: source.inspection().digest(),
            branch: entry.branch.as_deref(),
        };
        if self.flag("dry-run") {
            let candidate = noko_pkg::install_plan::Candidate {
                inspection: source.inspection(),
                source: source.source().clone(),
                registry: source.registry_id().map(str::to_owned),
                branch: entry.branch.clone(),
                expected_digest: source.inspection().digest(),
            };
            let plan = store
                .preview_upsert(&[candidate])
                .map_err(|e| e.to_string())?;
            support::warn_branch_pins(&plan.lock, [source.inspection()]);
            for change in plan.changes {
                println!("{change:?}");
            }
        } else {
            let result = store
                .update(
                    &entry.name,
                    &[input],
                    OperationOptions {
                        overwrite: true,
                        ..Default::default()
                    },
                    |_| false,
                )
                .map_err(|e| e.to_string())?;
            support::warn_branch_pins(&result.lock, [source.inspection()]);
        }
        Ok(())
    }
    async fn registry_record(
        &self,
        ctx: &Composition,
        cwd: &Path,
        entry: &noko_pkg::lockfile::LockEntry,
        cancel: &CancellationToken,
    ) -> Result<search::RegistryPackage, String> {
        let registry_id = entry
            .registry
            .as_deref()
            .ok_or("locked registry ID is missing")?;
        let selection = RegistrySelection {
            registry: if registry_id == "local"
                && self
                    .option("registry-local-path")
                    .or_else(|| self.option("local-path"))
                    .is_some()
            {
                None
            } else {
                Some(registry_id.to_owned())
            },
            local_path: self
                .option("registry-local-path")
                .or_else(|| self.option("local-path"))
                .map(|path| typed_option(cwd, path))
                .transpose()?,
            // Reacquire from the branch the lock entry was acquired with.
            branch: entry.branch.clone(),
            ..Default::default()
        };
        let http = search::registry_http_client();
        let records = search::RegistryDiscovery::new(cwd, &ctx.home, &http)
            .discover(
                search::DiscoveryCommand::List,
                &selection,
                &Default::default(),
                false,
                cancel,
            )
            .await
            .map_err(|e| e.to_string())?;
        records
            .into_iter()
            .find(|record| record.registry_id == registry_id && record.package.name == entry.name)
            .ok_or_else(|| format!("package {} not found in registry {registry_id}", entry.name))
    }
    pub(super) async fn checkout(&self, ctx: &Composition, cwd: &Path) -> Result<(), String> {
        let source =
            noko_pkg::github::GitHubSource::parse(self.one()?).map_err(|e| e.to_string())?;
        let configured_git = ctx.git_executable().map_err(|e| e.to_string())?;
        let git = noko_pkg::github::git_executable(
            configured_git.as_deref(),
            ctx.env.get("PATH").map(Into::into),
            cwd,
        )
        .map_err(|e| e.to_string())?;
        let target = scope(ctx, cwd, self.option("scope"))?;
        std::fs::create_dir_all(&target.lock_root).map_err(|e| e.to_string())?;
        let materialized = materialize::github(
            &source,
            &target.lock_root,
            None,
            &noko_procrun::SystemProcessRunner,
            &git,
            None,
        )
        .await
        .map_err(|e| e.to_string())?;
        std::fs::create_dir_all(&target.root).map_err(|e| e.to_string())?;
        let hook = sync::build_sync_hook(ctx, target.db_scope())?;
        let store = target.store().with_db_sync_hook(&hook);
        let scan_mode = match self.option("pre-install-check").unwrap_or("off") {
            "off" => Mode::Off,
            "warn" => Mode::Warn,
            "reject" => Mode::Reject,
            _ => return Err("invalid pre-install-check".into()),
        };
        let input = InstallSource {
            materialized: &materialized,
            expected_digest: materialized.inspection().digest(),
            branch: source.branch.as_deref(),
        };
        store
            .install(
                &[input],
                OperationOptions {
                    overwrite: self.flag("overwrite"),
                    scan_mode,
                    ..Default::default()
                },
                |_| false,
            )
            .map_err(|e| e.to_string())?;
        Ok(())
    }
}

/// Resolve a recorded local reference against the lockfile root.
///
/// A `Source` reference was computed between canonical paths, so its `..` parts
/// are removed lexically; the checked package reader accepts none. Other
/// references are matched as written.
fn recorded_path(base: &Path, source: &noko_pkg::lockfile::LockSource) -> Result<PathBuf, String> {
    let reference = source.reference.as_deref().unwrap_or("");
    if source.kind != "Source" {
        return Ok(base.join(reference));
    }
    let mut path = base.canonicalize().map_err(|e| e.to_string())?;
    for component in Path::new(reference).components() {
        match component {
            std::path::Component::ParentDir => {
                path.pop();
            }
            std::path::Component::CurDir => {}
            other => path.push(other),
        }
    }
    Ok(path)
}

fn copy_init_tree(source: &Path, destination: &Path) -> Result<(), String> {
    for entry in std::fs::read_dir(source).map_err(|e| e.to_string())? {
        let entry = entry.map_err(|e| e.to_string())?;
        let name = entry.file_name();
        if matches!(
            name.to_str(),
            Some("noko-package.json" | "riela-package.json")
        ) {
            continue;
        }
        let kind = entry.file_type().map_err(|e| e.to_string())?;
        let target = destination.join(name);
        if kind.is_dir() {
            std::fs::create_dir(&target).map_err(|e| e.to_string())?;
            copy_init_tree(&entry.path(), &target)?;
        } else if kind.is_file() {
            std::fs::copy(entry.path(), target).map_err(|e| e.to_string())?;
        } else {
            return Err("unsupported package filesystem entry".into());
        }
    }
    Ok(())
}

pub(super) async fn acquire_registry(
    record: &search::RegistryPackage,
    cwd: &Path,
    cancel: &CancellationToken,
) -> Result<materialize::Materialized, String> {
    let path = record.root.path.join(&record.package.directory);
    if path.is_dir() {
        return materialize::registry_directory(
            &path,
            &record.root.path,
            cwd,
            &record.registry_id,
            None,
        )
        .map_err(|e| e.to_string());
    }
    let bytes =
        std::fs::read(record.root.path.join("registry-index.json")).map_err(|e| e.to_string())?;
    #[cfg(test)]
    let test_origin = TEST_ARCHIVE_ORIGIN.try_with(Clone::clone).ok();
    #[cfg(test)]
    let http = if test_origin.is_some() {
        noko_httpx::HttpxClient::new(noko_httpx::ClientOptions::default())
    } else {
        search::registry_http_client()
    };
    #[cfg(not(test))]
    let http = search::registry_http_client();
    let downloader = materialize::registry::HttpArchiveDownloader::new(&http);
    #[cfg(test)]
    let downloader = if let Some(origin) = test_origin {
        downloader
            .with_loopback_origin(origin)
            .map_err(|e| e.to_string())?
    } else {
        downloader
    };
    materialize::registry(&bytes, &record.package.name, cwd, &downloader, cancel, None)
        .await
        .and_then(|source| source.with_registry_id(&record.registry_id))
        .map_err(|e| e.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;
    use wiremock::{
        Mock, MockServer, ResponseTemplate,
        matchers::{method, path},
    };

    #[tokio::test]
    async fn registry_archive_install_then_update_uses_recorded_registry() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let fixture = root.join("source");
        std::fs::create_dir(&fixture).unwrap();
        std::fs::write(
            fixture.join("noko-plugin.toml"),
            "id = \"fixture\"\nname = \"Fixture\"\nversion = \"1.0.0\"\n",
        )
        .unwrap();
        std::fs::write(fixture.join("payload"), "archive contents").unwrap();
        let archive = root.join("fixture.nokopkg");
        noko_pkg::archive::pack_package_archive(
            &fixture,
            &archive,
            noko_pkg::archive::ArchiveMethod::Store,
            None,
        )
        .unwrap();
        let bytes = std::fs::read(&archive).unwrap();
        let digest = ring::digest::digest(&ring::digest::SHA256, &bytes);
        let hash: String = digest
            .as_ref()
            .iter()
            .map(|byte| format!("{byte:02x}"))
            .collect();
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .and(path("/fixture.nokopkg"))
            .respond_with(ResponseTemplate::new(200).set_body_bytes(bytes))
            .expect(2)
            .mount(&server)
            .await;
        std::fs::create_dir(root.join("registry")).unwrap();
        std::fs::write(root.join("registry/registry-index.json"), serde_json::to_vec(&serde_json::json!({"packages":[{"name":"fixture","version":"1.0.0","directory":"packages/fixture","archiveURL":"https://example.invalid/fixture.nokopkg","archiveSHA256":hash}]})).unwrap()).unwrap();
        std::fs::create_dir_all(root.join(".noko/workflow-packages")).unwrap();
        std::fs::write(root.join(".noko/workflow-packages/registries.json"), r#"{"registries":[{"id":"local","url":"https://github.com/example/registry","localPath":"registry"}]}"#).unwrap();
        let ctx = Composition::from_parts(
            Default::default(),
            Default::default(),
            root.clone(),
            root.clone(),
            root.join(".noko"),
            root.join("noko"),
        );
        TEST_ARCHIVE_ORIGIN
            .scope(url::Url::parse(&server.uri()).unwrap(), async {
                for args in [
                    ["install", "fixture", "--registry", "local"].as_slice(),
                    ["update", "fixture"].as_slice(),
                ] {
                    let argv: Vec<String> = args.iter().map(|s| (*s).to_owned()).collect();
                    let result = super::super::parse(&argv, "package")
                        .unwrap()
                        .execute(&ctx, CancellationToken::new())
                        .await;
                    assert_eq!(result, crate::cli::exit::ExitStatus::Success);
                    let lock: serde_json::Value = serde_json::from_slice(
                        &std::fs::read(root.join("noko-lock.json")).unwrap(),
                    )
                    .unwrap();
                    assert_eq!(lock["packages"]["fixture"]["registry"], "local");
                }
                assert_eq!(
                    std::fs::read(root.join(".noko/packages/fixture/payload")).unwrap(),
                    b"archive contents"
                );
            })
            .await;
    }
}
