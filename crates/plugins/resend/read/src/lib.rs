#![forbid(unsafe_code)]
use http::Method;

/// A Resend command and its default HTTP operation. Scoped contact selectors
/// require a caller to select the corresponding segment or audience path.
#[derive(Debug, Clone)]
pub struct Operation {
    pub name: &'static str,
    pub method: Method,
    pub path: &'static str,
}

/// Provider operations available in this tier.
#[must_use]
pub fn operations() -> Vec<Operation> {
    vec![
        Operation {
            name: "emails get",
            method: Method::GET,
            path: "emails/{id}",
        },
        Operation {
            name: "emails list",
            method: Method::GET,
            path: "emails",
        },
        Operation {
            name: "emails attachments list",
            method: Method::GET,
            path: "emails/{email-id}/attachments",
        },
        Operation {
            name: "emails attachments get",
            method: Method::GET,
            path: "emails/{email-id}/attachments/{attachment-id}",
        },
        Operation {
            name: "receiving get",
            method: Method::GET,
            path: "emails/receiving/{id}",
        },
        Operation {
            name: "receiving list",
            method: Method::GET,
            path: "emails/receiving",
        },
        Operation {
            name: "receiving attachments list",
            method: Method::GET,
            path: "emails/receiving/{email-id}/attachments",
        },
        Operation {
            name: "receiving attachments get",
            method: Method::GET,
            path: "emails/receiving/{email-id}/attachments/{attachment-id}",
        },
        Operation {
            name: "domains get",
            method: Method::GET,
            path: "domains/{id}",
        },
        Operation {
            name: "domains list",
            method: Method::GET,
            path: "domains",
        },
        Operation {
            name: "domains claim get",
            method: Method::GET,
            path: "domains/{domain-id}/claim",
        },
        Operation {
            name: "api-keys list",
            method: Method::GET,
            path: "api-keys",
        },
        Operation {
            name: "segments get",
            method: Method::GET,
            path: "segments/{id}",
        },
        Operation {
            name: "segments list",
            method: Method::GET,
            path: "segments",
        },
        Operation {
            name: "audiences get",
            method: Method::GET,
            path: "audiences/{id}",
        },
        Operation {
            name: "audiences list",
            method: Method::GET,
            path: "audiences",
        },
        Operation {
            name: "contacts get",
            method: Method::GET,
            path: "contacts/{id}",
        },
        Operation {
            name: "contacts list",
            method: Method::GET,
            path: "contacts",
        },
        Operation {
            name: "contacts topics list",
            method: Method::GET,
            path: "contacts/{contact-id}/topics",
        },
        Operation {
            name: "contacts segments list",
            method: Method::GET,
            path: "contacts/{contact-id}/segments",
        },
        Operation {
            name: "contact-properties get",
            method: Method::GET,
            path: "contact-properties/{id}",
        },
        Operation {
            name: "contact-properties list",
            method: Method::GET,
            path: "contact-properties",
        },
        Operation {
            name: "contacts imports get",
            method: Method::GET,
            path: "contacts/imports/{id}",
        },
        Operation {
            name: "contacts imports list",
            method: Method::GET,
            path: "contacts/imports",
        },
        Operation {
            name: "broadcasts get",
            method: Method::GET,
            path: "broadcasts/{id}",
        },
        Operation {
            name: "broadcasts list",
            method: Method::GET,
            path: "broadcasts",
        },
        Operation {
            name: "templates get",
            method: Method::GET,
            path: "templates/{id}",
        },
        Operation {
            name: "templates list",
            method: Method::GET,
            path: "templates",
        },
        Operation {
            name: "topics get",
            method: Method::GET,
            path: "topics/{id}",
        },
        Operation {
            name: "topics list",
            method: Method::GET,
            path: "topics",
        },
        Operation {
            name: "webhooks get",
            method: Method::GET,
            path: "webhooks/{id}",
        },
        Operation {
            name: "webhooks list",
            method: Method::GET,
            path: "webhooks",
        },
        Operation {
            name: "automations get",
            method: Method::GET,
            path: "automations/{id}",
        },
        Operation {
            name: "automations list",
            method: Method::GET,
            path: "automations",
        },
        Operation {
            name: "automations runs list",
            method: Method::GET,
            path: "automations/{automation-id}/runs",
        },
        Operation {
            name: "automations runs get",
            method: Method::GET,
            path: "automations/{automation-id}/runs/{run-id}",
        },
        Operation {
            name: "events get",
            method: Method::GET,
            path: "events/{id}",
        },
        Operation {
            name: "events list",
            method: Method::GET,
            path: "events",
        },
        Operation {
            name: "logs get",
            method: Method::GET,
            path: "logs/{id}",
        },
        Operation {
            name: "logs list",
            method: Method::GET,
            path: "logs",
        },
        Operation {
            name: "oauth-grants list",
            method: Method::GET,
            path: "oauth/grants",
        },
        Operation {
            name: "suppressions get",
            method: Method::GET,
            path: "suppressions/{id}",
        },
        Operation {
            name: "suppressions list",
            method: Method::GET,
            path: "suppressions",
        },
    ]
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn operation_names_are_unique_and_tier_is_correct() {
        let entries = operations();
        let names: std::collections::BTreeSet<_> = entries.iter().map(|op| op.name).collect();
        assert_eq!(names.len(), entries.len());
        assert_eq!(entries.len(), 43);
        assert!(entries.iter().all(|op| op.method == Method::GET));
    }
}

