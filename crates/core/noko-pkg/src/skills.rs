//! Skill projection planning and staging for a package transaction.

use crate::{
    archive::{MAX_ENTRIES, MAX_ENTRY_BYTES, MAX_EXPANDED_BYTES},
    manifest::{Skill, SkillVendor, WorkflowManifest},
};
use icu_normalizer::{ComposingNormalizer, ComposingNormalizerBorrowed};
use noko_fsafe::{FileKind, FsafeError, Identity, Root, StatInfo, SyncMode};
use std::{
    collections::{BTreeMap, BTreeSet},
    io::ErrorKind,
    path::{Component, Path, PathBuf},
};

const SKILL_MARKER: &str = "SKILL.md";
const IGNORED: [&str; 5] = [".DS_Store", "__MACOSX", ".git", ".hg", ".svn"];
const ROOT_MANIFESTS: [&str; 3] = [
    "noko-package.json",
    "riela-package.json",
    "noko-plugin.toml",
];

#[derive(Debug, Clone, Copy)]
pub enum SkillScope<'a> {
    Project {
        working_directory: &'a Path,
    },
    User {
        home_directory: &'a Path,
        codex_home: Option<&'a Path>,
    },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ProjectionKind {
    Directory,
    File,
}

#[derive(Debug, PartialEq, Eq)]
struct SourceEntry {
    path: String,
    stat: StatInfo,
}

#[derive(Debug)]
pub struct SkillProjection {
    vendor: SkillVendor,
    name: String,
    source_root: Identity,
    source: String,
    entries: Vec<SourceEntry>,
    destination: PathBuf,
    kind: ProjectionKind,
}

impl SkillProjection {
    #[must_use]
    pub fn vendor(&self) -> SkillVendor {
        self.vendor
    }

    #[must_use]
    pub fn name(&self) -> &str {
        &self.name
    }

    #[must_use]
    pub fn source(&self) -> &str {
        &self.source
    }

    #[must_use]
    pub fn destination(&self) -> &Path {
        &self.destination
    }

    #[must_use]
    pub fn kind(&self) -> ProjectionKind {
        self.kind
    }
}

#[derive(Debug, thiserror::Error)]
pub enum SkillError {
    #[error("invalid skill name: {0}")]
    InvalidName(String),
    #[error("invalid or unsafe skill source: {0}")]
    InvalidSource(String),
    #[error("duplicate skill declaration for {vendor:?} skill {name}")]
    DuplicateDeclaration { vendor: SkillVendor, name: String },
    #[error("invalid skill destination: {0:?}")]
    InvalidDestination(PathBuf),
    #[error("conflicting skill projections for {0:?}")]
    ConflictingTarget(PathBuf),
    #[error("skill projection already exists: {0:?}; pass --overwrite to replace it")]
    DestinationExists(PathBuf),
    #[error("skill projection changed after preflight: {0:?}")]
    TargetChanged(PathBuf),
    #[error("skill inventory exceeds package bounds")]
    InventoryLimit,
    #[error(
        "skill staging needs a fresh slot in an owner-private directory outside the package and destination"
    )]
    UnsafeStaging,
    #[error("skill staging failed and cleanup failed: {cleanup}")]
    Cleanup {
        #[source]
        stage: Box<SkillError>,
        cleanup: FsafeError,
    },
    #[error(transparent)]
    Filesystem(#[from] FsafeError),
}

/// Resolve manifest skill declarations and the optional five-vendor directory.
/// Explicit entries take precedence over matching discovered entries, and each
/// vendor and name pair may be declared explicitly only once.
pub fn plan_skill_projections(
    package: &Root,
    manifest: &WorkflowManifest,
    scope: SkillScope<'_>,
) -> Result<Vec<SkillProjection>, SkillError> {
    require_unique_declarations(manifest.skills.iter().flatten())?;
    let mut targets = BTreeMap::new();
    for skill in manifest.skills.iter().flatten() {
        add_projection(&mut targets, package, skill, scope)?;
    }
    if let Some(directory) = &manifest.skill_directory {
        for skill in discover(package, directory)? {
            add_projection(&mut targets, package, &skill, scope)?;
        }
    }
    Ok(targets.into_values().collect())
}

