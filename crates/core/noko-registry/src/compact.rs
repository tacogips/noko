//! Validated compact specialist cards and deterministic pagination.
use crate::catalog::{Catalog, CatalogEntry, CatalogError, CatalogScope, CatalogSource};
use noko_fsafe::{FaultHooks, FaultPoint, FileKind, FsafeError, Identity, Root, StatInfo};
use ring::digest::{Context, SHA256, digest};
use serde::{Deserialize, Serialize};
use std::{
    io::Read as _,
    path::{Path, PathBuf},
    sync::{Arc, OnceLock},
};

const CACHE_DIRECTORY: &str = ".noko";
const CACHE_NAME: &str = "specialist-catalog.json";
const CACHE_FILE: &str = ".noko/specialist-catalog.json";
const MAX_CACHE_BYTES: u64 = 16 * 1024 * 1024;
const MAX_CLOSURE_FILES: usize = 512;

/// A compact specialist card.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Card {
    pub scope: String,
    pub origin_id: String,
    pub workflow_id: String,
    pub short_summary: String,
    pub tags: Vec<String>,
    pub domain: String,
}

/// Invalid card or pagination request.
#[derive(Debug, Clone, Copy, PartialEq, Eq, thiserror::Error)]
pub enum CompactError {
    #[error("invalid specialist card")]
    InvalidCard,
    #[error("duplicate specialist card")]
    DuplicateCard,
    #[error("invalid cursor or page size")]
    InvalidPage,
}

impl Card {
    fn identity(&self) -> (&str, &str, &str) {
        (&self.scope, &self.origin_id, &self.workflow_id)
    }

    fn cursor(&self) -> String {
        format!("{}|{}|{}", self.scope, self.origin_id, self.workflow_id)
    }

    fn validate(&self) -> Result<(), CompactError> {
        let safe = |value: &str| !value.is_empty() && !value.contains('|');
        if !safe(&self.scope)
            || !safe(&self.origin_id)
            || !safe(&self.workflow_id)
            || self.short_summary.chars().count() > 240
            || self.tags.len() > 8
            || self.tags.iter().any(|tag| tag.chars().count() > 32)
            || self.domain.chars().count() > 64
        {
            return Err(CompactError::InvalidCard);
        }
        Ok(())
    }
}

/// A validated catalog whose ordering is independent of input ordering.
#[derive(Debug, Clone)]
pub struct CompactCatalog {
    cards: Vec<Card>,
}

/// One page and a cursor for the next page, if any.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CardPage {
    pub cards: Vec<Card>,
    pub next_cursor: Option<String>,
}

impl CompactCatalog {
    /// Validate cards and reject duplicate cursor identities.
    pub fn new(mut cards: Vec<Card>) -> Result<Self, CompactError> {
        for card in &cards {
            card.validate()?;
        }
        cards.sort_by(|a, b| a.identity().cmp(&b.identity()));
        if cards
            .windows(2)
            .any(|pair| pair[0].identity() == pair[1].identity())
        {
            return Err(CompactError::DuplicateCard);
        }
        Ok(Self { cards })
    }

    /// Return at most `limit` cards after an existing cursor; default limit is 100.
    pub fn page(
        &self,
        cursor: Option<&str>,
        limit: Option<usize>,
    ) -> Result<CardPage, CompactError> {
        let limit = limit.unwrap_or(100);
        if !(1..=200).contains(&limit) {
            return Err(CompactError::InvalidPage);
        }
        let start = match cursor {
            Some(cursor) => {
                let mut parts = cursor.split('|');
                let identity = match (parts.next(), parts.next(), parts.next(), parts.next()) {
                    (Some(scope), Some(origin), Some(workflow), None)
                        if !scope.is_empty() && !origin.is_empty() && !workflow.is_empty() =>
                    {
                        (scope, origin, workflow)
                    }
                    _ => return Err(CompactError::InvalidPage),
                };
                self.cards
                    .binary_search_by(|card| card.identity().cmp(&identity))
                    .map_err(|_| CompactError::InvalidPage)?
                    + 1
            }
            None => 0,
        };
        let end = start.saturating_add(limit).min(self.cards.len());
        let cards = self.cards[start..end].to_vec();
        let next_cursor = if end < self.cards.len() {
            cards.last().map(Card::cursor)
        } else {
            None
        };
        Ok(CardPage { cards, next_cursor })
    }
}

