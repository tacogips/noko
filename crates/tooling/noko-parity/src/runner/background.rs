use super::{IsolatedHome, Recorder, Running, StepEvidence, read_jsonl};
use crate::{ParityError, fixture::Tokens};
use std::{collections::BTreeMap, time::Duration};

/// Capture the cumulative logs even when a process fails before the normal step epilogue.
pub(super) fn record_failure(
    mut step: StepEvidence,
    home: &IsolatedHome,
    recorder: &Recorder,
    tokens: &Tokens,
    steps: &mut Vec<StepEvidence>,
) -> Result<(), ParityError> {
    step.stdout = tokens.normalize(&step.stdout);
    step.stderr = tokens.normalize(&step.stderr);
    step.mock_trace = read_jsonl(&home.path("logs/mock.jsonl"))?;
    step.exec_log = read_jsonl(&home.path("logs/exec.jsonl"))?;
    step.egress_log = recorder.entries()?;
    for value in step
        .events
        .iter_mut()
        .chain(step.mock_trace.iter_mut())
        .chain(step.exec_log.iter_mut())
        .chain(step.egress_log.iter_mut())
    {
        tokens.normalize_value(value);
    }
    let previous = steps.last();
    step.mock_trace_delta = step
        .mock_trace
        .iter()
        .skip(previous.map_or(0, |s| s.mock_trace.len()))
        .cloned()
        .collect();
    step.egress_delta = step
        .egress_log
        .iter()
        .skip(previous.map_or(0, |s| s.egress_log.len()))
        .cloned()
        .collect();
    steps.push(step);
    Ok(())
}

/// Finish every outstanding CLI process, preserving whatever output it produced.
pub(super) fn finish_background(
    children: BTreeMap<String, Running>,
    tokens: &Tokens,
    steps: &mut Vec<StepEvidence>,
) -> Result<(), ParityError> {
    let mut first_error = None;
    for (handle, mut child) in children {
        if !matches!(child.child.try_wait(), Ok(Some(_))) {
            // Best effort: finish still reaps the process if delivery fails.
            let _ = super::send_signal(child.child.id(), "TERM", Duration::from_millis(100));
        }
        match child.finish(Duration::from_millis(200)) {
            Ok(mut step) => {
                step.background_handle = Some(handle);
                if let Some(previous) = steps.last() {
                    step.mock_trace = previous.mock_trace.clone();
                    step.exec_log = previous.exec_log.clone();
                    step.egress_log = previous.egress_log.clone();
                }
                step.stdout = tokens.normalize(&step.stdout);
                step.stderr = tokens.normalize(&step.stderr);
                for event in &mut step.events {
                    tokens.normalize_value(event);
                }
                steps.push(step);
            }
            Err(error) => {
                let mut step = super::empty_step();
                step.background_handle = Some(handle);
                step.exit_class = Some("cleanup-error".into());
                step.stderr = error.to_string();
                if let Some(previous) = steps.last() {
                    step.mock_trace = previous.mock_trace.clone();
                    step.exec_log = previous.exec_log.clone();
                    step.egress_log = previous.egress_log.clone();
                }
                steps.push(step);
                if first_error.is_none() {
                    first_error = Some(error);
                }
            }
        }
    }
    first_error.map_or(Ok(()), Err)
}
