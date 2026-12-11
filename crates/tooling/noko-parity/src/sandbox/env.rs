use super::IsolatedHome;
use std::{net::SocketAddr, process::Command};

/// Remove inherited environment and set only isolated paths and loopback proxies.
pub fn configure(command: &mut Command, home: &IsolatedHome, proxy: SocketAddr) {
    command.env_clear();
    let path = format!("{}:/usr/bin:/bin", home.path("bin").display());
    let proxy = format!("http://{proxy}");
    command.current_dir(home.path("project"));
    command
        .env("HOME", home.path("home"))
        .env("TMPDIR", home.path("tmp"))
        .env("XDG_CONFIG_HOME", home.path("home/.config"))
        .env("XDG_CACHE_HOME", home.path("home/.cache"))
        .env("XDG_DATA_HOME", home.path("home/.local/share"))
        .env("XDG_STATE_HOME", home.path("home/.local/state"))
        .env("PATH", path)
        .env("TZ", "UTC")
        .env("LANG", "C.UTF-8")
        .env("NO_COLOR", "1")
        .env("RIELA_SESSION_STORE", home.path("home/riela-sessions"))
        .env("RIELA_MEMORY_ROOT", home.path("home/riela-memory"))
        .env("RIELA_ADDON_STATE_DIR", home.path("home/riela-addons"))
        .env("RIELA_ARTIFACT_DIR", home.path("home/riela-artifacts"))
        .env("NOKO_STATE_DIR", home.path("home/noko-state"))
        .env("NOKO_PARITY_MOCK_TRACE", home.path("logs/mock.jsonl"))
        .env("NOKO_PARITY_EXEC_LOG", home.path("logs/exec.jsonl"));
    for key in [
        "HTTP_PROXY",
        "HTTPS_PROXY",
        "ALL_PROXY",
        "http_proxy",
        "https_proxy",
        "all_proxy",
    ] {
        command.env(key, &proxy);
    }
    command
        .env("NO_PROXY", "localhost,127.0.0.1,::1")
        .env("no_proxy", "localhost,127.0.0.1,::1");
}
