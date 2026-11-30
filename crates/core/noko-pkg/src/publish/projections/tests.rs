use super::*;
use noko_fsafe::{FaultHooks, FaultPoint, FsafeError, Root};
use std::{
    fs,
    os::unix::fs::MetadataExt,
    path::PathBuf,
    sync::{
        Arc, Mutex,
        atomic::{AtomicUsize, Ordering},
    },
};

struct SubstituteDuringStages {
    root: PathBuf,
    stages: AtomicUsize,
    substitute_during_rollback: bool,
    sentinels: Mutex<Vec<(PathBuf, u64)>>,
}

impl FaultHooks for SubstituteDuringStages {
    fn at(&self, point: FaultPoint, relative: &str) -> Result<(), FsafeError> {
        if point != FaultPoint::AfterTempWrite || !relative.starts_with(".noko-publish-file-stage-")
        {
            return Ok(());
        }
        let path = match self.stages.fetch_add(1, Ordering::Relaxed) {
            1 => {
                assert_eq!(
                    fs::read(self.root.join("a/fixture.json")).unwrap(),
                    b"first publication"
                );
                self.root.join("b/fixture.json")
            }
            2 if self.substitute_during_rollback => {
                let path = self.root.join("a/fixture.json");
                fs::rename(&path, self.root.join("owned-first")).unwrap();
                path
            }
            _ => return Ok(()),
        };
        fs::write(&path, b"independent").unwrap();
        self.sentinels
            .lock()
            .unwrap()
            .push((path.clone(), fs::metadata(&path).unwrap().ino()));
        Ok(())
    }
}

#[test]
fn initial_projection_conflict_preserves_its_inode_and_rolls_back_owned_new_file() {
    assert_rollback_preserves_substitutions(false, false);
}

#[test]
fn projection_replacement_during_rollback_retains_the_foreign_inode() {
    assert_rollback_preserves_substitutions(true, true);
}

#[test]
fn projection_rollback_restores_admitted_existing_bytes() {
    assert_rollback_preserves_substitutions(true, false);
}

fn assert_rollback_preserves_substitutions(
    first_was_present: bool,
    substitute_during_rollback: bool,
) {
    let temporary = tempfile::tempdir().unwrap();
    let path = temporary.path().canonicalize().unwrap();
    fs::create_dir(path.join("a")).unwrap();
    fs::create_dir(path.join("b")).unwrap();
    let first = path.join("a/fixture.json");
    if first_was_present {
        fs::write(&first, b"before").unwrap();
    }
    let hook = Arc::new(SubstituteDuringStages {
        root: path.clone(),
        stages: AtomicUsize::new(0),
        substitute_during_rollback,
        sentinels: Mutex::new(Vec::new()),
    });
    let root = Root::open(&path, true, Some(hook.clone())).unwrap();
    let first_stat = first_was_present.then(|| root.stat_at("a/fixture.json").unwrap());
    let preimages = [
        (
            "a/fixture.json".to_owned(),
            first_stat,
            first_stat.map(|stat| (b"before".to_vec(), stat.info.mode & 0o777)),
        ),
        ("b/fixture.json".to_owned(), None, None),
    ];
    let files = BTreeMap::from([
        ("a/fixture.json".to_owned(), b"first publication".to_vec()),
        ("b/fixture.json".to_owned(), b"second publication".to_vec()),
    ]);
    let failure = write(&root, &files, &preimages, first_was_present)
        .err()
        .expect("the independent second projection blocks publication");
    if substitute_during_rollback {
        assert!(matches!(
            failure,
            WriteFailure::Uncertain {
                rollback: Some(_),
                ..
            }
        ));
    } else {
        assert!(matches!(
            failure,
            WriteFailure::Restored(PublishError::Filesystem(FsafeError::IdentityChanged))
        ));
    }
    let sentinels = hook.sentinels.lock().unwrap();
    assert_eq!(sentinels.len(), 1 + usize::from(substitute_during_rollback));
    for (path, inode) in sentinels.iter() {
        assert_eq!(fs::metadata(path).unwrap().ino(), *inode);
        assert_eq!(fs::read(path).unwrap(), b"independent");
    }
    if substitute_during_rollback {
        assert_eq!(
            fs::read(path.join("owned-first")).unwrap(),
            b"first publication"
        );
    } else if first_was_present {
        assert_eq!(fs::read(&first).unwrap(), b"before");
    } else {
        assert!(!first.exists());
    }
}
