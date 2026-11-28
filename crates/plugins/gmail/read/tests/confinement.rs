#![forbid(unsafe_code)]

use std::path::PathBuf;
use std::sync::{
    Arc,
    atomic::{AtomicBool, Ordering},
};

use noko_fsafe::{FaultHooks, FaultPoint, FsafeError, Root};
use noko_plugin_gmail_read::digest::{AttachmentRoot, DisabledPdfOcrClient};

#[test]
fn oversized_text_is_not_previewed() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().canonicalize().unwrap();
    let file = path.join("large.txt");
    std::fs::write(&file, vec![b'x'; 15_000_001]).unwrap();
    let item = AttachmentRoot::open(&path)
        .unwrap()
        .inspect(
            Some(&file),
            "large.txt",
            "text/plain",
            &DisabledPdfOcrClient,
        )
        .unwrap();
    assert_eq!(item.status, "skipped_too_large");
    assert_eq!(item.content_category, "text_attachment");
    assert!(item.summary.is_none());
}

#[cfg(unix)]
#[test]
fn text_symlink_to_outside_is_denied() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let outside = tempfile::NamedTempFile::new().unwrap();
    let link = root.join("linked.txt");
    std::os::unix::fs::symlink(outside.path(), &link).unwrap();
    assert!(
        AttachmentRoot::open(&root)
            .unwrap()
            .inspect(
                Some(&link),
                "linked.txt",
                "text/plain",
                &DisabledPdfOcrClient
            )
            .is_err()
    );
}

struct ReplaceParent {
    original: PathBuf,
    moved: PathBuf,
    once: AtomicBool,
}
impl FaultHooks for ReplaceParent {
    fn at(&self, point: FaultPoint, _: &str) -> Result<(), FsafeError> {
        if point == FaultPoint::BeforeLeafOpen && !self.once.swap(true, Ordering::SeqCst) {
            std::fs::rename(&self.original, &self.moved).unwrap();
            std::fs::create_dir(&self.original).unwrap();
            std::fs::write(self.original.join("a.txt"), b"replacement").unwrap();
        }
        Ok(())
    }
}

#[test]
fn shipped_root_reads_from_pinned_parent_after_replacement() {
    let temp = tempfile::tempdir().unwrap();
    let temp_root = temp.path().canonicalize().unwrap();
    let parent = temp_root.join("parent");
    std::fs::create_dir(&parent).unwrap();
    std::fs::write(parent.join("a.txt"), b"original").unwrap();
    let hooks = Arc::new(ReplaceParent {
        original: parent.clone(),
        moved: temp_root.join("moved"),
        once: AtomicBool::new(false),
    });
    let root = Root::open(&parent, true, Some(hooks)).unwrap();
    assert_eq!(root.read_file("a.txt", 100).unwrap(), b"original");
}

struct GrowFile {
    file: PathBuf,
    once: AtomicBool,
}
impl FaultHooks for GrowFile {
    fn at(&self, point: FaultPoint, _: &str) -> Result<(), FsafeError> {
        if point == FaultPoint::BeforeLeafOpen && !self.once.swap(true, Ordering::SeqCst) {
            use std::io::Write;
            std::fs::OpenOptions::new()
                .append(true)
                .open(&self.file)
                .unwrap()
                .write_all(b"x")
                .unwrap();
        }
        Ok(())
    }
}

#[test]
fn shipped_root_rejects_growth_before_leaf_open() {
    let temp = tempfile::tempdir().unwrap();
    let temp_root = temp.path().canonicalize().unwrap();
    let file = temp_root.join("a.txt");
    std::fs::write(&file, vec![b'x'; 15_000_000]).unwrap();
    let hooks = Arc::new(GrowFile {
        file,
        once: AtomicBool::new(false),
    });
    let root = Root::open(&temp_root, true, Some(hooks)).unwrap();
    assert!(matches!(
        root.read_file("a.txt", 15_000_000),
        Err(FsafeError::TooLarge)
    ));
}
