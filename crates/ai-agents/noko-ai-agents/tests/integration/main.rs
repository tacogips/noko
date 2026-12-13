#![forbid(unsafe_code)]

#[cfg(unix)]
mod acp_external;
#[cfg(unix)]
mod antigravity_wire;
mod cli_drivers;
mod core_contracts;
mod decision_pricing_wire;
mod generation_wire;
mod http_conversation;
mod http_utilities;
mod http_vendors;
mod httpturn_transport;
#[cfg(unix)]
mod kiro_live;
mod models_anthropic;
mod models_cursor;
mod models_gemini;
mod models_openai;
mod models_openrouter;
mod muse_acp;
#[cfg(unix)]
mod opencode_live;
mod openrouter_decisions_cli;
mod openrouter_decisions_errors;
mod openrouter_decisions_live;
mod openrouter_decisions_validate;
mod openrouter_decisions_wire;
mod openrouter_extractions_wire;
#[cfg(unix)]
mod pi_live;
#[cfg(unix)]
mod pi_rpc;
mod proc_lineexchange;
mod routing_policy;
mod synthesis_live;
mod synthesis_wire;
mod transcription_json_wire;
mod transcription_openai_wire;
mod typesafe_cli;
mod typesafe_wire;
mod vendor_endpoint_policy;
