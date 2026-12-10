use crate::adapter::{AdapterEntry, AdapterError, AdapterKind, Exemption};
use noko_runner::{
    preflight::resolve_step_budget,
    prompt_guard::choose_spill_candidate,
    supervisor::{RaceOutcome, resolve_outcome_race},
};
use serde_json::{Value, json};

const MODULE: &str = "Core.RunnerCore";
macro_rules! hook {
    ($item:literal, $why:literal) => {
        AdapterKind::Exempt(Exemption::NeedsHook {
            crate_name: "noko-runner",
            item: $item,
            why: $why,
        })
    };
}
macro_rules! entry {
    ($name:literal, $kind:expr) => {
        AdapterEntry {
            module: MODULE,
            function: $name,
            kind: $kind,
        }
    };
}
pub const ENTRIES: &[AdapterEntry] = &[
    entry!(
        "totalReducibleBytes",
        hook!(
            "noko_runner::runner::prompt_guard::{choose_spill_candidate,spill_preview,spill_prompt}",
            "noko_runner::runner::prompt_guard::{choose_spill_candidate,spill_preview,spill_prompt} selects and spills content. The model uses a fixed 256-byte reduction and fuel abstraction; production uses a 256-grapheme preview and content-addressed JSON spill, with no matching standalone aggregate operation. Matching the model requires product implementation or a justified relation."
        )
    ),
    entry!(
        "spillStep",
        AdapterKind::Relational {
            call: spill_step,
            relation: selected_length,
            why: "Rust returns a candidate index while Lean returns its length"
        }
    ),
    entry!(
        "compactPrompt",
        hook!(
            "noko_runner::runner::prompt_guard::{choose_spill_candidate,spill_preview,spill_prompt}",
            "noko_runner::runner::prompt_guard::{choose_spill_candidate,spill_preview,spill_prompt} selects and spills content. The model uses a fixed 256-byte reduction and fuel abstraction; production uses a 256-grapheme preview and content-addressed JSON spill, with no matching standalone aggregate operation. Matching the model requires product implementation or a justified relation."
        )
    ),
    entry!(
        "compactFuel",
        hook!(
            "noko_runner::runner::prompt_guard::{choose_spill_candidate,spill_preview,spill_prompt}",
            "noko_runner::runner::prompt_guard::{choose_spill_candidate,spill_preview,spill_prompt} selects and spills content. The model uses a fixed 256-byte reduction and fuel abstraction; production uses a 256-grapheme preview and content-addressed JSON spill, with no matching standalone aggregate operation. Matching the model requires product implementation or a justified relation."
        )
    ),
    entry!(
        "runSteps",
        hook!(
            "runner::execution::WorkflowRunner::run_validated_snapshot",
            "runner::execution::WorkflowRunner::run_validated_snapshot: the modeled transition is embedded in the stateful loop with store and dispatcher effects; isolating it requires separating transition logic from those effects."
        )
    ),
    entry!("resolveOutcomeRace", AdapterKind::Direct { call: race }),
    entry!(
        "replayOrDispatch",
        hook!(
            "runner::execution::WorkflowRunner::run_validated_snapshot",
            "runner::execution::WorkflowRunner::run_validated_snapshot: the modeled transition is embedded in the stateful loop with store and dispatcher effects; isolating it requires separating transition logic from those effects."
        )
    ),
    entry!("effectiveBudget", AdapterKind::Direct { call: budget }),
    entry!(
        "stepRun",
        hook!(
            "runner::execution::WorkflowRunner::run_validated_snapshot",
            "runner::execution::WorkflowRunner::run_validated_snapshot: the modeled transition is embedded in the stateful loop with store and dispatcher effects; isolating it requires separating transition logic from those effects."
        )
    ),
    entry!(
        "spillReduction",
        hook!(
            "noko_runner::runner::prompt_guard::{choose_spill_candidate,spill_preview,spill_prompt}",
            "noko_runner::runner::prompt_guard::{choose_spill_candidate,spill_preview,spill_prompt} selects and spills content. The model uses a fixed 256-byte reduction and fuel abstraction; production uses a 256-grapheme preview and content-addressed JSON spill, with no matching standalone aggregate operation. Matching the model requires product implementation or a justified relation."
        )
    ),
    entry!(
        "reducibleBytes",
        hook!(
            "noko_runner::runner::prompt_guard::{choose_spill_candidate,spill_preview,spill_prompt}",
            "noko_runner::runner::prompt_guard::{choose_spill_candidate,spill_preview,spill_prompt} selects and spills content. The model uses a fixed 256-byte reduction and fuel abstraction; production uses a 256-grapheme preview and content-addressed JSON spill, with no matching standalone aggregate operation. Matching the model requires product implementation or a justified relation."
        )
    ),
    entry!(
        "preferCandidate",
        AdapterKind::Relational {
            call: prefer,
            relation: selected_length,
            why: "Rust returns a candidate index while Lean returns its length; current candidates are eligible"
        }
    ),
];
fn nat(v: &Value) -> Result<u64, AdapterError> {
    crate::canon::decode_u64(v).map_err(|e| AdapterError::Decode(e.to_string()))
}
fn field<'a>(v: &'a Value, key: &str) -> Result<&'a Value, AdapterError> {
    v.get(key).ok_or_else(|| AdapterError::Decode(key.into()))
}
fn num(v: &Value, key: &str) -> Result<u64, AdapterError> {
    nat(field(v, key)?)
}
fn usize_num(v: &Value, key: &str) -> Result<usize, AdapterError> {
    usize::try_from(num(v, key)?).map_err(|_| AdapterError::Domain(key.into()))
}
fn keys(v: &Value, names: &[&str]) -> Result<(), AdapterError> {
    crate::canon::exact_keys(v, names)
        .map(|_| ())
        .map_err(|e| AdapterError::Decode(e.to_string()))
}
fn budget(v: &Value) -> Result<Value, AdapterError> {
    keys(v, &["cliMaxSteps", "stepCount", "maxLoop"])?;
    let cli = field(v, "cliMaxSteps")?;
    let cli = if cli.is_null() { None } else { Some(nat(cli)?) };
    let count = usize_num(v, "stepCount")?;
    let max_loop = num(v, "maxLoop")?;
    if cli.is_none() && (count as u64).checked_add(max_loop).is_none() {
        return Err(AdapterError::Domain("budget overflow".into()));
    }
    Ok(json!(
        resolve_step_budget(cli, count, max_loop)
            .maximum
            .to_string()
    ))
}
fn race(v: &Value) -> Result<Value, AdapterError> {
    let names = [
        "parentCancelled",
        "supervisorExpired",
        "normalCompleted",
        "watchdogClaimed",
    ];
    keys(v, &names)?;
    let get = |key| {
        field(v, key)?
            .as_bool()
            .ok_or_else(|| AdapterError::Decode(key.into()))
    };
    let result = resolve_outcome_race(
        get(names[0])?,
        get(names[1])?,
        get(names[2])?,
        get(names[3])?,
    );
    Ok(json!(match result {
        RaceOutcome::ParentCancel => "parentCancel",
        RaceOutcome::SupervisorDeadline => "supervisorDeadline",
        RaceOutcome::NormalCompletion => "normalComplete",
        RaceOutcome::WatchdogClaim => "watchdogRecovery",
        RaceOutcome::Pending => "pending",
    }))
}
fn choices(v: &Value) -> Result<(Vec<usize>, usize), AdapterError> {
    if v.get("candidate").is_some() {
        keys(v, &["excess", "current", "candidate"])?;
        let current = field(v, "current")?;
        let mut values = Vec::new();
        if !current.is_null() {
            let n = usize::try_from(nat(current)?)
                .map_err(|_| AdapterError::Domain("current".into()))?;
            if n < 4096 {
                return Err(AdapterError::Domain("current must be eligible".into()));
            }
            values.push(n);
        }
        values.push(usize_num(v, "candidate")?);
        Ok((values, usize_num(v, "excess")?))
    } else {
        keys(v, &["budget", "totalBytes", "candidates"])?;
        let budget = usize_num(v, "budget")?;
        let total = usize_num(v, "totalBytes")?;
        let values = field(v, "candidates")?
            .as_array()
            .ok_or_else(|| AdapterError::Decode("candidates".into()))?
            .iter()
            .map(|v| usize::try_from(nat(v)?).map_err(|_| AdapterError::Domain("candidate".into())))
            .collect::<Result<Vec<_>, _>>()?;
        Ok((values, total.saturating_sub(budget)))
    }
}
fn select(v: &Value) -> Result<Value, AdapterError> {
    let (values, excess) = choices(v)?;
    Ok(json!(choose_spill_candidate(&values, excess)))
}
fn prefer(v: &Value) -> Result<Value, AdapterError> {
    select(v)
}
fn spill_step(v: &Value) -> Result<Value, AdapterError> {
    select(v)
}
fn selected_length(args: &Value, actual: &Value, expected: &Value) -> bool {
    let Ok((values, _)) = choices(args) else {
        return false;
    };
    match actual.as_u64() {
        Some(index) => usize::try_from(index)
            .ok()
            .and_then(|i| values.get(i))
            .is_some_and(|length| json!(length.to_string()) == *expected),
        None => actual.is_null() && expected.is_null(),
    }
}
