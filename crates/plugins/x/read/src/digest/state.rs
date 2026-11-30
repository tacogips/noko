//! Local read and persistence for the X digest cursor.

use std::{
    io,
    path::{Path, PathBuf},
    thread,
    time::{Duration, Instant},
};

use chrono::{SecondsFormat, TimeDelta};
use noko_clock::InstantUtc;
use noko_flock::{LockFile, LockMode};
use noko_fsafe::{
    Container, FsafeError, OwnerCheck, Root, StatInfo, current_euid, split_leaf, valid_rel,
};
use noko_plugin_x_core::{
    env::EnvMap,
    error::{XError, XErrorCode},
};
use noko_sqlitex::{Database, OpenMode, SqliteOptions, SqlitexError, TransactionBehavior};
use serde_json::{Map, Value, json};
use tokio_util::sync::CancellationToken;

use super::{account_username, max_posts, upstream_payloads};

const STATE_BYTES: usize = 1024 * 1024;
const DB_BYTES: usize = 16 * 1024 * 1024;
const PRIVATE_PREFIXES: &[&str] = &[
    ".noko-data",
    ".riela-data",
    ".noko-artifact",
    ".noko-artifacts",
    ".riela-artifact",
    ".riela-artifacts",
    ".private",
    "tmp",
    "temp",
];
const PRIVATE_DIR: OwnerCheck = OwnerCheck {
    want_dir: true,
    require_single_link: false,
    allowed_perm: Some(0o700),
};
const PRIVATE_FILE: OwnerCheck = OwnerCheck {
    want_dir: false,
    require_single_link: true,
    allowed_perm: Some(0o600),
};

type Object = Map<String, Value>;

/// Host-provided roots and already resolved workflow configuration.
pub struct DigestStateContext<'a> {
    /// Private host plugin state directory.
    pub state_root: Option<&'a Path>,
    /// Host workflow directory, where only private relative prefixes are admitted.
    pub working_directory: Option<&'a Path>,
    /// Optional private host artifact directory.
    pub artifact_directory: Option<&'a Path>,
    /// Admitted digest operation configuration.
    pub config: &'a Value,
    /// Resolved workflow input.
    pub workflow_input: &'a Value,
    /// Workflow identity used as the default KV scope.
    pub workflow_id: Option<&'a str>,
    /// Snapshot of the allowed digest options.
    pub env: &'a EnvMap,
}

/// Read local state and resolve the account and fetch window without provider access.
pub fn read_state(
    context: &DigestStateContext<'_>,
    now: InstantUtc,
    cancel: &CancellationToken,
) -> Result<Value, XError> {
    let account = account_username(
        text(context.workflow_input, "accountUsername")?,
        context.env,
    )?;
    let bare = account.strip_prefix('@').unwrap_or(&account);
    if !(1..=15).contains(&bare.len())
        || !bare
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || byte == b'_')
    {
        return Err(validation("Invalid digest account username"));
    }
    let lookback = positive_env(context.env, "LOOKBACK_MINUTES", 60)?;
    let maximum = max_posts(positive_env(context.env, "MAX_POSTS", 50)?);
    let delta = i64::try_from(lookback)
        .ok()
        .and_then(TimeDelta::try_minutes)
        .ok_or_else(|| validation("Invalid digest lookback"))?;
    let start = now
        .checked_sub_signed(delta)
        .ok_or_else(|| validation("Invalid digest lookback"))?;
    let storage = Storage::resolve(context)?;
    check_cancel(cancel)?;
    let previous = storage.read(cancel)?;
    let since = previous
        .get("lastPostId")
        .and_then(Value::as_str)
        .filter(|id| post_id(id))
        .unwrap_or("");
    let mut output = storage.fields();
    output.extend([
        ("accountUsername".into(), json!(account)),
        ("accountUsernameBare".into(), json!(bare)),
        ("lookbackMinutes".into(), json!(lookback)),
        ("maxPosts".into(), json!(maximum)),
        ("sinceId".into(), json!(since)),
        ("windowStartIso".into(), json!(iso(start))),
        ("requestedAt".into(), json!(iso(now))),
        ("previousState".into(), Value::Object(previous)),
        ("when".into(), json!({"always":true})),
    ]);
    Ok(Value::Object(output))
}

