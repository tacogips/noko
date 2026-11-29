use noko_plugin_anydoc_core::{AnydocRaceHooks, Engine, ErrorKind, Format, SafeRootReader};
use std::{cell::Cell, fs, io::Write, os::unix::fs::symlink, path::PathBuf};

struct Spy {
    calls: Cell<usize>,
    bytes: std::cell::RefCell<Vec<u8>>,
}
impl Engine for Spy {
    fn convert(&self, input: &[u8], _: Format) -> Result<String, ErrorKind> {
        self.calls.set(self.calls.get() + 1);
        self.bytes.replace(input.to_vec());
        Ok(String::new())
    }
}
impl Spy {
    fn new() -> Self {
        Self {
            calls: Cell::new(0),
            bytes: Default::default(),
        }
    }
}

fn run(
    reader: &SafeRootReader,
    rel: &str,
    cap: u64,
    hooks: &dyn AnydocRaceHooks,
    spy: &Spy,
) -> Result<String, ErrorKind> {
    let bytes = reader.read_bounded(rel, cap, hooks)?;
    spy.convert(&bytes, Format::Csv)
}

struct Hook {
    point: &'static str,
    name: String,
    victim: PathBuf,
    target: PathBuf,
    fired: Cell<bool>,
}
impl Hook {
    fn replace(&self, point: &str, name: &str) {
        if self.point != point || self.name != name {
            return;
        }
        self.fired.set(true);
        if self.victim.is_dir() {
            fs::rename(&self.victim, self.victim.with_extension("saved")).unwrap();
        } else {
            fs::remove_file(&self.victim).unwrap();
        }
        if point == "fifo" {
            assert!(
                std::process::Command::new("/usr/bin/mkfifo")
                    .arg(&self.victim)
                    .status()
                    .unwrap()
                    .success()
            );
        } else {
            symlink(&self.target, &self.victim).unwrap();
        }
    }
}
impl AnydocRaceHooks for Hook {
    fn before_root_ancestor_open(&self, component: &str) {
        self.replace("root", component);
    }
    fn before_intermediate_dir_open(&self, component: &str) {
        self.replace("dir", component);
    }
    fn before_leaf_open(&self, rel: &str) {
        self.replace("leaf", rel);
        self.replace("fifo", rel);
    }
    fn after_leaf_stat_before_read(&self, rel: &str, stat_size: u64) {
        if self.point == "growth" && self.name == rel {
            assert!(stat_size <= 4);
            self.fired.set(true);
            fs::OpenOptions::new()
                .append(true)
                .open(&self.victim)
                .unwrap()
                .write_all(b"12345")
                .unwrap();
        }
    }
}
fn fixture() -> (tempfile::TempDir, PathBuf) {
    let temp = tempfile::tempdir().unwrap();
    let base = fs::canonicalize(temp.path()).unwrap();
    (temp, base)
}
fn hook(point: &'static str, name: &str, victim: PathBuf, target: PathBuf) -> Hook {
    Hook {
        point,
        name: name.into(),
        victim,
        target,
        fired: Cell::new(false),
    }
}

#[test]
fn normal_read_passes_exact_bytes_once() {
    let (_temp, base) = fixture();
    fs::write(base.join("doc"), b"hello").unwrap();
    let reader = SafeRootReader::open_root(&base, &()).unwrap();
    let spy = Spy::new();
    assert!(run(&reader, "doc", 5, &(), &spy).is_ok());
    assert_eq!(spy.calls.get(), 1);
    assert_eq!(&*spy.bytes.borrow(), b"hello");
}

#[test]
fn root_ancestor_swap_rejected_before_conversion() {
    let (_temp, base) = fixture();
    let root = base.join("victim");
    let outside = base.join("outside");
    fs::create_dir(&root).unwrap();
    fs::create_dir(&outside).unwrap();
    let hook = hook("root", "victim", root.clone(), outside);
    let spy = Spy::new();
    let result = SafeRootReader::open_root(&root, &hook)
        .and_then(|reader| run(&reader, "doc", 4, &(), &spy));
    assert_eq!(result, Err(ErrorKind::PolicyBlocked));
    assert!(hook.fired.get());
    assert_eq!(spy.calls.get(), 0);
}

#[test]
fn intermediate_swap_rejected_before_conversion() {
    let (_temp, base) = fixture();
    fs::create_dir(base.join("sub")).unwrap();
    fs::create_dir(base.join("outside")).unwrap();
    let reader = SafeRootReader::open_root(&base, &()).unwrap();
    let hook = hook("dir", "sub", base.join("sub"), base.join("outside"));
    let spy = Spy::new();
    assert_eq!(
        run(&reader, "sub/doc", 4, &hook, &spy),
        Err(ErrorKind::PolicyBlocked)
    );
    assert!(hook.fired.get());
    assert_eq!(spy.calls.get(), 0);
}

#[test]
fn leaf_symlink_and_fifo_rejected_before_conversion() {
    for point in ["leaf", "fifo"] {
        let (_temp, base) = fixture();
        fs::write(base.join("doc"), b"a").unwrap();
        fs::write(base.join("outside"), b"a").unwrap();
        let reader = SafeRootReader::open_root(&base, &()).unwrap();
        let hook = hook(point, "doc", base.join("doc"), base.join("outside"));
        let spy = Spy::new();
        assert_eq!(
            run(&reader, "doc", 4, &hook, &spy),
            Err(ErrorKind::PolicyBlocked)
        );
        assert!(hook.fired.get());
        assert_eq!(spy.calls.get(), 0);
    }
}

#[test]
fn post_stat_growth_rejected_before_conversion() {
    let (_temp, base) = fixture();
    fs::write(base.join("doc"), b"a").unwrap();
    let reader = SafeRootReader::open_root(&base, &()).unwrap();
    let hook = hook("growth", "doc", base.join("doc"), base.clone());
    let spy = Spy::new();
    assert_eq!(
        run(&reader, "doc", 4, &hook, &spy),
        Err(ErrorKind::ResourceLimit)
    );
    assert!(hook.fired.get());
    assert_eq!(spy.calls.get(), 0);
}
