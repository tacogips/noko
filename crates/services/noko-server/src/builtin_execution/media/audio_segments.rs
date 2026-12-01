//! Authorized, bounded audio segmentation.
use super::custody::{batch, fingerprint};
use super::{MediaArtifactReference, MediaHost, ffmpeg, local, stage::BatchStage, tools};
use noko_session::{AdapterError, NodeOutcome, PluginAuthoredContext, PluginExecutionRequest};
use serde::Deserialize;
use serde_json::{Value, json};
use std::{sync::Arc, time::Duration};

fn invalid() -> AdapterError {
    AdapterError("invalid or unauthorized audio segmentation request".into())
}
#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Config {
    attachment_index: Option<usize>,
    segment_seconds: Option<f64>,
    silence_noise_db: Option<f64>,
    silence_min_seconds: Option<f64>,
    cache: Option<bool>,
    timeout_ms: Option<u64>,
}

impl MediaHost {
    pub(super) async fn execute_audio_segments(
        &self,
        request: &PluginExecutionRequest,
        authored: PluginAuthoredContext<'_>,
    ) -> Result<NodeOutcome, AdapterError> {
        if request.cancel.is_cancelled() || authored.version.is_some_and(|v| v != "1") {
            return Err(invalid());
        }
        let rendered = noko_adapter::workflow_plugin::data::render_config(
            "noko/audio-segments",
            authored.config.ok_or_else(invalid)?,
            &request.input,
        )
        .map_err(|_| invalid())?;
        let config: Config =
            serde_json::from_value(Value::Object(rendered)).map_err(|_| invalid())?;
        let target = config.segment_seconds.unwrap_or(180.0);
        let noise = config.silence_noise_db.unwrap_or(-35.0);
        let minimum = config.silence_min_seconds.unwrap_or(0.4);
        if !target.is_finite()
            || !(30.0..=600.0).contains(&target)
            || !noise.is_finite()
            || !(-100.0..=0.0).contains(&noise)
            || !minimum.is_finite()
            || !(0.05..=10.0).contains(&minimum)
            || config.timeout_ms == Some(0)
        {
            return Err(invalid());
        }
        let reference: MediaArtifactReference = serde_json::from_value(
            request
                .attachments
                .get(config.attachment_index.unwrap_or(0))
                .ok_or_else(invalid)?
                .value
                .clone(),
        )
        .map_err(|_| invalid())?;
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
        let timeout = config
            .timeout_ms
            .map(Duration::from_millis)
            .unwrap_or(self.grant.timeout)
            .min(self.grant.timeout);
        let deadline = tokio::time::Instant::now()
            .checked_add(timeout)
            .ok_or_else(invalid)?;
        let pinned = self.tools.clone().ok_or_else(invalid)?;
        let tool_identity = pinned.identity();
        let admitted = pinned
            .admit(tools::AdmissionContext {
                parent: self.pinned_root.clone(),
                parent_path: &self.grant.output_root,
                runner: &ports.runner,
                pool: &ports.pool,
                lifecycle: &ports.lifecycle,
                timeout,
                cancel: &request.cancel,
            })
            .await?;
        let identity = json!({"route":"audio-segments", "version":1, "grant":self.grant_identity, "input":reference.sha256, "segmentSeconds":target, "silenceNoiseDb":noise, "silenceMinSeconds":minimum, "tools":tool_identity, "nonce":if config.cache == Some(false) { Some(uuid::Uuid::new_v4().to_string()) } else { None }});
        if let Some((dir, manifest)) = batch::lookup_batch(
            &self.cache,
            &self.grant.output_root,
            &self.pinned_root,
            &identity,
            "audio-segments",
        )
        .map_err(|_| invalid())?
        {
            if request.cancel.is_cancelled() || tokio::time::Instant::now() >= deadline {
                return Err(invalid());
            }
            return output(&self.grant.output_root, &identity, &dir, &manifest, true);
        }
        let mut stage = BatchStage::create(self.pinned_root.clone())?;
        let source_path = reference.file_path.parent().ok_or_else(invalid)?;
        let source = noko_fsafe::Root::open(source_path, true, None).map_err(|_| invalid())?;
        let pin = stage.copy_input(
            &source,
            source_path,
            &reference,
            self.grant.max_input_bytes.min(25_000_000),
        )?;
        let work = stage.work_path(&self.grant.output_root);
        let mut stage = Arc::new(stage);
        let probe = run(
            &admitted.ffprobe,
            ports,
            &stage,
            &pin,
            &work,
            deadline,
            timeout,
            &request.cancel,
            ffmpeg::Operation::Probe,
        )
        .await?;
        let probe: Value = serde_json::from_slice(&probe.stdout).map_err(|_| invalid())?;
        if !probe
            .get("streams")
            .and_then(Value::as_array)
            .is_some_and(|s| {
                s.iter()
                    .any(|v| v.get("codec_type").and_then(Value::as_str) == Some("audio"))
            })
        {
            return Err(invalid());
        }
        let duration = probe
            .pointer("/format/duration")
            .and_then(Value::as_str)
            .and_then(|v| v.parse::<f64>().ok())
            .filter(|v| v.is_finite() && *v > 0.0 && *v <= 14_400.0)
            .ok_or_else(invalid)?;
        let normalized = run(
            &admitted.ffmpeg,
            ports,
            &stage,
            &pin,
            &work,
            deadline,
            timeout,
            &request.cancel,
            ffmpeg::Operation::Normalize,
        )
        .await?
        .stdout;
        let pin = Arc::get_mut(&mut stage)
            .ok_or_else(invalid)?
            .replace_input(&normalized)?;
        let silence = run(
            &admitted.ffmpeg,
            ports,
            &stage,
            &pin,
            &work,
            deadline,
            timeout,
            &request.cancel,
            ffmpeg::Operation::SilencesConfigured {
                noise,
                min_seconds: minimum,
            },
        )
        .await?;
        let silences =
            super::silence::parse_silences(&silence.stderr, duration, 4 * 1024 * 1024, 100_000)
                .map_err(|_| invalid())?;
        let segments = super::logic::plan_segments(duration, target, &silences, 100_000, 512)
            .map_err(|_| invalid())?;
        let mut cuts = Vec::with_capacity(segments.len());
        let mut total_bytes = 0usize;
        for segment in &segments {
            cuts.push(
                run(
                    &admitted.ffmpeg,
                    ports,
                    &stage,
                    &pin,
                    &work,
                    deadline,
                    timeout,
                    &request.cancel,
                    ffmpeg::Operation::Cut {
                        start: segment.start,
                        duration: segment.end - segment.start,
                    },
                )
                .await?
                .stdout,
            );
            total_bytes = total_bytes
                .checked_add(cuts.last().ok_or_else(invalid)?.len())
                .ok_or_else(invalid)?;
            if total_bytes > 128 * 1024 * 1024 {
                return Err(invalid());
            }
        }
        let mut outputs = Vec::with_capacity(cuts.len() + 1);
        outputs.push(batch::BatchOutput {
            bytes: &normalized,
            start: None,
            end: None,
        });
        outputs.extend(
            cuts.iter()
                .zip(&segments)
                .map(|(bytes, s)| batch::BatchOutput {
                    bytes,
                    start: Some(s.start),
                    end: Some(s.end),
                }),
        );
        if tokio::time::Instant::now() >= deadline {
            return Err(invalid());
        }
        let (dir, manifest, cached) = batch::publish_audio_batch(
            &self.cache,
            &self.grant.output_root,
            &self.pinned_root,
            &identity,
            &outputs,
            &request.cancel,
        )
        .map_err(|_| invalid())?;
        output(&self.grant.output_root, &identity, &dir, &manifest, cached)
    }
}

