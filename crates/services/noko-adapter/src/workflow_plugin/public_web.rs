//! Host-injected guarded PublicWeb workflow actions.
mod config;
mod response;

use std::time::Duration;

use base64::{Engine as _, engine::general_purpose::STANDARD};
use noko_clock::Clock;
use noko_publicweb::{
    browser::{BrowserBridge, BrowserError, BrowserPage, GuardedFetch, Mediator},
    parser::{PageProjection, parse_page},
    transport::{FetchBudget, FetchOptions, FetchResponse},
    url::parse_destination,
};
use noko_session::{
    AdapterError, AdapterFuture, NodeOutcome, PluginAuthoredContext, PluginExecutionRequest,
};
use serde_json::{Value, json};
use tokio::{sync::Semaphore, time::Instant};
use tokio_util::sync::CancellationToken;

use self::{
    config::{Action, Authored, Mode, Page},
    response::{Failure, response_payload},
};
use super::{BuiltinWorkflow, data};

const PAGE_BYTES: usize = 2_000_000;
const PAGE_OUTPUT_BYTES: usize = 4_000_000;
// The bridge charges each encoded link plus one separator. The array adds one byte.
const BROWSER_LINK_BYTES: usize = 128 * 1024 + 1;
const MIN_FETCH_TIME: Duration = Duration::from_millis(1);
// A permit remains with the parser even if the invocation stops waiting.
static PAGE_PARSERS: Semaphore = Semaphore::const_new(4);

/// Host-controlled guarded transport, renderer, and clock for authored actions.
pub struct PublicWebBuiltinWorkflow<'a, F, B> {
    pub fetcher: &'a F,
    pub browser: &'a B,
    pub fallback: &'a dyn BuiltinWorkflow,
    pub clock: &'a dyn Clock,
    pub timeout_ceiling: Duration,
}

fn invalid() -> AdapterError {
    AdapterError("invalid public-web configuration".into())
}

impl<F: GuardedFetch + Sync, B: BrowserBridge + Sync> BuiltinWorkflow
    for PublicWebBuiltinWorkflow<'_, F, B>
{
    fn execute<'a>(
        &'a self,
        id: &'a str,
        request: &'a PluginExecutionRequest,
    ) -> AdapterFuture<'a, NodeOutcome> {
        self.execute_authored(id, request, PluginAuthoredContext::default())
    }
    fn execute_authored<'a>(
        &'a self,
        id: &'a str,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async move {
            if id != "noko/public-web" {
                return self.fallback.execute_authored(id, request, authored).await;
            }
            self.run(request, authored).await
        })
    }
    fn execute_for_workflow<'a>(
        &'a self,
        id: &'a str,
        request: &'a PluginExecutionRequest,
        authored: PluginAuthoredContext<'a>,
        workflow_id: &'a noko_workflow::model::WorkflowId,
    ) -> AdapterFuture<'a, NodeOutcome> {
        Box::pin(async move {
            if id != "noko/public-web" {
                return self
                    .fallback
                    .execute_for_workflow(id, request, authored, workflow_id)
                    .await;
            }
            self.run(request, authored).await
        })
    }
}

