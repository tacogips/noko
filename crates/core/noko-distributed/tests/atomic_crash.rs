use std::{process::Command, sync::Arc};

use noko_distributed::store::SnapshotStore;
use noko_fsafe::{FaultHooks, FaultPoint, FsafeError, Root};

struct CrashAt(FaultPoint);

impl FaultHooks for CrashAt {
    fn at(&self, point: FaultPoint, _: &str) -> Result<(), FsafeError> {
        if point == self.0 {
            std::process::exit(73);
        }
        Ok(())
    }
}

#[test]
fn atomic_crash_child() {
    let Ok(dir) = std::env::var("NOKO_ATOMIC_CRASH_DIR") else {
        return;
    };
    let point = match std::env::var("NOKO_ATOMIC_CRASH_POINT").unwrap().as_str() {
        "temp" => FaultPoint::AfterTempWrite,
        "rename" => FaultPoint::AfterRename,
        _ => panic!("unknown crash point"),
    };
    let root = Root::open(
        std::path::Path::new(&dir),
        true,
        Some(Arc::new(CrashAt(point))),
    )
    .unwrap();
    root.write_atomic("snapshot.json", b"2", 0o600).unwrap();
    panic!("fault hook did not terminate the child");
}

#[test]
fn process_crashes_preserve_a_readable_atomic_snapshot() {
    for (point, expected) in [("temp", 1_u64), ("rename", 2_u64)] {
        let temp = tempfile::tempdir().unwrap();
        let dir = temp.path().canonicalize().unwrap();
        let path = dir.join("snapshot.json");
        let store = SnapshotStore::open(&path).unwrap();
        store.save(&1_u64).unwrap();
        let output = Command::new(std::env::current_exe().unwrap())
            .args(["--exact", "atomic_crash_child"])
            .env("NOKO_ATOMIC_CRASH_DIR", &dir)
            .env("NOKO_ATOMIC_CRASH_POINT", point)
            .output()
            .unwrap();
        assert_eq!(output.status.code(), Some(73));
        let reopened = SnapshotStore::open(&path).unwrap();
        assert_eq!(reopened.load::<u64>().unwrap(), expected);
        reopened.save(&3_u64).unwrap();
        assert_eq!(reopened.load::<u64>().unwrap(), 3);
    }
}