/// Reject repeated declarations before scope filtering or source reads, so a
/// later entry can never be silently dropped in favor of an earlier one.
fn require_unique_declarations<'a>(
    skills: impl Iterator<Item = &'a Skill>,
) -> Result<(), SkillError> {
    let mut declared = BTreeSet::new();
    for skill in skills {
        let vendor = match skill.vendor {
            SkillVendor::Codex => "codex",
            SkillVendor::Claude => "claude",
            SkillVendor::Cursor => "cursor",
            SkillVendor::Agents => "agents",
            SkillVendor::Gemini => "gemini",
        };
        if !declared.insert((vendor, skill.name.as_str())) {
            return Err(SkillError::DuplicateDeclaration {
                vendor: skill.vendor,
                name: skill.name.clone(),
            });
        }
    }
    Ok(())
}

fn add_projection(
    targets: &mut BTreeMap<String, SkillProjection>,
    package: &Root,
    skill: &Skill,
    scope: SkillScope<'_>,
) -> Result<(), SkillError> {
    let source = source_path(package, skill)?;
    let (destination, kind) = match destination(skill, scope)? {
        Some(target) => target,
        None => return Ok(()),
    };
    let key = destination_key(&destination)?;
    if let Some(previous) = targets.get(&key) {
        if previous.vendor == skill.vendor
            && previous.name == skill.name
            && previous.destination == destination
        {
            return Ok(());
        }
        return Err(SkillError::ConflictingTarget(destination));
    }
    if nested_target_exists(targets, &key) {
        return Err(SkillError::ConflictingTarget(destination));
    }
    let entries = source_entries(package, &source)?;
    targets.insert(
        key,
        SkillProjection {
            vendor: skill.vendor,
            name: skill.name.clone(),
            source_root: package.identity(),
            source,
            entries,
            destination,
            kind,
        },
    );
    Ok(())
}

fn destination(
    skill: &Skill,
    scope: SkillScope<'_>,
) -> Result<Option<(PathBuf, ProjectionKind)>, SkillError> {
    if skill.name.len() > 80
        || !skill
            .name
            .bytes()
            .next()
            .is_some_and(|byte| byte.is_ascii_alphanumeric())
        || !skill
            .name
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'.' | b'_' | b'-'))
    {
        return Err(SkillError::InvalidName(skill.name.clone()));
    }
    let (base, project, codex_base) = match scope {
        SkillScope::Project { working_directory } => (working_directory, true, None),
        SkillScope::User {
            home_directory,
            codex_home,
        } => (home_directory, false, codex_home),
    };
    let (path, kind) = match skill.vendor {
        SkillVendor::Codex => (
            codex_base
                .map_or_else(|| base.join(".codex"), Path::to_path_buf)
                .join("skills")
                .join(&skill.name),
            ProjectionKind::Directory,
        ),
        SkillVendor::Claude => (
            base.join(".claude/skills").join(&skill.name),
            ProjectionKind::Directory,
        ),
        SkillVendor::Cursor if project => (
            base.join(".cursor/rules")
                .join(format!("{}.mdc", skill.name)),
            ProjectionKind::File,
        ),
        // Never the project-root instruction files: those belong to the user.
        SkillVendor::Agents if project => (
            base.join(".agents/skills")
                .join(&skill.name)
                .join("AGENTS.md"),
            ProjectionKind::File,
        ),
        SkillVendor::Gemini if project => (
            base.join(".gemini/skills")
                .join(&skill.name)
                .join("GEMINI.md"),
            ProjectionKind::File,
        ),
        _ => return Ok(None),
    };
    absolute_relative(&path)?;
    Ok(Some((path, kind)))
}

