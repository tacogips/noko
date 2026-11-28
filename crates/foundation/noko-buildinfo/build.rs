use std::{env, fs, path::Path, process::Command};

fn main() {
    println!("cargo:rerun-if-changed=../../../VERSION");
    let version = fs::read_to_string("../../../VERSION").expect("read root VERSION");
    println!("cargo:rustc-env=NOKO_BUILD_VERSION={}", version.trim());
    println!(
        "cargo:rustc-env=NOKO_BUILD_TARGET={}",
        env::var("TARGET").expect("Cargo provides TARGET")
    );
    let git = Path::new("../../../.git");
    let commit = if git.exists() {
        println!("cargo:rerun-if-changed=../../../.git/HEAD");
        Command::new("git")
            .args(["rev-parse", "--short=12", "HEAD"])
            .output()
            .ok()
            .filter(|output| output.status.success())
            .and_then(|output| String::from_utf8(output.stdout).ok())
            .map(|value| value.trim().to_owned())
            .unwrap_or_default()
    } else {
        String::new()
    };
    println!("cargo:rustc-env=NOKO_BUILD_GIT_COMMIT={commit}");
}
