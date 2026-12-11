use super::{ResearchDrones, ResearchThreadStore, ThreadError, ThreadStatus, TurnRole};
use crate::{
    archetypes::ResearchAnswer,
    ids::{DroneId, ThreadRef},
    launcher::{StructuredTurn, TurnKind, TurnRunner},
};
use noko_knowledge::{KnowledgeStore, NoteId};
use noko_redact::Redactor;
use noko_search::{
    SearchIndex,
    retrieve::{RetrievalQuery, SearchScope},
};
use noko_tasks::{TaskStore, TopicId, WorkItemId, WorkItemKind};
use std::{collections::HashSet, sync::Arc, time::Duration};

/// Answer and source identifiers from a research turn.
#[derive(Debug, Clone)]
pub struct ResearchTurn {
    pub thread_ref: ThreadRef,
    pub answer_markdown: String,
    pub citations: Vec<String>,
    pub drone_refs: Vec<DroneId>,
}

#[derive(Debug, thiserror::Error)]
pub enum AskError {
    #[error(transparent)]
    Thread(#[from] ThreadError),
    #[error(transparent)]
    Search(#[from] noko_search::SearchError),
    #[error(transparent)]
    Knowledge(#[from] noko_knowledge::KnowledgeError),
    #[error(transparent)]
    Task(#[from] noko_tasks::TaskError),
    #[error(transparent)]
    Turn(#[from] crate::launcher::TurnError),
    #[error(transparent)]
    Json(#[from] serde_json::Error),
    #[error("thread is closed or belongs to another topic")]
    TopicMismatch,
    #[error("answer cites a document outside retrieved sources")]
    InvalidCitation,
    #[error("research drone execution is unavailable")]
    DroneUnavailable,
    #[error("research drone failed: {0}")]
    Drone(String),
    #[error("research round limit exceeded")]
    RoundLimit,
}

/// Retrieval, redaction and answer generation over the local stores.
pub struct ResearchEngine<'a> {
    pub threads: &'a ResearchThreadStore,
    pub search: &'a SearchIndex,
    pub tasks: &'a dyn TaskStore,
    pub knowledge: &'a dyn KnowledgeStore,
    pub turns: Arc<dyn TurnRunner>,
    pub redactor: Redactor,
    pub drones: Option<&'a ResearchDrones>,
}
impl ResearchEngine<'_> {
    /// Create a handoff reference without generating an answer.
    pub fn handoff(&self, topic: &TopicId, question: &str) -> Result<ThreadRef, AskError> {
        let thread = self.threads.create(topic)?;
        self.threads
            .append(thread, TurnRole::User, question, &[], None)?;
        Ok(thread)
    }
    /// Retrieve topic-authorized material and ask the research turn runner.
    pub async fn ask(
        &self,
        thread: Option<ThreadRef>,
        topic: &TopicId,
        question: &str,
        scope: &[TopicId],
    ) -> Result<ResearchTurn, AskError> {
        let mut thread = thread;
        let mut created = false;
        let result = self
            .ask_inner(&mut thread, &mut created, topic, question, scope)
            .await;
        if result.is_err()
            && created
            && let Some(id) = thread
        {
            self.threads.mark_failed(id)?;
        }
        result
    }

    async fn ask_inner(
        &self,
        thread: &mut Option<ThreadRef>,
        created: &mut bool,
        topic: &TopicId,
        question: &str,
        scope: &[TopicId],
    ) -> Result<ResearchTurn, AskError> {
        if let Some(id) = *thread {
            let t = self.threads.get(id)?.ok_or(ThreadError::NotFound)?;
            if t.topic != *topic || t.status != ThreadStatus::Open || t.chat_log_note.is_some() {
                return Err(AskError::TopicMismatch);
            }
        }
        let general = TopicId::new("topic:general")?;
        let allowed: Vec<String> = scope
            .iter()
            .filter(|id| **id == *topic || **id == general)
            .map(ToString::to_string)
            .collect();
        let query = RetrievalQuery {
            text: question.into(),
            topic: None,
            allowed_topics: allowed.clone(),
            classes: vec![],
            limit: 20,
            expand_graph: false,
            scope: SearchScope::All,
        };
        let hits = self.search.retrieve(&query, &[])?;
        let mut snippets = Vec::new();
        let mut remaining = 32 * 1024;
        for hit in hits.into_iter().take(20) {
            let Some((kind, id)) = hit.doc_key.split_once(':') else {
                continue;
            };
            let Ok(id) = uuid::Uuid::parse_str(id) else {
                continue;
            };
            let value = match kind {
                "note" => self
                    .knowledge
                    .get_note(NoteId(id))?
                    .filter(|note| note.topic.as_ref().is_some_and(|t| allowed.contains(t)))
                    .map(|n| n.body_markdown),
                "item" => {
                    let id = WorkItemId(id);
                    if let Some(item) = self.tasks.get_item(&id)? {
                        let topic_item = if item.kind == WorkItemKind::Topic {
                            Some(id)
                        } else {
                            self.tasks.primary_ancestor_topic(&id)?
                        };
                        let source_topic = match topic_item {
                            Some(id) => self.tasks.get_topic_config(&id)?,
                            None => None,
                        };
                        if source_topic.is_some_and(|t| allowed.contains(&t.to_string())) {
                            Some(item.title)
                        } else {
                            None
                        }
                    } else {
                        None
                    }
                }
                _ => None,
            };
            if let Some(value) = value {
                let value = self.redactor.redact_str(&value);
                let mut end = value.len().min(remaining);
                while !value.is_char_boundary(end) {
                    end -= 1;
                }
                remaining -= end;
                snippets.push(serde_json::json!({"doc_key":hit.doc_key,"text":&value[..end]}));
                if remaining == 0 {
                    break;
                }
            }
        }
        let safe_question = self.redactor.redact_str(question);
        let mut drone_outputs = Vec::new();
        let mut drone_refs = Vec::new();
        let mut answer = None;
        for round in 0..3 {
            let response = self.turns.run_structured(StructuredTurn {
                kind: TurnKind::ResearchAnswer,
                topic: topic.clone(),
                input: serde_json::json!({"question":safe_question,"snippets":snippets,"drone_outputs":drone_outputs}),
                timeout: Duration::from_secs(120),
            }).await?;
            let current: ResearchAnswer = serde_json::from_value(response)?;
            if !current.needs_research_drone {
                answer = Some(current);
                break;
            }
            if round == 2 || drone_refs.len() >= 2 {
                return Err(AskError::RoundLimit);
            }
            if !scope.contains(topic) {
                return Err(AskError::TopicMismatch);
            }
            let drones = self.drones.ok_or(AskError::DroneUnavailable)?;
            let config = self
                .tasks
                .get_topic(topic)?
                .ok_or(AskError::DroneUnavailable)?;
            let plan = self.redactor.redact_str(&current.research_plan);
            let (id, output_ref, output) = drones
                .run(config, &plan, crate::archetypes::ArchetypeKind::ReadonlyQa)
                .await
                .map_err(AskError::Drone)?;
            drone_refs.push(id);
            let thread_id = match *thread {
                Some(id) => {
                    let records = self.threads.turns(id)?;
                    let pending = records
                        .iter()
                        .rev()
                        .find(|turn| turn.role != TurnRole::DroneRef)
                        .is_some_and(|turn| {
                            turn.role == TurnRole::User && turn.text == safe_question
                        });
                    if !pending {
                        self.threads
                            .append(id, TurnRole::User, question, &[], None)?;
                    }
                    id
                }
                None => {
                    let id = self.threads.create(topic)?;
                    *thread = Some(id);
                    *created = true;
                    self.threads
                        .append(id, TurnRole::User, question, &[], None)?;
                    id
                }
            };
            self.threads.append(
                thread_id,
                TurnRole::DroneRef,
                &output_ref.to_string(),
                &[],
                Some(id),
            )?;
            // The output may end midway through a secret at the read limit.
            // The streaming redactor masks a final suffix that could be a prefix.
            let mut stream = self.redactor.stream();
            let mut redacted = stream.push(&output);
            redacted.push_str(&stream.finish());
            let mut end = redacted.len().min(32 * 1024);
            while !redacted.is_char_boundary(end) {
                end -= 1;
            }
            redacted.truncate(end);
            drone_outputs.push(redacted);
        }
        let answer = answer.ok_or(AskError::RoundLimit)?;
        let source_keys: HashSet<&str> = snippets
            .iter()
            .filter_map(|s| s.get("doc_key").and_then(serde_json::Value::as_str))
            .collect();
        if answer
            .cited_doc_keys
            .iter()
            .any(|key| !source_keys.contains(key.as_str()))
        {
            return Err(AskError::InvalidCitation);
        }
        let answer_markdown = self.redactor.redact_str(&answer.answer_markdown);
        let thread = match *thread {
            Some(id) => id,
            None => {
                let id = self.threads.create(topic)?;
                *thread = Some(id);
                *created = true;
                id
            }
        };
        let pending = self
            .threads
            .turns(thread)?
            .iter()
            .rev()
            .find(|turn| turn.role != TurnRole::DroneRef)
            .is_some_and(|turn| turn.role == TurnRole::User && turn.text == safe_question);
        if !pending {
            self.threads
                .append(thread, TurnRole::User, question, &[], None)?;
        }
        self.threads.append(
            thread,
            TurnRole::Bot,
            &answer_markdown,
            &answer.cited_doc_keys,
            None,
        )?;
        Ok(ResearchTurn {
            thread_ref: thread,
            answer_markdown,
            citations: answer.cited_doc_keys,
            drone_refs,
        })
    }
}