/// Construct a global or scoped contact path, rejecting segment-scoped single-contact requests.
pub fn contact_path(
    identifier: Option<&str>,
    segment: Option<&str>,
    audience: Option<&str>,
) -> Result<String, &'static str> {
    let segment = segment.filter(|s| !s.is_empty());
    let audience = audience.filter(|s| !s.is_empty());
    if identifier.is_some() && segment.is_some() {
        return Err("a segment cannot scope one contact");
    }
    let mut parts = Vec::new();
    if let Some(id) = segment {
        parts.extend(["segments", id]);
    } else if let Some(id) = audience {
        parts.extend(["audiences", id]);
    }
    parts.push("contacts");
    if let Some(id) = identifier {
        parts.push(id);
    }
    if parts
        .iter()
        .any(|s| s.trim().is_empty() || *s == "." || *s == "..")
    {
        return Err("invalid identifier");
    }
    let mut url = url::Url::parse("https://example.invalid/").map_err(|_| "invalid path")?;
    {
        let mut path = url.path_segments_mut().map_err(|_| "invalid path")?;
        path.clear();
        for part in parts {
            path.push(part);
        }
    }
    Ok(url.path().trim_start_matches('/').to_owned())
}

#[cfg(test)]
mod contact_tests {
    use super::contact_path;
    #[test]
    fn scoped_paths_and_identifier_encoding() {
        assert_eq!(
            contact_path(None, Some("s/1"), None).unwrap(),
            "segments/s%2F1/contacts"
        );
        assert_eq!(
            contact_path(Some("user@example.com"), None, Some("a")).unwrap(),
            "audiences/a/contacts/user@example.com"
        );
        assert!(contact_path(Some("id"), Some("s"), None).is_err());
        assert!(contact_path(Some(".."), None, None).is_err());
    }
}

#[cfg(test)]
mod parity_tests {
    use super::*;
    #[test]
    fn nested_and_alias_routes_match_provider_and_cli_flags() {
        let entries = operations();
        for (name, path) in [
            ("templates get", "templates/{id}"),
            ("suppressions get", "suppressions/{id}"),
            (
                "receiving attachments get",
                "emails/receiving/{email-id}/attachments/{attachment-id}",
            ),
            (
                "automations runs get",
                "automations/{automation-id}/runs/{run-id}",
            ),
        ] {
            assert_eq!(
                entries.iter().find(|op| op.name == name).unwrap().path,
                path
            );
        }
    }
}