fn absolute_relative(path: &Path) -> Result<&str, SkillError> {
    let invalid = || SkillError::InvalidDestination(path.into());
    let rel = path.strip_prefix("/").map_err(|_| invalid())?;
    let value = rel.to_str().ok_or_else(invalid)?;
    if !noko_fsafe::valid_rel(value)
        || !rel
            .components()
            .all(|component| matches!(component, Component::Normal(_)))
    {
        return Err(invalid());
    }
    Ok(value)
}

fn destination_key(path: &Path) -> Result<String, SkillError> {
    let relative = absolute_relative(path)?;
    // Planned targets must also remain distinct when applied on an insensitive volume.
    Ok(ComposingNormalizer::new_nfc()
        .normalize(relative)
        .to_lowercase())
}

fn nested_target_exists<T>(targets: &BTreeMap<String, T>, key: &str) -> bool {
    let child_prefix = format!("{key}/");
    Path::new(key)
        .ancestors()
        .skip(1)
        .filter_map(Path::to_str)
        .any(|parent| targets.contains_key(parent))
        || targets
            .range(child_prefix.clone()..)
            .next()
            .is_some_and(|(candidate, _)| candidate.starts_with(&child_prefix))
}

fn join(parent: &str, leaf: &str) -> String {
    if parent.is_empty() {
        leaf.into()
    } else if leaf.is_empty() {
        parent.into()
    } else {
        format!("{parent}/{leaf}")
    }
}

fn included(path: &str) -> bool {
    !ROOT_MANIFESTS.contains(&path) && !path.split('/').any(|part| IGNORED.contains(&part))
}

fn source_rel(path: &str) -> Result<&str, SkillError> {
    if path == "." {
        return Ok("");
    }
    if !noko_fsafe::valid_rel(path)
        || path.len() > 4096
        || path.contains(['\\', ':'])
        || path.chars().any(char::is_control)
        || !included(path)
    {
        return Err(SkillError::InvalidSource(path.into()));
    }
    Ok(path)
}

fn optional_stat(root: &Root, rel: &str) -> Result<Option<StatInfo>, SkillError> {
    match root.stat_at(rel) {
        Ok(stat) => Ok(Some(stat)),
        Err(FsafeError::Io { source, .. }) if source.kind() == ErrorKind::NotFound => Ok(None),
        Err(error) => Err(error.into()),
    }
}

/// Resolve spelling against existing names and prove the requested alias
/// really addresses that entry. This prevents an ignored-path case alias.
fn exact_source(package: &Root, rel: &str) -> Result<String, SkillError> {
    if rel.is_empty() {
        return Ok(String::new());
    }
    let nfc = ComposingNormalizer::new_nfc();
    let mut directory = package.open_dir("")?;
    let mut result = String::new();
    let mut components = rel.split('/').peekable();
    while let Some(component) = components.next() {
        let normalized = nfc.normalize(component);
        let mut aliases = directory
            .names_at("")?
            .into_iter()
            .filter(|actual| nfc.normalize(actual) == normalized);
        let actual = aliases
            .next()
            .ok_or_else(|| SkillError::InvalidSource(rel.into()))?;
        if aliases.next().is_some() {
            return Err(SkillError::InvalidSource(rel.into()));
        }
        let actual_stat = directory.stat_at(&actual)?;
        if actual_stat != directory.stat_at(component)? {
            return Err(SkillError::InvalidSource(rel.into()));
        }
        result = join(&result, &actual);
        if !included(&result) {
            return Err(SkillError::InvalidSource(rel.into()));
        }
        if components.peek().is_some() {
            let next = directory.open_dir(&actual)?;
            if next.identity() != actual_stat.info.identity {
                return Err(FsafeError::IdentityChanged.into());
            }
            directory = next;
        }
    }
    Ok(result)
}