/// Atomically persist a nonempty cursor and describe the existing send condition.
pub fn persist_state(
    context: &DigestStateContext<'_>,
    resolved_input: &Value,
    now: InstantUtc,
    cancel: &CancellationToken,
) -> Result<Value, XError> {
    persist_state_checked(context, resolved_input, now, cancel, |_| true)
}

/// Admit the result payload before making the optional durable cursor update.
pub fn persist_state_checked(
    context: &DigestStateContext<'_>,
    resolved_input: &Value,
    now: InstantUtc,
    cancel: &CancellationToken,
    accept: impl FnOnce(&Value) -> bool,
) -> Result<Value, XError> {
    let payload = upstream_payloads(resolved_input).last();
    let field = |key| payload.and_then(|payload| payload.get(key));
    let cursor = field("maxFetchedPostId")
        .and_then(Value::as_str)
        .unwrap_or("");
    if !cursor.is_empty() && !post_id(cursor) {
        return Err(validation("Invalid digest cursor"));
    }
    let should_send = field("shouldSendTelegram")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let reply = field("replyText").and_then(Value::as_str).unwrap_or("");
    let retained = field("topicDigests")
        .and_then(Value::as_array)
        .map_or(0, Vec::len);
    let storage = Storage::resolve(context)?;
    check_cancel(cancel)?;
    let mut output = storage.fields();
    output.extend([
        ("shouldSendTelegram".into(), json!(should_send)),
        ("replyText".into(), json!(reply)),
        ("maxFetchedPostId".into(), json!(cursor)),
        ("persisted".into(), json!(!cursor.is_empty())),
        (
            "when".into(),
            json!({"should_send_telegram":should_send && !reply.trim().is_empty()}),
        ),
    ]);
    let output = Value::Object(output);
    if !accept(&output) {
        return Err(validation("Digest output exceeded its budget"));
    }
    check_cancel(cancel)?;
    if !cursor.is_empty() {
        let timestamp = iso(now);
        let state =
            json!({"lastPostId":cursor,"updatedAt":timestamp,"retainedTopicCount":retained});
        storage.write(&state, &timestamp, cancel)?;
    }
    Ok(output)
}

enum Storage {
    File {
        target: Target,
        display: String,
    },
    Kv {
        target: Target,
        id: String,
        scope: String,
        key: String,
    },
}

impl Storage {
    fn resolve(context: &DigestStateContext<'_>) -> Result<Self, XError> {
        match configured(context, "stateBackend")?.unwrap_or("file") {
            "file" => {
                let preferred = text(context.workflow_input, "stateFile")?
                    .or(text(context.config, "stateFile")?)
                    .or_else(|| env_option(context.env, "STATE_FILE"));
                let target = Target::file(context, preferred)?;
                let display = preferred.unwrap_or(&target.relative).to_owned();
                Ok(Self::File { target, display })
            }
            "kv" => {
                let root = context.state_root.ok_or_else(path_error)?;
                let id = configured(context, "stateStoreId")?.unwrap_or("x-digest");
                let key = configured(context, "stateKey")?.unwrap_or("digest-state");
                let scope = configured(context, "stateScope")?
                    .or(context.workflow_id)
                    .ok_or_else(|| validation("Digest KV scope is required"))?;
                if !valid_store_id(id) || !valid_label(scope, 512) || !valid_label(key, 1024) {
                    return Err(validation("Invalid digest KV identifier"));
                }
                let requested = configured(context, "kvRoot")?.unwrap_or("kv");
                let relative_root = within_root(root, requested, true)?;
                let path = root.join(relative_root).join(format!("{id}.sqlite"));
                let target = Target::under(
                    root,
                    path.as_os_str().to_str().ok_or_else(path_error)?,
                    false,
                )?;
                Ok(Self::Kv {
                    target,
                    id: id.into(),
                    scope: scope.into(),
                    key: key.into(),
                })
            }
            _ => Err(validation("Invalid digest state backend")),
        }
    }

