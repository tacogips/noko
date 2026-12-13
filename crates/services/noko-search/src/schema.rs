#![forbid(unsafe_code)]

use tantivy::schema::{
    FacetOptions, Field, IndexRecordOption, STORED, STRING, Schema, TextFieldIndexing, TextOptions,
};

/// Current on-disk search schema version.
pub const SCHEMA_VERSION: u32 = 4;

/// Authorization scope for documents without a topic.
pub const LOCAL_OWNER_SCOPE: &str = "owner:local";

#[derive(Clone, Copy)]
pub(crate) struct SearchSchema {
    pub doc_key: Field,
    pub kind: Field,
    pub topic: Field,
    pub class: Field,
    pub library: Field,
    pub title: Field,
    pub body: Field,
    pub updated_at: Field,
    pub memory_source: Field,
    pub memory_id: Field,
    pub workflow_id: Field,
    pub entry_id: Field,
    pub raw_trigrams: Field,
}

impl SearchSchema {
    pub fn build() -> (Schema, Self) {
        let mut builder = Schema::builder();
        let doc_key = builder.add_text_field("doc_key", STRING | STORED);
        let kind = builder.add_text_field("kind", STRING | STORED);
        let facet = FacetOptions::default().set_stored();
        let topic = builder.add_facet_field("topic", facet.clone());
        let class = builder.add_facet_field("class", facet.clone());
        let library = builder.add_facet_field("library", facet);
        let text = TextOptions::default().set_stored().set_indexing_options(
            TextFieldIndexing::default()
                .set_tokenizer("noko_text")
                .set_index_option(IndexRecordOption::WithFreqsAndPositions),
        );
        let title = builder.add_text_field("title", text.clone());
        let body = builder.add_text_field("body", text);
        let updated_at = builder.add_text_field("updated_at", STRING | STORED);
        let memory_source = builder.add_text_field("memory_source", STRING | STORED);
        let memory_id = builder.add_text_field("memory_id", STRING | STORED);
        let workflow_id = builder.add_text_field("workflow_id", STRING | STORED);
        let entry_id = builder.add_i64_field("entry_id", STORED);
        let raw = TextOptions::default().set_indexing_options(
            TextFieldIndexing::default()
                .set_tokenizer("noko_raw_trigram")
                .set_index_option(IndexRecordOption::WithFreqsAndPositions),
        );
        let raw_trigrams = builder.add_text_field("raw_trigrams", raw);
        (
            builder.build(),
            Self {
                doc_key,
                kind,
                topic,
                class,
                library,
                title,
                body,
                updated_at,
                memory_source,
                memory_id,
                workflow_id,
                entry_id,
                raw_trigrams,
            },
        )
    }
}

/// Encode an authorized topic or local-owner scope as a facet.
#[must_use]
pub fn topic_facet(value: &str) -> tantivy::schema::Facet {
    tantivy::schema::Facet::from_path(["topic", value])
}
