use super::*;

const START: &str = "2026-10-22T00:00:00Z";
const END: &str = "2026-10-23T00:00:00Z";
const QUERY: &str = "from:fixture_amber OR from:fixture_cobalt";

fn input() -> Value {
    json!({
        "expectedHandle":"fixture_owner","authorHandles":["fixture_amber","fixture_cobalt"],
        "start":START,"end":END,"earliest":"2026-10-21T00:00:00Z","authorDailyPostThreshold":10
    })
}

fn body(handle: &str, created: &str) -> Value {
    json!({"author":{"username":handle},"createdAt":created})
}

fn window<'a>(handles: &'a [String], posts: &'a [Value]) -> SamplingWindow<'a> {
    SamplingWindow {
        start: START,
        end: END,
        query: QUERY,
        options_end: END,
        handles,
        posts,
        had_pending_scan: false,
        has_pending_scan: false,
        complete: true,
        truncated: false,
        sampled: false,
        success: true,
    }
}

fn old_state() -> Value {
    json!({
        "version":1,"timezone":"UTC","auto_day":"2026-10-22","auto":{},
        "through":{},"pending":{},"days":{
            "2026-10-22":{"fixture_cobalt":{"posts":40,"seconds":86400}}
        }
    })
}

#[test]
fn swift_draw_vectors_and_distribution_match() {
    let cutoff = "2026-10-22T01:00:00Z";
    for (handle, prefix) in [
        ("fixture_amber", 0x02fd_2f7e_16a9_528a_u64),
        ("fixture_cobalt", 0xa4aa_1513_daae_5337_u64),
    ] {
        let value = draw_value(handle, cutoff).unwrap();
        assert_eq!(value, prefix as f64 / 18_446_744_073_709_551_616.0);
        assert_eq!(
            value,
            draw_value(&handle.to_ascii_uppercase(), "2026-10-21T20:00:00-05:00").unwrap()
        );
    }
    let start = InstantUtc::from_timestamp(1_700_000_000, 0).unwrap();
    let draws = (0..4000)
        .filter(|index| {
            let end = start
                .checked_add_signed(chrono::TimeDelta::seconds(*index))
                .unwrap()
                .to_rfc3339_opts(SecondsFormat::Secs, true);
            let draw = draw_value("fixture_cobalt", &end).unwrap();
            assert!((0.0..1.0).contains(&draw));
            draw < 0.25
        })
        .count();
    assert!((880..=1120).contains(&draws), "{draws}");
}

#[test]
fn auto_rolls_daily_but_explicit_probability_wins_and_timezone_resets_state() {
    let mut config = input();
    config["previous"] = json!({"author_sampling":old_state()});
    let options = AuthorOptions::parse(&config).unwrap();
    let state = SamplingState::new(&options).unwrap();
    assert_eq!(state.volume("FIXTURE_COBALT"), Some(40.0));
    assert_eq!(state.auto["fixture_cobalt"].probability, 0.25);

    config["authorSampling"] = json!({"fixture_cobalt":0.5});
    let options = AuthorOptions::parse(&config).unwrap();
    let state = SamplingState::new(&options).unwrap();
    assert_eq!(state.volume("fixture_cobalt"), Some(40.0));
    assert!(state.auto.is_empty());

    config.as_object_mut().unwrap().remove("authorSampling");
    config["previous"]["author_sampling"]["auto_day"] = json!("2026-10-23");
    config["previous"]["author_sampling"]["auto"] =
        json!({"fixture_cobalt":{"probability":0.5,"observed_daily_volume":20}});
    let options = AuthorOptions::parse(&config).unwrap();
    let state = SamplingState::new(&options).unwrap();
    assert_eq!(state.auto["fixture_cobalt"].probability, 0.5);

    config["timezone"] = json!("Asia/Tokyo");
    let options = AuthorOptions::parse(&config).unwrap();
    let state = SamplingState::new(&options).unwrap();
    assert!(state.auto.is_empty());
    assert!(state.volume("fixture_cobalt").is_none());
    assert_eq!(state.to_json()["timezone"], "Asia/Tokyo");
}