impl<F: GuardedFetch + Sync, B: BrowserBridge + Sync> PublicWebBuiltinWorkflow<'_, F, B> {
    async fn run(
        &self,
        request: &PluginExecutionRequest,
        authored: PluginAuthoredContext<'_>,
    ) -> Result<NodeOutcome, AdapterError> {
        check_cancel(&request.cancel).map_err(Failure::error)?;
        if authored.version.is_some_and(|version| version != "1") {
            return Err(invalid());
        }
        let config = data::render_config(
            "noko/public-web",
            authored.config.ok_or_else(invalid)?,
            &request.input,
        )?;
        if serde_json::to_vec(&config).map_err(|_| invalid())?.len() > PAGE_OUTPUT_BYTES {
            return Err(invalid());
        }
        let Authored {
            url,
            blocked,
            action,
        } = Authored::read(&config)?;
        let output = match action {
            Action::Page(page) => self.page(url, &blocked, &page, &request.cancel).await?,
            Action::Parse { page, body } => {
                let deadline = Instant::now() + page.timeout.min(self.timeout_ceiling);
                check_interruption(&request.cancel, deadline).map_err(Failure::error)?;
                let bytes = STANDARD
                    .decode(body)
                    .map_err(|_| Failure::Invalid.error())?;
                if bytes.len() > PAGE_BYTES {
                    return Err(Failure::Budget.error());
                }
                let projected =
                    project_document(url, &blocked, bytes, &page, deadline, &request.cancel)
                        .await
                        .map_err(Failure::error)?;
                let output = self.project(&page, projected)?;
                check_interruption(&request.cancel, deadline).map_err(Failure::error)?;
                output
            }
            Action::Response(response) => {
                let outcome = async {
                    let options = response.options(&blocked, self.timeout_ceiling)?;
                    let deadline = Instant::now() + options.timeout;
                    let received = self.fetch(url, options, deadline, &request.cancel).await?;
                    response_payload(received, response.failure_mode, &blocked)
                }
                .await;
                response.failure_mode.project(outcome)?
            }
        };
        check_cancel(&request.cancel).map_err(Failure::error)?;
        Ok(NodeOutcome { output })
    }

    async fn page(
        &self,
        url: &str,
        blocked: &[&str],
        page: &Page,
        cancel: &CancellationToken,
    ) -> Result<Value, AdapterError> {
        let deadline = Instant::now() + page.timeout.min(self.timeout_ceiling);
        if page.mode == Mode::Browser && !page.metadata_only {
            return self
                .browser_page(url, blocked, page, deadline, cancel)
                .await;
        }
        let response = self
            .fetch(
                url,
                FetchOptions {
                    blocked_hosts: blocked,
                    body_limit: PAGE_BYTES,
                    ..FetchOptions::default()
                },
                deadline,
                cancel,
            )
            .await;
        let projection = match response {
            Ok(response) if response.status == 200 => {
                project_document(
                    &response.url,
                    blocked,
                    response.body,
                    page,
                    deadline,
                    cancel,
                )
                .await
            }
            Ok(response) => Err(Failure::status(response.status)),
            Err(error) => Err(error),
        };
        match projection {
            Ok(projected) => {
                if page.metadata_only
                    || page.mode == Mode::Http
                    || page.include_raw
                    || projected
                        .page
                        .text
                        .chars()
                        .take(page.max_text_chars)
                        .count()
                        >= page.min_text_chars
                {
                    let output = self.project(page, projected)?;
                    check_interruption(cancel, deadline).map_err(Failure::error)?;
                    return Ok(output);
                }
                self.browser_page(url, blocked, page, deadline, cancel)
                    .await
            }
            Err(error)
                if page.mode == Mode::Auto
                    && !page.metadata_only
                    && !page.include_raw
                    && error.can_render() =>
            {
                self.browser_page(url, blocked, page, deadline, cancel)
                    .await
            }
            Err(error) => Err(error.error()),
        }
    }

    async fn browser_page(
        &self,
        url: &str,
        blocked: &[&str],
        page: &Page,
        deadline: Instant,
        cancel: &CancellationToken,
    ) -> Result<Value, AdapterError> {
        check_interruption(cancel, deadline).map_err(Failure::error)?;
        parse_destination(url, blocked).map_err(|e| Failure::from(e).error())?;
        let child = cancel.child_token();
        let _guard = child.clone().drop_guard();
        let mut mediator = Mediator::with_deadline(self.fetcher, blocked, None, deadline, &child);
        let render = self
            .browser
            .render_page(url, page.wait, page.max_text_chars, &mut mediator);
        tokio::pin!(render);
        let (result, interrupted) = tokio::select! {
            biased;
            () = cancel.cancelled() => (Err(Failure::Cancelled), true),
            () = tokio::time::sleep_until(deadline) => (Err(Failure::Deadline), true),
            result = &mut render => (result.map_err(|error| match error {
                BrowserError::Fetch(error) => Failure::from(error),
                BrowserError::Blocked => Failure::Blocked,
                BrowserError::Unavailable | BrowserError::Failed => Failure::Transport,
            }), false),
        };
        if interrupted {
            child.cancel();
            let _ = tokio::time::timeout(Duration::from_secs(1), &mut render).await;
        }
        let projected = browser_projection(
            result.map_err(Failure::error)?,
            blocked,
            page,
            deadline,
            cancel,
        )
        .await
        .map_err(Failure::error)?;
        let output = self.project_with_method(page, projected, "browser")?;
        check_interruption(cancel, deadline).map_err(Failure::error)?;
        Ok(output)
    }

    async fn fetch(
        &self,
        url: &str,
        mut options: FetchOptions<'_>,
        deadline: Instant,
        cancel: &CancellationToken,
    ) -> Result<FetchResponse, Failure> {
        check_cancel(cancel)?;
        parse_destination(url, options.blocked_hosts).map_err(Failure::from)?;
        let remaining = deadline.saturating_duration_since(Instant::now());
        if remaining.is_zero() {
            return Err(Failure::Deadline);
        }
        options.timeout = remaining.max(MIN_FETCH_TIME);
        let mut budget = FetchBudget {
            requests_remaining: 4,
            bytes_remaining: options.body_limit,
        };
        let response = tokio::select! {
            biased;
            () = cancel.cancelled() => return Err(Failure::Cancelled),
            () = tokio::time::sleep_until(deadline) => return Err(Failure::Deadline),
            response = self.fetcher.fetch(url, &options, cancel, &mut budget) => response.map_err(Failure::from)?,
        };
        if response.body.len() > options.body_limit {
            return Err(Failure::Budget);
        }
        Ok(response)
    }

    fn project(&self, page: &Page, projected: ProjectedPage) -> Result<Value, AdapterError> {
        self.project_with_method(page, projected, "http")
    }

    fn project_with_method(
        &self,
        page: &Page,
        projected: ProjectedPage,
        method: &str,
    ) -> Result<Value, AdapterError> {
        let ProjectedPage {
            url,
            page: projected,
            raw,
        } = projected;
        let mut output = json!({
            "kind": "web-page",
            "url": url,
            "title": truncate(&projected.title, 500),
            "text": truncate(&projected.text, page.max_text_chars),
            "links": projected.links,
            "method": method,
            "fetched_at": self.clock.now().to_rfc3339_opts(chrono::SecondsFormat::Secs, true),
            "content_scope": if page.metadata_only { "public-headline-and-lead" } else { "page" },
            "published_at": projected.published_at.as_deref().map(|date| truncate(date, 80)),
        });
        if page.metadata_only {
            output["canonical"] = json!(projected.canonical);
        }
        if let Some(raw) = raw {
            output["raw_body_base64"] = json!(STANDARD.encode(raw));
        }
        if output_len(&output)? > PAGE_OUTPUT_BYTES {
            return Err(Failure::Budget.error());
        }
        Ok(output)
    }
}

