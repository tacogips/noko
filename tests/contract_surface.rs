#[path = "contract_surface/cli.rs"]
mod cli;
#[path = "contract_surface/manifests.rs"]
mod manifests;
#[path = "contract_surface/routes.rs"]
mod routes;

use std::path::PathBuf;

fn compare_contract(name: &str, actual: &str) {
    let path = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("testdata/contracts")
        .join(name);
    if std::env::var_os("NOKO_BLESS_CONTRACTS").as_deref() == Some(std::ffi::OsStr::new("1")) {
        std::fs::create_dir_all(path.parent().expect("contract directory"))
            .expect("create contracts");
        std::fs::write(&path, actual).expect("write contract");
        return;
    }
    let expected = std::fs::read_to_string(&path).expect("read committed contract");
    if expected != actual {
        let temp = tempfile::tempdir().expect("diff directory");
        let before = temp.path().join("expected");
        let after = temp.path().join("actual");
        std::fs::write(&before, expected).expect("expected diff");
        std::fs::write(&after, actual).expect("actual diff");
        let output = std::process::Command::new("diff")
            .args(["-u", "--label", name, "--label", "live"])
            .arg(before)
            .arg(after)
            .output()
            .expect("run diff");
        panic!(
            "contract mismatch:\n{}",
            String::from_utf8_lossy(&output.stdout)
        );
    }
}