#[test]
fn pending_scan_resumes_and_replay_does_not_double_count() {
    let options = AuthorOptions::parse(&input()).unwrap();
    let first = [body("fixture_amber", "2026-10-22T00:00:01Z")];
    let second = [
        body("fixture_amber", "2026-10-22T12:00:00Z"),
        body("fixture_cobalt", "2026-10-22T14:00:00Z"),
        body("not_configured", "2026-10-22T12:00:00Z"),
        body("fixture_amber", END),
    ];
    let mut sampling = SamplingState::new(&options).unwrap();
    let mut scan = window(&options.handles, &first);
    scan.complete = false;
    scan.has_pending_scan = true;
    sampling.apply(scan).unwrap();
    assert!(sampling.volume("fixture_amber").is_none());
    let mut config = input();
    config["previous"] = json!({"author_sampling":sampling.to_json()});

    let resumed_options = AuthorOptions::parse(&config).unwrap();
    let mut resumed = SamplingState::new(&resumed_options).unwrap();
    resumed.retain_pending(&[QUERY.to_owned()]);
    let mut scan = window(&resumed_options.handles, &second);
    scan.had_pending_scan = true;
    resumed.apply(scan).unwrap();
    assert_eq!(resumed.volume("fixture_amber"), Some(2.0));
    assert_eq!(resumed.volume("fixture_cobalt"), Some(1.0));
    assert_eq!(resumed.to_json()["pending"], json!({}));
    assert_eq!(
        resumed.to_json()["through"]["fixture_amber"],
        "2026-10-23T00:00:00.000Z"
    );

    resumed
        .apply(window(&resumed_options.handles, &second))
        .unwrap();
    assert_eq!(resumed.volume("fixture_amber"), Some(2.0));
    assert_eq!(resumed.volume("fixture_cobalt"), Some(1.0));
}

#[test]
fn sampled_truncation_credits_only_the_observed_window_and_failure_is_inert() {
    let options = AuthorOptions::parse(&input()).unwrap();
    let posts = [
        body("fixture_amber", "2026-10-22T12:00:00Z"),
        body("fixture_cobalt", "2026-10-22T18:00:00Z"),
    ];
    let mut state = SamplingState::new(&options).unwrap();
    let mut span = window(&options.handles, &posts);
    span.sampled = true;
    span.truncated = true;
    span.complete = false;
    span.success = false;
    state.apply(span).unwrap();
    assert_eq!(state.to_json()["days"], json!({}));

    let mut span = window(&options.handles, &posts);
    span.sampled = true;
    span.truncated = true;
    span.complete = false;
    state.apply(span).unwrap();
    assert_eq!(
        state.to_json()["days"]["2026-10-23"]["fixture_amber"]["posts"],
        1
    );
    assert_eq!(
        state.to_json()["days"]["2026-10-23"]["fixture_amber"]["seconds"].as_f64(),
        Some(43_200.0)
    );
    assert!(state.volume("fixture_amber").is_none());
}

#[test]
fn rejects_irregular_saved_counts_and_prunes_seven_local_days() {
    let mut config = input();
    config["previous"] = json!({"author_sampling":old_state()});
    for bad in [
        json!({"posts":-1,"seconds":86400}),
        json!({"posts":1,"seconds":-1}),
        json!({"posts":1,"seconds":86400,"extra":true}),
    ] {
        config["previous"]["author_sampling"]["days"]["2026-10-22"]["fixture_cobalt"] = bad;
        let options = AuthorOptions::parse(&config).unwrap();
        assert!(matches!(
            SamplingState::new(&options),
            Err(CollectError::Invalid)
        ));
    }
    config["previous"]["author_sampling"] = old_state();
    config["previous"]["author_sampling"]["days"]["2026-10-16"] = json!({
        "fixture_amber":{"posts":10,"seconds":86400}
    });
    config["previous"]["author_sampling"]["days"]["2026-10-17"] = json!({
        "fixture_amber":{"posts":20,"seconds":86400}
    });
    let options = AuthorOptions::parse(&config).unwrap();
    let state = SamplingState::new(&options).unwrap();
    assert_eq!(state.volume("fixture_amber"), Some(20.0));
    assert!(state.to_json()["days"].get("2026-10-16").is_none());
}
