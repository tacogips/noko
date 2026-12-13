use super::CliIo;
use crate::{
    core::{EnvMap, Vendor},
    driver::httpturn::StreamingHttpTransport,
    utilities::{
        models::{ListModelsRequest, PricingMode, list_models},
        transcription::{TranscriptionRequest, transcribe},
        usage::subscription_usage,
    },
};
use noko_cliargs::{Scanner, Token};
use noko_clock::Clock;
use serde_json::{Value, json};
use std::{collections::HashMap, sync::Arc, time::Duration};
use tokio::io::AsyncWriteExt;
use tokio_util::sync::CancellationToken;

pub(super) async fn run(
    command: &str,
    args: &[String],
    env: EnvMap,
    mut io: CliIo,
    cancel: CancellationToken,
    transport: Arc<dyn StreamingHttpTransport>,
    clock: Arc<dyn Clock>,
) -> i32 {
    let mut scan = Scanner::new(args);
    let mut values = HashMap::new();
    while let Some(token) = scan.next_token() {
        let (key, value) = match token {
            Token::Positional(v) if v == command => continue,
            Token::LongFlag(v) => match scan.consume_value(true) {
                Ok(value) => (v, value),
                Err(_) => {
                    let _ = io
                        .stderr
                        .write_all(b"UsageError: missing or invalid option value\n")
                        .await;
                    return 2;
                }
            },
            Token::AttachedValue { flag, value } => (flag, value),
            _ => {
                let _ = io
                    .stderr
                    .write_all(b"UsageError: unexpected argument\n")
                    .await;
                return 2;
            }
        };
        let allowed = match command {
            "models" => &[
                "vendor",
                "protocol-version",
                "base-url",
                "api-key-env",
                "pricing",
            ][..],
            "subscription-usage" => &["vendor", "protocol-version", "executable"][..],
            "transcribe" => &[
                "vendor",
                "protocol-version",
                "audio",
                "mime-type",
                "model",
                "base-url",
                "api-key-env",
            ][..],
            "decide" => &[
                "protocol-version",
                "provider",
                "request-stdin",
                "route",
                "test-loopback",
                "model",
                "prompt",
                "kind",
                "options",
                "min",
                "max",
                "base-url",
                "api-key-env",
            ][..],
            _ => &[][..],
        };
        if value.is_empty() || value.starts_with('-') || !allowed.contains(&key.as_str()) {
            let _ = io
                .stderr
                .write_all(b"UsageError: unknown option or invalid value\n")
                .await;
            return 2;
        }
        values.insert(key, value);
    }
    if command == "decide" {
        return match values.get("provider").map(String::as_str) {
            Some("typesafe") => super::typesafe::run(&values, env, io, cancel, transport).await,
            Some("openrouter") => {
                super::openrouter_decisions::run(&values, env, io, cancel, transport).await
            }
            _ => {
                let _ = io.stderr.write_all(b"UsageError: use --provider openrouter --request-stdin true; legacy decide flags no longer apply\n").await;
                2
            }
        };
    }
    if values.contains_key("request-stdin") || values.contains_key("test-loopback") {
        let _ = io
            .stderr
            .write_all(b"UsageError: typed options require --provider typesafe\n")
            .await;
        return 2;
    }
    let vendor = match values
        .get("vendor")
        .map(String::as_str)
        .unwrap_or("openai")
        .parse::<Vendor>()
    {
        Ok(v) => v,
        Err(e) => {
            let _ = io
                .stderr
                .write_all(format!("UsageError: {e}\n").as_bytes())
                .await;
            return 2;
        }
    };
    let version = values
        .get("protocol-version")
        .map(String::as_str)
        .unwrap_or("1.0");
    let result:Result<Value,String>=match command {
        "subscription-usage"=>subscription_usage(vendor,version,values.get("executable").map(String::as_str),&env,clock.clone(),cancel.clone()).await.map(|u| json!({"vendor":u.vendor.as_str(),"status":u.status.as_str(),"planTier":u.plan_tier,"source":u.source,"capturedAt":u.captured_at,"credits":u.credits,"limitHit":u.limit_hit,"nextResetAt":u.next_reset_at,"windows":u.windows.iter().map(|w| json!({"kind":match w.kind { crate::utilities::usage::UsageWindowKind::FiveHour=>"fiveHour",crate::utilities::usage::UsageWindowKind::Weekly=>"weekly",crate::utilities::usage::UsageWindowKind::BillingCycle=>"billingCycle",crate::utilities::usage::UsageWindowKind::Other(_)=>"other"},"minutes":w.minutes,"windowSeconds":w.window_seconds,"utilizationPct":w.utilization_pct,"remainingPct":w.remaining_pct,"used":w.used,"limit":w.limit,"resetsAt":w.resets_at,"limitHit":w.limit_hit})).collect::<Vec<_>>() })).map_err(|e|e.to_string()),
        "models"=>{ let pricing_mode=match values.get("pricing").map(String::as_str).unwrap_or("auto") {"auto"=>PricingMode::Auto,"offline"=>PricingMode::Offline,"off"=>PricingMode::Off,_=>{let _=io.stderr.write_all(b"UsageError: invalid pricing mode\n").await;return 2;}}; list_models(ListModelsRequest{vendor,protocol_version:version.into(),base_url:values.get("base-url").cloned(),api_key_env:values.get("api-key-env").cloned(),pricing_mode,env},transport.as_ref(),clock.as_ref(),&cancel).await.map(|models|json!(models.iter().map(|m|json!({"id":m.id,"displayName":m.display_name,"contextWindow":m.context_window,"pricing":m.pricing.as_ref().map(|p|json!({"inputPerMillionUsd":p.input_per_million_usd,"outputPerMillionUsd":p.output_per_million_usd,"source":p.source}))})).collect::<Vec<_>>())).map_err(|e|e.to_string()) },
        "transcribe"=>{ let Some(path)=values.get("audio") else { let _=io.stderr.write_all(b"UsageError: --audio is required\n").await; return 2; }; transcribe(TranscriptionRequest{vendor,protocol_version:version.into(),timeout:Duration::from_secs(60),audio_path:path.into(),mime_type:values.get("mime-type").cloned().unwrap_or_else(||"audio/wav".into()),model:values.get("model").cloned(),base_url:values.get("base-url").cloned(),api_key_env:values.get("api-key-env").cloned(),env},transport.as_ref(),clock.as_ref(),&cancel).await.map(|t|json!({"text":t.text})).map_err(|e|e.to_string()) },
        _=>return 2,
    };
    match result {
        Ok(mut value) => {
            value.sort_all_objects();
            let _ = io.stdout.write_all(format!("{value}\n").as_bytes()).await;
            0
        }
        Err(error) => {
            let _ = io.stderr.write_all(format!("{error}\n").as_bytes()).await;
            1
        }
    }
}