fn source_path(package: &Root, skill: &Skill) -> Result<String, SkillError> {
    let requested = source_rel(&skill.source_path)?;
    let path = exact_source(package, requested)?;
    let supplied = package.stat_at(&path)?;
    let leaf = path.rsplit('/').next().unwrap_or_default();
    let directory = supplied.info.kind == FileKind::Directory;
    let (source, marker) = match skill.vendor {
        SkillVendor::Codex | SkillVendor::Claude => {
            let parent = if leaf == SKILL_MARKER && supplied.info.kind == FileKind::Regular {
                path.rsplit_once('/')
                    .map_or("", |(parent, _)| parent)
                    .to_owned()
            } else if directory {
                path
            } else {
                return Err(SkillError::InvalidSource(skill.source_path.clone()));
            };
            (parent.clone(), join(&parent, SKILL_MARKER))
        }
        SkillVendor::Cursor | SkillVendor::Agents | SkillVendor::Gemini => {
            let path = if directory {
                let name = match skill.vendor {
                    SkillVendor::Cursor => format!("{}.mdc", skill.name),
                    SkillVendor::Agents => "AGENTS.md".into(),
                    SkillVendor::Gemini => "GEMINI.md".into(),
                    _ => unreachable!("file vendor"),
                };
                join(&path, &name)
            } else {
                path
            };
            let leaf = path.rsplit('/').next().unwrap_or_default();
            let supported = match skill.vendor {
                SkillVendor::Cursor => leaf.ends_with(".mdc"),
                SkillVendor::Agents => leaf == "AGENTS.md",
                SkillVendor::Gemini => leaf == "GEMINI.md",
                _ => unreachable!("file vendor"),
            };
            if !supported {
                return Err(SkillError::InvalidSource(skill.source_path.clone()));
            }
            (path.clone(), path)
        }
    };
    let marker = exact_source(package, &marker)?;
    if package.stat_at(&marker)?.info.kind != FileKind::Regular {
        return Err(SkillError::InvalidSource(skill.source_path.clone()));
    }
    if matches!(skill.vendor, SkillVendor::Codex | SkillVendor::Claude) {
        Ok(source)
    } else {
        Ok(marker)
    }
}

fn discover(package: &Root, declared: &str) -> Result<Vec<Skill>, SkillError> {
    let declared = source_rel(declared)?;
    let Some(stat) = optional_stat(package, declared)? else {
        return Ok(Vec::new());
    };
    if stat.info.kind != FileKind::Directory {
        return Err(SkillError::InvalidSource(declared.into()));
    }
    let base = exact_source(package, declared)?;
    let mut found = Vec::new();
    for (directory, vendor) in [
        ("codex", SkillVendor::Codex),
        ("claude", SkillVendor::Claude),
        ("cursor", SkillVendor::Cursor),
        ("agents", SkillVendor::Agents),
        ("gemini", SkillVendor::Gemini),
    ] {
        let Some(vendor_dir_stat) = optional_stat(package, &join(&base, directory))? else {
            continue;
        };
        if vendor_dir_stat.info.kind != FileKind::Directory {
            continue;
        }
        let prefix = exact_source(package, &join(&base, directory))?;
        let child = package.open_dir(&prefix)?;
        for name in child.names_at("")? {
            let kind = child.stat_at(&name)?.info.kind;
            let selected = match vendor {
                SkillVendor::Codex | SkillVendor::Claude if kind == FileKind::Directory => {
                    if optional_stat(&child, &join(&name, SKILL_MARKER))?.is_some() {
                        Some(name.as_str())
                    } else {
                        None
                    }
                }
                SkillVendor::Cursor if kind == FileKind::Regular => name.strip_suffix(".mdc"),
                SkillVendor::Agents if name == "AGENTS.md" => Some("agents"),
                SkillVendor::Gemini if name == "GEMINI.md" => Some("gemini"),
                _ => None,
            };
            if let Some(skill_name) = selected {
                found.push(Skill {
                    vendor,
                    name: skill_name.into(),
                    source_path: join(&prefix, &name),
                });
            }
        }
    }
    Ok(found)
}

