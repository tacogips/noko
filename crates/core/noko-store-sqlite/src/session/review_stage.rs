//! Stable review-stage serialization and narrowly scoped legacy comparison.
use noko_session::StepExecution;

pub(super) fn encode(stage: &StepExecution) -> Result<String, serde_json::Error> {
    let mut stage = stage.clone();
    stage.input_snapshot.sort_all_objects();
    if let Some(output) = &mut stage.accepted_output {
        output.sort_all_objects();
    }
    stage.metadata.sort_all_objects();
    serde_json::to_string(&stage)
}

#[derive(Debug, PartialEq)]
enum Raw<'a> {
    Atom(&'a str),
    Array(Vec<Raw<'a>>),
    Object(Vec<(&'a str, String, Raw<'a>)>),
}

struct Parser<'a> {
    input: &'a str,
    pos: usize,
}

impl<'a> Parser<'a> {
    fn byte(&self) -> Option<u8> {
        self.input.as_bytes().get(self.pos).copied()
    }

    fn string(&mut self) -> Option<&'a str> {
        let start = self.pos;
        if self.byte()? != b'"' {
            return None;
        }
        self.pos += 1;
        while let Some(byte) = self.byte() {
            self.pos += 1;
            match byte {
                b'\\' => self.pos += 1,
                b'"' => return self.input.get(start..self.pos),
                _ => {}
            }
        }
        None
    }

    fn value(&mut self) -> Option<Raw<'a>> {
        match self.byte()? {
            b'{' => {
                self.pos += 1;
                let mut members = Vec::new();
                if self.byte()? != b'}' {
                    loop {
                        let raw_key = self.string()?;
                        let key: String = serde_json::from_str(raw_key).ok()?;
                        if members.iter().any(|(_, existing, _)| existing == &key) {
                            return None;
                        }
                        if self.byte()? != b':' {
                            return None;
                        }
                        self.pos += 1;
                        let value = self.value()?;
                        members.push((raw_key, key, value));
                        if self.byte()? != b',' {
                            break;
                        }
                        self.pos += 1;
                    }
                }
                if self.byte()? != b'}' {
                    return None;
                }
                self.pos += 1;
                Some(Raw::Object(members))
            }
            b'[' => {
                self.pos += 1;
                let mut items = Vec::new();
                if self.byte()? != b']' {
                    loop {
                        items.push(self.value()?);
                        if self.byte()? != b',' {
                            break;
                        }
                        self.pos += 1;
                    }
                }
                if self.byte()? != b']' {
                    return None;
                }
                self.pos += 1;
                Some(Raw::Array(items))
            }
            b'"' => Some(Raw::Atom(self.string()?)),
            _ => {
                let start = self.pos;
                while self
                    .byte()
                    .is_some_and(|b| !matches!(b, b',' | b']' | b'}'))
                {
                    self.pos += 1;
                }
                Some(Raw::Atom(self.input.get(start..self.pos)?))
            }
        }
    }
}

fn parse(input: &str) -> Option<Raw<'_>> {
    // Validate syntax and reject whitespace outside strings: encoded stages are compact.
    serde_json::from_str::<serde_json::Value>(input).ok()?;
    let mut parser = Parser { input, pos: 0 };
    let result = parser.value()?;
    (parser.pos == input.len()).then_some(result)
}

fn unordered(left: &Raw<'_>, right: &Raw<'_>) -> bool {
    match (left, right) {
        (Raw::Object(a), Raw::Object(b)) => {
            a.len() == b.len()
                && a.iter().all(|(raw, key, value)| {
                    b.iter().any(|(other_raw, other_key, other_value)| {
                        raw == other_raw && key == other_key && unordered(value, other_value)
                    })
                })
        }
        (Raw::Array(a), Raw::Array(b)) => {
            a.len() == b.len() && a.iter().zip(b).all(|(a, b)| unordered(a, b))
        }
        _ => left == right,
    }
}

pub(super) fn matches(stored: &str, expected: &str) -> bool {
    let (Some(Raw::Object(stored)), Some(Raw::Object(expected))) = (parse(stored), parse(expected))
    else {
        return false;
    };
    stored.len() == expected.len()
        && stored.iter().zip(&expected).all(
            |((raw, key, value), (other_raw, other_key, other_value))| {
                raw == other_raw
                    && key == other_key
                    && if matches!(
                        key.as_str(),
                        "inputSnapshot" | "acceptedOutput" | "metadata"
                    ) {
                        unordered(value, other_value)
                    } else {
                        value == other_value
                    }
            },
        )
}

#[cfg(test)]
mod tests {
    use super::matches;

    #[test]
    fn review_stage_encoder_matches_literal_feature_off_bytes() {
        let legacy = r#"{"executionId":"legacy-review","stepId":"step","nodeId":"node","attempt":1,"status":"running","failureKind":null,"failureReason":null,"inputSnapshot":{"z":{"y":2,"b":1},"a":0},"acceptedOutput":{"z":{"y":2,"b":1},"a":0},"outputDigest":null,"startedAt":"2020-01-01T00:00:00Z","completedAt":null,"tokens":0,"cost":0,"durationMs":0,"backend":null,"metadata":{"z":{"y":2,"b":1},"a":0}}"#;
        let canonical = r#"{"executionId":"legacy-review","stepId":"step","nodeId":"node","attempt":1,"status":"running","failureKind":null,"failureReason":null,"inputSnapshot":{"a":0,"z":{"b":1,"y":2}},"acceptedOutput":{"a":0,"z":{"b":1,"y":2}},"outputDigest":null,"startedAt":"2020-01-01T00:00:00Z","completedAt":null,"tokens":0,"cost":0,"durationMs":0,"backend":null,"metadata":{"a":0,"z":{"b":1,"y":2}}}"#;
        let mut stage: noko_session::StepExecution = serde_json::from_str(legacy).unwrap();
        stage.input_snapshot = serde_json::json!({"z": {"y": 2, "b": 1}, "a": 0});
        stage.accepted_output = Some(serde_json::json!({"z": {"y": 2, "b": 1}, "a": 0}));
        stage.metadata = serde_json::json!({"z": {"y": 2, "b": 1}, "a": 0});
        let encoded = super::encode(&stage).unwrap();
        assert_eq!(encoded, canonical);
        assert!(matches(legacy, &encoded));
    }

    #[test]
    fn review_stage_raw_order_and_rejections() {
        let expected =
            r#"{"inputSnapshot":{"a":1,"b":{"c":"a","d":1}},"metadata":{},"other":null}"#;
        let legacy = r#"{"inputSnapshot":{"b":{"d":1,"c":"a"},"a":1},"metadata":{},"other":null}"#;
        assert!(matches(legacy, expected));
        for bad in [
            r#"{"metadata":{},"inputSnapshot":{"a":1,"b":{"c":"a","d":1}},"other":null}"#,
            r#"{"inputSnapshot":{"a":1,"a":1,"b":{"c":"a","d":1}},"metadata":{},"other":null}"#,
            r#"{"inputSnapshot":{"a":1.0,"b":{"c":"a","d":1}},"metadata":{},"other":null}"#,
            r#"{"inputSnapshot":{"a":1,"b":{"c":"\u0061","d":1}},"metadata":{},"other":null}"#,
            r#"{"inputSnapshot": {"a":1,"b":{"c":"a","d":1}},"metadata":{},"other":null}"#,
            r#"{"inputSnapshot":{},"metadata":{}}"#,
            "not json",
        ] {
            assert!(!matches(bad, expected), "{bad}");
        }
    }
}
