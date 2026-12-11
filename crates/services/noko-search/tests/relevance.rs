use std::collections::BTreeSet;
use std::future::Future;
use std::task::{Context, Poll, Waker};

use noko_search::relevance::{
    MockRelevanceFilter, RelevanceFilter, RelevanceItem, validate_jev_output,
};

fn item(id: &str, score_milli: i32) -> RelevanceItem {
    RelevanceItem {
        id: id.into(),
        score_milli,
    }
}

#[test]
fn jev_rejects_out_of_range_scores() {
    let allowed = BTreeSet::from(["a".into()]);
    assert_eq!(
        validate_jev_output(
            &allowed,
            0,
            vec![item("a", -1), item("a", 1001), item("a", 1000)]
        ),
        vec![item("a", 1000)]
    );
}

#[test]
fn jev_rejects_injected_ids() {
    let allowed = BTreeSet::from(["a".into()]);
    assert_eq!(
        validate_jev_output(&allowed, 0, vec![item("evil", 900), item("a", 500)]),
        vec![item("a", 500)]
    );
}

#[test]
fn jev_vectors_match_lean() {
    let allowed = BTreeSet::from(["1".into(), "2".into()]);
    assert_eq!(
        validate_jev_output(
            &allowed,
            500,
            vec![
                item("1", 500),
                item("2", 1000),
                item("1", 499),
                item("2", 1001),
                item("3", 750),
            ]
        ),
        vec![item("1", 500), item("2", 1000)]
    );
    assert!(validate_jev_output(&BTreeSet::new(), 0, vec![item("1", 0)]).is_empty());
}

#[test]
fn mock_filter_reranks() {
    let mut context = Context::from_waker(Waker::noop());
    let filter = MockRelevanceFilter;
    let mut future = filter.filter_and_rerank(
        "query",
        vec![item("b", 800), item("a", 800), item("c", 200)],
        300,
    );
    match Future::poll(future.as_mut(), &mut context) {
        Poll::Ready(items) => assert_eq!(items, vec![item("a", 800), item("b", 800)]),
        Poll::Pending => panic!("mock must complete immediately"),
    }
}