fn source_entries(package: &Root, source: &str) -> Result<Vec<SourceEntry>, SkillError> {
    fn walk(
        root: &Root,
        full_path: &str,
        path: &str,
        stat: StatInfo,
        depth: usize,
        bytes: &mut u64,
        entries: &mut Vec<SourceEntry>,
    ) -> Result<(), SkillError> {
        if depth > 128 || entries.len() >= MAX_ENTRIES || full_path.len() > 4096 {
            return Err(SkillError::InventoryLimit);
        }
        entries.push(SourceEntry {
            path: path.into(),
            stat,
        });
        match stat.info.kind {
            FileKind::Regular => {
                *bytes = bytes
                    .checked_add(stat.info.size)
                    .ok_or(SkillError::InventoryLimit)?;
                if stat.info.size > MAX_ENTRY_BYTES || *bytes > MAX_EXPANDED_BYTES {
                    return Err(SkillError::InventoryLimit);
                }
            }
            FileKind::Directory => {
                let directory = root.open_dir(full_path)?;
                if directory.identity() != stat.info.identity {
                    return Err(FsafeError::IdentityChanged.into());
                }
                let nfc = ComposingNormalizer::new_nfc();
                let mut names = std::collections::BTreeSet::new();
                for name in directory.names_at("")? {
                    let child = join(full_path, &name);
                    if !included(&child) {
                        continue;
                    }
                    if !names.insert(nfc.normalize(&name).into_owned()) {
                        return Err(SkillError::InvalidSource(child));
                    }
                    walk(
                        root,
                        &child,
                        &join(path, &name),
                        directory.stat_at(&name)?,
                        depth + 1,
                        bytes,
                        entries,
                    )?;
                }
            }
            _ => return Err(SkillError::InvalidSource(full_path.into())),
        }
        if root.stat_at(full_path)? != stat {
            return Err(FsafeError::IdentityChanged.into());
        }
        Ok(())
    }
    let mut entries = Vec::new();
    let mut bytes = 0;
    walk(
        package,
        source,
        "",
        package.stat_at(source)?,
        0,
        &mut bytes,
        &mut entries,
    )?;
    Ok(entries)
}

/// The live pathname state inspected before the transaction journals its
/// backups and staged replacements. The call does not create any directories.
#[derive(Debug, PartialEq, Eq)]
pub struct SkillTargetSnapshot {
    destination: PathBuf,
    ancestors: Vec<Identity>,
    entry: Option<StatInfo>,
}

impl SkillTargetSnapshot {
    #[must_use]
    pub fn destination(&self) -> &Path {
        &self.destination
    }

    #[must_use]
    pub fn entry(&self) -> Option<StatInfo> {
        self.entry
    }

    /// Recheck before any live mutations. After the transaction starts
    /// creating absent parents, it must use its own pinned parent and CAS.
    pub fn require_unchanged(&self) -> Result<(), SkillError> {
        if target_snapshot(&self.destination)? != *self {
            return Err(SkillError::TargetChanged(self.destination.clone()));
        }
        Ok(())
    }
}

/// Preflight every planned target before staging or journaling. With overwrite
/// only the exact target is authorized, and its observed identity is returned.
pub fn preflight_skill_projections<'a>(
    projections: impl IntoIterator<Item = &'a SkillProjection>,
    overwrite: bool,
) -> Result<Vec<SkillTargetSnapshot>, SkillError> {
    let mut targets = BTreeMap::new();
    for projection in projections {
        let key = destination_key(projection.destination())?;
        if targets.contains_key(&key) || nested_target_exists(&targets, &key) {
            return Err(SkillError::ConflictingTarget(
                projection.destination.clone(),
            ));
        }
        let snapshot = target_snapshot(projection.destination())?;
        if snapshot.entry.is_some() && !overwrite {
            return Err(SkillError::DestinationExists(
                projection.destination.clone(),
            ));
        }
        targets.insert(key, snapshot);
    }
    Ok(targets.into_values().collect())
}

