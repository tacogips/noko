use crate::adapter::{AdapterEntry, AdapterError, AdapterKind};
use noko_google_auth::env::{EnvGroup, ExternalSource, select_external};
use serde_json::{Value, json};

pub const ENTRIES: &[AdapterEntry] = &[
    AdapterEntry {
        module: "Plugins.Google.GoogleOAuthScope",
        function: "isWriteScope",
        kind: AdapterKind::Exempt(crate::adapter::Exemption::NonRuntimePolicy {
            reference: "NokoSpec.Plugins.Google.GoogleOAuthScope.reader_scopes_no_write: proof-only classifier with no Rust scope classifier; Rust scope selection is exercised by requiredScopes",
        }),
    },
    AdapterEntry {
        module: "Plugins.Google.GoogleOAuthScope",
        function: "requiredScopes",
        kind: AdapterKind::Relational {
            call: required_scopes,
            relation: scope_names,
            why: "Lean scope tags correspond to the exact Google OAuth scope URIs returned by Rust.",
        },
    },
    AdapterEntry {
        module: "Plugins.Google.GoogleOAuthScope",
        function: "EnvGroup.activeCount",
        kind: AdapterKind::Exempt(crate::adapter::Exemption::ModelHelper {
            covered_by: "selectExternal",
        }),
    },
    AdapterEntry {
        module: "Plugins.Google.GoogleOAuthScope",
        function: "selectFromGroup",
        kind: AdapterKind::Direct { call: select_group },
    },
    AdapterEntry {
        module: "Plugins.Google.GoogleOAuthScope",
        function: "selectExternal",
        kind: AdapterKind::Direct { call: select },
    },
    AdapterEntry {
        module: "Plugins.Google.GoogleOAuthScope",
        function: "resolveTokenSource",
        kind: AdapterKind::Direct { call: source },
    },
    AdapterEntry {
        module: "Plugins.Google.GoogleOAuthScope",
        function: "tokenRefreshDue",
        kind: AdapterKind::Direct { call: refresh },
    },
    AdapterEntry {
        module: "Plugins.Google.GoogleOAuthScope",
        function: "revokeDecision",
        kind: AdapterKind::Direct { call: revoke },
    },
    AdapterEntry {
        module: "Plugins.Google.GoogleOAuthScope",
        function: "invalidRaptDecision",
        kind: AdapterKind::Direct { call: invalid_rapt },
    },
];

fn group(v: &Value) -> Result<EnvGroup, AdapterError> {
    let b = |key: &str| {
        v.get(key)
            .and_then(Value::as_bool)
            .ok_or_else(|| AdapterError::Decode(key.into()))
    };
    Ok(EnvGroup {
        access_token: b("accessToken")?,
        token_store_json: b("tokenStoreJson")?,
        token_store_path: b("tokenStorePath")?,
        service_account_json: b("serviceAccountJson")?,
        service_account_path: b("serviceAccountPath")?,
    })
}
fn select(args: &Value) -> Result<Value, AdapterError> {
    let p = group(&args["profileGroup"])?;
    let q = group(&args["productGroup"])?;
    match select_external(p, q) {
        Ok(source) => {
            let value = source
                .map(|s| match s {
                    ExternalSource::AccessToken => "accessToken",
                    ExternalSource::TokenStoreJson => "tokenStoreJson",
                    ExternalSource::TokenStorePath => "tokenStorePath",
                    ExternalSource::ServiceAccountJson => "serviceAccountJson",
                    ExternalSource::ServiceAccountPath => "serviceAccountPath",
                })
                .map(|kind| json!({"kind":kind,"fields":{}}));
            Ok(json!({"kind":"ok","value":value}))
        }
        Err(_) => Ok(json!({"kind":"error","error":{"kind":"conflictingSources","fields":{}}})),
    }
}
fn invalid_rapt(args: &Value) -> Result<Value, AdapterError> {
    let e = args
        .get("oauthError")
        .and_then(Value::as_str)
        .ok_or_else(|| AdapterError::Decode("oauthError".into()))?;
    let s = args
        .get("oauthErrorSubtype")
        .and_then(Value::as_str)
        .ok_or_else(|| AdapterError::Decode("oauthErrorSubtype".into()))?;
    Ok(if noko_google_auth::product::is_invalid_rapt(e, s) {
        json!({"kind":"authRequired","fields":{"automaticRetry":false}})
    } else {
        json!({"kind":"otherError","fields":{}})
    })
}

