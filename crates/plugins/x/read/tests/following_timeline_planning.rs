//! Admission and selected result contracts for the following timeline.

use std::time::Duration;

use noko_plugin_x_core::error::XErrorCode;
use noko_plugin_x_read::{
    graphql_read::Projection,
    recent_search::{RecentSearchPage, execute::ReadPage},
    sdk_reader::{PlannedRead, ProviderFailure, ReadPlan, plan_read},
};
use serde_json::{Value, json};

const TIMEOUT: Duration = Duration::from_secs(3);
const REMAINING: Duration = Duration::from_secs(2);

#[test]
fn default_and_explicit_bounds_produce_the_same_typed_plan() {
    let PlannedRead {
        plan: defaults,
        projection,
    } = plan_read(
        &json!({"operation":"followingTimeline"}),
        TIMEOUT,
        REMAINING,
    )
    .unwrap()
    .unwrap();
    assert!(projection.is_none());
    let explicit = json!({"operation":"followingTimeline","arguments":{
        "maxResults":10,"maxUsers":25,"maxResultsPerUser":10,"includePromoted":false,
    }});
    let explicit = plan_read(&explicit, TIMEOUT, REMAINING).unwrap().unwrap();
    assert_eq!(defaults, explicit.plan);
    let ReadPlan::FollowingTimeline(defaults) = defaults else {
        panic!("expected a following timeline");
    };
    assert_eq!(defaults.policy.timeout, REMAINING);
    assert_eq!(defaults.policy.retries, 0);
    assert_eq!(defaults.policy.provider_failure, ProviderFailure::Fail);
}

#[test]
fn legacy_aliases_and_structured_selection_share_a_typed_projection() {
    let literal = r#"
        { followingTimeline(maxResults: 1, maxUsers: 1, maxResultsPerUser: 5, includePromoted: true) {
            posts { id createdAt promotionStatus metrics { impressionCount repostCount } }
            pageInfo { resultCount }
        }}
    "#;
    let structured = json!({
        "operation":"followingTimeline","arguments":{
            "maxResults":1,"maxUsers":1,"maxResultsPerUser":5,"includePromoted":true
        },
        "selection":[
            "posts.id","posts.createdAt","posts.promotionStatus",
            "posts.metrics.impressionCount","posts.metrics.repostCount","pageInfo.resultCount"
        ],
        "providerFailure":"output"
    });
    let template = json!({"queryTemplate":literal,"providerFailure":"output"});
    let canonical = plan_read(&structured, TIMEOUT, REMAINING).unwrap().unwrap();
    let legacy = plan_read(&template, TIMEOUT, REMAINING).unwrap().unwrap();
    assert_eq!(canonical.plan, legacy.plan);
    let ReadPlan::FollowingTimeline(ref plan) = canonical.plan else {
        panic!("expected a following timeline");
    };
    assert_eq!(plan.policy.timeout, REMAINING);
    assert_eq!(plan.policy.provider_failure, ProviderFailure::Output);

    let page = RecentSearchPage::from_provider_payload(json!({"data":[{
        "id":"901","createdAt":"2026-06-23T03:15:00Z","promotionStatus":"UNKNOWN",
        "metrics":{"impressionCount":0,"repostCount":null,"likeCount":12},
        "text":"not selected","rawFixture":"provider-only"
    }]}))
    .unwrap();
    let canonical_projection = canonical
        .projection
        .unwrap()
        .project(ReadPage::FollowingTimeline(page.clone()))
        .unwrap();
    let legacy_projection = legacy
        .projection
        .unwrap()
        .project(ReadPage::FollowingTimeline(page.clone()))
        .unwrap();
    assert_eq!(canonical_projection, legacy_projection);
    assert_eq!(
        legacy_projection,
        json!({"data":{"followingTimeline":{
            "posts":[{"id":"901","createdAt":"2026-06-23T03:15:00Z","promotionStatus":"UNKNOWN",
                      "metrics":{"impressionCount":0,"repostCount":null}}],"pageInfo":{"resultCount":1}
        }}})
    );

    let (_, aliased) = Projection::plan(
        "{ timeline: followingTimeline { rows: posts { stats: metrics { views: impressionCount } } } }",
        TIMEOUT,
    ).unwrap();
    assert_eq!(
        aliased.project(ReadPage::FollowingTimeline(page)).unwrap(),
        json!({"data":{"timeline":{"rows":[{"stats":{"views":0}}]}}})
    );
}

#[test]
fn limit_exhaustion_and_invalid_shape_fail_before_execution() {
    for arguments in [
        json!({"maxResults":0}),
        json!({"maxResults":101}),
        json!({"maxUsers":0}),
        json!({"maxUsers":101}),
        json!({"maxResultsPerUser":4}),
        json!({"maxResultsPerUser":101}),
        json!({"maxResults":null}),
        json!({"maxUsers":2.5}),
        json!({"includePromoted":"true"}),
        json!({"downloadMedia":true}),
        json!({"mediaRootDir":"local-fixture"}),
        json!({"forceDownload":true}),
        Value::Null,
    ] {
        let config = json!({"operation":"followingTimeline","arguments":arguments});
        assert!(plan_read(&config, TIMEOUT, REMAINING).is_err(), "{config}");
    }
    for source in [
        "{ followingTimeline(maxResults: 1, maxResults: 2) { posts { id } } }",
        "{ followingTimeline(maxResults: null) { posts { id } } }",
        "query Q($limit: Int) { followingTimeline(maxResults: $limit) { posts { id } } }",
        "{ followingTimeline { posts { metrics { inventedMetric } } } }",
        "{ followingTimeline { posts { metrics } } }",
        "{ followingTimeline { posts { promotionStatus { code } } } }",
        "{ followingTimeline { lookupAvailability { status } } }",
        "{ followingTimeline { posts { replies { id } } } }",
    ] {
        assert!(Projection::plan(source, TIMEOUT).is_err(), "{source}");
        let config = json!({"queryTemplate":source});
        assert!(plan_read(&config, TIMEOUT, REMAINING).is_err(), "{source}");
    }
    let maximums = json!({"operation":"followingTimeline","arguments":{
        "maxResults":100,"maxUsers":100,"maxResultsPerUser":100
    }});
    assert!(plan_read(&maximums, TIMEOUT, REMAINING).unwrap().is_some());
    let unsupported = Projection::plan(
        "{ followingTimeline { posts { replies { id } } } }",
        TIMEOUT,
    );
    assert!(matches!(unsupported, Err(XErrorCode::Unsupported)));
}
