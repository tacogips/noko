//! Admission and projection for the reader's supported GraphQL operation.

use std::{collections::BTreeSet, time::Duration};

use noko_plugin_x_core::error::XErrorCode;
use noko_tool_kit::{
    catalog::OperationKind,
    graphql::{
        ast::{Field, GqlValue},
        parser::parse,
        projection::{check_result, project},
    },
};
use serde_json::{Map, Value, json};

use crate::{
    following_timeline::FollowingTimelineRequest,
    post_details::PostFields,
    recent_search::{PageInfo, execute::ReadPage},
    sdk_reader::{
        AccountMePlan, FollowingTimelinePlan, ReadPlan, WorkflowPolicy, plan_post_lookup,
        plan_recent_search, post_lookup_arguments, validate,
    },
};

/// Validated field selection for one typed X read operation.
pub struct Projection(Field);

impl Projection {
    pub(crate) fn from_selection(
        operation: &'static str,
        selection: Vec<Field>,
    ) -> Result<Self, XErrorCode> {
        let parent = match operation {
            "accountMe" => Selection::Author,
            "posts" => Selection::Page { lookup: true },
            "searchPosts" | "followingTimeline" => Selection::Page { lookup: false },
            _ => return Err(XErrorCode::Unsupported),
        };
        validate_selection(&selection, parent)?;
        Ok(Self(Field {
            name: operation.to_owned(),
            alias: None,
            arguments: Vec::new(),
            selection,
        }))
    }

    pub(crate) fn post_fields(&self) -> PostFields {
        requested_post_fields(&self.0.selection)
    }

    /// Prepare one literal GraphQL query and the selection for its response.
    pub fn plan(source: &str, timeout: Duration) -> Result<(ReadPlan, Self), XErrorCode> {
        use XErrorCode::{Unsupported, ValidationError};

        let document = parse(source).map_err(|_| ValidationError)?;
        if document.kind != OperationKind::Query || !document.variables.is_empty() {
            return Err(Unsupported);
        }
        let [root]: [Field; 1] = document.fields.try_into().map_err(|_| Unsupported)?;
        if root.name == "followingTimeline" {
            let policy = validate(&json!({"operation":"followingTimeline"}), timeout, timeout)
                .map_err(|_| ValidationError)?;
            let (plan, projection) = Self::plan_following_timeline(root, policy)?;
            return Ok((ReadPlan::FollowingTimeline(plan), projection));
        }
        let plan = match root.name.as_str() {
            "accountMe" => {
                if !root.arguments.is_empty() {
                    return Err(Unsupported);
                }
                validate_selection(&root.selection, Selection::Author)?;
                let policy = validate(&json!({"operation":"accountMe"}), timeout, timeout)
                    .map_err(|_| ValidationError)?;
                Some(ReadPlan::AccountMe(AccountMePlan { policy }))
            }
            "searchPosts" => {
                validate_selection(&root.selection, Selection::Page { lookup: false })?;
                let mut arguments = Map::new();
                for (name, argument) in &root.arguments {
                    let value = match argument {
                        GqlValue::Null => Value::Null,
                        GqlValue::Number(value) => Value::Number(value.clone()),
                        GqlValue::String(value) => Value::String(value.clone()),
                        _ => return Err(ValidationError),
                    };
                    if arguments.insert(name.clone(), value).is_some() {
                        return Err(ValidationError);
                    }
                }
                let config = json!({"operation": "searchPosts", "arguments": arguments});
                plan_recent_search(&config, timeout, timeout)
                    .map_err(|_| ValidationError)?
                    .map(|mut plan| {
                        plan.request.fields = requested_post_fields(&root.selection);
                        ReadPlan::RecentSearch(plan)
                    })
            }
            "posts" => {
                validate_lookup_selection(&root.selection)?;
                if root.arguments.iter().any(|(name, _)| name != "ids") {
                    return Err(Unsupported);
                }
                let arguments =
                    post_lookup_arguments(&root.arguments).map_err(|_| ValidationError)?;
                let config = json!({"operation": "posts", "arguments": arguments});
                plan_post_lookup(&config, timeout, timeout)
                    .map_err(|_| ValidationError)?
                    .map(|mut plan| {
                        plan.request.fields = requested_post_fields(&root.selection);
                        ReadPlan::PostLookup(plan)
                    })
            }
            _ => return Err(Unsupported),
        };
        Ok((plan.ok_or(Unsupported)?, Self(root)))
    }

