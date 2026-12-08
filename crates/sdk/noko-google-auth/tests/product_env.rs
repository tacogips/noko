use noko_google_auth::env::{
    EnvError, EnvGroup, ExternalSource, ProfileName, TokenSource, callback_config, refresh_due,
    resolve_alias, select_external, select_token_source, xdg_root,
};
use noko_google_auth::product::{
    GoogleProduct as P, GoogleRole as R, MarketingSubProduct as M, add_cloud_platform_scope,
    is_guarded_revoke_product, is_invalid_rapt, requires_custom_gcloud_client, scopes_for,
};
use noko_tool_kit::EnvMap;
use proptest::prelude::*;
use std::path::Path;

#[test]
fn scope_matrix_and_product_policy() {
    assert_eq!(
        scopes_for(P::Gmail, R::MessageBox, None).unwrap(),
        ["https://mail.google.com/"]
    );
    assert!(scopes_for(P::Docs, R::Reader, Some(M::AdSense)).is_none());
    assert!(scopes_for(P::Marketing, R::Writer, Some(M::AdSense)).is_none());
    assert!(scopes_for(P::Marketing, R::Admin, Some(M::AdMob)).is_none());
    assert_eq!(
        scopes_for(P::Marketing, R::Reader, Some(M::AdMob))
            .unwrap()
            .len(),
        2
    );
    assert!(requires_custom_gcloud_client(P::Gmail));
    assert!(!requires_custom_gcloud_client(P::Service));
    assert!(is_guarded_revoke_product(P::Ocr));
    assert!(is_invalid_rapt("invalid_grant", "invalid_rapt"));
    let mut scopes = scopes_for(P::Service, R::Reader, None).unwrap();
    add_cloud_platform_scope(&mut scopes);
    assert_eq!(scopes.len(), 1);
}

#[test]
fn external_alias_and_path_isolation() {
    let profile = EnvGroup {
        access_token: true,
        ..Default::default()
    };
    let product = EnvGroup {
        token_store_json: true,
        service_account_json: true,
        ..Default::default()
    };
    assert_eq!(
        select_external(profile, product),
        Ok(Some(ExternalSource::AccessToken))
    );
    assert_eq!(
        select_external(EnvGroup::default(), product),
        Err(EnvError::Conflict)
    );
    let mut env = EnvMap::new();
    env.insert("NOKO_TEST".into(), "one".into());
    env.insert("LEGACY_TEST".into(), "two".into());
    assert_eq!(
        resolve_alias(&env, "NOKO_TEST", &["LEGACY_TEST"]),
        Err(EnvError::Conflict)
    );
    env.insert("HOME".into(), "/home/user".into());
    assert_eq!(
        xdg_root(&env, "XDG_CONFIG_HOME", ".config").unwrap(),
        Path::new("/home/user/.config")
    );
    env.insert("XDG_CONFIG_HOME".into(), "relative".into());
    assert_eq!(
        xdg_root(&env, "XDG_CONFIG_HOME", ".config"),
        Err(EnvError::InvalidPath)
    );
    assert_eq!(callback_config(None, Some(Path::new("shared")), true), None);
}

proptest! {
    #[test]
    fn profile_validation_matches_ascii(value in ".{0,160}") {
        let valid = !value.is_empty() && value.len() <= 128 && value.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-');
        prop_assert_eq!(ProfileName::parse(&value).is_ok(), valid);
    }
    #[test]
    fn token_precedence_and_margin(explicit: bool, stored: bool, legacy: bool, revoked: bool, now: u64, expiry: u64) {
        let expected = if explicit { TokenSource::Explicit } else if stored { TokenSource::Stored } else if legacy && !revoked { TokenSource::Legacy } else { TokenSource::None };
        prop_assert_eq!(select_token_source(explicit, stored, legacy, revoked), expected);
        prop_assert_eq!(refresh_due(now, expiry, 60), expiry <= now.saturating_add(60));
    }
}

