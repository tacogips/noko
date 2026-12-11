use super::*;

type OperationSpec = (
    OperationKind,
    &'static str,
    &'static [(&'static str, &'static str, bool)],
);

const OPS: &[OperationSpec] = &[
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

/// Root operation definitions contributed to the Gmail catalog.
#[must_use]
pub fn send_catalog_entries() -> Vec<Operation> {
    OPS.iter()
        .map(|(kind, name, args)| Operation {
            name: (*name).into(),
            kind: *kind,
            description: match *name {
                "replyMessage" => {
                    Some("Send a reply immediately; this operation is non-idempotent.".into())
                }
                "forwardMessage" => {
                    Some("Send a forward immediately; this operation is non-idempotent.".into())
                }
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

struct SendResolver {
    name: &'static str,
    ctx: Arc<GmailCallContext>,
}
impl Resolver for SendResolver {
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
        "sendMessage" => send_message(ctx, &parse_mail(args)?, optional(args, "threadId")).await,
        "replyMessage" => reply_message(ctx, required(args, "messageId")?, parse_mail(args)?).await,
        "forwardMessage" => {
            let mode = match args.get("asAttachment").and_then(Value::as_bool) {
                Some(true) => ForwardMode::Attachment,
                Some(false) => ForwardMode::Quoted,
                None => return Err(GmailCallError::InvalidArgument),
            };
            forward_message(ctx, required(args, "messageId")?, parse_mail(args)?, mode).await
        }
        "sendDraft" => send_draft(ctx, required(args, "id")?).await,
        _ => Err(GmailCallError::InvalidArgument),
    }
}

/// Register the four send mutations.
pub fn register_send_resolvers(resolvers: &mut ResolverMap, ctx: Arc<GmailCallContext>) {
    for (kind, name, _) in OPS {
        resolvers.insert(
            (*kind, (*name).into()),
            Arc::new(SendResolver {
                name,
                ctx: Arc::clone(&ctx),
            }),
        );
    }
}