struct ProjectedPage {
    url: String,
    page: PageProjection,
    raw: Option<Vec<u8>>,
}

async fn project_document(
    url: &str,
    blocked: &[&str],
    bytes: Vec<u8>,
    options: &Page,
    deadline: Instant,
    cancel: &CancellationToken,
) -> Result<ProjectedPage, Failure> {
    check_interruption(cancel, deadline)?;
    let base = parse_destination(url, blocked).map_err(Failure::from)?;
    let metadata_only = options.metadata_only;
    let include_raw = options.include_raw;
    let link_pattern = options.link_pattern.clone();
    run_page_projection(deadline, cancel, move |parse_cancel| {
        let page = parse_page(
            &bytes,
            &base,
            metadata_only,
            link_pattern.as_ref(),
            deadline,
            parse_cancel,
        )
        .map_err(Failure::from)?;
        Ok(ProjectedPage {
            url: base.into(),
            page,
            raw: include_raw.then_some(bytes),
        })
    })
    .await
}

async fn run_page_projection(
    deadline: Instant,
    cancel: &CancellationToken,
    project: impl FnOnce(&CancellationToken) -> Result<ProjectedPage, Failure> + Send + 'static,
) -> Result<ProjectedPage, Failure> {
    check_interruption(cancel, deadline)?;
    let parse_cancel = cancel.child_token();
    let _cancel_when_dropped = parse_cancel.clone().drop_guard();
    let permit = tokio::select! {
        biased;
        () = cancel.cancelled() => return Err(Failure::Cancelled),
        () = tokio::time::sleep_until(deadline) => return Err(Failure::Deadline),
        permit = PAGE_PARSERS.acquire() => permit.map_err(|_| Failure::Invalid)?,
    };
    let job = tokio::task::spawn_blocking(move || {
        let _permit = permit;
        check_interruption(&parse_cancel, deadline)?;
        project(&parse_cancel)
    });
    let result = tokio::select! {
        biased;
        () = cancel.cancelled() => return Err(Failure::Cancelled),
        () = tokio::time::sleep_until(deadline) => return Err(Failure::Deadline),
        result = job => result,
    };
    check_interruption(cancel, deadline)?;
    result.map_err(|_| Failure::Invalid)?
}

