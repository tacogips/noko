//! Select a bounded, corpus-independent set of matching authorized documents.
use std::collections::BTreeMap;
use tantivy::collector::{Collector, SegmentCollector};
use tantivy::schema::{Field, Value};
use tantivy::{DocAddress, DocId, Score, SegmentOrdinal, SegmentReader, TantivyDocument};

pub(crate) struct Candidates {
    pub key_field: Field,
    pub limit: usize,
}

pub(crate) struct SegmentCandidates {
    key_field: Field,
    limit: usize,
    segment: SegmentOrdinal,
    store: tantivy::store::StoreReader,
    docs: BTreeMap<String, DocAddress>,
    error: Option<tantivy::TantivyError>,
}

impl Collector for Candidates {
    type Fruit = Vec<DocAddress>;
    type Child = SegmentCandidates;

    fn for_segment(
        &self,
        segment: SegmentOrdinal,
        reader: &SegmentReader,
    ) -> tantivy::Result<Self::Child> {
        Ok(SegmentCandidates {
            key_field: self.key_field,
            limit: self.limit,
            segment,
            store: reader.get_store_reader(10)?,
            docs: BTreeMap::new(),
            error: None,
        })
    }
    fn requires_scoring(&self) -> bool {
        false
    }
    fn merge_fruits(
        &self,
        fruits: Vec<<Self::Child as SegmentCollector>::Fruit>,
    ) -> tantivy::Result<Self::Fruit> {
        let mut docs = BTreeMap::new();
        for fruit in fruits {
            let (part, error) = fruit;
            if let Some(error) = error {
                return Err(error);
            }
            docs.extend(part);
            while docs.len() > self.limit {
                docs.pop_last();
            }
        }
        Ok(docs.into_values().collect())
    }
}
impl SegmentCollector for SegmentCandidates {
    type Fruit = (BTreeMap<String, DocAddress>, Option<tantivy::TantivyError>);
    fn collect(&mut self, doc: DocId, _score: Score) {
        if self.error.is_some() {
            return;
        }
        match self.store.get::<TantivyDocument>(doc) {
            Ok(document) => {
                if let Some(key) = document.get_first(self.key_field).and_then(|v| v.as_str()) {
                    self.docs
                        .insert(key.to_owned(), DocAddress::new(self.segment, doc));
                    if self.docs.len() > self.limit {
                        self.docs.pop_last();
                    }
                }
            }
            Err(error) => self.error = Some(error),
        }
    }
    fn harvest(self) -> Self::Fruit {
        (self.docs, self.error)
    }
}