    fn fields(&self) -> Object {
        match self {
            Self::File { display, .. } => Object::from_iter([
                ("stateBackend".into(), json!("file")),
                ("stateFile".into(), json!(display)),
            ]),
            Self::Kv {
                target,
                id,
                scope,
                key,
            } => Object::from_iter([
                ("stateBackend".into(), json!("kv")),
                ("stateFile".into(), json!("")),
                ("stateStoreId".into(), json!(id)),
                ("stateScope".into(), json!(scope)),
                ("stateKey".into(), json!(key)),
                (
                    "stateStorePath".into(),
                    json!(target.root.join(&target.relative)),
                ),
            ]),
        }
    }

    fn read(&self, cancel: &CancellationToken) -> Result<Object, XError> {
        match self {
            Self::File { target, .. } => {
                let Some((directory, leaf)) = target.open_parent(false)? else {
                    return Ok(Object::new());
                };
                let bytes = checked_bytes(&directory, &leaf, STATE_BYTES)?;
                Ok(bytes
                    .as_deref()
                    .and_then(|bytes| serde_json::from_slice(bytes).ok())
                    .unwrap_or_default())
            }
            Self::Kv {
                target, scope, key, ..
            } => {
                let Some((directory, leaf)) = target.open_parent(false)? else {
                    return Ok(Object::new());
                };
                require_standalone_db(&directory, &leaf)?;
                let Some(bytes) = checked_bytes(&directory, &leaf, DB_BYTES)? else {
                    return Ok(Object::new());
                };
                with_scratch(&directory, Some(&bytes), cancel, |scratch| {
                    let db = open_db(scratch, OpenMode::StrictReadOnly, cancel)?;
                    if !db
                        .table_names()
                        .map_err(|_| storage_error())?
                        .iter()
                        .any(|name| name == "kv_entries")
                    {
                        return Ok(Object::new());
                    }
                    let payload: Option<String> = db.connection().query_row(
                        "SELECT (SELECT CASE WHEN length(value_json) <= ?3 THEN json(value_json) END FROM kv_entries WHERE scope=?1 AND key=?2)",
                        (scope, key, STATE_BYTES as i64), |row| row.get(0),
                    ).map_err(|_| storage_error())?;
                    check_cancel(cancel)?;
                    match payload {
                        Some(payload) if payload.len() <= STATE_BYTES => {
                            Ok(serde_json::from_str(&payload).unwrap_or_default())
                        }
                        Some(_) => Err(storage_error()),
                        None => Ok(Object::new()),
                    }
                })
            }
        }
    }

    fn write(
        &self,
        state: &Value,
        timestamp: &str,
        cancel: &CancellationToken,
    ) -> Result<(), XError> {
        match self {
            Self::File { target, .. } => {
                let (directory, leaf) = target.open_parent(true)?.ok_or_else(path_error)?;
                check_leaf(&directory, &leaf)?;
                let data = serde_json::to_vec_pretty(state).map_err(|_| storage_error())?;
                check_cancel(cancel)?;
                directory
                    .write_atomic(&leaf, &data, 0o600)
                    .map_err(|_| storage_error())
            }
            Self::Kv {
                target,
                id,
                scope,
                key,
            } => {
                let (directory, leaf) = target.open_parent(true)?.ok_or_else(path_error)?;
                let lock_name = format!(".{id}.sqlite.lock");
                let (_lock, lock_identity) = lock(&directory, &lock_name, cancel)?;
                require_standalone_db(&directory, &leaf)?;
                let before = check_leaf(&directory, &leaf)?;
                let existing = checked_bytes(&directory, &leaf, DB_BYTES)?;
                let payload = serde_json::to_string(state).map_err(|_| storage_error())?;
                let data = with_scratch(&directory, existing.as_deref(), cancel, |scratch| {
                    let mut db = open_db(scratch, OpenMode::ReadWriteCreate, cancel)?;
                    db.connection()
                        .pragma_update(None, "journal_mode", "DELETE")
                        .map_err(|_| storage_error())?;
                    db.with_transaction(TransactionBehavior::Immediate, |tx| {
                        tx.execute(
                            "CREATE TABLE IF NOT EXISTS kv_entries (scope TEXT NOT NULL, key TEXT NOT NULL, value_json BLOB NOT NULL, created_at TEXT NOT NULL, updated_at TEXT NOT NULL, PRIMARY KEY(scope,key))",
                            [],
                        )?;
                        tx.execute(
                            "INSERT INTO kv_entries(scope,key,value_json,created_at,updated_at) VALUES (?1,?2,jsonb(?3),?4,?4) ON CONFLICT(scope,key) DO UPDATE SET value_json=excluded.value_json,updated_at=excluded.updated_at",
                            (scope,key,&payload,timestamp),
                        )?;
                        Ok::<_, SqlitexError>(())
                    }).map_err(|_| storage_error())?;
                    drop(db);
                    checked_bytes(scratch.root(), "state.sqlite", DB_BYTES)?
                        .ok_or_else(storage_error)
                })?;
                if check_leaf(&directory, &leaf)? != before
                    || check_leaf(&directory, &lock_name)?.map(|stat| stat.info.identity)
                        != Some(lock_identity)
                {
                    return Err(path_error());
                }
                require_standalone_db(&directory, &leaf)?;
                check_cancel(cancel)?;
                directory
                    .write_atomic(&leaf, &data, 0o600)
                    .map_err(|_| storage_error())
            }
        }
    }
}

