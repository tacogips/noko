//! Guarded admission and single-hop response handling shared by readers and browsers.
use super::*;
use noko_regexpx::{RegexOptions, Regexpx};

/// One admitted response. Redirect continuations contain a reserved, pinned next hop.
pub enum GuardedHop {
    Terminal(FetchResponse),
    Redirect {
        response: FetchResponse,
        continuation: HopContinuation,
    },
}

/// Opaque single-use authority to send the already admitted next request.
pub struct HopContinuation {
    destination: AdmittedDestination,
    redirects: usize,
    owner: Arc<()>,
}
impl HopContinuation {
    /// Canonical admitted URL, including its browser-visible fragment.
    pub fn url(&self) -> &::url::Url {
        &self.destination.url
    }
}

/// One chain's immutable policy, deadline and cancellation scope.
pub struct HopSession<'a, R> {
    fetcher: &'a Fetcher<R>,
    options: FetchOptions<'a>,
    cancel: &'a CancellationToken,
    deadline: Instant,
    pattern: Option<Regexpx>,
    owner: Arc<()>,
    started: bool,
}
impl<'a, R: Resolver> HopSession<'a, R> {
    /// Create a chain with one deadline shared by all admission and sends.
    pub fn new(
        fetcher: &'a Fetcher<R>,
        options: &FetchOptions<'a>,
        cancel: &'a CancellationToken,
    ) -> Result<Self, FetchError> {
        if options.timeout < Duration::from_millis(1)
            || options.timeout > Duration::from_secs(120)
            || !(1..=8_000_000).contains(&options.body_limit)
            || invalid_conditional_headers(options)
        {
            return Err(FetchError::InvalidOptions);
        }
        let pattern = options
            .allowed_url_pattern
            .map(|p| {
                if p.len() > 1024 {
                    return Err(FetchError::InvalidPattern);
                }
                Regexpx::compile(&format!("\\A(?:{p})\\z"), RegexOptions::default())
                    .map_err(|_| FetchError::InvalidPattern)
            })
            .transpose()?;
        Ok(Self {
            fetcher,
            options: *options,
            cancel,
            deadline: Instant::now() + options.timeout,
            pattern,
            owner: Arc::new(()),
            started: false,
        })
    }
    /// Admit and send the first hop, charging the shared budget.
    pub async fn start(
        &mut self,
        url: &str,
        budget: &mut FetchBudget,
    ) -> Result<GuardedHop, FetchError> {
        self.start_with(url, &DirectTransport::default(), Some(budget))
            .await
    }
    /// Consume a continuation and send its pinned destination without another admission.
    ///
    /// The caller must pass the same shared budget used by `start`. The
    /// continuation already reserved its request against that budget.
    pub async fn advance(
        &mut self,
        continuation: HopContinuation,
        budget: &mut FetchBudget,
    ) -> Result<GuardedHop, FetchError> {
        self.continue_with(continuation, &DirectTransport::default(), Some(budget))
            .await
    }
    pub(super) async fn start_with<T: Transport>(
        &mut self,
        url: &str,
        transport: &T,
        mut budget: Option<&mut FetchBudget>,
    ) -> Result<GuardedHop, FetchError> {
        if self.started {
            return Err(FetchError::InvalidOptions);
        }
        self.started = true;
        let operation = async {
            let admitted = self.admit(url, budget.as_deref_mut()).await?;
            self.send(admitted, 0, transport, budget).await
        };
        tokio::select! { biased; () = self.cancel.cancelled() => Err(FetchError::Cancelled), () = tokio::time::sleep_until(self.deadline) => Err(FetchError::Deadline), result = operation => result }
    }
    pub(super) async fn continue_with<T: Transport>(
        &self,
        continuation: HopContinuation,
        transport: &T,
        budget: Option<&mut FetchBudget>,
    ) -> Result<GuardedHop, FetchError> {
        if !Arc::ptr_eq(&self.owner, &continuation.owner) {
            return Err(FetchError::InvalidRedirect);
        }
        let operation = self.send(
            continuation.destination,
            continuation.redirects,
            transport,
            budget,
        );
        tokio::select! { biased; () = self.cancel.cancelled() => Err(FetchError::Cancelled), () = tokio::time::sleep_until(self.deadline) => Err(FetchError::Deadline), result = operation => result }
    }
    async fn admit(
        &self,
        url: &str,
        budget: Option<&mut FetchBudget>,
    ) -> Result<AdmittedDestination, FetchError> {
        if self.cancel.is_cancelled() {
            return Err(FetchError::Cancelled);
        }
        if Instant::now() >= self.deadline {
            return Err(FetchError::Deadline);
        }
        if let Some(budget) = budget {
            if budget.requests_remaining == 0 || budget.bytes_remaining == 0 {
                return Err(FetchError::BudgetExceeded);
            }
            budget.requests_remaining -= 1;
        }
        if let Some(pattern) = &self.pattern {
            require_pattern(pattern, url)?;
            let normalized = crate::url::parse_destination(url, self.options.blocked_hosts)
                .map_err(|error| FetchError::Resolve(ResolveError::Admission(error)))?;
            require_pattern(pattern, normalized.as_str())?;
        }
        self.fetcher
            .resolver
            .admit(url, self.options.blocked_hosts, self.deadline, self.cancel)
            .await
            .map_err(|e| match e {
                ResolveError::Cancelled => FetchError::Cancelled,
                ResolveError::Deadline => FetchError::Deadline,
                other => FetchError::Resolve(other),
            })
    }
    async fn send<T: Transport>(
        &self,
        admitted: AdmittedDestination,
        redirects: usize,
        transport: &T,
        mut budget: Option<&mut FetchBudget>,
    ) -> Result<GuardedHop, FetchError> {
        if self.cancel.is_cancelled() {
            return Err(FetchError::Cancelled);
        }
        if Instant::now() >= self.deadline {
            return Err(FetchError::Deadline);
        }
        let mut options = self.options;
        if let Some(b) = budget.as_deref() {
            if b.bytes_remaining == 0 {
                return Err(FetchError::BudgetExceeded);
            }
            options.body_limit = options.body_limit.min(b.bytes_remaining);
        }
        let response = transport.send(&admitted, &options, self.deadline).await?;
        check_headers(&response.headers)?;
        let status = response.status;
        let body = if status == StatusCode::OK && options.method != Method::Head {
            response.body
        } else {
            Vec::new()
        };
        if body.len() > options.body_limit {
            return Err(FetchError::BodyTooLarge);
        }
        if let Some(b) = budget.as_deref_mut() {
            b.bytes_remaining -= body.len();
        }
        let result = FetchResponse {
            status: status.as_u16(),
            url: admitted.url.to_string(),
            headers: response.headers,
            body,
        };
        match status {
            StatusCode::OK | StatusCode::NOT_MODIFIED => Ok(GuardedHop::Terminal(result)),
            StatusCode::MOVED_PERMANENTLY
            | StatusCode::FOUND
            | StatusCode::SEE_OTHER
            | StatusCode::TEMPORARY_REDIRECT
            | StatusCode::PERMANENT_REDIRECT => {
                if redirects == 3 {
                    return Err(FetchError::TooManyRedirects);
                }
                let next =
                    redirect_input(&admitted.url, &result.headers, self.options.blocked_hosts)?;
                let destination = self.admit(&next, budget).await?;
                Ok(GuardedHop::Redirect {
                    response: result,
                    continuation: HopContinuation {
                        destination,
                        redirects: redirects + 1,
                        owner: Arc::clone(&self.owner),
                    },
                })
            }
            _ => Err(FetchError::Status(status.as_u16())),
        }
    }
}
fn require_pattern(pattern: &Regexpx, url: &str) -> Result<(), FetchError> {
    if !pattern
        .is_match(url)
        .map_err(|_| FetchError::InvalidPattern)?
    {
        return Err(FetchError::PatternMismatch);
    }
    Ok(())
}

