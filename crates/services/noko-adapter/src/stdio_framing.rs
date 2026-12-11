//! Riela's standard I/O node protocol (`LocalWorkflowStdioNodeExecutor`).
//!
//! A command or container node receives one JSON line on stdin and publishes at
//! most one JSON object, written as one JSONL record on stdout. Riela retains
//! output without a bound; Noko bounds every stream and never publishes a
//! partial record.

use noko_redact::Redactor;
use noko_runner::dispatch::stdio::NO_OUTPUT_KEY;
pub(crate) use noko_sandbox::{
    MAX_STDIO_INPUT, MAX_STDIO_STDERR, MAX_STDIO_STDOUT, MAX_STDIO_TOTAL,
};
use serde_json::{Map, Value};

/// The `nodeType` of a standard I/O node.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum StdioKind {
    Command,
    Container,
}

impl StdioKind {
    pub(crate) fn name(self) -> &'static str {
        match self {
            Self::Command => "command",
            Self::Container => "container",
        }
    }
}

/// Identity and data of one invocation.
#[derive(Debug, Default)]
pub(crate) struct Invocation {
    pub workflow_id: String,
    pub workflow_execution_id: String,
    pub step_id: String,
    pub node_id: String,
    pub execution_index: u64,
    pub variables: Map<String, Value>,
    pub input: Map<String, Value>,
}

impl Invocation {
    /// The variables Riela sets for the process of a command node. A container
    /// guest does not receive them, as in Riela.
    pub(crate) fn environment(&self) -> [(&'static str, String); 4] {
        [
            ("RIELA_WORKFLOW_ID", self.workflow_id.clone()),
            (
                "RIELA_WORKFLOW_EXECUTION_ID",
                self.workflow_execution_id.clone(),
            ),
            ("RIELA_NODE_ID", self.node_id.clone()),
            (
                "RIELA_NODE_EXEC_ID",
                format!("{}#{}", self.step_id, self.execution_index),
            ),
        ]
    }

    /// The invocation envelope as one newline-terminated JSON record. Node
    /// memory and loop policy are not offered to standard I/O nodes.
    pub(crate) fn line(&self, kind: StdioKind) -> Result<Vec<u8>, String> {
        let mut envelope = serde_json::json!({
            "workflowId": self.workflow_id,
            "workflowExecutionId": self.workflow_execution_id,
            "stepId": self.step_id,
            "nodeId": self.node_id,
            "executionIndex": self.execution_index,
            "nodeType": kind.name(),
            "variables": self.variables,
            "input": self.input,
            "availableMemories": [],
        });
        envelope.sort_all_objects();
        let mut line = serde_json::to_vec(&envelope)
            .map_err(|_| "failed to encode stdio node input".to_owned())?;
        line.push(b'\n');
        if line.len() as u64 > MAX_STDIO_INPUT {
            return Err(format!(
                "{} node input exceeds the {MAX_STDIO_INPUT} byte limit",
                kind.name()
            ));
        }
        Ok(line)
    }
}

/// The captured result of a node process.
pub(crate) struct Captured<'a> {
    pub exit_code: i32,
    pub stdout: &'a [u8],
    pub stderr: &'a [u8],
}