struct Target {
    root: PathBuf,
    relative: String,
    workflow_root: bool,
}

impl Target {
    fn file(context: &DigestStateContext<'_>, preferred: Option<&str>) -> Result<Self, XError> {
        let Some(requested) = preferred else {
            if let Some(root) = context.state_root.or(context.artifact_directory) {
                return Self::under(root, "x-digest/state.json", false);
            }
            return Self::under(
                context.working_directory.ok_or_else(path_error)?,
                ".noko-data/x-digest/state.json",
                true,
            );
        };
        if Path::new(requested).is_absolute() {
            for root in [context.state_root, context.artifact_directory]
                .into_iter()
                .flatten()
            {
                if let Ok(target) = Self::under(root, requested, false) {
                    return Ok(target);
                }
            }
            return Self::under(
                context.working_directory.ok_or_else(path_error)?,
                requested,
                true,
            );
        }
        if let Some(root) = context
            .working_directory
            .filter(|_| private_prefix(requested))
        {
            return Self::under(root, requested, true);
        }
        Self::under(
            context
                .state_root
                .or(context.artifact_directory)
                .ok_or_else(path_error)?,
            requested,
            false,
        )
    }

    fn under(root: &Path, requested: &str, workflow_root: bool) -> Result<Self, XError> {
        let relative = within_root(root, requested, false)?;
        if workflow_root && !private_prefix(&relative) {
            return Err(path_error());
        }
        Ok(Self {
            root: root.to_path_buf(),
            relative,
            workflow_root,
        })
    }

    fn open_parent(&self, create: bool) -> Result<Option<(Root, String)>, XError> {
        let mut root = Root::open(&self.root, true, None).map_err(|_| path_error())?;
        check_directory(&root, self.workflow_root)?;
        let (parent, leaf) = split_leaf(&self.relative).map_err(|_| path_error())?;
        for component in parent.split('/').filter(|part| !part.is_empty()) {
            let next = match root.open_dir(component) {
                Ok(dir) => dir,
                Err(error) if not_found(&error) => {
                    if !create {
                        return Ok(None);
                    }
                    match root.mkdir_at(component, 0o700) {
                        Ok(()) | Err(FsafeError::AlreadyExists) => {}
                        Err(_) => return Err(path_error()),
                    }
                    root.open_dir(component).map_err(|_| path_error())?
                }
                Err(_) => return Err(path_error()),
            };
            check_directory(&next, false)?;
            root = next;
        }
        Ok(Some((root, leaf)))
    }
}

