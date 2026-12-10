//! Tier-independent operation definitions.
use noko_plugin_gmail_core::{GmailMode, GmailOpKind, mode_allows};
use noko_tool_kit::catalog::{ArgDef, Catalog, Operation, OperationKind, TypeRef};

mod draft {
    use super::OperationKind;
    type OperationSpec = (
        OperationKind,
        &'static str,
        &'static [(&'static str, &'static str, bool)],
    );

    pub(super) const OPS: &[OperationSpec] = &[
        (
            OperationKind::Query,
            "drafts",
            &[
                ("first", "Int", false),
                ("after", "String", false),
                ("q", "String", false),
            ],
        ),
        (
            OperationKind::Query,
            "draft",
            &[("id", "String", true), ("format", "String", false)],
        ),
        (
            OperationKind::Mutation,
            "createDraft",
            &[("mail", "JSON", true), ("threadId", "String", false)],
        ),
        (
            OperationKind::Mutation,
            "updateDraft",
            &[
                ("id", "String", true),
                ("mail", "JSON", true),
                ("threadId", "String", false),
            ],
        ),
        (
            OperationKind::Mutation,
            "deleteDraft",
            &[("id", "String", true)],
        ),
        (
            OperationKind::Mutation,
            "createReplyDraft",
            &[("messageId", "String", true), ("mail", "JSON", true)],
        ),
        (
            OperationKind::Mutation,
            "createForwardDraft",
            &[
                ("messageId", "String", true),
                ("mail", "JSON", true),
                ("asAttachment", "Boolean", true),
            ],
        ),
    ];
}

mod send {
    use super::OperationKind;
    type OperationSpec = (
        OperationKind,
        &'static str,
        &'static [(&'static str, &'static str, bool)],
    );

    pub(super) const OPS: &[OperationSpec] = &[
        (
            OperationKind::Mutation,
            "sendMessage",
            &[("mail", "JSON", true), ("threadId", "String", false)],
        ),
        (
            OperationKind::Mutation,
            "replyMessage",
            &[("messageId", "String", true), ("mail", "JSON", true)],
        ),
        (
            OperationKind::Mutation,
            "forwardMessage",
            &[
                ("messageId", "String", true),
                ("mail", "JSON", true),
                ("asAttachment", "Boolean", true),
            ],
        ),
        (
            OperationKind::Mutation,
            "sendDraft",
            &[("id", "String", true)],
        ),
    ];
}

mod mailbox {
    type Arguments = &'static [(&'static str, &'static str, bool)];
    type OperationSpec = (&'static str, Arguments);
    const ID: Arguments = &[("id", "String", true)];
    const CONFIRMED_ID: Arguments = &[("id", "String", true), ("confirm", "Boolean", true)];
    const LABELS: Arguments = &[
        ("id", "String", true),
        ("addLabelIds", "JSON", false),
        ("removeLabelIds", "JSON", false),
    ];
    pub(super) const OPS: &[OperationSpec] = &[
        ("modifyMessageLabels", LABELS),
        ("modifyThreadLabels", LABELS),
        (
            "batchModifyMessageLabels",
            &[
                ("ids", "JSON", true),
                ("addLabelIds", "JSON", false),
                ("removeLabelIds", "JSON", false),
            ],
        ),
        ("trashMessage", ID),
        ("untrashMessage", ID),
        ("trashThread", ID),
        ("untrashThread", ID),
        ("deleteMessage", CONFIRMED_ID),
        ("deleteThread", CONFIRMED_ID),
        (
            "batchDeleteMessages",
            &[("ids", "JSON", true), ("confirm", "Boolean", true)],
        ),
        ("createLabel", &[("label", "JSON", true)]),
        (
            "updateLabel",
            &[("id", "String", true), ("label", "JSON", true)],
        ),
        ("deleteLabel", ID),
    ];
}

fn operation(kind: OperationKind, name: &str, args: &[(&str, &str, bool)]) -> Operation {
    Operation {
        name: name.into(),
        kind,
        description: match name {
            "replyMessage" => {
                Some("Sends the reply immediately; this operation is non-idempotent.".into())
            }
            "forwardMessage" => Some(
                "Sends the forwarded message immediately; this operation is non-idempotent.".into(),
            ),
            _ => None,
        },
        args: args
            .iter()
            .map(|(name, ty, required)| {
                let ty = TypeRef::Named((*ty).into());
                ArgDef {
                    name: (*name).into(),
                    description: None,
                    ty: if *required {
                        TypeRef::NonNull(Box::new(ty))
                    } else {
                        ty
                    },
                    default_value: None,
                }
            })
            .collect(),
        result_type: Some(TypeRef::Named("JSON".into())),
    }
}
/// Complete known operation catalog with capability policy.
#[must_use]
pub fn catalog(mode: Option<GmailMode>) -> Catalog {
    let mut ops = vec![(
        operation(OperationKind::Query, "message", &[("id", "String", true)]),
        GmailOpKind::ReadQuery,
    )];
    for (name, args) in [
        ("profile", &[][..]),
        ("labels", &[][..]),
        ("thread", &[("id", "String", true)][..]),
        (
            "attachment",
            &[("messageId", "String", true), ("id", "String", true)][..],
        ),
        (
            "threads",
            &[
                ("first", "Int", false),
                ("after", "String", false),
                ("q", "String", false),
            ][..],
        ),
    ] {
        ops.push((
            operation(OperationKind::Query, name, args),
            GmailOpKind::ReadQuery,
        ));
    }
    ops.extend(
        draft::OPS
            .iter()
            .map(|(kind, name, args)| (operation(*kind, name, args), GmailOpKind::DraftMutation)),
    );
    ops.extend(
        send::OPS
            .iter()
            .map(|(kind, name, args)| (operation(*kind, name, args), GmailOpKind::SendMutation)),
    );
    ops.extend(mailbox::OPS.iter().map(|(name, args)| {
        (
            operation(OperationKind::Mutation, name, args),
            GmailOpKind::MailboxMutation,
        )
    }));
    for name in ["importMessage", "insertMessage"] {
        let mut args = vec![
            ("raw", "String", false),
            ("filePath", "String", false),
            ("labelIds", "JSON", false),
            ("threadId", "String", false),
            ("internalDateSource", "String", false),
            ("deleted", "Boolean", false),
        ];
        if name == "importMessage" {
            args.extend([
                ("neverMarkSpam", "Boolean", false),
                ("processForCalendar", "Boolean", false),
            ]);
        }
        ops.push((
            operation(OperationKind::Mutation, name, &args),
            GmailOpKind::IngestMutation,
        ));
    }
    Catalog {
        provider: "gmail".into(),
        tier: format!("{mode:?}"),
        types: vec![],
        operations: ops
            .into_iter()
            .filter(|(_, op)| mode.is_none_or(|m| mode_allows(m, *op)))
            .map(|(operation, _)| operation)
            .collect(),
    }
}
