# S3 and Webhooky parity evidence

The authoritative sweep evidence is in `target/IMPL-07/evidence/P11-E4-PLUG-SWEEP/`. The full run and targeted run record their respective exit statuses; `targeted-run.log` covers the S3 wrapper after substitution of `${prebuilt_bin}`.

The S3 direct help case reached the prebuilt binary. The installed `check` case failed before a network request because the plugin configuration was inaccessible. Plugin mode loads `config.json` under `NOKO_PLUGIN_CONFIG_DIR` (`crates/plugins/s3/cli/src/lib.rs:85-96`), and the backend endpoint is a configuration field (`crates/plugins/s3/config/src/lib.rs:119`). Loopback outbound behavior remains pending.

Webhooky WebSocket behavior remains pending: the previous runner rejected `websocket-daemon` as an unknown step variant, as recorded in `target/IMPL-07/evidence/P11-E4-NOW-OTHER-B1-R2/review-findings.md`. A missing-binary install assertion is not evidence of WebSocket behavior.
