//! Exercises the real CLI with a synthetic Mach-O Apple Container executable.
#![cfg(target_os = "macos")]

use super::*;
use std::os::unix::fs::PermissionsExt;

#[test]
fn run_apple_admitted_fake_cli_reaches_container_launch() {
    let h = Harness::new();
    let libexec = h.root.join("libexec");
    fs::create_dir(&libexec).unwrap();
    fs::create_dir(libexec.join("container-plugins")).unwrap();
    let source = h.root.join("fake-container.c");
    fs::write(&source, r#"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
int main(int argc, char **argv) {
    const char *root = getenv("CONTAINER_INSTALL_ROOT");
    if (!root || argc < 2) return 1;
    char path[4096];
    snprintf(path, sizeof(path), "%s/calls", root);
    FILE *f = fopen(path, "a");
    if (!f) return 1;
    for (int i = 1; i < argc; i++) fprintf(f, "%s%s", i == 1 ? "" : " ", argv[i]);
    fputc('\n', f); fclose(f);
    if (!strcmp(argv[1], "--version")) puts("container CLI version 9.9.9 (build: release, commit: x)");
    else if (!strcmp(argv[1], "image")) puts("[{\"configuration\":{\"descriptor\":{\"digest\":\"sha256:855e0c338a02dc32335f6b2eef6a48ff5f61a85a47437a4f1311b132913657ca\"}}}]");
    else if (!strcmp(argv[1], "inspect") && argc == 3) printf("[{\"id\":\"%s\"}]\n", argv[2]);
    return 0;
}
"#).unwrap();
    let cli = libexec.join("container");
    let compiler = Command::new("/usr/bin/cc")
        .arg(&source)
        .arg("-o")
        .arg(&cli)
        .output()
        .unwrap();
    assert!(
        compiler.status.success(),
        "{}",
        String::from_utf8_lossy(&compiler.stderr)
    );
    fs::set_permissions(&cli, fs::Permissions::from_mode(0o755)).unwrap();
    let registered = h
        .command()
        .args([
            "sandbox",
            "container",
            "register",
            "apple",
            "--runtime",
            "apple-container",
            "--image",
            "synthetic:local",
            "--runner-path",
        ])
        .arg(&cli)
        .output()
        .unwrap();
    assert!(
        registered.status.success(),
        "{}",
        String::from_utf8_lossy(&registered.stderr)
    );
    let default = h
        .command()
        .args(["sandbox", "container", "default", "apple"])
        .output()
        .unwrap();
    assert!(
        default.status.success(),
        "{}",
        String::from_utf8_lossy(&default.stderr)
    );
    let config = h.root.join(".noko/config.toml");
    fs::write(&config, format!("[sandbox.apple_container]\nenabled = true\ncli_path = {:?}\nallowed_versions = ['9.9.9']\ntrust_admin_group = true\n", cli.to_str().unwrap())).unwrap();
    fs::set_permissions(config, fs::Permissions::from_mode(0o600)).unwrap();
    fs::create_dir_all(h.root.join("workflow")).unwrap();
    fs::write(
        h.root.join("workflow/node.json"),
        r#"{"nodeType":"container","container":{"runtime":"default","command":["/bin/cat"]}}"#,
    )
    .unwrap();
    let output = h.run(r#"{"id":"apple_fixture","nodeRegistry":[{"id":"container","nodeFile":"node.json"}],"steps":[{"id":"container","nodeId":"container"}]}"#);
    assert!(
        output.status.success(),
        "stdout: {}\nstderr: {}\nfake calls: {:?}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr),
        fs::read_to_string(h.root.join("calls"))
    );
    let calls = fs::read_to_string(h.root.join("calls")).unwrap();
    assert!(calls.lines().any(|line| line == "--version"), "{calls}");
    assert!(
        calls
            .lines()
            .any(|line| line.starts_with("image inspect synthetic:local")),
        "{calls}"
    );
    assert!(
        calls
            .lines()
            .any(|line| line.starts_with("run --name ") && line.contains("--entrypoint /bin/cat")),
        "{calls}"
    );
    assert!(
        calls
            .lines()
            .any(|line| line.starts_with("delete --force ")),
        "{calls}"
    );
}