/// The published object, or `None` when stdout holds no record.
///
/// Oversized stdout fails first. A nonzero exit then fails with the trimmed
/// stderr, whatever stdout holds. Every
/// string and key of the object, and the failure text, is redacted.
pub(crate) fn output(
    kind: StdioKind,
    node_id: &str,
    captured: &Captured<'_>,
    redactor: &Redactor,
) -> Result<Option<Map<String, Value>>, String> {
    let kind = kind.name();
    // Checked first: an overflowing process may have been stopped for it, and
    // its exit status then says nothing about the node.
    if captured.stdout.len() as u64 > MAX_STDIO_STDOUT {
        return Err(format!(
            "{kind} node stdout exceeded the {MAX_STDIO_STDOUT} byte limit"
        ));
    }
    if captured.exit_code != 0 {
        let stderr = redactor.redact_str(&String::from_utf8_lossy(captured.stderr));
        return Err(format!(
            "{kind} node '{node_id}' failed with exit code {}: {}",
            captured.exit_code,
            stderr.trim()
        ));
    }
    let stdout = String::from_utf8_lossy(captured.stdout);
    // JSONL records are separated by line feeds only.
    let mut records = stdout
        .split('\n')
        .map(str::trim)
        .filter(|record| !record.is_empty());
    let Some(record) = records.next() else {
        return Ok(None);
    };
    if records.next().is_some() {
        return Err(format!(
            "{kind} node stdout must contain at most one JSONL output record"
        ));
    }
    let value: Value = serde_json::from_str(record).map_err(|error| {
        format!(
            "{kind} node stdout must contain valid JSONL: {}",
            redactor.redact_str(&error.to_string())
        )
    })?;
    let Value::Object(object) = value else {
        return Err(format!(
            "{kind} node stdout JSONL output must contain a top-level JSON object"
        ));
    };
    if object.contains_key(NO_OUTPUT_KEY) {
        return Err(format!(
            "{kind} node stdout must not set the reserved key '{NO_OUTPUT_KEY}'"
        ));
    }
    Ok(Some(redact_object(object, redactor)))
}

fn redact_object(object: Map<String, Value>, redactor: &Redactor) -> Map<String, Value> {
    object
        .into_iter()
        .map(|(key, value)| (redactor.redact_str(&key), redact_value(value, redactor)))
        .collect()
}

