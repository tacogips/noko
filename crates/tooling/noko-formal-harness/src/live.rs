//! Opt-in randomized local-oracle checks.
use crate::{
    config::HarnessConfig,
    pool::OraclePool,
    protocol::{OracleReply, OracleRequest},
    vectors,
};
use proptest::test_runner::{Config, RngAlgorithm, TestRng, TestRunner};
use std::{path::Path, time::Duration};

/// Exercise one registry group against the local oracle using caller-supplied configuration.
pub fn run_group(root: &Path, group: &str, config: &HarnessConfig) -> Result<(), String> {
    if !config.live {
        println!("SKIPPED {group}: NOKO_FORMAL_ORACLE is not 1");
        return Ok(());
    }
    if !config.oracle_bin.is_file() {
        return Err(format!(
            "missing oracle binary: {}",
            config.oracle_bin.display()
        ));
    }
    let run_seed = config.seed.unwrap_or_else(|| {
        let mut seed = [0; 16];
        ring::rand::SecureRandom::fill(&ring::rand::SystemRandom::new(), &mut seed)
            .expect("system random");
        seed
    });
    let seed_hex: String = run_seed.iter().map(|b| format!("{b:02x}")).collect();
    println!("formal live seed: {seed_hex}");
    let registry =
        crate::registry::RegistrySnapshot::load(&root.join("testdata/formal/registry.json"))
            .map_err(|e| e.to_string())?;
    let pool = OraclePool::new(
        config.oracle_bin.clone(),
        vec![],
        config.workers,
        Duration::from_millis(config.timeout_ms),
    )
    .map_err(|e| e.to_string())?;
    for entry in crate::adapters::entries().into_iter().filter(|entry| {
        entry.kind.call().is_some()
            && registry.entries.iter().any(|r| {
                r.group == group && r.module == entry.module && r.function == entry.function
            })
            && (config.modules.is_empty() || config.modules.iter().any(|m| m == entry.module))
    }) {
        let strategy = crate::r#gen::strategy(entry.module, entry.function)
            .ok_or_else(|| format!("missing generator: {}/{}", entry.module, entry.function))?;
        let digest = ring::digest::digest(
            &ring::digest::SHA256,
            format!("{seed_hex}/{}/{}", entry.module, entry.function).as_bytes(),
        );
        let mut runner = TestRunner::new_with_rng(
            Config {
                cases: config.cases,
                failure_persistence: None,
                ..Config::default()
            },
            TestRng::from_seed(RngAlgorithm::ChaCha, digest.as_ref()),
        );
        runner.run(&strategy, |args| {
            let request = OracleRequest { id: 0, module: entry.module.into(), function: entry.function.into(), args: args.clone() };
            let expected = match pool.request(&request) { Ok(OracleReply::Ok { result, .. }) => result, Ok(OracleReply::Err { error, .. }) => serde_json::json!({"ok":false,"error":error}), other => return Err(proptest::test_runner::TestCaseError::fail(format!("oracle error: {other:?}"))) };
            match vectors::matches(&entry, &args, &expected) { Ok(true) => Ok(()), other => Err(proptest::test_runner::TestCaseError::fail(format!("seed {seed_hex}, {}/{} args {args} expected {expected}, actual {:?}, comparison {other:?}", entry.module, entry.function, entry.kind.call().map(|call| call(&args))))) }
        }).map_err(|e| format!("{e}"))?;
    }
    Ok(())
}
