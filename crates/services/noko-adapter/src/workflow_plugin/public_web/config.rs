use super::{
    AdapterError, Duration, MIN_FETCH_TIME, Value, invalid,
    response::{Failure, FailureMode},
};
use noko_publicweb::{parser::PageLinkPattern, transport::FetchOptions};
use serde_json::Map;

pub(super) struct Authored<'a> {
    pub url: &'a str,
    pub blocked: Vec<&'a str>,
    pub action: Action<'a>,
}

pub(super) enum Action<'a> {
    Page(Page),
    Parse { page: Page, body: &'a str },
    Response(Response<'a>),
}

impl<'a> Authored<'a> {
    pub(super) fn read(config: &'a Map<String, Value>) -> Result<Self, AdapterError> {
        let action = string(config, "action")?.unwrap_or("page");
        let fields: &[&str] = match action {
            "page" => &["options", "metadataOnly", "includeRaw", "linkPattern"],
            "parse" => &["options", "metadataOnly", "bodyBase64"],
            "response" => &[
                "headers",
                "maximumBytes",
                "timeoutMs",
                "allowedURLPattern",
                "failureMode",
            ],
            _ => return Err(invalid()),
        };
        if config.keys().any(|name| {
            !["action", "url", "blockedHosts"].contains(&name.as_str())
                && !fields.contains(&name.as_str())
        }) {
            return Err(invalid());
        }
        let url = string(config, "url")?.ok_or_else(invalid)?;
        let blocked = match config.get("blockedHosts") {
            None => Vec::new(),
            Some(value) => value
                .as_array()
                .ok_or_else(invalid)?
                .iter()
                .map(|host| host.as_str().ok_or_else(invalid))
                .collect::<Result<_, _>>()?,
        };
        let action = match action {
            "page" => Action::Page(Page::read(config)?),
            "parse" => {
                let body = string(config, "bodyBase64")?
                    .filter(|body| body.len() <= 2_666_668)
                    .ok_or_else(invalid)?;
                Action::Parse {
                    page: Page::read(config)?,
                    body,
                }
            }
            "response" => Action::Response(Response {
                config,
                failure_mode: match string(config, "failureMode")?.unwrap_or("throw") {
                    "throw" => FailureMode::Throw,
                    "result" => FailureMode::Result,
                    _ => return Err(invalid()),
                },
            }),
            _ => return Err(invalid()),
        };
        Ok(Self {
            url,
            blocked,
            action,
        })
    }
}

#[derive(PartialEq, Eq)]
pub(super) enum Mode {
    Auto,
    Http,
    Browser,
}

pub(super) struct Page {
    pub mode: Mode,
    pub timeout: Duration,
    pub min_text_chars: usize,
    pub max_text_chars: usize,
    pub metadata_only: bool,
    pub include_raw: bool,
    pub link_pattern: Option<PageLinkPattern>,
}

impl Page {
    fn read(config: &Map<String, Value>) -> Result<Self, AdapterError> {
        let empty = Map::new();
        let options = object(config, "options")?.unwrap_or(&empty);
        if options.keys().any(|key| {
            ![
                "mode",
                "minTextChars",
                "waitMs",
                "timeoutMs",
                "maxTextChars",
            ]
            .contains(&key.as_str())
        }) {
            return Err(invalid());
        }
        let mode = match string(options, "mode")?.unwrap_or("auto") {
            "auto" => Mode::Auto,
            "http" => Mode::Http,
            "browser" => Mode::Browser,
            _ => return Err(invalid()),
        };
        // The current browser result lacks the required page projection, but
        // validate its authored timing exactly the same way as HTTP and parse.
        bounded(options, "waitMs", 1500, 0, 5000)?;
        let timeout = Duration::from_millis(bounded(options, "timeoutMs", 20_000, 1000, 30_000)?);
        let metadata_only = boolean(config, "metadataOnly")?;
        let include_raw = boolean(config, "includeRaw")?;
        if include_raw && mode == Mode::Browser && !metadata_only {
            return Err(invalid());
        }
        let link_pattern = string(config, "linkPattern")?
            .map(PageLinkPattern::new)
            .transpose()
            .map_err(|_| invalid())?;
        Ok(Self {
            mode,
            timeout,
            min_text_chars: bounded(options, "minTextChars", 400, 0, 20_000)? as usize,
            max_text_chars: bounded(options, "maxTextChars", 20_000, 1, 50_000)? as usize,
            metadata_only,
            include_raw,
            link_pattern,
        })
    }
}

pub(super) struct Response<'a> {
    config: &'a Map<String, Value>,
    pub failure_mode: FailureMode,
}