fn target_snapshot(destination: &Path) -> Result<SkillTargetSnapshot, SkillError> {
    let rel = absolute_relative(destination)?;
    let mut root = Root::open(Path::new("/"), true, None)?;
    let nfc = ComposingNormalizer::new_nfc();
    let mut ancestors = vec![root.identity()];
    let mut components = rel.split('/').peekable();
    let mut entry = None;
    while let Some(component) = components.next() {
        let Some(stat) = optional_stat(&root, component)? else {
            break;
        };
        let leaf = components.peek().is_none();
        if !exact_target_entry(&root, component, stat, leaf, &nfc)? {
            return Err(SkillError::InvalidDestination(destination.into()));
        }
        if leaf {
            if !matches!(stat.info.kind, FileKind::Regular | FileKind::Directory) {
                return Err(SkillError::InvalidDestination(destination.into()));
            }
            entry = Some(stat);
            break;
        }
        let child = root.open_dir(component)?;
        if child.identity() != stat.info.identity {
            return Err(FsafeError::IdentityChanged.into());
        }
        ancestors.push(child.identity());
        root = child;
    }
    Ok(SkillTargetSnapshot {
        destination: destination.into(),
        ancestors,
        entry,
    })
}

fn exact_target_entry(
    root: &Root,
    component: &str,
    expected: StatInfo,
    leaf: bool,
    nfc: &ComposingNormalizerBorrowed<'_>,
) -> Result<bool, SkillError> {
    let normalized = nfc.normalize(component);
    let mut matched = root
        .names_at("")?
        .into_iter()
        .filter(|name| nfc.normalize(name) == normalized);
    let Some(name) = matched.next() else {
        return Ok(false);
    };
    if matched.next().is_some() {
        return Ok(false);
    }
    let observed = root.stat_at(&name)?;
    if leaf {
        return Ok(observed == expected);
    }
    // Other users of the same ancestor may create or remove siblings. That
    // changes its timestamps, but the directory still pins the same name.
    Ok(observed.info.kind == FileKind::Directory
        && expected.info.kind == FileKind::Directory
        && observed.info.identity == expected.info.identity)
}

/// Stage one independent file or directory in a fresh owner-private slot.
/// Returns its path relative to stage_parent. The transaction records this
/// path and before/after digests before it publishes anything.
pub fn stage_skill_projection(
    projection: &SkillProjection,
    package: &Root,
    stage_parent: &Root,
    slot: &str,
) -> Result<String, SkillError> {
    let stage_path = stage_parent.stable_path()?;
    let package_path = package.stable_path()?;
    let stage_stat = stage_parent.stat_at("")?;
    let stage_key = destination_key(&stage_path)?;
    let package_key = destination_key(&package_path)?;
    let live_key = destination_key(&projection.destination)?;
    if !noko_fsafe::valid_component(slot.as_bytes())
        || Path::new(&stage_key).starts_with(&package_key)
        || Path::new(&live_key).starts_with(&stage_key)
        || Path::new(&stage_key).starts_with(&live_key)
        || stage_stat.info.uid != noko_fsafe::current_euid()
        || stage_stat.info.mode & 0o077 != 0
    {
        return Err(SkillError::UnsafeStaging);
    }
    if package.identity() != projection.source_root
        || source_entries(package, &projection.source)? != projection.entries
    {
        return Err(FsafeError::IdentityChanged.into());
    }
    stage_parent.mkdir_at(slot, 0o700)?;
    let owned_slot = stage_parent.open_dir(slot)?;
    let result = (|| {
        for entry in &projection.entries {
            let dest = join("projection", &entry.path);
            if entry.stat.info.kind == FileKind::Directory {
                owned_slot.mkdir_at(&dest, 0o700)?;
            } else {
                stage_file(
                    package,
                    &join(&projection.source, &entry.path),
                    &owned_slot,
                    &dest,
                    entry.stat,
                )?;
            }
        }
        if source_entries(package, &projection.source)? != projection.entries {
            return Err(FsafeError::IdentityChanged.into());
        }
        owned_slot.sync_tree("", SyncMode::FullBarrier)?;
        stage_parent.sync_dir(SyncMode::FullBarrier)?;
        if stage_parent.stable_path()? != stage_path
            || Root::open(&stage_path, true, None)?.identity() != stage_parent.identity()
            || stage_parent.stat_at(slot)?.info.identity != owned_slot.identity()
        {
            return Err(FsafeError::IdentityChanged.into());
        }
        Ok(join(slot, "projection"))
    })();
    match result {
        Ok(path) => Ok(path),
        Err(stage) => {
            let cleanup = stage_parent.stat_at(slot).and_then(|record| {
                if record.info.identity != owned_slot.identity() {
                    return Err(FsafeError::IdentityChanged);
                }
                stage_parent.remove_sealed_tree(slot)
            });
            if let Err(cleanup) = cleanup {
                return Err(SkillError::Cleanup {
                    stage: Box::new(stage),
                    cleanup,
                });
            }
            Err(stage)
        }
    }
}