#[allow(clippy::too_many_arguments)]
async fn run(
    tool: &tools::AdmittedTool,
    ports: &local::Ports,
    stage: &Arc<BatchStage>,
    pin: &super::stage::InputPin,
    work: &std::path::Path,
    deadline: tokio::time::Instant,
    timeout: Duration,
    cancel: &tokio_util::sync::CancellationToken,
    operation: ffmpeg::Operation,
) -> Result<noko_procrun::RunResult, AdapterError> {
    ffmpeg::run(ffmpeg::Execution {
        tool,
        lifecycle: &ports.lifecycle,
        pool: &ports.pool,
        runner: &ports.runner,
        custody: stage.clone(),
        cancel,
        deadline,
        timeout,
        work,
        input: stage.child_input_fd(pin)?,
        operation,
    })
    .await
}

fn output(
    root: &std::path::Path,
    identity: &Value,
    dir: &str,
    manifest: &batch::BatchManifest,
    cached: bool,
) -> Result<NodeOutcome, AdapterError> {
    let audio = manifest
        .entries
        .first()
        .filter(|e| e.role == "audio")
        .ok_or_else(invalid)?;
    let reference = |e: &batch::BatchEntry| MediaArtifactReference {
        file_path: root.join(dir).join(&e.name),
        mime_type: e.mime.clone(),
        byte_length: e.bytes,
        sha256: e.sha256.clone(),
        format: e.format.clone(),
        role: e.role.clone(),
        fingerprint: fingerprint(identity),
    };
    let mut segments = Vec::new();
    for e in &manifest.entries[1..] {
        segments.push(json!({"index":e.index,"startSeconds":e.start.ok_or_else(invalid)?,"endSeconds":e.end.ok_or_else(invalid)?,"artifact":reference(e)}));
    }
    let duration = manifest
        .entries
        .last()
        .and_then(|e| e.end)
        .ok_or_else(invalid)?;
    let value = json!({"audioSegments":{"status":"completed","durationSeconds":duration,"audio":reference(audio),"segments":segments,"cached":cached}});
    if serde_json::to_vec(&value).map_err(|_| invalid())?.len() > 4 * 1024 * 1024 {
        return Err(invalid());
    }
    Ok(NodeOutcome { output: value })
}
