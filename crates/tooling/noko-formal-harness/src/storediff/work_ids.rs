//! Stable bidirectional identifiers for a work-store adapter instance.
use serde_json::{Value, json};
use std::collections::{BTreeMap, BTreeSet};

#[derive(Default)]
pub(super) struct Domain {
    forward: BTreeMap<String, String>,
    reverse: BTreeMap<String, String>,
}
impl Domain {
    fn register(&mut self, raw: &str) {
        if self.forward.contains_key(raw) {
            return;
        }
        let numeric = raw
            .parse::<i64>()
            .ok()
            .filter(|n| *n >= 0 && n.to_string() == raw)
            .map(|n| n.to_string());
        let canonical = numeric
            .filter(|n| !self.reverse.contains_key(n))
            .unwrap_or_else(|| {
                (0_i64..)
                    .map(|n| n.to_string())
                    .find(|n| !self.reverse.contains_key(n))
                    .expect("identifier space exhausted")
            });
        self.forward.insert(raw.to_owned(), canonical.clone());
        self.reverse.insert(canonical, raw.to_owned());
    }
    pub(super) fn resolve(&self, id: u64) -> String {
        let canonical = id.to_string();
        self.reverse.get(&canonical).cloned().unwrap_or(canonical)
    }
}
#[derive(Default)]
pub(super) struct IdMaps {
    pub(super) tasks: Domain,
    pub(super) attempts: Domain,
    pub(super) decisions: Domain,
    pub(super) handovers: Domain,
}
impl IdMaps {
    pub(super) fn project(&mut self, state: &mut Value) {
        let ids = |tables: &[&str], fields: &[&str]| {
            let mut values = BTreeSet::new();
            for table in [
                "tasks",
                "attempts",
                "leases",
                "cancellations",
                "appliedDecisions",
                "handovers",
            ] {
                for row in state[table].as_array().into_iter().flatten() {
                    if tables.contains(&table)
                        && let Some(id) = row[0].as_str()
                    {
                        values.insert(id.to_owned());
                    }
                    for field in fields {
                        if let Some(id) = row[1][*field].as_str() {
                            values.insert(id.to_owned());
                        }
                    }
                }
            }
            values
        };
        for (tables, fields, domain) in [
            (&["tasks"][..], &["taskId"][..], &mut self.tasks),
            (
                &["attempts", "leases", "cancellations"][..],
                &["attemptId", "successor"][..],
                &mut self.attempts,
            ),
            (
                &["appliedDecisions"][..],
                &["decisionId"][..],
                &mut self.decisions,
            ),
            (&["handovers"][..], &["handoverId"][..], &mut self.handovers),
        ] {
            let values = ids(tables, fields);
            // Reserve canonical numeric spellings before allocating other IDs.
            for id in values.iter().filter(|id| id.parse::<i64>().is_ok()) {
                domain.register(id);
            }
            for id in &values {
                domain.register(id);
            }
        }
        for (table, domain) in [
            ("tasks", &self.tasks),
            ("attempts", &self.attempts),
            ("leases", &self.attempts),
            ("cancellations", &self.attempts),
            ("appliedDecisions", &self.decisions),
            ("handovers", &self.handovers),
        ] {
            if let Some(rows) = state[table].as_array_mut() {
                for row in rows {
                    if let Some(id) = row[0].as_str().and_then(|id| domain.forward.get(id)) {
                        row[0] = json!(id);
                    }
                    for (field, domain) in [
                        ("taskId", &self.tasks),
                        ("attemptId", &self.attempts),
                        ("successor", &self.attempts),
                        ("decisionId", &self.decisions),
                        ("handoverId", &self.handovers),
                    ] {
                        if let Some(id) =
                            row[1][field].as_str().and_then(|id| domain.forward.get(id))
                        {
                            row[1][field] = json!(id);
                        }
                    }
                }
            }
        }
    }
}