#[test]
fn product_environment_bindings_and_client_selection() {
    use noko_google_auth::env::{
        ClientSource, external_source, oauth_client_source, select_config_paths,
    };
    let mut env = EnvMap::new();
    let profile = ProfileName::parse("work-profile").unwrap();
    env.insert(
        "GOOGLE_DOCUMENTS_GATEWAY_CREDENTIAL_WORK_PROFILE_ACCESS_TOKEN".into(),
        String::new(),
    );
    env.insert("GOOGLE_DOCS_GATEWAY_TOKEN_STORE_PATH".into(), "file".into());
    assert_eq!(
        external_source(&env, P::Docs, Some(&profile)),
        Ok(Some(ExternalSource::AccessToken))
    );
    env.insert(
        "NOKO_GOOGLE_DOCS_CREDENTIAL_WORK_PROFILE_ACCESS_TOKEN".into(),
        "different".into(),
    );
    assert_eq!(
        external_source(&env, P::Docs, Some(&profile)),
        Ok(Some(ExternalSource::AccessToken))
    );
    env.insert(
        "GOOGLE_DOCUMENTS_GATEWAY_CREDENTIAL_WORK_PROFILE_ACCESS_TOKEN".into(),
        "other".into(),
    );
    assert_eq!(
        external_source(&env, P::Docs, Some(&profile)),
        Err(EnvError::Conflict)
    );
    env.insert(
        "NOKO_GOOGLE_DOCS_CREDENTIAL_WORK_PROFILE_OAUTH_CLIENT_JSON".into(),
        "{}".into(),
    );
    env.insert(
        "GOOGLE_DOCS_GATEWAY_OAUTH_CLIENT_PATH".into(),
        "/shared".into(),
    );
    assert_eq!(
        oauth_client_source(&env, P::Docs, Some(&profile)),
        Ok(Some(ClientSource::Json("{}")))
    );
    let paths = select_config_paths(
        Some(Path::new("product-client")),
        None,
        Some(Path::new("service-client")),
        Some(Path::new("service-callback")),
        false,
    );
    assert_eq!(paths.client, Some(Path::new("product-client")));
    assert_eq!(paths.callback, None);
}

#[test]
fn legacy_xdg_fallback_obeys_revocation() {
    use noko_google_auth::env::{legacy_xdg_directory, select_xdg_location};
    let mut env = EnvMap::new();
    env.insert("HOME".into(), "/home/user".into());
    let legacy = legacy_xdg_directory(&env, P::Gmail, true).unwrap();
    assert_eq!(legacy, Path::new("/home/user/.local/state/gmail-gateway"));
    let canonical = Path::new("/home/user/.local/state/noko/gmail");
    let selected =
        select_xdg_location(canonical, &legacy, false, |p| Ok::<_, ()>(p == legacy)).unwrap();
    assert_eq!(selected.as_deref(), Some(legacy.as_path()));
    let mut calls = 0;
    let selected = select_xdg_location(canonical, &legacy, true, |_| {
        calls += 1;
        Ok::<_, ()>(false)
    })
    .unwrap();
    assert_eq!(selected, None);
    assert_eq!(calls, 1);
}

proptest! {
    #[test]
    fn profile_group_shadows_product_conflicts(profile_access: bool, profile_json: bool, product_access: bool, product_json: bool) {
        let profile = EnvGroup { access_token: profile_access, token_store_json: profile_json, ..Default::default() };
        let product = EnvGroup { access_token: product_access, token_store_json: product_json, ..Default::default() };
        let chosen = if profile_access || profile_json { profile } else { product };
        let expected = match (chosen.access_token, chosen.token_store_json) {
            (true, true) => Err(EnvError::Conflict),
            (true, false) => Ok(Some(ExternalSource::AccessToken)),
            (false, true) => Ok(Some(ExternalSource::TokenStoreJson)),
            (false, false) => Ok(None),
        };
        prop_assert_eq!(select_external(profile, product), expected);
    }
}

#[test]
fn reader_scope_matrix_is_exact_and_read_only() {
    let cases: &[(P, &[&str])] = &[
        (P::Gmail, &["gmail.readonly"]),
        (P::Docs, &["documents.readonly"]),
        (P::Sheets, &["spreadsheets.readonly"]),
        (P::Drive, &["drive.readonly"]),
        (
            P::Calendar,
            &[
                "calendar.events.readonly",
                "calendar.calendarlist.readonly",
                "calendar.freebusy",
            ],
        ),
        (P::Analytics, &["analytics.readonly", "tagmanager.readonly"]),
        (P::Youtube, &["youtube.readonly"]),
    ];
    for &(product, suffixes) in cases {
        let expected: Vec<String> = suffixes
            .iter()
            .map(|s| format!("https://www.googleapis.com/auth/{s}"))
            .collect();
        let actual = scopes_for(product, R::Reader, None).unwrap();
        assert_eq!(actual, expected, "{product:?}");
        assert!(
            actual
                .iter()
                .all(|s| s.ends_with(".readonly") || s.ends_with(".freebusy")),
            "{product:?}"
        );
    }
}

