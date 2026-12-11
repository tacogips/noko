use super::*;

type OperationSpec = (
    OperationKind,
    &'static str,
    &'static [(&'static str, &'static str, bool)],
);

const OPS: &[OperationSpec] = &[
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

/// Root operation definitions contributed to the Gmail catalog.
#[must_use]
pub fn draft_catalog_entries() -> Vec<Operation> {
    OPS.iter()
        .map(|(kind, name, args)| Operation {
            name: (*name).into(),
            kind: *kind,
            description: None,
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
        })
        .collect()
}

fn required<'a>(args: &'a Map<String, Value>, name: &str) -> Result<&'a str, GmailCallError> {
    args.get(name)
        .and_then(Value::as_str)
        .ok_or(GmailCallError::InvalidArgument)
}
fn optional<'a>(args: &'a Map<String, Value>, name: &str) -> Option<&'a str> {
    args.get(name).and_then(Value::as_str)
}
fn strings(value: Option<&Value>) -> Result<Vec<String>, GmailCallError> {
    value.map_or(Ok(Vec::new()), |v| {
        v.as_array()
            .ok_or(GmailCallError::InvalidArgument)?
            .iter()
            .map(|item| {
                item.as_str()
                    .map(str::to_owned)
                    .ok_or(GmailCallError::InvalidArgument)
            })
            .collect()
    })
}
fn parse_mail(args: &Map<String, Value>) -> Result<OutboundMail, GmailCallError> {
    let mail = args
        .get("mail")
        .and_then(Value::as_object)
        .ok_or(GmailCallError::InvalidArgument)?;
    let attachments = mail.get("attachments").map_or(Ok(Vec::new()), |v| {
        v.as_array()
            .ok_or(GmailCallError::InvalidArgument)?
            .iter()
            .map(|item| {
                let item = item.as_object().ok_or(GmailCallError::InvalidArgument)?;
                Ok(Attachment {
                    filename: required(item, "filename")?.into(),
                    content_type: required(item, "contentType")?.into(),
                    bytes: URL_SAFE_NO_PAD
                        .decode(required(item, "data")?)
                        .map_err(|_| GmailCallError::InvalidArgument)?,
                })
            })
            .collect()
    })?;
    Ok(OutboundMail {
        from: required(mail, "from")?.into(),
        to: strings(mail.get("to"))?,
        cc: strings(mail.get("cc"))?,
        subject: required(mail, "subject")?.into(),
        text: required(mail, "text")?.into(),
        attachments,
        in_reply_to: optional(mail, "inReplyTo").map(str::to_owned),
        references: strings(mail.get("references"))?,
    })
}

struct DraftResolver {
    name: &'static str,
    ctx: Arc<GmailCallContext>,
}
impl Resolver for DraftResolver {
    fn resolve(&self, args: Map<String, Value>) -> ResolverFuture<'_> {
        Box::pin(async move {
            execute(self.name, &self.ctx, &args)
                .await
                .map_err(|error| ResolverError {
                    message: error.to_string(),
                    published: true,
                })
        })
    }
}

async fn execute(
    name: &str,
    ctx: &GmailCallContext,
    args: &Map<String, Value>,
) -> Result<Value, GmailCallError> {
    match name {
        "drafts" => {
            let first = args
                .get("first")
                .map(|v| {
                    v.as_u64()
                        .and_then(|n| u32::try_from(n).ok())
                        .ok_or(GmailCallError::InvalidArgument)
                })
                .transpose()?;
            drafts(ctx, first, optional(args, "after"), optional(args, "q")).await
        }
        "draft" => draft(ctx, required(args, "id")?, optional(args, "format")).await,
        "createDraft" => create_draft(ctx, &parse_mail(args)?, optional(args, "threadId")).await,
        "updateDraft" => {
            update_draft(
                ctx,
                required(args, "id")?,
                &parse_mail(args)?,
                optional(args, "threadId"),
            )
            .await
        }
        "deleteDraft" => delete_draft(ctx, required(args, "id")?).await,
        "createReplyDraft" => {
            create_reply_draft(ctx, required(args, "messageId")?, parse_mail(args)?).await
        }
        "createForwardDraft" => {
            let content = match args.get("asAttachment").and_then(Value::as_bool) {
                Some(true) => ForwardMode::Attachment,
                Some(false) => ForwardMode::Quoted,
                None => return Err(GmailCallError::InvalidArgument),
            };
            create_forward_draft(
                ctx,
                required(args, "messageId")?,
                parse_mail(args)?,
                content,
            )
            .await
        }
        _ => Err(GmailCallError::InvalidArgument),
    }
}

/// Register the two queries and five draft mutations.
pub fn register_draft_resolvers(resolvers: &mut ResolverMap, ctx: Arc<GmailCallContext>) {
    for (kind, name, _) in OPS {
        resolvers.insert(
            (*kind, (*name).into()),
            Arc::new(DraftResolver {
                name,
                ctx: Arc::clone(&ctx),
            }),
        );
    }
}
