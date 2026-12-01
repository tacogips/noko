//! Host-controlled video sampling and atomic frame publication.
use super::custody::batch::{BatchOutput, lookup_batch, publish_video_batch};
use super::{
    MediaArtifactReference, MediaHost,
    ffmpeg::{self, Execution, Operation},
    logic,
    stage::BatchStage,
    tools::AdmissionContext,
};
use noko_session::{AdapterError, NodeOutcome, PluginAuthoredContext, PluginExecutionRequest};
use serde::Deserialize;
use serde_json::{Value, json};
use std::{sync::Arc, time::Duration};

fn invalid() -> AdapterError {
    AdapterError("invalid video frames request".into())
}
#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Config {
    options: Options,
    context: Option<Value>,
}
#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Options {
    interval_seconds: Option<f64>,
    dedupe_threshold: Option<f64>,
    width: Option<u32>,
    carry_forward: Option<bool>,
    segments: Option<Vec<Value>>,
    cache: Option<bool>,
    timeout_ms: Option<u64>,
}

impl MediaHost {
    pub(super) async fn execute_video(
        &self,
        request: &PluginExecutionRequest,
        authored: PluginAuthoredContext<'_>,
    ) -> Result<NodeOutcome, AdapterError> {
        if request.cancel.is_cancelled()
            || authored.version.is_some_and(|v| v != "1")
            || request.attachments.len() != 1
        {
            return Err(invalid());
        }
        let rendered = noko_adapter::workflow_plugin::data::render_config(
            "noko/video-frames",
            authored.config.ok_or_else(invalid)?,
            &request.input,
        )
        .map_err(|_| invalid())?;
        let config: Config =
            serde_json::from_value(Value::Object(rendered)).map_err(|_| invalid())?;
        let options = config.options;
        let interval = options.interval_seconds.unwrap_or(10.0);
        let threshold = options.dedupe_threshold.unwrap_or(0.15);
        let width = options.width.unwrap_or(960);
        if !interval.is_finite()
            || !(1.0..=600.0).contains(&interval)
            || !threshold.is_finite()
            || !(0.0..=1.0).contains(&threshold)
            || !(2..=7680).contains(&width)
            || options.timeout_ms == Some(0)
        {
            return Err(invalid());
        }
        if let Some(segments) = &options.segments {
            for segment in segments {
                let fields = segment.as_object().ok_or_else(invalid)?;
                let start = fields
                    .get("startSeconds")
                    .and_then(Value::as_f64)
                    .filter(|n| n.is_finite() && *n >= 0.0)
                    .ok_or_else(invalid)?;
                fields
                    .get("endSeconds")
                    .and_then(Value::as_f64)
                    .filter(|n| n.is_finite() && *n > start)
                    .ok_or_else(invalid)?;
            }
        }
        let reference: MediaArtifactReference =
            serde_json::from_value(request.attachments[0].value.clone()).map_err(|_| invalid())?;
        if reference.byte_length > self.grant.max_input_bytes {
            return Err(invalid());
        }
        if !self
            .grant
            .artifacts
            .values()
            .flatten()
            .any(|r| r == &reference)
        {
            return Err(invalid());
        }
        let ports = self.local.as_ref().ok_or_else(invalid)?;
        let timeout = options
            .timeout_ms
            .map(Duration::from_millis)
            .unwrap_or(self.grant.timeout)
            .min(self.grant.timeout);
        let deadline = tokio::time::Instant::now()
            .checked_add(timeout)
            .ok_or_else(invalid)?;
        let pins = self.tools.clone().ok_or_else(invalid)?;
        pins.recheck()?;
        let nonce = (!options.cache.unwrap_or(true)).then(|| uuid::Uuid::new_v4().to_string());
        let identity = json!({"route":"video-frames","version":1,"grant":self.grant_identity,"input":reference.sha256,"interval":interval,"threshold":threshold,"width":width,"carry":options.carry_forward.unwrap_or(true),"segments":options.segments,"nonce":nonce});
        let cached = if options.cache.unwrap_or(true) {
            lookup_batch(
                &self.cache,
                &self.grant.output_root,
                &self.pinned_root,
                &identity,
                "video-frames",
            )
            .map_err(|_| invalid())?
        } else {
            None
        };
        let (dir, manifest, hit, sampled) = if let Some((dir, manifest)) = cached {
            if request.cancel.is_cancelled() {
                return Err(invalid());
            }
            let sampled = manifest.sampled.ok_or_else(invalid)?;
            (dir, manifest, true, sampled)
        } else {
            let tools = pins
                .admit(AdmissionContext {
                    parent: self.pinned_root.clone(),
                    parent_path: &self.grant.output_root,
                    runner: &ports.runner,
                    pool: &ports.pool,
                    lifecycle: &ports.lifecycle,
                    timeout: deadline.saturating_duration_since(tokio::time::Instant::now()),
                    cancel: &request.cancel,
                })
                .await?;
            let mut stage = BatchStage::create(self.pinned_root.clone())?;
            let pin = stage.copy_input_checked(
                &self.pinned_root,
                &self.grant.output_root,
                &reference,
                self.grant.max_input_bytes,
                || !request.cancel.is_cancelled() && tokio::time::Instant::now() < deadline,
            )?;
            let stage = Arc::new(stage);
            let work = stage.work_path(&self.grant.output_root);
            let invoke = |operation, probe| -> Result<_, AdapterError> {
                Ok(ffmpeg::run(Execution {
                    tool: if probe { &tools.ffprobe } else { &tools.ffmpeg },
                    lifecycle: &ports.lifecycle,
                    pool: &ports.pool,
                    runner: &ports.runner,
                    custody: stage.clone(),
                    cancel: &request.cancel,
                    deadline,
                    timeout,
                    work: &work,
                    input: stage.child_input_fd(&pin)?,
                    operation,
                }))
            };
            let invoke_frame = |operation| -> Result<_, AdapterError> {
                Ok(ffmpeg::run_frame(Execution {
                    tool: &tools.ffmpeg,
                    lifecycle: &ports.lifecycle,
                    pool: &ports.pool,
                    runner: &ports.runner,
                    custody: stage.clone(),
                    cancel: &request.cancel,
                    deadline,
                    timeout,
                    work: &work,
                    input: stage.child_input_fd(&pin)?,
                    operation,
                }))
            };
            let probe = invoke(Operation::Probe, true)?.await?;
            let data: Value = serde_json::from_slice(&probe.stdout).map_err(|_| invalid())?;
            let duration = data
                .pointer("/format/duration")
                .and_then(Value::as_str)
                .and_then(|s| s.parse::<f64>().ok())
                .ok_or_else(invalid)?;
            let video = data["streams"]
                .as_array()
                .is_some_and(|s| s.iter().any(|v| v["codec_type"] == "video"));
            let mut output = Vec::<(f64, Vec<u8>)>::new();
            let mut output_bytes = 0usize;
            let sampled;
            if video {
                let limit = (duration / interval).ceil() as u32 + 1;
                if limit > 10_000 {
                    return Err(invalid());
                }
                let gray = invoke(
                    Operation::Gray {
                        frames: limit,
                        interval,
                    },
                    false,
                )?
                .await?
                .stdout;
                sampled = gray.len() / 272;
                let hashes = gray
                    .as_chunks::<272>()
                    .0
                    .iter()
                    .map(|frame| logic::difference_hash(frame))
                    .collect::<Result<Vec<_>, _>>()
                    .map_err(|_| invalid())?;
                let kept =
                    logic::kept_frame_indices(&hashes, threshold, 10_000).map_err(|_| invalid())?;
                if kept.len() > 1000 {
                    return Err(invalid());
                }
                for (pos, index) in kept.iter().enumerate() {
                    let time = logic::frame_timestamp(*index, interval).map_err(|_| invalid())?;
                    let first = invoke_frame(Operation::Jpeg {
                        timestamp: time,
                        width,
                        last_retry: false,
                    })?
                    .await;
                    let result = if matches!(first, Err(ffmpeg::RunError::ProcessExit))
                        && pos + 1 == kept.len()
                        && !request.cancel.is_cancelled()
                        && ports.lifecycle.teardown_verified()
                    {
                        invoke_frame(Operation::Jpeg {
                            timestamp: time,
                            width,
                            last_retry: true,
                        })?
                        .await
                    } else {
                        first
                    };
                    match result {
                        Ok(frame) => {
                            output_bytes = output_bytes
                                .checked_add(frame.stdout.len())
                                .ok_or_else(invalid)?;
                            if output_bytes > 96 * 1024 * 1024 {
                                return Err(invalid());
                            }
                            output.push((time, frame.stdout));
                        }
                        Err(ffmpeg::RunError::ProcessExit) => {}
                        Err(ffmpeg::RunError::Unsafe(e)) => return Err(e),
                    }
                }
            } else {
                sampled = 0;
            }
            // Bound the final JSON before the publication CAS. Account for each
            // frame in the top-level list and twice in every segment.
            let segment_bytes = serde_json::to_vec(&options.segments)
                .map_err(|_| invalid())?
                .len();
            let path_bytes = serde_json::to_string(&self.grant.output_root)
                .map_err(|_| invalid())?
                .len();
            let segment_count = options.segments.as_ref().map_or(0, Vec::len);
            let estimate = segment_count
                .checked_mul(2)
                .and_then(|n| n.checked_add(1))
                .and_then(|n| n.checked_mul(output.len()))
                .and_then(|n| n.checked_mul(path_bytes.saturating_add(256)))
                .and_then(|n| n.checked_add(segment_bytes))
                .and_then(|n| n.checked_add(path_bytes.saturating_mul(2)))
                .and_then(|n| n.checked_add(4096))
                .ok_or_else(invalid)?;
            if estimate > 4 * 1024 * 1024 {
                return Err(invalid());
            }
            let batch: Vec<_> = output
                .iter()
                .map(|(time, bytes)| BatchOutput {
                    bytes,
                    start: Some(*time),
                    end: None,
                })
                .collect();
            let (dir, manifest, hit) = publish_video_batch(
                &self.cache,
                &self.grant.output_root,
                &self.pinned_root,
                &identity,
                &batch,
                &request.cancel,
                sampled,
            )
            .map_err(|_| invalid())?;
            (dir, manifest, hit, sampled)
        };
        let frames: Vec<Value> = manifest.entries.iter().map(|entry| json!({"timeSeconds":entry.start,"path":self.grant.output_root.join(&dir).join(&entry.name)})).collect();
        let mut result = json!({"status":"completed","intervalSeconds":interval,"dedupeThreshold":threshold,"sampled":sampled,"kept":frames.len(),"frames":frames,"outputDir":self.grant.output_root.join(&dir),"sourcePath":reference.file_path,"cached":hit});
        if let Some(segments) = options.segments {
            let mut out = Vec::new();
            for mut segment in segments {
                let fields = segment.as_object_mut().ok_or_else(invalid)?;
                let start = fields
                    .get("startSeconds")
                    .and_then(Value::as_f64)
                    .filter(|n| n.is_finite())
                    .ok_or_else(invalid)?;
                let end = fields
                    .get("endSeconds")
                    .and_then(Value::as_f64)
                    .filter(|n| n.is_finite() && *n > start)
                    .ok_or_else(invalid)?;
                let mut selected: Vec<_> = frames
                    .iter()
                    .filter(|f| {
                        f["timeSeconds"]
                            .as_f64()
                            .is_some_and(|t| t >= start && t < end)
                    })
                    .map(|f| (f, false))
                    .collect();
                if selected.is_empty()
                    && options.carry_forward.unwrap_or(true)
                    && let Some(f) = frames
                        .iter()
                        .rev()
                        .find(|f| f["timeSeconds"].as_f64().is_some_and(|t| t < start))
                {
                    selected.push((f, true));
                }
                fields.insert("frames".into(), Value::Array(selected.iter().map(|(f, carried)| json!({"timeSeconds":f["timeSeconds"],"path":f["path"],"kind":"image","mediaType":"image/jpeg","carried":carried})).collect()));
                fields.insert(
                    "imagePaths".into(),
                    Value::Array(selected.iter().map(|(f, _)| f["path"].clone()).collect()),
                );
                out.push(segment);
            }
            result["segments"] = json!(out);
        }
        let mut output = json!({"videoFrames":result});
        if let Some(context) = config.context {
            output["context"] = context;
        }
        if serde_json::to_vec(&output).map_err(|_| invalid())?.len() > 4 * 1024 * 1024 {
            return Err(invalid());
        }
        Ok(NodeOutcome { output })
    }
}