#[test]
fn product_and_marketing_role_matrix_matches_formal_model() {
    let products = [
        P::Calendar,
        P::Gmail,
        P::Docs,
        P::Sheets,
        P::Drive,
        P::Analytics,
        P::Ocr,
        P::Service,
        P::Youtube,
    ];
    let roles = [
        R::Reader,
        R::Draft,
        R::Sender,
        R::Threads,
        R::MessageBox,
        R::Writer,
        R::Deleter,
        R::Admin,
        R::Auth,
    ];
    let subs = [
        M::GoogleAds,
        M::AdSense,
        M::AdMob,
        M::AnalyticsData,
        M::SearchConsole,
    ];
    for product in products {
        for role in roles {
            for sub in subs {
                assert_eq!(
                    scopes_for(product, role, Some(sub)),
                    None,
                    "{product:?} {role:?} {sub:?}"
                );
            }
        }
    }
    for role in roles {
        assert_eq!(scopes_for(P::Marketing, role, None), None, "{role:?}");
        for sub in [M::AdSense, M::AnalyticsData, M::SearchConsole] {
            assert_eq!(
                scopes_for(P::Marketing, role, Some(sub)).is_some(),
                role == R::Reader,
                "{role:?} {sub:?}"
            );
        }
        assert_eq!(
            scopes_for(P::Marketing, role, Some(M::AdMob)).is_some(),
            matches!(role, R::Reader | R::Writer),
            "{role:?}"
        );
        let ads = matches!(role, R::Reader | R::Writer | R::Deleter | R::Admin);
        assert_eq!(
            scopes_for(P::Marketing, role, Some(M::GoogleAds)),
            ads.then(|| vec!["https://www.googleapis.com/auth/adwords".to_owned()]),
            "{role:?}"
        );
    }
    assert_eq!(
        scopes_for(P::Marketing, R::Reader, Some(M::AdMob)).unwrap(),
        [
            "https://www.googleapis.com/auth/admob.readonly",
            "https://www.googleapis.com/auth/admob.report"
        ]
    );
    assert_eq!(
        scopes_for(P::Marketing, R::Writer, Some(M::AdMob)).unwrap(),
        ["https://www.googleapis.com/auth/admob.monetization"]
    );
}

#[test]
fn product_policies_and_cloud_scope_match_matrix() {
    let cases = [
        (P::Calendar, true, false),
        (P::Gmail, true, true),
        (P::Docs, true, true),
        (P::Sheets, true, true),
        (P::Drive, true, true),
        (P::Analytics, true, false),
        (P::Marketing, true, false),
        (P::Ocr, false, true),
        (P::Service, false, false),
        (P::Youtube, true, false),
    ];
    for (product, custom, guarded) in cases {
        assert_eq!(
            requires_custom_gcloud_client(product),
            custom,
            "{product:?}"
        );
        assert_eq!(is_guarded_revoke_product(product), guarded, "{product:?}");
    }
    let mut scopes = vec!["https://www.googleapis.com/auth/gmail.readonly".to_owned()];
    add_cloud_platform_scope(&mut scopes);
    assert_eq!(
        scopes,
        [
            "https://www.googleapis.com/auth/gmail.readonly",
            "https://www.googleapis.com/auth/cloud-platform"
        ]
    );
    add_cloud_platform_scope(&mut scopes);
    assert_eq!(scopes.len(), 2);
}

#[test]
fn only_listed_product_role_pairs_have_scopes() {
    let valid: &[(P, &[R])] = &[
        (P::Calendar, &[R::Reader, R::Writer]),
        (
            P::Gmail,
            &[R::Reader, R::Draft, R::Sender, R::Threads, R::MessageBox],
        ),
        (P::Docs, &[R::Reader, R::Writer]),
        (P::Sheets, &[R::Reader, R::Writer]),
        (P::Drive, &[R::Reader, R::Writer]),
        (P::Analytics, &[R::Reader, R::Writer, R::Admin]),
        (P::Marketing, &[]),
        (P::Ocr, &[R::Reader, R::Writer, R::Deleter]),
        (
            P::Service,
            &[R::Reader, R::Writer, R::Deleter, R::Admin, R::Auth],
        ),
        (P::Youtube, &[R::Reader, R::Writer]),
    ];
    let roles = [
        R::Reader,
        R::Draft,
        R::Sender,
        R::Threads,
        R::MessageBox,
        R::Writer,
        R::Deleter,
        R::Admin,
        R::Auth,
    ];
    for &(product, allowed) in valid {
        for role in roles {
            assert_eq!(
                scopes_for(product, role, None).is_some(),
                allowed.contains(&role),
                "{product:?} {role:?}"
            );
        }
    }
}

#[test]
fn profile_names_cannot_collide_in_variables_or_directories() {
    for name in ["team-prod", "work2", "a"] {
        assert_eq!(ProfileName::parse(name).unwrap().as_str(), name);
    }
    // Each of these would share a variable or a directory with a name accepted above.
    for name in ["team_prod", "Team-Prod", "TEAM-PROD", "Work2", "A"] {
        assert_eq!(
            ProfileName::parse(name),
            Err(EnvError::InvalidProfile),
            "{name}"
        );
    }
}