fn redact_value(value: Value, redactor: &Redactor) -> Value {
    match value {
        Value::String(text) => Value::String(redactor.redact_str(&text)),
        Value::Number(number) => {
            let text = number.to_string();
            let redacted = redactor.redact_str(&text);
            if redacted == text {
                Value::Number(number)
            } else {
                Value::String(redacted)
            }
        }
        Value::Array(items) => Value::Array(
            items
                .into_iter()
                .map(|item| redact_value(item, redactor))
                .collect(),
        ),
        Value::Object(object) => Value::Object(redact_object(object, redactor)),
        other => other,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn parse(exit_code: i32, stdout: &[u8], stderr: &str) -> Result<Option<Value>, String> {
        let mut redactor = Redactor::new();
        redactor.register_secret("invented-secret");
        output(
            StdioKind::Command,
            "greet",
            &Captured {
                exit_code,
                stdout,
                stderr: stderr.as_bytes(),
            },
            &redactor,
        )
        .map(|object| object.map(Value::Object))
    }

    #[test]
    fn one_record_becomes_the_payload_and_no_record_means_no_output() {
        for stdout in [
            "{\"a\":1}",
            "{\"a\":1}\n",
            "\n  {\"a\":1}\r\n\n",
            "{\"a\":1}\n   \n",
        ] {
            assert_eq!(
                parse(0, stdout.as_bytes(), "noise").unwrap(),
                Some(json!({"a":1})),
                "{stdout:?}"
            );
        }
        for stdout in ["", "\n\n", "  \r\n"] {
            assert_eq!(parse(0, stdout.as_bytes(), "").unwrap(), None);
        }
        // A Unicode line separator is payload, not a record boundary.
        assert_eq!(
            parse(0, "{\"a\":\"x\u{2028}y\"}".as_bytes(), "").unwrap(),
            Some(json!({"a":"x\u{2028}y"}))
        );
    }

    #[test]
    fn invalid_records_are_rejected_with_riela_messages() {
        for (stdout, message) in [
            ("{\"a\":1}\n{\"b\":2}\n", "at most one JSONL output record"),
            ("progress\n{\"b\":2}\n", "at most one JSONL output record"),
            ("hello", "must contain valid JSONL"),
            ("{\"a\":", "must contain valid JSONL"),
            ("[1]", "top-level JSON object"),
            ("\"text\"", "top-level JSON object"),
            ("{\"$nokoStdioNoOutput\":true}", "reserved key"),
            ("{\"$nokoStdioNoOutput\":false,\"a\":1}", "reserved key"),
        ] {
            let error = parse(0, stdout.as_bytes(), "").unwrap_err();
            assert!(error.contains(message), "{stdout:?}: {error}");
            assert!(error.starts_with("command node stdout"), "{error}");
        }
    }

    #[test]
    fn a_failed_process_reports_stderr_and_discards_partial_output() {
        let error = parse(3, b"{\"a\":1}\n", "  broke: invented-secret\n").unwrap_err();
        assert_eq!(
            error,
            "command node 'greet' failed with exit code 3: broke: [REDACTED]"
        );
    }

    #[test]
    fn oversized_stdout_is_never_parsed() {
        let mut stdout = vec![b' '; MAX_STDIO_STDOUT as usize + 1];
        stdout[..2].copy_from_slice(b"{}");
        let error = parse(0, &stdout, "").unwrap_err();
        assert!(error.contains("exceeded"), "{error}");
        stdout.pop();
        assert_eq!(parse(0, &stdout, "").unwrap(), Some(json!({})));
    }

    #[test]
    fn secrets_are_removed_from_keys_values_and_nested_items() {
        let stdout = br#"{"invented-secret":["invented-secret",{"v":"a invented-secret"}],"n":7}"#;
        assert_eq!(
            parse(0, stdout, "").unwrap(),
            Some(json!({"[REDACTED]":["[REDACTED]",{"v":"a [REDACTED]"}],"n":7}))
        );
    }

    #[test]
    fn invocation_wire_sorts_nested_values() {
        let nested: Value = serde_json::from_str(r#"{"z":1,"a":{"z":2,"a":3}}"#).unwrap();
        let invocation = Invocation {
            input: nested.as_object().unwrap().clone(),
            ..Default::default()
        };
        assert_eq!(
            invocation.line(StdioKind::Command).unwrap().as_slice(),
            &b"{\"availableMemories\":[],\"executionIndex\":0,\"input\":{\"a\":{\"a\":3,\"z\":2},\"z\":1},\"nodeId\":\"\",\"nodeType\":\"command\",\"stepId\":\"\",\"variables\":{},\"workflowExecutionId\":\"\",\"workflowId\":\"\"}\n"[..]
        );
    }

    #[test]
    fn the_invocation_is_one_bounded_line_with_riela_fields() {
        let mut invocation = Invocation {
            workflow_id: "flow".into(),
            workflow_execution_id: "session".into(),
            step_id: "step".into(),
            node_id: "node".into(),
            execution_index: 2,
            variables: json!({"name":"a\nb"}).as_object().unwrap().clone(),
            input: json!({"upstream":true}).as_object().unwrap().clone(),
        };
        let line = invocation.line(StdioKind::Container).unwrap();
        assert_eq!(line.iter().filter(|byte| **byte == b'\n').count(), 1);
        assert_eq!(line.last(), Some(&b'\n'));
        assert_eq!(
            serde_json::from_slice::<Value>(&line).unwrap(),
            json!({"workflowId":"flow","workflowExecutionId":"session","stepId":"step",
                "nodeId":"node","executionIndex":2,"nodeType":"container",
                "variables":{"name":"a\nb"},"input":{"upstream":true},"availableMemories":[]})
        );
        assert_eq!(
            invocation.environment()[3],
            ("RIELA_NODE_EXEC_ID", "step#2".to_owned())
        );
        invocation.variables.insert(
            "large".into(),
            Value::String("x".repeat(MAX_STDIO_INPUT as usize)),
        );
        let error = invocation.line(StdioKind::Command).unwrap_err();
        assert!(error.contains("input exceeds"), "{error}");
    }
}