impl<'a> Response<'a> {
    pub(super) fn options(
        &self,
        blocked: &'a [&'a str],
        ceiling: Duration,
    ) -> Result<FetchOptions<'a>, Failure> {
        self.checked_options(blocked, ceiling)
            .map_err(|_| Failure::Invalid)
    }

    fn checked_options(
        &self,
        blocked: &'a [&'a str],
        ceiling: Duration,
    ) -> Result<FetchOptions<'a>, AdapterError> {
        let mut etag = None;
        let mut modified = None;
        if let Some(headers) = object(self.config, "headers")? {
            if headers.len() > 2 {
                return Err(invalid());
            }
            for (name, value) in headers {
                let target = if name.eq_ignore_ascii_case("if-none-match") {
                    &mut etag
                } else if name.eq_ignore_ascii_case("if-modified-since") {
                    &mut modified
                } else {
                    return Err(invalid());
                };
                let header = value
                    .as_str()
                    .filter(|value| {
                        !value.is_empty()
                            && value.len() <= 1024
                            && !value.chars().any(char::is_control)
                    })
                    .ok_or_else(invalid)?;
                if target.replace(header).is_some() {
                    return Err(invalid());
                }
            }
        }
        let timeout = Duration::from_millis(bounded(self.config, "timeoutMs", 25_000, 1, 120_000)?)
            .min(ceiling);
        if timeout < MIN_FETCH_TIME {
            return Err(invalid());
        }
        let allowed_url_pattern = string(self.config, "allowedURLPattern")?;
        if allowed_url_pattern.is_some_and(|pattern| pattern.len() > 1024) {
            return Err(invalid());
        }
        Ok(FetchOptions {
            timeout,
            body_limit: bounded(self.config, "maximumBytes", 2_000_000, 1, 5_000_000)? as usize,
            blocked_hosts: blocked,
            allowed_url_pattern,
            if_none_match: etag,
            if_modified_since: modified,
            ..FetchOptions::default()
        })
    }
}

fn bounded(
    config: &Map<String, Value>,
    name: &str,
    default: u64,
    min: u64,
    max: u64,
) -> Result<u64, AdapterError> {
    match config.get(name) {
        None => Ok(default),
        Some(value) => value
            .as_u64()
            .filter(|n| (min..=max).contains(n))
            .ok_or_else(invalid),
    }
}

fn string<'a>(config: &'a Map<String, Value>, name: &str) -> Result<Option<&'a str>, AdapterError> {
    config
        .get(name)
        .map(|value| {
            value
                .as_str()
                .filter(|value| !value.is_empty())
                .ok_or_else(invalid)
        })
        .transpose()
}

fn boolean(config: &Map<String, Value>, name: &str) -> Result<bool, AdapterError> {
    config
        .get(name)
        .map_or(Ok(false), |value| value.as_bool().ok_or_else(invalid))
}

fn object<'a>(
    config: &'a Map<String, Value>,
    name: &str,
) -> Result<Option<&'a Map<String, Value>>, AdapterError> {
    config
        .get(name)
        .map(|value| value.as_object().ok_or_else(invalid))
        .transpose()
}
