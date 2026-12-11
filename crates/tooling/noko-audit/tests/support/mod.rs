use noko_audit::{
    AuditReport, EvidenceInputs, GateEvidence, Ledgers, PinnedTrees, audit_with_evidence,
    ledger::load_ledgers,
};
use std::{
    collections::BTreeMap,
    ffi::OsString,
    fs,
    path::{Path, PathBuf},
    process::Command,
};
use tempfile::TempDir;

pub struct Fixture {
    pub dir: TempDir,
    pub trees: PinnedTrees,
    pub path: OsString,
    hashes: BTreeMap<PathBuf, Vec<u8>>,
}

fn files(root: &Path) -> Vec<PathBuf> {
    let mut paths = vec![
        root.join("traceability.toml"),
        root.join("defects.toml"),
        root.join("gaps.toml"),
        root.join("drift.toml"),
    ];
    paths.extend(
        fs::read_dir(root.join("traceability"))
            .expect("fragments")
            .map(|entry| entry.expect("entry").path()),
    );
    paths.sort();
    paths
}
fn hash(path: &Path) -> Vec<u8> {
    let output = Command::new("shasum")
        .arg("-a")
        .arg("256")
        .arg(path)
        .output()
        .expect("shasum");
    assert!(output.status.success());
    output
        .stdout
        .split(|byte| *byte == b' ')
        .next()
        .expect("hash")
        .to_vec()
}
impl Fixture {
    pub fn new() -> Self {
        let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../..");
        let source = root.join("testdata/audit");
        let dir = tempfile::tempdir().expect("tempdir");
        fs::create_dir(dir.path().join("traceability")).expect("fragment directory");
        let mut hashes = BTreeMap::new();
        for file in files(&source) {
            let relative = file.strip_prefix(&source).expect("relative path");
            hashes.insert(file.clone(), hash(&file));
            fs::copy(&file, dir.path().join(relative)).expect("copy ledger");
        }
        let mut trees: PinnedTrees =
            serde_json::from_slice(&fs::read(source.join("trees.json")).expect("tree pins"))
                .expect("parse pins");
        trees
            .resolve_tree_roots(Some(
                &root.join("../vemna").canonicalize().expect("upstream root"),
            ))
            .expect("resolve pins");
        trees.noko = root;
        let fixture = Self {
            dir,
            trees,
            path: std::env::var_os("PATH").unwrap_or_default(),
            hashes,
        };
        fixture.write_evidence();
        fixture
    }
    pub fn ledgers(&self) -> Ledgers {
        load_ledgers(self.dir.path()).expect("load copied ledgers")
    }
    fn write_evidence(&self) {
        let mut suites = serde_json::Map::new();
        for row in self.ledgers().rows {
            for entry in row.test_evidence {
                let (binary, test) = entry.split_once(' ').expect("binary and test");
                let suite = suites
                    .entry(binary.to_owned())
                    .or_insert_with(|| serde_json::json!({"testcases": {}}));
                suite["testcases"]
                    .as_object_mut()
                    .expect("testcases")
                    .insert(test.to_owned(), serde_json::json!({}));
            }
        }
        fs::write(
            self.dir.path().join("list.json"),
            serde_json::to_vec(&serde_json::json!({"rust-suites": suites})).expect("JSON"),
        )
        .expect("list");
        fs::write(self.dir.path().join("matrix.toml"), "[[area]]\nname = 'test'\n[[area.gate]]\nid = 'formal-verify'\ncommand = 'synthetic gate'\nevidence = ['formal.log']\nrequired = true\n[[area.gate]]\nid = 'archtest'\ncommand = 'synthetic gate'\nevidence = ['archtest.log']\nrequired = true\n[[area.gate]]\nid = 'supply-chain'\ncommand = 'synthetic gate'\nevidence = ['supply-chain.log']\nrequired = true\n").expect("matrix");
        fs::write(self.dir.path().join("decisions.md"), "").expect("decisions");
        for gate in ["formal", "archtest", "supply-chain"] {
            fs::write(
                self.dir.path().join(format!("{gate}.log")),
                "synthetic gate\nREVISION=abc\nEXIT_STATUS=0\n",
            )
            .expect("gate");
        }
    }
    pub fn report(&self) -> AuditReport {
        audit_with_evidence(
            &self.trees,
            &self.ledgers(),
            &GateEvidence {
                formal_clean: true,
                archtest_clean: true,
                supply_chain_clean: true,
            },
            &self.path,
            &EvidenceInputs {
                nextest_list: self.dir.path().join("list.json"),
            },
        )
        .expect("audit")
    }
    pub fn edit(&self, relative: &str, key: &str, edit: impl FnOnce(&mut Vec<toml::Value>)) {
        let path = self.dir.path().join(relative);
        let mut value: toml::Value =
            toml::from_str(&fs::read_to_string(&path).expect("read copy")).expect("parse copy");
        edit(value[key].as_array_mut().expect("rows"));
        fs::write(path, toml::to_string(&value).expect("serialize copy")).expect("write copy");
    }
    pub fn fragment(&self, id: &str) -> String {
        files(self.dir.path())
            .into_iter()
            .filter(|p| p.parent().is_some_and(|p| p.ends_with("traceability")))
            .find(|p| {
                let v: toml::Value = toml::from_str(&fs::read_to_string(p).expect("read fragment"))
                    .expect("fragment");
                v.get("row")
                    .and_then(toml::Value::as_array)
                    .is_some_and(|rows| rows.iter().any(|row| row["id"].as_str() == Some(id)))
            })
            .expect("row fragment")
            .strip_prefix(self.dir.path())
            .expect("relative")
            .to_string_lossy()
            .into_owned()
    }
    pub fn cli_report(&self) -> serde_json::Value {
        let trees = self.dir.path().join("trees.json");
        fs::write(&trees, serde_json::to_vec(&self.trees).expect("trees")).expect("write pins");
        let report = self.dir.path().join("report.json");
        let mut command = Command::new(env!("CARGO_BIN_EXE_noko-audit"));
        command
            .env("HOME", self.dir.path())
            .env("NOKO_STATE_DIR", self.dir.path().join("state"))
            .arg("check")
            .arg("--trees")
            .arg(trees)
            .arg("--ledgers")
            .arg(self.dir.path())
            .arg("--search-path")
            .arg(&self.path)
            .arg("--nextest-list")
            .arg(self.dir.path().join("list.json"))
            .arg("--report")
            .arg(&report);
        command
            .arg("--matrix")
            .arg(self.dir.path().join("matrix.toml"))
            .arg("--root")
            .arg(self.dir.path())
            .arg("--head")
            .arg("abc")
            .arg("--decisions")
            .arg(self.dir.path().join("decisions.md"));
        let output = command.output().expect("run audit");
        assert_eq!(
            output.status.code(),
            Some(1),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        serde_json::from_slice(&fs::read(report).expect("report")).expect("report JSON")
    }
}
impl Drop for Fixture {
    fn drop(&mut self) {
        // A second panic while unwinding would abort and hide the original failure.
        if std::thread::panicking() {
            return;
        }
        let current: BTreeMap<_, _> = self
            .hashes
            .keys()
            .map(|path| (path.clone(), hash(path)))
            .collect();
        assert_eq!(self.hashes, current, "authoritative ledgers changed");
    }
}
