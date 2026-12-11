const BINARY: &str = env!("CARGO_BIN_EXE_noko-gmail-sender");
const TIER: &str = "sender";

include!("../../noko-gmail-reader/tests/support/cli_end_to_end.rs");
