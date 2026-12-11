use tantivy::schema::{
    FacetOptions, Field, IndexRecordOption, STORED, STRING, Schema, TextFieldIndexing, TextOptions,
};

/// Current on-disk search schema version.
// Version 3 reindexes topicless documents with the local-owner facet.
pub const SCHEMA_VERSION: u32 = 3;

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
            },
        )
    }
}

/// Encode an authorized topic or local-owner scope as a facet.
#[must_use]
pub fn topic_facet(value: &str) -> tantivy::schema::Facet {
    tantivy::schema::Facet::from_path(["topic", value])
}
