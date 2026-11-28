//! Pure vulnerability triage over caller-supplied inputs.
use chrono::NaiveDate;
use serde_json::Value;
pub const FORBIDDEN_OVERRIDE_ENV_VARS: [&str; 3] = [
    "NOKO_AUDIT_INPUT",
    "NOKO_AUDIT_NOW",
    "NOKO_AUDIT_TRIAGE_FILE",
];
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TriageRow {
    pub crate_name: String,
    pub advisory: String,
    pub reachable: String,
    pub action: String,
    pub reason: String,
    pub review_date: String,
}
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TriageReport {
    pub advisories: Vec<String>,
}
#[derive(Debug, thiserror::Error)]
pub enum TriageError {
    #[error("audit: forbidden override environment variable set: {0}")]
    ForbiddenOverrideEnv(String),
    #[error("audit: invalid data: {0}")]
    Invalid(String),
}
pub fn reject_forbidden_override_env(env: &[(String, String)]) -> Result<(), TriageError> {
    for (key, _) in env {
        if FORBIDDEN_OVERRIDE_ENV_VARS.contains(&key.as_str()) {
            return Err(TriageError::ForbiddenOverrideEnv(key.clone()));
        }
    }
    Ok(())
}
pub fn parse_triage_table(markdown: &str) -> Result<Vec<TriageRow>, TriageError> {
    let section = markdown
        .split_once("### 3.3 Active Vulnerability Triage Table")
        .ok_or_else(|| TriageError::Invalid("triage table missing".into()))?
        .1
        .split("\n### ")
        .next()
        .unwrap_or("")
        .split("\n## ")
        .next()
        .unwrap_or("");
    let mut rows = Vec::new();
    let mut header = false;
    for line in section
        .lines()
        .map(str::trim)
        .filter(|l| l.starts_with('|'))
    {
        let cells: Vec<_> = line.trim_matches('|').split('|').map(str::trim).collect();
        if cells.len() != 6 {
            return Err(TriageError::Invalid("malformed triage row".into()));
        }
        if cells[0] == "Crate" {
            header = true;
            continue;
        }
        if cells[0].starts_with('-') || cells[0].starts_with("(none recorded yet;") {
            continue;
        }
        rows.push(TriageRow {
            crate_name: cells[0].into(),
            advisory: cells[1].into(),
            reachable: cells[2].into(),
            action: cells[3].into(),
            reason: cells[4].into(),
            review_date: cells[5].into(),
        });
    }
    if !header {
        return Err(TriageError::Invalid("triage header missing".into()));
    }
    Ok(rows)
}
pub fn evaluate_audit(
    audit_json: &str,
    triage_rows: &[TriageRow],
    today_utc: NaiveDate,
    env: &[(String, String)],
    production_mode: bool,
) -> Result<TriageReport, TriageError> {
    if production_mode {
        reject_forbidden_override_env(env)?;
    }
    let audit: Value =
        serde_json::from_str(audit_json).map_err(|e| TriageError::Invalid(e.to_string()))?;
    if audit
        .get("error")
        .is_some_and(|v| !v.is_null() && v != false)
        || audit
            .get("errors")
            .is_some_and(|v| !v.is_null() && v.as_array().is_none_or(|a| !a.is_empty()))
    {
        return Err(TriageError::Invalid("scanner error".into()));
    }
    let list = audit
        .get("vulnerabilities")
        .and_then(|v| v.get("list"))
        .and_then(Value::as_array)
        .ok_or_else(|| TriageError::Invalid("missing vulnerabilities list".into()))?;
    let id_re = regex::Regex::new(r"^RUSTSEC-[0-9]{4}-[0-9]{4,}$")
        .map_err(|e| TriageError::Invalid(e.to_string()))?;
    for row in triage_rows {
        if !id_re.is_match(&row.advisory)
            || row.reason.trim().is_empty()
            || !matches!(row.reachable.as_str(), "yes" | "no")
        {
            return Err(TriageError::Invalid(format!(
                "invalid row {}",
                row.advisory
            )));
        }
        let date = NaiveDate::parse_from_str(&row.review_date, "%Y-%m-%d")
            .map_err(|_| TriageError::Invalid(format!("invalid review date {}", row.advisory)))?;
        if row.review_date != date.format("%Y-%m-%d").to_string()
            || row.action != "accept"
            || date < today_utc
        {
            return Err(TriageError::Invalid(format!(
                "unacceptable triage {}",
                row.advisory
            )));
        }
    }
    let mut advisories = Vec::new();
    for item in list {
        let id = item
            .pointer("/advisory/id")
            .and_then(Value::as_str)
            .ok_or_else(|| TriageError::Invalid("missing advisory id".into()))?;
        if !id_re.is_match(id) {
            return Err(TriageError::Invalid(format!("invalid advisory {id}")));
        }
        if !triage_rows
            .iter()
            .any(|r| r.advisory == id && r.action == "accept")
        {
            return Err(TriageError::Invalid(format!("unmatched advisory {id}")));
        }
        advisories.push(id.to_owned());
    }
    Ok(TriageReport { advisories })
}