// Absolute targets keep their wire spelling until both policy checks run.
// Resolve relative locations against the admitted base before matching a full URL.
fn redirect_input(
    base: &::url::Url,
    headers: &hyper::HeaderMap,
    blocked: &[&str],
) -> Result<String, FetchError> {
    let mut locations = headers.get_all(header::LOCATION).iter();
    let location = locations
        .next()
        .ok_or(FetchError::InvalidRedirect)?
        .to_str()
        .map_err(|_| FetchError::InvalidRedirect)?;
    if locations.next().is_some()
        || location.is_empty()
        || location.len() > 4096
        || location.contains('\\')
        || location
            .chars()
            .any(|c| c.is_control() || c.is_whitespace())
    {
        return Err(FetchError::InvalidRedirect);
    }
    let absolute = if location.starts_with("//") {
        Some(format!("https:{location}"))
    } else if location.contains("://") {
        Some(location.to_owned())
    } else {
        if location
            .split(['/', '?', '#'])
            .next()
            .is_some_and(|part| part.contains(':'))
        {
            return Err(FetchError::InvalidRedirect);
        }
        None
    };
    if let Some(mut raw) = absolute {
        crate::url::parse_destination(&raw, blocked).map_err(|_| FetchError::InvalidRedirect)?;
        if !location.contains('#')
            && let Some(fragment) = base.fragment()
        {
            raw.push('#');
            raw.push_str(fragment);
        }
        return Ok(raw);
    }
    let mut next = base
        .join(location)
        .map_err(|_| FetchError::InvalidRedirect)?;
    if !location.contains('#') {
        next.set_fragment(base.fragment());
    }
    Ok(next.to_string())
}

#[cfg(test)]
impl HopContinuation {
    pub(crate) fn synthetic(url: &str) -> Self {
        Self {
            destination: AdmittedDestination {
                url: ::url::Url::parse(url).unwrap(),
                address: "8.8.8.8:443".parse().unwrap(),
            },
            redirects: 1,
            owner: Arc::new(()),
        }
    }
}