fn check_interruption(cancel: &CancellationToken, deadline: Instant) -> Result<(), Failure> {
    check_cancel(cancel)?;
    if Instant::now() >= deadline {
        return Err(Failure::Deadline);
    }
    Ok(())
}

fn truncate(value: &str, maximum: usize) -> String {
    value.chars().take(maximum).collect()
}

fn check_cancel(cancel: &CancellationToken) -> Result<(), Failure> {
    if cancel.is_cancelled() {
        return Err(Failure::Cancelled);
    }
    Ok(())
}

fn output_len(value: &Value) -> Result<usize, AdapterError> {
    serde_json::to_vec(value)
        .map(|bytes| bytes.len())
        .map_err(|_| invalid())
}

async fn browser_projection(
    value: BrowserPage,
    blocked: &[&str],
    page: &Page,
    deadline: Instant,
    cancel: &CancellationToken,
) -> Result<ProjectedPage, Failure> {
    use std::collections::HashSet;
    if value.url.len() > 4096
        || value.title.chars().count() > 500
        || value.text.chars().count() > page.max_text_chars
        || value.links.len() > 200
        || value.links.iter().any(|link| link.len() > 4096)
        || value
            .published_at
            .as_ref()
            .is_some_and(|date| date.chars().count() > 80)
    {
        return Err(Failure::Invalid);
    }
    let base = parse_destination(&value.url, blocked).map_err(Failure::from)?;
    let link_pattern = page.link_pattern.clone();
    run_page_projection(deadline, cancel, move |cancel| {
        let mut bytes = 1;
        for href in &value.links {
            check_interruption(cancel, deadline)?;
            bytes += serde_json::to_vec(href)
                .map_err(|_| Failure::Invalid)?
                .len()
                + 1;
            if bytes > BROWSER_LINK_BYTES {
                return Err(Failure::Budget);
            }
        }
        let mut seen = HashSet::new();
        let mut links = Vec::new();
        for href in value.links {
            check_interruption(cancel, deadline)?;
            let Ok(link) = base.join(&href) else { continue };
            if link.scheme() != "https"
                || !link.username().is_empty()
                || link.password().is_some()
                || link.port_or_known_default() != Some(443)
                || link.as_str().len() > 4096
            {
                continue;
            }
            if let Some(pattern) = &link_pattern
                && !pattern.matches(&base, &link).map_err(Failure::from)?
            {
                continue;
            }
            if seen.insert(link.clone()) {
                links.push(link.to_string());
            }
            if links.len() == 50 {
                break;
            }
        }
        Ok(ProjectedPage {
            url: base.to_string(),
            raw: None,
            page: PageProjection {
                title: value.title,
                text: value.text,
                links,
                published_at: value.published_at,
                canonical: None,
            },
        })
    })
    .await
}
