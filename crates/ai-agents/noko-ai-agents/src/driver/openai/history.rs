//! Bounded in-memory conversation history for stateless vendor APIs.
//!
//! Anthropic, Gemini and OpenRouter keep no server-side conversation, so every
//! request must replay the earlier turns. History is kept in whole user and
//! assistant pairs so the wire roles always alternate.
use serde_json::Value;
use std::collections::VecDeque;

/// Most prior turns replayed with a request.
pub(super) const MAX_HISTORY_TURNS: usize = 32;
/// Most serialized bytes of prior turns replayed with a request.
pub(super) const MAX_HISTORY_BYTES: usize = 4 * 1024 * 1024;

struct Turn {
    user: Value,
    assistant: Value,
    bytes: usize,
}

/// A user message awaiting the assistant reply that completes its turn.
pub(super) struct PendingTurn {
    pub(super) user: Value,
    /// The same message without attachments, used when `user` is too large to keep.
    pub(super) user_text_only: Value,
}

#[derive(Default)]
pub(super) struct History {
    turns: VecDeque<Turn>,
    bytes: usize,
}

impl History {
    /// Prior messages, oldest first, followed by `current`.
    pub(super) fn messages_with(&self, current: &Value) -> Vec<Value> {
        self.turns
            .iter()
            .flat_map(|turn| [turn.user.clone(), turn.assistant.clone()])
            .chain([current.clone()])
            .collect()
    }

    /// Record a completed turn and evict the oldest turns beyond the bounds.
    ///
    /// A turn that cannot fit even without attachments clears the history, so
    /// that later requests never replay a conversation with a hole in it.
    pub(super) fn record(&mut self, pending: PendingTurn, assistant: Value) {
        let assistant_bytes = serialized_len(&assistant);
        let mut user = pending.user;
        let mut bytes = serialized_len(&user).saturating_add(assistant_bytes);
        if bytes > MAX_HISTORY_BYTES {
            user = pending.user_text_only;
            bytes = serialized_len(&user).saturating_add(assistant_bytes);
        }
        if bytes > MAX_HISTORY_BYTES {
            self.turns.clear();
            self.bytes = 0;
            return;
        }
        self.turns.push_back(Turn {
            user,
            assistant,
            bytes,
        });
        self.bytes = self.bytes.saturating_add(bytes);
        while self.turns.len() > MAX_HISTORY_TURNS || self.bytes > MAX_HISTORY_BYTES {
            let Some(oldest) = self.turns.pop_front() else {
                break;
            };
            self.bytes = self.bytes.saturating_sub(oldest.bytes);
        }
    }
}

fn serialized_len(value: &Value) -> usize {
    value.to_string().len()
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn turn(text: &str) -> PendingTurn {
        PendingTurn {
            user: json!({"role":"user","content":text}),
            user_text_only: json!({"role":"user","content":text}),
        }
    }

    fn reply() -> Value {
        json!({"role":"assistant","content":"ok"})
    }

    #[test]
    fn evicts_oldest_whole_turns_beyond_the_turn_bound() {
        let mut history = History::default();
        for index in 0..MAX_HISTORY_TURNS + 3 {
            history.record(turn(&index.to_string()), reply());
        }
        let messages = history.messages_with(&json!({"role":"user","content":"now"}));
        assert_eq!(messages.len(), MAX_HISTORY_TURNS * 2 + 1);
        assert_eq!(messages[0]["content"], "3");
        assert_eq!(messages[1]["role"], "assistant");
        assert_eq!(messages.last().unwrap()["content"], "now");
    }

    #[test]
    fn byte_bound_drops_old_turns_and_attachments() {
        let mut history = History::default();
        let large = "x".repeat(MAX_HISTORY_BYTES / 2);
        history.record(turn(&large), reply());
        history.record(turn(&large), reply());
        assert_eq!(history.messages_with(&Value::Null).len(), 3);

        let attachment = "y".repeat(MAX_HISTORY_BYTES + 1);
        history.record(
            PendingTurn {
                user: json!({"role":"user","content":attachment}),
                user_text_only: json!({"role":"user","content":"caption"}),
            },
            reply(),
        );
        let messages = history.messages_with(&Value::Null);
        assert_eq!(messages[messages.len() - 3]["content"], "caption");
        assert!(history.bytes <= MAX_HISTORY_BYTES);
    }

    #[test]
    fn a_turn_that_cannot_fit_clears_history() {
        let mut history = History::default();
        history.record(turn("a"), reply());
        history.record(turn(&"x".repeat(MAX_HISTORY_BYTES)), reply());
        assert_eq!(history.messages_with(&Value::Null).len(), 1);
        assert_eq!(history.bytes, 0);
    }
}
