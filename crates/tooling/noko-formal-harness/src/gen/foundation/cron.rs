//! Parseable schedules and bounded UTC or fixed-offset searches.
use chrono::{DateTime, Datelike, Timelike};
use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};

fn schedule(hour: u32, dom: u32, dow: u32, restricted: bool) -> Value {
    let range = |end: u32| (0..=end).map(|n| n.to_string()).collect::<Vec<_>>();
    json!({"seconds":range(59),"minutes":range(59),"hours":[hour.to_string()],"daysOfMonth":[dom.to_string()],"months":(1..=12).map(|n| n.to_string()).collect::<Vec<_>>(),"daysOfWeek":[dow.to_string()],"domRestricted":restricted,"dowRestricted":restricted})
}
fn local(epoch: i64) -> Value {
    let d = DateTime::from_timestamp(epoch, 0).expect("generated epoch is valid");
    json!({"second":d.second().to_string(),"minute":d.minute().to_string(),"hour":d.hour().to_string(),"dayOfMonth":d.day().to_string(),"month":d.month().to_string(),"dayOfWeek":d.weekday().num_days_from_sunday().to_string()})
}
fn previous(
    epoch: i64,
    hour: u32,
    offset: i32,
    nanos: u32,
    width: i64,
    sparse: Option<(u32, u32, u32, u32)>,
) -> Value {
    let mut sched = schedule(hour, 1, 1, false);
    if let Some((second, minute, dom, dow)) = sparse {
        sched["seconds"] = json!([second.to_string()]);
        sched["minutes"] = json!([minute.to_string()]);
        sched["daysOfMonth"] = json!([dom.to_string()]);
        sched["daysOfWeek"] = json!([dow.to_string()]);
        sched["domRestricted"] = json!(true);
        sched["dowRestricted"] = json!(true);
    }
    json!({"sched":sched,"projection":if offset==0 { json!({"kind":"utc"}) } else { json!({"kind":"fixedOffset","fields":{"offsetSec":offset.to_string()}}) },"before":{"epochSec":epoch.to_string(),"subsecNanos":nanos.to_string()},"lower":{"epochSec":(epoch-width).to_string(),"subsecNanos":"0"}})
}
pub fn boundaries(function: &str) -> Vec<Value> {
    match function {
        "maximumCatchUpSeconds" | "searchHorizonYears" => vec![json!({})],
        "everyModulus" => ["seconds", "minutes", "hours"]
            .into_iter()
            .map(|unit| json!({"unit":unit}))
            .collect(),
        "normalizeDow" => (0u64..=7)
            .chain(std::iter::once(u64::MAX))
            .map(|d| json!({"d":d.to_string()}))
            .collect(),
        "validateEvery" => ["seconds", "minutes", "hours"]
            .into_iter()
            .flat_map(|unit| {
                [0, 1, 2, 5, 24, 59, 60, 61, u32::MAX as u64]
                    .into_iter()
                    .map(move |n| json!({"unit":unit,"n":n.to_string()}))
            })
            .collect(),
        "previousOccurrence" => vec![
            previous(1_700_000_000, 12, 0, 0, 100, None),
            previous(1_700_000_000, 9, 32400, 1, 60, Some((0, 0, 1, 1))),
        ],
        "matches" => vec![json!({"sched":schedule(0,1,4,true),"dt":local(0)})],
        _ => vec![],
    }
}
pub fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    match function {
        "maximumCatchUpSeconds" | "searchHorizonYears" => Some(Just(json!({})).boxed()),
        "everyModulus" => Some(
            (0usize..3)
                .prop_map(|u| json!({"unit":(["seconds", "minutes", "hours"][u])}))
                .boxed(),
        ),
        "normalizeDow" => Some((0u64..=7).prop_map(|d| json!({"d":d.to_string()})).boxed()),
        "validateEvery" => Some(
            (0usize..3, 0u64..500)
                .prop_map(
                    |(u, n)| json!({"unit":(["seconds","minutes","hours"][u]),"n":n.to_string()}),
                )
                .boxed(),
        ),
        "matches" => Some(
            (
                0i64..2_000_000_000,
                0u32..24,
                1u32..32,
                0u32..8,
                any::<bool>(),
            )
                .prop_map(|(epoch, h, d, w, hit)| {
                    let hour = if hit {
                        DateTime::from_timestamp(epoch, 0)
                            .expect("valid epoch")
                            .hour()
                    } else {
                        h
                    };
                    json!({"sched":schedule(hour,d,w,!hit),"dt":local(epoch)})
                })
                .boxed(),
        ),
        "previousOccurrence" => Some(
            (
                1_600_000_000i64..1_800_000_000,
                0u32..24,
                0usize..3,
                0u32..2,
                1i64..=1_048_576,
                proptest::option::of((0u32..60, 0u32..60, 1u32..29, 0u32..7)),
            )
                .prop_map(|(epoch, h, z, n, w, sparse)| {
                    previous(epoch, h, [0, 32400, -18000][z], n, w, sparse)
                })
                .boxed(),
        ),
        _ => None,
    }
}
pub fn exhaustive_domain_size(function: &str) -> Option<usize> {
    match function {
        "maximumCatchUpSeconds" | "searchHorizonYears" => Some(1),
        "everyModulus" => Some(3),
        "normalizeDow" => Some(9),
        _ => None,
    }
}
pub fn exhaustive_domain(function: &str) -> Option<Vec<Value>> {
    exhaustive_domain_size(function).map(|_| boundaries(function))
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Foundation.Cron",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