fn within_root(root: &Path, path: &str, allow_root: bool) -> Result<String, XError> {
    let root = root
        .to_str()
        .filter(|root| root.starts_with('/') && valid_rel(&root[1..]))
        .ok_or_else(path_error)?;
    let relative = if let Some(absolute) = path.strip_prefix('/') {
        if !valid_rel(absolute) {
            return Err(path_error());
        }
        noko_fsafe::trim_root(path, root).ok_or_else(path_error)?
    } else {
        path.to_owned()
    };
    if (allow_root && relative.is_empty()) || valid_rel(&relative) {
        Ok(relative)
    } else {
        Err(path_error())
    }
}

fn private_prefix(relative: &str) -> bool {
    relative
        .split_once('/')
        .is_some_and(|(prefix, _)| PRIVATE_PREFIXES.contains(&prefix))
}

fn check_directory(root: &Root, allow_shared_read: bool) -> Result<(), XError> {
    let stat = root.stat_at("").map_err(|_| path_error())?;
    let mut policy = PRIVATE_DIR;
    if allow_shared_read {
        let mode = stat.info.mode & 0o777;
        if mode & 0o700 != 0o700 || mode & 0o022 != 0 {
            return Err(path_error());
        }
        policy.allowed_perm = Some(mode);
    }
    noko_fsafe::check_owner_policy(&stat.info, &policy, current_euid()).map_err(|_| path_error())
}

fn check_leaf(root: &Root, name: &str) -> Result<Option<StatInfo>, XError> {
    let stat = match root.stat_at(name) {
        Ok(stat) => stat,
        Err(error) if not_found(&error) => return Ok(None),
        Err(_) => return Err(path_error()),
    };
    noko_fsafe::check_owner_policy(&stat.info, &PRIVATE_FILE, current_euid())
        .map_err(|_| path_error())?;
    Ok(Some(stat))
}

fn checked_bytes(root: &Root, name: &str, limit: usize) -> Result<Option<Vec<u8>>, XError> {
    match root.read_file_checked(name, limit as u64, &PRIVATE_FILE) {
        Ok(bytes) => Ok(Some(bytes)),
        Err(error) if not_found(&error) => Ok(None),
        Err(_) => Err(path_error()),
    }
}

fn require_standalone_db(root: &Root, leaf: &str) -> Result<(), XError> {
    // A file snapshot cannot represent another writer's uncheckpointed journal.
    for suffix in ["-wal", "-shm", "-journal"] {
        if check_leaf(root, &format!("{leaf}{suffix}"))?.is_some() {
            return Err(storage_error());
        }
    }
    Ok(())
}

fn with_scratch<T>(
    directory: &Root,
    bytes: Option<&[u8]>,
    cancel: &CancellationToken,
    run: impl FnOnce(&Container) -> Result<T, XError>,
) -> Result<T, XError> {
    check_cancel(cancel)?;
    let path = directory.stable_path().map_err(|_| path_error())?;
    let wrapper = Root::open(&path, true, None).map_err(|_| path_error())?;
    if wrapper.identity() != directory.identity() {
        return Err(path_error());
    }
    let scratch = Container::create(&path, ".x-digest-work-").map_err(|_| storage_error())?;
    let result = (|| {
        scratch.require_identity().map_err(|_| path_error())?;
        // SQLite only opens this private copy; sidecars never touch the store.
        scratch
            .root()
            .write_atomic("state.sqlite", bytes.unwrap_or_default(), 0o600)
            .map_err(|_| storage_error())?;
        check_cancel(cancel)?;
        let value = run(&scratch)?;
        scratch.require_identity().map_err(|_| path_error())?;
        Ok(value)
    })();
    let cleaned = scratch.destroy().map_err(|_| storage_error());
    let value = result?;
    cleaned?;
    Ok(value)
}

fn open_db(
    scratch: &Container,
    mode: OpenMode,
    cancel: &CancellationToken,
) -> Result<Database, XError> {
    let opts = SqliteOptions {
        enable_wal: false,
        require_fts5: false,
        wait_for_locks: false,
        ..SqliteOptions::default()
    };
    Database::open(
        &scratch.path().join("state.sqlite"),
        mode,
        &opts,
        cancel.clone(),
    )
    .map_err(|error| {
        if matches!(error, SqlitexError::Cancelled) {
            cancelled()
        } else {
            storage_error()
        }
    })
}

