use std::{env, path::PathBuf, process::Command};

fn main() {
    println!("cargo:rerun-if-changed=native/apple_xpc.c");
    if env::var("CARGO_CFG_TARGET_OS").as_deref() != Ok("macos") {
        return;
    }
    let output =
        PathBuf::from(env::var_os("OUT_DIR").expect("OUT_DIR is set")).join("noko-apple-xpc");
    let status = Command::new("/usr/bin/clang")
        .args([
            "-fblocks",
            "-Wall",
            "-Wextra",
            "-Werror",
            "native/apple_xpc.c",
            "-o",
        ])
        .arg(output)
        .env_clear()
        .env("PATH", "/usr/bin:/bin")
        .status()
        .expect("macOS SDK compiler must be available at build time");
    assert!(status.success(), "compiling the macOS XPC helper failed");
}
