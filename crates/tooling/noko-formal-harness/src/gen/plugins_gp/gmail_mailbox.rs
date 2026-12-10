//! Boundary and hostile Gmail mutation error reasons.
use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};

pub fn boundaries(function: &str) -> Vec<Value> {
    if function == "malformedPlannerRejected" {
        return vec![
            json!({"kind":"mailboxId","args":{}}),
            json!({"kind":"mailboxId","args":{"id":7}}),
            json!({"kind":"mailboxIds","args":{"confirm":true}}),
            json!({"kind":"mailboxIds","args":{"ids":"one","confirm":true}}),
            json!({"kind":"mailboxIds","args":{"ids":[7],"confirm":true}}),
            json!({"kind":"mailboxLabels","args":{"id":"one","addLabelIds":[7]}}),
            json!({"kind":"mailboxLabels","args":{"id":"one","addLabelIds":"one"}}),
            json!({"kind":"ingestFile","args":{}}),
            json!({"kind":"ingestFile","args":{"filePath":7}}),
            json!({"kind":"ingestThread","args":{"filePath":"message.eml","threadId":7}}),
            json!({"kind":"ingestLabels","args":{"filePath":"message.eml","labelIds":[7]}}),
            json!({"kind":"ingestLabels","args":{"filePath":"message.eml","labelIds":"INBOX"}}),
        ];
    }
    if function == "readPathAccepted" {
        let mut cases = Vec::new();
        for depth in 1..=4 {
            for link in 0..depth {
                let mut symlinks = vec![false; depth + 1];
                symlinks[link] = true;
                let mut components = (0..depth).map(|i| format!("dir{i}")).collect::<Vec<_>>();
                components.push("mail.pdf".into());
                cases.push(json!({"components":components,"absolute":false,"symlinks":symlinks,"isPdf":true,"size":"1"}));
            }
        }
        for size in [1, 14_999_999, 15_000_000, 15_000_001] {
            cases.push(json!({"components":["dir","mail.pdf"],"absolute":false,"symlinks":[false,false],"isPdf":true,"size":size.to_string()}));
        }
        cases.extend([
            json!({"components":["..","mail.pdf"],"absolute":false,"symlinks":[false,false],"isPdf":true,"size":"1"}),
            json!({"components":["mail.pdf"],"absolute":true,"symlinks":[false],"isPdf":true,"size":"1"}),
            json!({"components":["mail.txt"],"absolute":false,"symlinks":[false],"isPdf":false,"size":"1"}),
        ]);
        return cases;
    }
    if function == "fixedGetAccepted" {
        return [
            (2, false),
            (2, true),
            (32 * 1024 * 1024 - 1, false),
            (32 * 1024 * 1024, false),
            (32 * 1024 * 1024 + 1, false),
        ]
        .into_iter()
        .map(|(length, cancelled)| json!({"length":length.to_string(),"cancelled":cancelled}))
        .collect();
    }
    if function == "confirmedLabelPolicy" {
        return ["INBOX", "TRASH", "custom", "", "a/b"]
            .into_iter()
            .flat_map(|id| {
                [true, false].into_iter().flat_map(move |update| {
                    [true, false].map(
                        move |confirmed| json!({"id":id,"update":update,"confirmed":confirmed}),
                    )
                })
            })
            .collect();
    }
    if function == "ingestFileOutcome" {
        return [0usize, 3, 4, 5 * 1024 * 1024, 5 * 1024 * 1024 + 1, 25 * 1024 * 1024, 25 * 1024 * 1024 + 1]
            .into_iter().map(|length| json!({"operation":"insertMessage","thread":null,"labels":[],"length":length.to_string(),"separator":true})).chain([
                json!({"operation":"importMessage","thread":"a/b","labels":[],"length":"4","separator":true}),
                json!({"operation":"insertMessage","thread":null,"labels":[],"length":"4","separator":false}),
            ]).collect();
    }
    if function == "readOutcome" {
        return ["normal", "symlink", "outside", "oversizedPdf", "unknown"]
            .into_iter()
            .map(|scenario| json!({"scenario":scenario}))
            .collect();
    }
    if function == "planMailboxAccepted" {
        let mut cases = Vec::new();
        for operation in [
            "modifyMessageLabels",
            "modifyThreadLabels",
            "batchModifyMessageLabels",
            "trashMessage",
            "untrashMessage",
            "trashThread",
            "untrashThread",
            "deleteMessage",
            "deleteThread",
            "batchDeleteMessages",
            "createLabel",
            "updateLabel",
            "deleteLabel",
            "unknown",
        ] {
            for id in ["one", "INBOX", "a/b", "..", "%2F", ""] {
                for confirmed in [false, true] {
                    cases.push(json!({"operation":operation,"id":id,"ids":["one"],"add":[],"remove":[],"confirmed":confirmed}));
                }
            }
        }
        for count in [0, 1, 999, 1000, 1001] {
            cases.push(json!({"operation":"batchDeleteMessages","id":"one","ids":(0..count).map(|n| format!("id{n}")).collect::<Vec<_>>(),"add":[],"remove":[],"confirmed":true}));
        }
        for count in [99, 100, 101] {
            cases.push(json!({"operation":"modifyMessageLabels","id":"one","ids":[],"add":(0..count).map(|n| format!("id{n}")).collect::<Vec<_>>(),"remove":[],"confirmed":false}));
        }
        cases.push(json!({"operation":"modifyMessageLabels","id":"one","ids":[],"add":["same"],"remove":["same"],"confirmed":false}));
        return cases;
    }
    if function == "planLabel" {
        return ["INBOX", "custom", "", "a/b", "..", "%2F"]
            .into_iter()
            .flat_map(|id| [true, false].map(move |update| json!({"id":id,"update":update})))
            .collect();
    }
    if function == "ingestIdsAccepted" {
        return vec![
            json!({"thread":null,"labels":[]}),
            json!({"thread":"one","labels":["INBOX"]}),
            json!({"thread":"a/b","labels":[]}),
            json!({"thread":null,"labels":[".."]}),
            json!({"thread":null,"labels":["%2F"]}),
        ];
    }
    if function == "confirm" {
        return vec![
            json!({}),
            json!({"value": null}),
            json!({"value": false}),
            json!({"value": "true"}),
            json!({"value": true}),
        ];
    }
    if matches!(function, "systemLabel" | "canDeleteLabel") {
        return [
            "",
            "INBOX",
            "TRASH",
            "CATEGORY_SOCIAL",
            "custom",
            "a/b",
            "..",
            "%2F",
        ]
        .into_iter()
        .map(|id| json!({"id": id}))
        .collect();
    }
    if function == "validIds" {
        return vec![
            json!({"ids": [], "max": "0", "required": false}),
            json!({"ids": [], "max": "1", "required": true}),
            json!({"ids": ["one"], "max": "1", "required": true}),
            json!({"ids": ["one", "one"], "max": "2", "required": true}),
            json!({"ids": ["a", "b"], "max": "1", "required": true}),
            json!({"ids": ["a/b"], "max": "1000", "required": true}),
            json!({"ids": (0..1000).map(|i| format!("id{i}")).collect::<Vec<_>>(), "max": "1000", "required": true}),
            json!({"ids": (0..1001).map(|i| format!("id{i}")).collect::<Vec<_>>(), "max": "1000", "required": true}),
        ];
    }
    if function != "rateLimited403" {
        return vec![];
    }
    [
        vec![],
        vec!["rateLimitExceeded"],
        vec!["userRateLimitExceeded"],
        vec!["insufficientPermissions"],
        vec!["rateLimitExceeded", "insufficientPermissions"],
        vec!["rateLimitExceeded", "userRateLimitExceeded"],
    ]
    .into_iter()
    .map(|reasons| json!({"reasons": reasons}))
    .collect()
}
pub fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    match function {
        "malformedPlannerRejected" => Some((
            proptest::sample::select(vec!["mailboxId", "mailboxIds", "mailboxLabels", "ingestFile", "ingestThread", "ingestLabels"]),
            any::<u32>(),
        ).prop_map(|(kind, value)| match kind {
            "mailboxId" => json!({"kind":kind,"args":{"id":value}}),
            "mailboxIds" => json!({"kind":kind,"args":{"confirm":true,"ids":[value]}}),
            "mailboxLabels" => json!({"kind":kind,"args":{"id":"one","addLabelIds":[value]}}),
            "ingestFile" => json!({"kind":kind,"args":{"filePath":value}}),
            "ingestThread" => json!({"kind":kind,"args":{"filePath":"message.eml","threadId":value}}),
            _ => json!({"kind":kind,"args":{"filePath":"message.eml","labelIds":[value]}}),
        }).boxed()),
        "readPathAccepted" => Some((proptest::sample::select(boundaries(function)), any::<u32>())
            .prop_map(|(mut args, suffix)| {
                let components = args["components"].as_array_mut().expect("generated components");
                let index = usize::from(components[0] == "..");
                let name = components[index].as_str().expect("generated name");
                components[index] = json!(format!("{name}-{suffix}"));
                args
            }).boxed()),
        "fixedGetAccepted" => Some((2usize..1024, any::<bool>())
            .prop_map(|(length, cancelled)| json!({"length":length.to_string(),"cancelled":cancelled}))
            .boxed()),
        "confirmedLabelPolicy" => Some((
            prop_oneof![Just("INBOX".to_owned()), Just("TRASH".to_owned()), "[A-Za-z0-9_/%.-]{0,15}"],
            any::<bool>(), any::<bool>()
        ).prop_map(|(id, update, confirmed)| json!({"id":id,"update":update,"confirmed":confirmed})).boxed()),
        "ingestFileOutcome" => Some((proptest::sample::select(vec!["insertMessage", "importMessage", "invalid"]), proptest::option::of("[A-Za-z0-9_/%.-]{0,8}"), proptest::collection::vec("[A-Za-z0-9_/%.-]{0,8}", 0..4), 0usize..30, any::<bool>()).prop_map(|(operation,thread,labels,length,separator)| json!({"operation":operation,"thread":thread,"labels":labels,"length":length.to_string(),"separator":separator})).boxed()),
        "readOutcome" => Some("[a-zA-Z0-9_]{1,24}"
            .prop_map(|scenario| json!({"scenario":scenario}))
            .boxed()),
        "planMailboxAccepted" => Some((
            proptest::sample::select(vec!["modifyMessageLabels", "modifyThreadLabels", "batchModifyMessageLabels", "trashMessage", "untrashMessage", "trashThread", "untrashThread", "deleteMessage", "deleteThread", "batchDeleteMessages", "createLabel", "updateLabel", "deleteLabel", "unknown"]),
            "[A-Za-z0-9_/%.-]{0,8}",
            proptest::collection::vec("[A-Za-z0-9_/%.-]{0,8}", 0..4),
            proptest::collection::vec("[A-Za-z0-9_/%.-]{0,8}", 0..4),
            proptest::collection::vec("[A-Za-z0-9_/%.-]{0,8}", 0..4),
            any::<bool>(),
        ).prop_map(|(operation,id,ids,add,remove,confirmed)| json!({"operation":operation,"id":id,"ids":ids,"add":add,"remove":remove,"confirmed":confirmed})).boxed()),
        "planLabel" => Some(("[A-Za-z0-9_/%.-]{0,15}", any::<bool>())
            .prop_map(|(id, update)| json!({"id":id,"update":update})).boxed()),
        "ingestIdsAccepted" => Some((proptest::option::of("[A-Za-z0-9_/%.-]{0,8}"),
            proptest::collection::vec("[A-Za-z0-9_/%.-]{0,8}", 0..6))
            .prop_map(|(thread, labels)| json!({"thread":thread,"labels":labels})).boxed()),
        "confirm" => Some(proptest::option::of(any::<bool>()).prop_map(|value| json!({"value": value})).boxed()),
        "systemLabel" | "canDeleteLabel" => Some(
            "[A-Za-z0-9_/%.-]{0,15}"
                .prop_map(|id| json!({"id": id}))
                .boxed(),
        ),
        "validIds" => Some(
            (
                proptest::collection::vec("[A-Za-z0-9_/%.-]{0,8}", 0..6),
                0usize..7,
                any::<bool>(),
            )
                .prop_map(|(ids, max, required)| json!({"ids":ids, "max":max.to_string(), "required":required}))
                .boxed(),
        ),
        "rateLimited403" => Some(
            proptest::collection::vec(
                proptest::sample::select(vec![
                    "rateLimitExceeded",
                    "userRateLimitExceeded",
                    "insufficientPermissions",
                    "",
                    "other",
                ]),
                0..5,
            )
            .prop_map(|reasons| json!({"reasons":reasons}))
            .boxed(),
        ),
        _ => None,
    }
}
pub fn exhaustive_domain_size(function: &str) -> Option<usize> {
    (function == "confirm").then_some(5)
}
pub fn exhaustive_domain(function: &str) -> Option<Vec<Value>> {
    exhaustive_domain_size(function).map(|_| boundaries(function))
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Plugins.Google.GmailMailbox",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
