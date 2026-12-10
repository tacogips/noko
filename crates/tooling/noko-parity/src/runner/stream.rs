// Streams use blank-line-delimited SSE data or newline-delimited JSON values.
pub(super) fn stream_events(output: &str) -> Vec<serde_json::Value> {
    let mut events = Vec::new();
    let mut data = Vec::new();
    for line in output
        .split_inclusive('\n')
        .filter(|line| line.ends_with('\n'))
    {
        let line = line.trim_end_matches(['\r', '\n']);
        if line.is_empty() {
            if !data.is_empty() {
                let event = data.join("\n");
                events.push(serde_json::from_str(&event).unwrap_or_else(|_| event.into()));
                data.clear();
            }
        } else if let Some(value) = line.strip_prefix("data:") {
            data.push(value.strip_prefix(' ').unwrap_or(value));
        } else if let Ok(value) = serde_json::from_str(line) {
            events.push(value);
        }
    }
    events
}