    pub(crate) fn plan_following_timeline(
        root: Field,
        policy: WorkflowPolicy,
    ) -> Result<(FollowingTimelinePlan, Self), XErrorCode> {
        validate_selection(&root.selection, Selection::Page { lookup: false })?;
        let mut arguments = Map::new();
        for (name, argument) in &root.arguments {
            let value = match argument {
                GqlValue::Null => Value::Null,
                GqlValue::Boolean(value) => Value::Bool(*value),
                GqlValue::Number(value) => Value::Number(value.clone()),
                _ => return Err(XErrorCode::ValidationError),
            };
            if arguments.insert(name.clone(), value).is_some() {
                return Err(XErrorCode::ValidationError);
            }
        }
        let mut request = FollowingTimelineRequest::from_arguments(&arguments)
            .map_err(|_| XErrorCode::ValidationError)?;
        request.fields = requested_post_fields(&root.selection);
        Ok((FollowingTimelinePlan { request, policy }, Self(root)))
    }

    /// Return only requested GraphQL fields and their aliases.
    pub fn project(&self, page: ReadPage) -> Result<Value, XErrorCode> {
        let (posts, info, availability) = match (self.0.name.as_str(), page) {
            ("accountMe", ReadPage::AccountMe(profile)) => {
                let selected = project(&json!(profile), &self.0.selection)
                    .map_err(|_| XErrorCode::UpstreamFailure)?;
                return Ok(json!({"data": {self.0.response_key(): selected}}));
            }
            ("searchPosts", ReadPage::RecentSearch(page))
            | ("followingTimeline", ReadPage::FollowingTimeline(page)) => {
                (page.posts, page.page_info, None)
            }
            ("posts", ReadPage::PostLookup(page)) => {
                (page.posts, page.page_info, Some(page.lookup_availability))
            }
            _ => return Err(XErrorCode::InternalError),
        };
        let detailed = requested_post_fields(&self.0.selection).any();
        let posts = posts
            .into_iter()
            .map(|post| {
                let Value::Object(mut fields) = post else {
                    return Err(XErrorCode::UpstreamFailure);
                };
                if !detailed {
                    fields.retain(|name, value| {
                        matches!(name.as_str(), "id" | "text") && value.is_string()
                    });
                }
                Ok(Value::Object(fields))
            })
            .collect::<Result<Vec<_>, _>>()?;
        let PageInfo {
            result_count,
            next_token,
            previous_token,
            newest_id,
            oldest_id,
        } = info;
        let result = json!({
            "posts": Value::Array(posts),
            "pageInfo": {
                "resultCount": result_count,
                "nextToken": next_token,
                "previousToken": previous_token,
                "newestId": newest_id,
                "oldestId": oldest_id,
            },
            "lookupAvailability": availability,
        });
        if !detailed {
            check_result(&result).map_err(|_| XErrorCode::UpstreamFailure)?;
        }
        let selected =
            project(&result, &self.0.selection).map_err(|_| XErrorCode::UpstreamFailure)?;
        if detailed {
            check_result(&selected).map_err(|_| XErrorCode::UpstreamFailure)?;
        }
        Ok(json!({"data": {self.0.response_key(): selected}}))
    }
}

#[derive(Clone, Copy)]
enum Selection {
    Page { lookup: bool },
    RootPost,
    ReferencedPost { remaining: u8 },
    PageInfo,
    Availability,
    Author,
    Media,
    MediaAvailability,
    Reference,
    ReferenceAvailability,
    UrlEntity,
    Metrics,
}

pub(crate) fn requested_post_fields(fields: &[Field]) -> PostFields {
    let mut requested = PostFields::default();
    let mut pending: Vec<_> = fields
        .iter()
        .filter(|field| field.name == "posts")
        .flat_map(|field| &field.selection)
        .collect();
    while let Some(field) = pending.pop() {
        match field.name.as_str() {
            "text" => requested.text = true,
            "createdAt" => requested.created_at = true,
            "urlEntities" => requested.url_entities = true,
            "author" => requested.author = true,
            "metrics" => requested.metrics = true,
            "promotionStatus" => requested.promotion_status = true,
            "media" | "mediaAvailability" | "mediaCoverageComplete" => requested.media = true,
            "referenceAvailability" | "referenceCoverageComplete" | "references" => {
                requested.references = true
            }
            "quote" | "replyTo" | "repost" | "referencedPosts" => {
                requested.references = true;
                pending.extend(&field.selection);
            }
            _ => {}
        }
    }
    requested
}