fn stage_file(
    package: &Root,
    source: &str,
    stage: &Root,
    destination: &str,
    expected: StatInfo,
) -> Result<(), FsafeError> {
    #[cfg(unix)]
    {
        use std::{fs::Permissions, io::Read, os::unix::fs::PermissionsExt};
        let (from_parent, from_leaf) = noko_fsafe::split_leaf(source)?;
        let from = package.open_dir(&from_parent)?;
        let mut input = crate::checked_file::CheckedFile::open(&from, &from_leaf, expected)?;
        // The destination is inside the exclusively created transaction slot.
        let (mut output, _) = stage.open_lock_file(destination, 0o600)?;
        let size = input.size();
        let copied =
            std::io::copy(&mut input.file.by_ref().take(size), &mut output).map_err(|source| {
                FsafeError::Io {
                    op: "stage skill file",
                    path: destination.into(),
                    source,
                }
            })?;
        if copied != size {
            return Err(FsafeError::IdentityChanged);
        }
        input.verify(&from, &from_leaf)?;
        output
            .set_permissions(Permissions::from_mode(expected.info.mode & 0o777))
            .map_err(|source| FsafeError::Io {
                op: "set staged skill permissions",
                path: destination.into(),
                source,
            })?;
        Ok(())
    }
    #[cfg(not(unix))]
    {
        let _ = (package, source, stage, destination, expected);
        Err(FsafeError::Unsupported)
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use std::{
        fs,
        time::{Duration, UNIX_EPOCH},
    };

    #[test]
    fn exact_target_spelling_ignores_ancestor_epoch_but_rejects_leaf_drift_and_symlinks() {
        let temp = tempfile::tempdir().unwrap();
        let path = temp.path().canonicalize().unwrap();
        fs::create_dir(path.join("ancestor")).unwrap();
        fs::write(path.join("AGENTS.md"), b"initial leaf").unwrap();
        let root = Root::open(&path, true, None).unwrap();
        let nfc = ComposingNormalizer::new_nfc();

        let ancestor = root.stat_at("ancestor").unwrap();
        fs::write(path.join("ancestor/unrelated"), b"new sibling").unwrap();
        fs::File::open(path.join("ancestor"))
            .unwrap()
            .set_times(fs::FileTimes::new().set_modified(UNIX_EPOCH + Duration::from_secs(20)))
            .unwrap();
        assert_ne!(root.stat_at("ancestor").unwrap(), ancestor);
        assert!(exact_target_entry(&root, "ancestor", ancestor, false, &nfc).unwrap());

        let leaf = root.stat_at("AGENTS.md").unwrap();
        fs::write(path.join("AGENTS.md"), b"changed live target bytes").unwrap();
        assert!(!exact_target_entry(&root, "AGENTS.md", leaf, true, &nfc).unwrap());

        fs::rename(path.join("ancestor"), path.join("moved")).unwrap();
        std::os::unix::fs::symlink(path.join("moved"), path.join("ancestor")).unwrap();
        assert!(!exact_target_entry(&root, "ancestor", ancestor, false, &nfc).unwrap());
    }
}