fn select_group(args: &Value) -> Result<Value, AdapterError> {
    select(
        &json!({"profileGroup":args["g"],"productGroup":{"accessToken":false,"tokenStoreJson":false,"tokenStorePath":false,"serviceAccountJson":false,"serviceAccountPath":false}}),
    )
}
fn source(args: &Value) -> Result<Value, AdapterError> {
    use noko_google_auth::env::{TokenSource, select_token_source};
    let b = |k: &str| {
        args.get(k)
            .and_then(Value::as_bool)
            .ok_or_else(|| AdapterError::Decode(k.into()))
    };
    let kind =
        match select_token_source(b("hasExternal")?, b("stored")?, b("legacy")?, b("revoked")?) {
            TokenSource::Explicit => "explicit",
            TokenSource::Stored => "stored",
            TokenSource::Legacy => "legacy",
            TokenSource::None => "none",
        };
    Ok(json!({"kind":kind,"fields":{}}))
}
fn refresh(args: &Value) -> Result<Value, AdapterError> {
    let n =
        |k: &str| crate::canon::decode_u64(&args[k]).map_err(|_| AdapterError::Decode(k.into()));
    Ok(json!(noko_google_auth::env::refresh_due(
        n("now")?,
        n("expiresAt")?,
        n("margin")?
    )))
}
fn required_scopes(args: &Value) -> Result<Value, AdapterError> {
    use noko_google_auth::product::{
        GoogleProduct as P, GoogleRole as R, MarketingSubProduct as M, scopes_for,
    };
    let tag = |k: &str| {
        args.get(k)
            .and_then(|v| v.get("kind"))
            .and_then(Value::as_str)
            .ok_or_else(|| AdapterError::Decode(k.into()))
    };
    let p = match tag("p")? {
        "calendar" => P::Calendar,
        "gmail" => P::Gmail,
        "docs" => P::Docs,
        "sheets" => P::Sheets,
        "drive" => P::Drive,
        "analytics" => P::Analytics,
        "ocr" => P::Ocr,
        "service" => P::Service,
        "youtube" => P::Youtube,
        "marketing" => P::Marketing,
        _ => return Err(AdapterError::Domain("product".into())),
    };
    let r = match tag("r")? {
        "reader" => R::Reader,
        "draft" => R::Draft,
        "sender" => R::Sender,
        "threads" => R::Threads,
        "messageBox" => R::MessageBox,
        "writer" => R::Writer,
        "deleter" => R::Deleter,
        "admin" => R::Admin,
        "auth" => R::Auth,
        _ => return Err(AdapterError::Decode("role".into())),
    };
    let sub = if args["sub"].is_null() {
        None
    } else {
        Some(match args["sub"]["kind"].as_str() {
            Some("googleAds") => M::GoogleAds,
            Some("adsense") => M::AdSense,
            Some("admob") => M::AdMob,
            Some("analyticsData") => M::AnalyticsData,
            Some("searchConsole") => M::SearchConsole,
            _ => return Err(AdapterError::Decode("sub".into())),
        })
    };
    Ok(json!(scopes_for(p, r, sub)))
}
fn scope_names(_args: &Value, actual: &Value, expected: &Value) -> bool {
    let Some(actual) = actual.as_array() else {
        return actual == expected;
    };
    let Some(expected) = expected.as_array() else {
        return false;
    };
    actual.len() == expected.len()
        && actual.iter().zip(expected).all(|(uri, tag)| {
            let Some(uri) = uri.as_str() else {
                return false;
            };
            let Some(tag) = tag["kind"].as_str() else {
                return false;
            };
            let suffix = match tag {
                "calendarEventsReadonly" => "calendar.events.readonly",
                "calendarEvents" => "calendar.events",
                "calendarListReadonly" => "calendar.calendarlist.readonly",
                "calendarFreebusy" => "calendar.freebusy",
                "gmailReadonly" => "gmail.readonly",
                "gmailCompose" => "gmail.compose",
                "gmailSend" => "gmail.send",
                "gmailModify" => "gmail.modify",
                "gmailInsert" => "gmail.insert",
                "gmailFull" => return uri == "https://mail.google.com/",
                "documentsReadonly" => "documents.readonly",
                "documents" => "documents",
                "spreadsheetsReadonly" => "spreadsheets.readonly",
                "spreadsheets" => "spreadsheets",
                "driveReadonly" => "drive.readonly",
                "driveFile" => "drive.file",
                "analyticsReadonly" => "analytics.readonly",
                "tagmanagerReadonly" => "tagmanager.readonly",
                "analytics" => "analytics",
                "analyticsEdit" => "analytics.edit",
                "analyticsManageUsers" => "analytics.manage.users",
                "analyticsManageUsersReadonly" => "analytics.manage.users.readonly",
                "tagmanagerEditContainers" => "tagmanager.edit.containers",
                "tagmanagerEditContainerVersions" => "tagmanager.edit.containerversions",
                "tagmanagerPublish" => "tagmanager.publish",
                "tagmanagerDeleteContainers" => "tagmanager.delete.containers",
                "tagmanagerManageAccounts" => "tagmanager.manage.accounts",
                "tagmanagerManageUsers" => "tagmanager.manage.users",
                "adwords" => "adwords",
                "adsenseReadonly" => "adsense.readonly",
                "admobReadonly" => "admob.readonly",
                "admobReport" => "admob.report",
                "admobMonetization" => "admob.monetization",
                "webmastersReadonly" => "webmasters.readonly",
                "cloudPlatform" => "cloud-platform",
                "youtubeReadonly" => "youtube.readonly",
                "youtubeForceSsl" => "youtube.force-ssl",
                _ => return false,
            };
            uri.strip_prefix("https://www.googleapis.com/auth/") == Some(suffix)
        })
}

