//! Configuration is supplied explicitly by the caller.
use crate::protocol::OracleError;
use std::path::PathBuf;

#[derive(Debug, Clone)]
pub struct HarnessConfig {
    pub oracle_bin: PathBuf,
    pub workers: usize,
    pub timeout_ms: u64,
    pub cases: u32,
    pub seed: Option<[u8; 16]>,
    pub modules: Vec<String>,
    pub live: bool,
}
impl Default for HarnessConfig {
    fn default() -> Self {
        Self {
            oracle_bin: PathBuf::from("formal/.lake/build/bin/noko-oracle"),
            workers: 2,
            timeout_ms: 30_000,
            cases: 256,
            seed: None,
            modules: Vec::new(),
            live: false,
        }
    }
}
impl HarnessConfig {
    pub fn from_pairs<I, K, V>(pairs: I) -> Result<Self, OracleError>
    where
        I: IntoIterator<Item = (K, V)>,
        K: AsRef<str>,
        V: AsRef<str>,
    {
        let mut config = Self::default();
        for (key, value) in pairs {
            let value = value.as_ref();
            let bad = || {
                OracleError::Protocol(format!("invalid configuration value for {}", key.as_ref()))
            };
            match key.as_ref() {
                "NOKO_FORMAL_ORACLE" => {
                    config.live = match value {
                        "1" => true,
                        "0" => false,
                        _ => return Err(bad()),
                    }
                }
                "NOKO_FORMAL_ORACLE_BIN" => config.oracle_bin = value.into(),
                "NOKO_FORMAL_WORKERS" => {
                    config.workers = value.parse().map_err(|_| bad())?;
                    if config.workers == 0 {
                        return Err(bad());
                    }
                }
                "NOKO_FORMAL_TIMEOUT_MS" => {
                    config.timeout_ms = value.parse().map_err(|_| bad())?;
                    if config.timeout_ms == 0 {
                        return Err(bad());
                    }
                }
                "NOKO_FORMAL_CASES" => {
                    config.cases = value.parse().map_err(|_| bad())?;
                    if config.cases == 0 {
                        return Err(bad());
                    }
                }
                "NOKO_FORMAL_SEED" => {
                    if value.len() != 32 || !value.is_ascii() {
                        return Err(bad());
                    }
                    let mut seed = [0; 16];
                    for (index, byte) in seed.iter_mut().enumerate() {
                        *byte = u8::from_str_radix(&value[index * 2..index * 2 + 2], 16)
                            .map_err(|_| bad())?;
                    }
                    config.seed = Some(seed);
                }
                "NOKO_FORMAL_MODULES" => {
                    config.modules = value
                        .split(',')
                        .map(str::trim)
                        .filter(|v| !v.is_empty())
                        .map(str::to_owned)
                        .collect()
                }
                _ => {
                    return Err(OracleError::Protocol(format!(
                        "unknown configuration key {}",
                        key.as_ref()
                    )));
                }
            }
        }
        Ok(config)
    }
}

#[cfg(test)]
mod tests {
    use super::HarnessConfig;

    #[test]
    fn defaults_and_live_switch() {
        let config = HarnessConfig::from_pairs(Vec::<(&str, &str)>::new()).unwrap();
        assert_eq!(
            (config.workers, config.timeout_ms, config.cases),
            (2, 30_000, 256)
        );
        assert_eq!(config.seed, None);
        assert!(!config.live);
        for (value, expected) in [("1", true), ("0", false)] {
            assert_eq!(
                HarnessConfig::from_pairs([("NOKO_FORMAL_ORACLE", value)])
                    .unwrap()
                    .live,
                expected
            );
        }
        assert!(HarnessConfig::from_pairs([("NOKO_FORMAL_ORACLE", "yes")]).is_err());
    }

    #[test]
    fn numeric_values_must_be_positive() {
        for key in [
            "NOKO_FORMAL_WORKERS",
            "NOKO_FORMAL_TIMEOUT_MS",
            "NOKO_FORMAL_CASES",
        ] {
            for value in ["0", "invalid"] {
                assert!(
                    HarnessConfig::from_pairs([(key, value)]).is_err(),
                    "{key}: {value}"
                );
            }
        }
        let config = HarnessConfig::from_pairs([
            ("NOKO_FORMAL_WORKERS", "3"),
            ("NOKO_FORMAL_TIMEOUT_MS", "42"),
            ("NOKO_FORMAL_CASES", "7"),
        ])
        .unwrap();
        assert_eq!(
            (config.workers, config.timeout_ms, config.cases),
            (3, 42, 7)
        );
    }

    #[test]
    fn validates_seed_modules_and_unknown_keys() {
        let config = HarnessConfig::from_pairs([
            ("NOKO_FORMAL_SEED", "00112233445566778899aabbccddeeff"),
            ("NOKO_FORMAL_MODULES", " alpha, , beta ,, "),
            ("NOKO_FORMAL_ORACLE_BIN", "custom/oracle"),
        ])
        .unwrap();
        assert_eq!(
            config.seed,
            Some([
                0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xaa, 0xbb, 0xcc, 0xdd,
                0xee, 0xff
            ])
        );
        assert_eq!(config.modules, ["alpha", "beta"]);
        assert_eq!(config.oracle_bin, std::path::PathBuf::from("custom/oracle"));
        for seed in [
            "0".repeat(31),
            "0".repeat(33),
            "g".repeat(32),
            "é".repeat(16),
        ] {
            assert!(HarnessConfig::from_pairs([("NOKO_FORMAL_SEED", seed)]).is_err());
        }
        assert!(HarnessConfig::from_pairs([("NOKO_FORMAL_UNKNOWN", "x")]).is_err());
    }
}
