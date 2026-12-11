use noko_formal_harness::config::HarnessConfig;
use std::path::PathBuf;

pub fn workspace() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../..")
}

#[allow(dead_code)] // Not every integration test uses live oracle configuration.
pub fn config() -> HarnessConfig {
    let pairs = std::env::vars().filter(|(key, _)| key.starts_with("NOKO_FORMAL_"));
    let mut config =
        HarnessConfig::from_pairs(pairs).expect("invalid formal harness configuration");
    if config.oracle_bin.is_relative() {
        config.oracle_bin = workspace().join(&config.oracle_bin);
    }
    config
}