fn revoke(args: &Value) -> Result<Value, AdapterError> {
    use noko_google_auth::{
        bootstrap::validate_revoke_selection,
        product::{GoogleProduct, is_guarded_revoke_product},
    };
    let confirm = args
        .get("confirm")
        .and_then(Value::as_bool)
        .ok_or_else(|| AdapterError::Decode("confirm".into()))?;
    // Lean's revokeDecision models confirmation only and has no product parameter.
    let mut options = vec!["--profile".to_owned(), "example".to_owned()];
    if confirm {
        options.extend(["--confirm-credential".to_owned(), "example".to_owned()]);
    }
    let products = [
        GoogleProduct::Calendar,
        GoogleProduct::Gmail,
        GoogleProduct::Docs,
        GoogleProduct::Sheets,
        GoogleProduct::Drive,
        GoogleProduct::Analytics,
        GoogleProduct::Marketing,
        GoogleProduct::Ocr,
        GoogleProduct::Service,
        GoogleProduct::Youtube,
    ];
    let mut outcomes = products
        .into_iter()
        .filter(|product| is_guarded_revoke_product(*product))
        .map(|product| validate_revoke_selection(product, &options).is_ok());
    let first = outcomes
        .next()
        .ok_or_else(|| AdapterError::Domain("no guarded product".into()))?;
    if outcomes.any(|outcome| outcome != first) {
        return Err(AdapterError::Domain(
            "inconsistent guarded revoke decisions".into(),
        ));
    }
    let kind = if first { "ok" } else { "confirmRequired" };
    Ok(json!({"kind":kind,"fields":{}}))
}