pub(crate) fn validate_lookup_selection(fields: &[Field]) -> Result<(), XErrorCode> {
    validate_selection(fields, Selection::Page { lookup: true })
}

fn validate_selection(fields: &[Field], parent: Selection) -> Result<(), XErrorCode> {
    use XErrorCode::{Unsupported, ValidationError};

    if fields.is_empty() {
        return Err(ValidationError);
    }
    let mut response_keys = BTreeSet::new();
    let mut names = BTreeSet::new();
    for field in fields {
        if !field.arguments.is_empty()
            || !response_keys.insert(field.response_key())
            || !names.insert(field.name.as_str())
        {
            return Err(ValidationError);
        }
        match (parent, field.name.as_str()) {
            (Selection::Page { .. }, "posts") => {
                validate_selection(&field.selection, Selection::RootPost)?
            }
            (Selection::Page { .. }, "pageInfo") => {
                validate_selection(&field.selection, Selection::PageInfo)?;
            }
            (Selection::Page { lookup: true }, "lookupAvailability") => {
                validate_selection(&field.selection, Selection::Availability)?;
            }
            (Selection::RootPost | Selection::ReferencedPost { .. }, "author") => {
                validate_selection(&field.selection, Selection::Author)?;
            }
            (Selection::RootPost | Selection::ReferencedPost { .. }, "urlEntities") => {
                validate_selection(&field.selection, Selection::UrlEntity)?;
            }
            (Selection::RootPost | Selection::ReferencedPost { .. }, "metrics") => {
                validate_selection(&field.selection, Selection::Metrics)?;
            }
            (Selection::RootPost | Selection::ReferencedPost { .. }, "media") => {
                validate_selection(&field.selection, Selection::Media)?;
            }
            (Selection::RootPost | Selection::ReferencedPost { .. }, "mediaAvailability") => {
                validate_selection(&field.selection, Selection::MediaAvailability)?;
            }
            (Selection::RootPost | Selection::ReferencedPost { .. }, "referenceAvailability") => {
                validate_selection(&field.selection, Selection::ReferenceAvailability)?;
            }
            (Selection::RootPost | Selection::ReferencedPost { remaining: 1 }, "references") => {
                validate_selection(&field.selection, Selection::Reference)?;
            }
            (Selection::RootPost, "referencedPosts" | "quote" | "replyTo" | "repost") => {
                validate_selection(&field.selection, Selection::ReferencedPost { remaining: 1 })?;
            }
            (Selection::ReferencedPost { remaining: 1 }, "quote" | "replyTo" | "repost") => {
                validate_selection(&field.selection, Selection::ReferencedPost { remaining: 0 })?;
            }
            (
                Selection::RootPost | Selection::ReferencedPost { .. },
                "id"
                | "text"
                | "createdAt"
                | "promotionStatus"
                | "mediaCoverageComplete"
                | "referenceCoverageComplete",
            )
            | (Selection::ReferencedPost { .. }, "relation")
            | (Selection::Author, "id" | "username" | "name")
            | (
                Selection::Media,
                "kind" | "contentType" | "sourceUrl" | "previewImageUrl" | "localFilePath",
            )
            | (Selection::MediaAvailability, "mediaKey" | "status" | "reason")
            | (Selection::UrlEntity, "url" | "expandedUrl" | "displayUrl" | "source")
            | (
                Selection::Metrics,
                "impressionCount" | "likeCount" | "replyCount" | "repostCount" | "quoteCount"
                | "bookmarkCount",
            )
            | (Selection::Reference, "id" | "relation")
            | (Selection::ReferenceAvailability, "postId" | "relation" | "status" | "reason")
            | (Selection::Availability, "postId" | "status" | "reason")
            | (
                Selection::PageInfo,
                "resultCount" | "nextToken" | "previousToken" | "newestId" | "oldestId",
            ) => {
                if !field.selection.is_empty() {
                    return Err(ValidationError);
                }
            }
            _ => return Err(Unsupported),
        }
    }
    Ok(())
}
