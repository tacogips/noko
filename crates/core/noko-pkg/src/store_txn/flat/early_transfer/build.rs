//! Bounded durable ownership for the initial checkpoint construction.
use super::*;

const WITNESS_PREFIX: &str = ".noko-flat-build-witness-";
const TEMP_PREFIX: &str = ".noko-flat-witness-temp-";
const WITNESS_FILE: &str = "witness.json";
const MAX_WITNESS: u64 = 4096;

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Witness {
    transaction: String,
    store: ArtifactBinding,
    flock: ArtifactBinding,
    container: Scratch,
}

fn witness_name(id: Uuid) -> String {
    format!("{WITNESS_PREFIX}{}", id.simple())
}

fn read_witness(root: &Root, name: &str) -> Result<(StatInfo, Vec<u8>, Witness), TransactionError> {
    let stat = root.stat_at(name)?;
    check_private(stat, FileKind::Regular)?;
    if stat.info.size > MAX_WITNESS {
        return Err(unsafe_entry());
    }
    let mut file = CheckedFile::open(root, name, stat)?;
    let mut bytes = Vec::new();
    (&mut file.file)
        .take(MAX_WITNESS + 1)
        .read_to_end(&mut bytes)?;
    file.verify(root, name)?;
    if bytes.len() as u64 != stat.info.size {
        return Err(unsafe_entry());
    }
    let witness = serde_json::from_slice(&bytes).map_err(|_| unsafe_entry())?;
    Ok((stat, bytes, witness))
}

pub(super) fn create(
    guard: &StoreGuard,
    id: Uuid,
    build: &Container,
) -> Result<(), TransactionError> {
    guard.require_current_lock()?;
    build.require_identity()?;
    let packages = guard.root();
    let source = build
        .path()
        .file_name()
        .and_then(|n| n.to_str())
        .ok_or_else(unsafe_entry)?;
    let prefix = format!(".noko-flat-checkpoint-build-{id}-");
    if !simple_uuid_suffix(source, &prefix)
        || optional_exact(packages, &witness_name(id))?.is_some()
    {
        return Err(unsafe_entry());
    }
    let witness = Witness {
        transaction: id.to_string(),
        store: packages.identity().into(),
        flock: guard.lock_identity().into(),
        container: Scratch {
            name: source.to_owned(),
            identity: build.root().identity().into(),
        },
    };
    let bytes = serde_json::to_vec(&witness).map_err(|_| unsafe_entry())?;
    if bytes.len() as u64 > MAX_WITNESS {
        return Err(unsafe_entry());
    }
    let temp = Container::create(&packages.stable_path()?, TEMP_PREFIX)?;
    temp.root().write_atomic(WITNESS_FILE, &bytes, 0o600)?;
    temp.root().sync_dir(SyncMode::FullBarrier)?;
    guard.require_current_lock()?;
    build.require_identity()?;
    temp.require_identity()?;
    let temp_name = temp
        .path()
        .file_name()
        .and_then(|n| n.to_str())
        .ok_or_else(unsafe_entry)?;
    let (stat, captured, _) = read_witness(temp.root(), WITNESS_FILE)?;
    if captured != bytes {
        return Err(unsafe_entry());
    }
    packages.rename_exclusive(&format!("{temp_name}/{WITNESS_FILE}"), &witness_name(id))?;
    temp.root().sync_dir(SyncMode::FullBarrier)?;
    packages.sync_dir(SyncMode::FullBarrier)?;
    let (published, captured, _) = read_witness(packages, &witness_name(id))?;
    if published != stat || captured != bytes {
        return Err(unsafe_entry());
    }
    temp.require_identity()?;
    temp.destroy()?;
    packages.sync_dir(SyncMode::FullBarrier)?;
    Ok(())
}

/// Reclaim only a container explicitly identified by a valid witness.
pub(super) fn recover(guard: &StoreGuard) -> Result<(), TransactionError> {
    guard.require_exclusive()?;
    guard.require_current_lock()?;
    let packages = guard.root();
    let mut names = Vec::new();
    for name in packages.names_at("")? {
        if !simple_uuid_suffix(&name, WITNESS_PREFIX) {
            continue;
        }
        let stat = packages.stat_at(&name)?;
        if stat.info.kind == FileKind::Directory {
            check_private(stat, FileKind::Directory)?;
            let root = packages.open_dir(&name)?;
            if root.stat_at("")? == stat && root.names_at("")?.is_empty() {
                continue;
            }
            if root.stat_at("")? != stat || root.names_at("")? != [WITNESS_FILE] {
                return Err(unsafe_entry());
            }
        }
        names.push(name);
    }
    if names.len() > 1 {
        return Err(unsafe_entry());
    }
    let Some(name) = names.first() else {
        return Ok(());
    };
    let stat = packages.stat_at(name)?;
    let legacy = if stat.info.kind == FileKind::Directory {
        Some(packages.open_dir(name)?)
    } else {
        None
    };
    let witness_root = legacy.as_ref().unwrap_or(packages);
    let leaf = if legacy.is_some() { WITNESS_FILE } else { name };
    let (witness_stat, bytes, witness) = read_witness(witness_root, leaf)?;
    let id = canonical_id(&witness.transaction)?;
    let prefix = format!(".noko-flat-checkpoint-build-{id}-");
    if *name != witness_name(id)
        || witness.store != packages.identity().into()
        || witness.flock != guard.lock_identity().into()
        || !simple_uuid_suffix(&witness.container.name, &prefix)
    {
        return Err(unsafe_entry());
    }
    let source = optional_exact(packages, &witness.container.name)?;
    let published = optional_exact(packages, &name_for(id))?;
    if source.is_some() && published.is_some() {
        return Err(unsafe_entry());
    }
    for entry in [source, published].into_iter().flatten() {
        check_private(entry, FileKind::Directory)?;
        check_owned(entry, witness.container.identity, FileKind::Directory)?;
    }
    guard.require_current_lock()?;
    if read_witness(witness_root, leaf)?.0 != witness_stat
        || read_witness(witness_root, leaf)?.1 != bytes
    {
        return Err(unsafe_entry());
    }
    if source.is_some() {
        let container = Container::open(
            &packages.stable_path()?.join(&witness.container.name),
            &prefix,
        )?;
        if ArtifactBinding::from(container.root().identity()) != witness.container.identity {
            return Err(unsafe_entry());
        }
        container.destroy()?;
        packages.sync_dir(SyncMode::FullBarrier)?;
    }
    guard.require_current_lock()?;
    if read_witness(witness_root, leaf)?.0 != witness_stat
        || read_witness(witness_root, leaf)?.1 != bytes
    {
        return Err(unsafe_entry());
    }
    if let Some(root) = &legacy
        && (packages.stat_at(name)? != stat || root.stat_at("")? != stat)
    {
        return Err(unsafe_entry());
    }
    #[cfg(test)]
    if packages.stat_at(".noko-test-witness-before-unlink").is_ok() {
        std::process::exit(75);
    }
    witness_root.unlink_at(leaf)?;
    witness_root.sync_dir(SyncMode::FullBarrier)?;
    #[cfg(test)]
    if packages.stat_at(".noko-test-witness-after-unlink").is_ok() {
        std::process::exit(76);
    }
    packages.sync_dir(SyncMode::FullBarrier)?;
    Ok(())
}

#[cfg(all(test, unix))]
#[path = "build_tests.rs"]
mod preparation_tests;