fn lock(
    root: &Root,
    name: &str,
    cancel: &CancellationToken,
) -> Result<(LockFile, noko_fsafe::Identity), XError> {
    let started = Instant::now();
    let (file, info) = loop {
        check_cancel(cancel)?;
        match root.open_lock_file(name, 0o600) {
            Ok(opened) => break opened,
            Err(error) if not_found(&error) && started.elapsed() < Duration::from_secs(2) => {
                thread::sleep(Duration::from_millis(5))
            }
            Err(_) => return Err(path_error()),
        }
    };
    noko_fsafe::check_owner_policy(&info, &PRIVATE_FILE, current_euid())
        .map_err(|_| path_error())?;
    let lock = LockFile::from_file(file);
    loop {
        check_cancel(cancel)?;
        if lock
            .try_lock(LockMode::Exclusive)
            .map_err(|_| storage_error())?
        {
            break;
        }
        if started.elapsed() >= Duration::from_secs(2) {
            return Err(storage_error());
        }
        thread::sleep(Duration::from_millis(5));
    }
    if check_leaf(root, name)?.map(|stat| stat.info.identity) != Some(info.identity) {
        return Err(path_error());
    }
    Ok((lock, info.identity))
}

fn configured<'a>(context: &DigestStateContext<'a>, key: &str) -> Result<Option<&'a str>, XError> {
    if let Some(value) = text(context.config, key)? {
        return Ok(Some(value));
    }
    text(context.workflow_input, key)
}

fn text<'a>(value: &'a Value, key: &str) -> Result<Option<&'a str>, XError> {
    match value.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::String(value)) => Ok((!value.is_empty()).then_some(value)),
        _ => Err(validation("Invalid digest state option")),
    }
}

fn env_option<'a>(env: &'a EnvMap, suffix: &str) -> Option<&'a str> {
    ["NOKO_X_DIGEST_", "RIELA_X_DIGEST_"]
        .into_iter()
        .find_map(|prefix| {
            env.get(&format!("{prefix}{suffix}"))
                .map(|value| value.trim())
                .filter(|value| !value.is_empty())
        })
}

fn positive_env(env: &EnvMap, suffix: &str, fallback: u64) -> Result<u64, XError> {
    match env_option(env, suffix) {
        Some(value) => value
            .parse::<u64>()
            .ok()
            .filter(|value| *value > 0)
            .ok_or_else(|| validation("Invalid positive digest option")),
        None => Ok(fallback),
    }
}

fn valid_store_id(value: &str) -> bool {
    let mut bytes = value.bytes();
    value.len() <= 128
        && bytes
            .next()
            .is_some_and(|byte| byte.is_ascii_alphanumeric())
        && bytes.all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'.' | b'-' | b'_'))
}

fn valid_label(value: &str, limit: usize) -> bool {
    (1..=limit).contains(&value.len())
        && value.trim() == value
        && !value.chars().any(char::is_control)
}

fn post_id(value: &str) -> bool {
    (1..=32).contains(&value.len()) && value.bytes().all(|byte| byte.is_ascii_digit())
}

fn iso(value: InstantUtc) -> String {
    value.to_rfc3339_opts(SecondsFormat::Secs, true)
}

fn not_found(error: &FsafeError) -> bool {
    matches!(error, FsafeError::Io { source, .. } if source.kind() == io::ErrorKind::NotFound)
}

fn check_cancel(cancel: &CancellationToken) -> Result<(), XError> {
    if cancel.is_cancelled() {
        Err(cancelled())
    } else {
        Ok(())
    }
}

fn validation(message: &'static str) -> XError {
    XError::new(XErrorCode::ValidationError, message)
}

fn path_error() -> XError {
    XError::new(
        XErrorCode::PermissionDenied,
        "Digest state requires an authorized private path",
    )
}

fn storage_error() -> XError {
    XError::new(
        XErrorCode::InternalError,
        "Digest state storage is unavailable",
    )
}

fn cancelled() -> XError {
    XError::new(
        XErrorCode::NetworkFailure,
        "Digest state operation cancelled",
    )
}

#[cfg(test)]
#[path = "state/tests.rs"]
mod tests;