/// Errors while reading or persisting a compact cache or computing a revision.
#[derive(Debug, thiserror::Error)]
pub enum CompactStorageError {
    #[error("compact storage filesystem error: {0}")]
    Filesystem(#[from] noko_fsafe::FsafeError),
    #[error("compact cache JSON error: {0}")]
    Json(#[from] serde_json::Error),
    #[error("invalid compact cache: {0}")]
    Catalog(#[from] CompactError),
    #[error("catalog error: {0}")]
    Registry(#[from] crate::catalog::CatalogError),
    #[error("installed package does not provide verified closure evidence")]
    UnsupportedPackageClosure,
    #[error("cached specialist is stale or unavailable")]
    StaleCard,
    #[error("compact closure I/O error: {0}")]
    Io(#[from] std::io::Error),
    #[error("workflow closure contains too many files or changed during capture")]
    InvalidClosure,
    #[error("compact cache exceeds the maximum size")]
    CacheTooLarge,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct CompactDocument {
    cards: Vec<Card>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    specialists: Vec<SpecialistCard>,
}

/// Public discovery metadata, excluding executable content and source locators.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct SpecialistCard {
    pub card: Card,
    pub workflow_name: String,
    pub source: CatalogSource,
    pub revision: String,
    pub active: bool,
}

impl CompactDocument {
    fn load(directory: &Path) -> Result<Self, CompactStorageError> {
        let bytes = Root::open(directory, true, None)?.read_file(CACHE_FILE, MAX_CACHE_BYTES)?;
        Ok(serde_json::from_slice(&bytes)?)
    }

    fn encode(&self) -> Result<Vec<u8>, CompactStorageError> {
        let bytes = serde_json::to_vec(self)?;
        if bytes.len() as u64 > MAX_CACHE_BYTES {
            return Err(CompactStorageError::CacheTooLarge);
        }
        Ok(bytes)
    }
}

struct BoundDirectory {
    path: PathBuf,
    identity: Identity,
}

impl BoundDirectory {
    fn pin(root: &Root) -> Result<Self, FsafeError> {
        Ok(Self {
            path: root.stable_path()?,
            identity: root.identity(),
        })
    }

    fn verify(&self, root: &Root) -> Result<(), FsafeError> {
        if root.identity() != self.identity || root.stable_path()? != self.path {
            return Err(FsafeError::IdentityChanged);
        }
        Ok(())
    }
}

struct CachePlacement {
    input: PathBuf,
    base: BoundDirectory,
    parent: Option<BoundDirectory>,
    sources: Vec<BoundDirectory>,
}

impl CachePlacement {
    fn verify(&self) -> Result<(), FsafeError> {
        let base = Root::open(&self.input, true, None)?;
        self.base.verify(&base)?;
        match (&self.parent, open_cache_parent(&base)?) {
            (Some(expected), Some(parent)) => expected.verify(&parent)?,
            (None, None) => {}
            _ => return Err(FsafeError::IdentityChanged),
        }
        for source in &self.sources {
            source.verify(&Root::open(&source.path, true, None)?)?;
        }
        Ok(())
    }

    fn check_overlap(&self, source: &BoundDirectory) -> Result<(), CatalogError> {
        let destination = self.parent.as_ref().map_or_else(
            || self.base.path.join(CACHE_DIRECTORY).join(CACHE_NAME),
            |parent| parent.path.join(CACHE_NAME),
        );
        if destination.starts_with(&source.path) {
            return Err(CatalogError::InvalidSource);
        }
        Ok(())
    }
}

#[derive(Default)]
struct PublicationCheck(OnceLock<CachePlacement>);

impl FaultHooks for PublicationCheck {
    fn at(&self, point: FaultPoint, _: &str) -> Result<(), FsafeError> {
        if matches!(point, FaultPoint::BeforeLeafOpen | FaultPoint::BeforeRename)
            && let Some(placement) = self.0.get()
        {
            placement.verify()?;
        }
        Ok(())
    }
}

struct CachePublication {
    base: Root,
    parent: Option<Root>,
    placement: CachePlacement,
    boundary_check: Arc<PublicationCheck>,
}

impl CachePublication {
    fn open(directory: &Path) -> Result<Self, FsafeError> {
        let boundary_check = Arc::new(PublicationCheck::default());
        let base = Root::open(directory, true, Some(boundary_check.clone()))?;
        let parent = open_cache_parent(&base)?;
        let placement = CachePlacement {
            input: directory.to_path_buf(),
            base: BoundDirectory::pin(&base)?,
            parent: parent.as_ref().map(BoundDirectory::pin).transpose()?,
            sources: Vec::new(),
        };
        Ok(Self {
            base,
            parent,
            placement,
            boundary_check,
        })
    }

    fn protect(&mut self, root: &Root) -> Result<(), CompactStorageError> {
        let source = BoundDirectory::pin(root)?;
        self.placement.check_overlap(&source)?;
        self.placement.sources.push(source);
        Ok(())
    }

    fn publish(mut self, bytes: &[u8]) -> Result<(), CompactStorageError> {
        self.placement.verify()?;
        let parent = match self.parent {
            Some(parent) => parent,
            None => {
                // A cache parent appearing since the initial check is a substitution.
                self.base.mkdir_at(CACHE_DIRECTORY, 0o700)?;
                let parent = self.base.open_dir(CACHE_DIRECTORY)?;
                self.placement.parent = Some(BoundDirectory::pin(&parent)?);
                parent
            }
        };
        for source in &self.placement.sources {
            self.placement.check_overlap(source)?;
        }
        self.boundary_check
            .0
            .set(self.placement)
            .map_err(|_| FsafeError::IdentityChanged)?;
        // Keep the original destination and parent descriptors through publication.
        // Boundary checks also reject reparenting detected during the staged write.
        parent.write_atomic(CACHE_NAME, bytes, 0o600)?;
        Ok(())
    }
}

fn open_cache_parent(base: &Root) -> Result<Option<Root>, FsafeError> {
    match base.open_dir(CACHE_DIRECTORY) {
        Ok(parent) => Ok(Some(parent)),
        Err(FsafeError::Io { source, .. }) if source.kind() == std::io::ErrorKind::NotFound => {
            Ok(None)
        }
        Err(error) => Err(error),
    }
}

impl CompactCatalog {
    /// Atomically persist validated cards under the working directory's `.noko` directory.
    pub fn save(&self, working_directory: &Path) -> Result<(), CompactStorageError> {
        let bytes = CompactDocument {
            cards: self.cards.clone(),
            specialists: Vec::new(),
        }
        .encode()?;
        CachePublication::open(working_directory)?.publish(&bytes)
    }

    /// Load and revalidate the persisted compact catalog.
    pub fn load(working_directory: &Path) -> Result<Self, CompactStorageError> {
        Ok(Self::new(CompactDocument::load(working_directory)?.cards)?)
    }
}

/// Compute the reference closure revision under a pinned, no-follow root.
/// File contents are read incrementally and the outer hash retains only each digest.
pub fn closure_revision(directory: &Path) -> Result<String, CompactStorageError> {
    let root = Root::open(directory, true, None)?;
    pinned_closure_revision(&root, directory, None)
}

pub(crate) fn pinned_closure_revision(
    root: &Root,
    directory: &Path,
    definition: Option<&[u8]>,
) -> Result<String, CompactStorageError> {
    let files = closure_files(root)?;
    let detached = noko_dirtxn::pinfs::Detached::create(&std::env::temp_dir())?;
    let revision = (|| {
        root.copy_tree("", detached.root(), "capture")?;
        let capture = detached.root().open_dir("capture")?;
        let captured_files = closure_files(&capture)?;
        if files.len() != captured_files.len() {
            return Err(CompactStorageError::InvalidClosure);
        }
        let mut outer = Context::new(&SHA256);
        let expected_definition = definition.map(|bytes| digest(&SHA256, bytes));
        let mut verified_definition = expected_definition.is_none();
        for ((path, source), (captured_path, copy)) in files.iter().zip(&captured_files) {
            let executable = source.info.mode & 0o111 != 0;
            if path != captured_path
                || source.info.size != copy.info.size
                || executable != (copy.info.mode & 0o111 != 0)
            {
                return Err(CompactStorageError::InvalidClosure);
            }
            let inner = digest_captured_file(&capture, path, copy)?;
            if path == "workflow.json" {
                verified_definition = expected_definition
                    .as_ref()
                    .is_none_or(|expected| expected.as_ref() == inner.as_ref());
            }
            outer.update(path.as_bytes());
            outer.update(&[0]);
            outer.update(inner.as_ref());
            outer.update(&[0, u8::from(executable)]);
        }
        if !verified_definition
            || files != closure_files(root)?
            || Root::open(directory, true, None)?.identity() != root.identity()
        {
            return Err(CompactStorageError::InvalidClosure);
        }
        let hex = outer
            .finish()
            .as_ref()
            .iter()
            .map(|byte| format!("{byte:02x}"))
            .collect::<String>();
        Ok(format!("sha256:{hex}"))
    })();
    let cleanup = match detached.root().stat_at("capture") {
        Ok(_) => detached.root().remove_sealed_tree("capture"),
        Err(FsafeError::Io { ref source, .. }) if source.kind() == std::io::ErrorKind::NotFound => {
            Ok(())
        }
        Err(error) => Err(error),
    };
    let close = detached.close();
    let revision = revision?;
    cleanup?;
    close?;
    Ok(revision)
}

fn closure_files(root: &Root) -> Result<Vec<(String, StatInfo)>, CompactStorageError> {
    let mut files = Vec::new();
    for entry in root.inventory()? {
        match entry.info.kind {
            FileKind::Directory => continue,
            FileKind::Regular if files.len() < MAX_CLOSURE_FILES => {}
            _ => return Err(CompactStorageError::InvalidClosure),
        }
        let stat = root.stat_at(&entry.path)?;
        if entry.info != stat.info {
            return Err(CompactStorageError::InvalidClosure);
        }
        files.push((entry.path, stat));
    }
    files.sort_unstable_by(|(a, _), (b, _)| a.cmp(b));
    Ok(files)
}

fn digest_captured_file(
    capture: &Root,
    path: &str,
    expected: &StatInfo,
) -> Result<ring::digest::Digest, CompactStorageError> {
    use std::os::unix::fs::MetadataExt as _;

    // Only the owner-private copy is opened by path. Check the opened file
    // against its descriptor-relative inventory before reading a byte.
    let mut file = std::fs::File::open(capture.stable_path()?.join(path))?;
    let metadata = file.metadata()?;
    if !metadata.is_file()
        || metadata.dev() != expected.info.identity.dev
        || metadata.ino() != expected.info.identity.ino
        || capture.stat_at(path)? != *expected
    {
        return Err(CompactStorageError::InvalidClosure);
    }
    let mut hash = Context::new(&SHA256);
    let mut buffer = [0_u8; 64 * 1024];
    loop {
        let count = file.read(&mut buffer)?;
        if count == 0 {
            break;
        }
        hash.update(&buffer[..count]);
    }
    if capture.stat_at(path)? != *expected {
        return Err(CompactStorageError::InvalidClosure);
    }
    Ok(hash.finish())
}

/// Authoritative catalog operations with cached discovery.
pub struct SpecialistCatalog;

impl SpecialistCatalog {
    /// Rebuild the cache from usable configured entries and atomically persist it.
    pub fn refresh(
        catalog: &Catalog,
        directory: &Path,
    ) -> Result<Vec<SpecialistCard>, CompactStorageError> {
        let mut publication = CachePublication::open(directory)?;
        let session = catalog.optional_session()?;
        let entries = catalog.compact_list_locked(session.as_ref())?;
        let mut specialists = Vec::new();
        for entry in entries {
            if entry.unavailable {
                continue;
            }
            let data = catalog.compact_data(&entry, |root| publication.protect(root))?;
            specialists.push(make_card(entry, data)?);
        }
        specialists.sort_by(|a, b| a.card.identity().cmp(&b.card.identity()));
        let cards = CompactCatalog::new(specialists.iter().map(|s| s.card.clone()).collect())?;
        let bytes = CompactDocument {
            cards: cards.cards,
            specialists: specialists.clone(),
        }
        .encode()?;
        publication.publish(&bytes)?;
        Ok(specialists)
    }

    /// Read specialist discovery metadata from the cache only.
    pub fn list(directory: &Path) -> Result<Vec<SpecialistCard>, CompactStorageError> {
        let document = CompactDocument::load(directory)?;
        let cards = CompactCatalog::new(document.cards)?;
        let mut specialists = document.specialists;
        specialists.sort_by(|a, b| a.card.identity().cmp(&b.card.identity()));
        if !specialists.is_empty()
            && (specialists.len() != cards.cards.len()
                || specialists
                    .iter()
                    .zip(&cards.cards)
                    .any(|(specialist, card)| {
                        specialist.card != *card || !valid_revision(&specialist.revision)
                    }))
        {
            return Err(CompactError::InvalidCard.into());
        }
        Ok(specialists)
    }

    /// Resolve by workflow ID and reject inactive or changed closures.
    pub fn select(
        catalog: &Catalog,
        directory: &Path,
        workflow_id: &str,
        origin_id: Option<&str>,
    ) -> Result<SpecialistCard, CompactStorageError> {
        let candidates = Self::list(directory)?;
        let session = catalog.optional_session()?;
        let entry = catalog.resolve_id_locked(session.as_ref(), workflow_id, origin_id)?;
        if entry.unavailable {
            return Err(CompactStorageError::StaleCard);
        }
        let data = catalog.compact_data(&entry, |_| Ok(()))?;
        let current = make_card(entry, data)?;
        if !current.active
            || !candidates.iter().any(|cached| {
                cached.card.identity() == current.card.identity()
                    && cached.revision == current.revision
            })
        {
            return Err(CompactStorageError::StaleCard);
        }
        Ok(current)
    }
}

fn valid_revision(revision: &str) -> bool {
    revision.strip_prefix("sha256:").is_some_and(|hex| {
        hex.len() == 64
            && hex
                .bytes()
                .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
    })
}

fn make_card(
    entry: CatalogEntry,
    (bytes, revision, active): (Vec<u8>, String, bool),
) -> Result<SpecialistCard, CompactStorageError> {
    let value: serde_json::Value = serde_json::from_slice(&bytes)?;
    let summary = value["shortSummary"]
        .as_str()
        .or_else(|| value["description"].as_str())
        .map_or_else(|| format!("Workflow {}", entry.workflow_id), str::to_owned);
    let tags = value["tags"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(serde_json::Value::as_str)
        .take(8)
        .map(|tag| normalize(tag, 32))
        .filter(|tag| !tag.is_empty())
        .collect();
    let card = Card {
        scope: match entry.scope {
            CatalogScope::Project => "project",
            CatalogScope::User => "user",
        }
        .into(),
        origin_id: entry.candidate.origin_id,
        workflow_id: entry.workflow_id,
        short_summary: normalize(&summary, 240),
        tags,
        domain: normalize(value["domain"].as_str().unwrap_or(""), 64),
    };
    card.validate()?;
    Ok(SpecialistCard {
        card,
        workflow_name: entry.candidate.workflow_name,
        source: entry.source,
        revision,
        active,
    })
}

fn normalize(value: &str, limit: usize) -> String {
    let mut words = value.split_whitespace();
    let Some(first) = words.next() else {
        return String::new();
    };
    first
        .chars()
        .chain(words.flat_map(|word| std::iter::once(' ').chain(word.chars())))
        .take(limit)
        .collect()
}
