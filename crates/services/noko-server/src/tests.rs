use super::*;

fn config() -> GateConfig<'static> {
    GateConfig {
        authority: "localhost:8787",
        origin: "http://localhost:8787",
        csrf_token: b"csrf-test",
    }
}
fn headers() -> HeaderMap {
    let mut h = HeaderMap::new();
    h.insert("host", HeaderValue::from_static("LOCALHOST:8787"));
    h
}
fn route(method: Method, path: &str) -> Result<Route, Rejection> {
    admit(&config(), &method, path, &headers(), 0).map(|r| r.route)
}

#[test]
fn ordered_routes_and_limits() {
    let cases = [
        (
            Method::POST,
            "/api/v1/pairing/redeem",
            Route::PairingRedeem,
            4096,
        ),
        (
            Method::POST,
            "/distributed/v1/worker",
            Route::Worker,
            2 * MIB,
        ),
        (Method::POST, "/api/v1/auth/login", Route::Auth, 65536),
        (Method::GET, "/healthz", Route::Health, 0),
        (Method::GET, "/overview", Route::Overview, 0),
        (Method::POST, "/graphql", Route::Graphql, 5 * MIB),
        (Method::POST, "/api/v1/thing", Route::Api, 2 * MIB),
        (Method::HEAD, "/index.html", Route::Static, 0),
    ];
    for (method, path, expected, limit) in cases {
        let mut h = headers();
        h.insert("authorization", HeaderValue::from_static("Bearer test"));
        h.insert("content-type", HeaderValue::from_static("application/json"));
        let admitted = admit(&config(), &method, path, &h, limit).unwrap();
        assert_eq!(admitted.route, expected);
        assert_eq!(admitted.body_limit, limit);
        assert_eq!(
            admit(&config(), &method, path, &h, limit + 1)
                .err()
                .unwrap()
                .status,
            StatusCode::PAYLOAD_TOO_LARGE
        );
    }
}
#[test]
fn reserved_paths_and_methods_never_reach_static() {
    for path in [
        "/api",
        "/api/foo",
        "/graphql/foo",
        "/healthz/x",
        "/overview/x",
        "/distributed/x",
        "/note",
        "/note/register",
        "/api/v1/workflow-editor/generations",
    ] {
        assert!(route(Method::GET, path).is_err(), "{path}");
    }
    for (method, path) in [
        (Method::POST, "/asset"),
        (Method::GET, "/graphql"),
        (Method::HEAD, "/healthz"),
        (Method::GET, "/distributed/v1/worker"),
        (Method::GET, "/api/v1/pairing/redeem"),
    ] {
        assert!(route(method, path).is_err());
    }
    assert_eq!(route(Method::GET, "/%61pi/v1/auth/login"), Ok(Route::Auth));
}
#[test]
fn unsafe_and_ambiguous_paths_fail() {
    for path in [
        "/%00foo",
        "/a/%2e%2e/b",
        "/%2e",
        "/a%5cb",
        "/a%2fb",
        "/a//b",
        "/a/",
        "/%",
        "/%ff",
        "/a?x",
    ] {
        assert_eq!(
            route(Method::GET, path).err().unwrap().code,
            "invalid_path",
            "{path}"
        );
    }
}
#[test]
fn host_must_be_unique_valid_and_match_case_insensitively() {
    let mut h = headers();
    assert!(admit(&config(), &Method::GET, "/", &h, 0).is_ok());
    h.append("host", HeaderValue::from_static("localhost:8787"));
    assert_eq!(
        admit(&config(), &Method::GET, "/", &h, 0)
            .err()
            .unwrap()
            .code,
        "invalid_host"
    );
    let mut ipv6 = HeaderMap::new();
    ipv6.insert("host", HeaderValue::from_static("[::1]:8787"));
    let c = GateConfig {
        authority: "[::1]:8787",
        ..config()
    };
    assert!(admit(&c, &Method::GET, "/", &ipv6, 0).is_ok());
    for invalid in ["bad_host:8787", "[invalid]:8787"] {
        let mut h = HeaderMap::new();
        h.insert("host", HeaderValue::from_str(invalid).unwrap());
        let c = GateConfig {
            authority: invalid,
            ..config()
        };
        assert_eq!(
            admit(&c, &Method::GET, "/", &h, 0).err().unwrap().code,
            "invalid_host"
        );
    }
    for host in [
        "localhost:8788",
        "localhost:8787,localhost:8787",
        "user@localhost:8787",
        "localhost:",
        "localhost:abc",
        "localhost:99999",
        "localhost:0",
    ] {
        let mut h = HeaderMap::new();
        h.insert("host", HeaderValue::from_str(host).unwrap());
        assert_eq!(
            admit(&config(), &Method::GET, "/", &h, 0)
                .err()
                .unwrap()
                .code,
            "invalid_host",
            "{host}"
        );
    }
}
#[test]
fn browser_gate_requires_exact_origin_csrf_and_json() {
    let mut h = headers();
    h.insert("origin", HeaderValue::from_static("http://localhost:8787"));
    h.insert("x-noko-csrf", HeaderValue::from_static("csrf-test"));
    h.insert(
        "content-type",
        HeaderValue::from_static(" application/json ; charset=utf-8"),
    );
    assert!(
        admit(&config(), &Method::POST, "/graphql", &h, 0)
            .unwrap()
            .browser
    );
    h.insert("origin", HeaderValue::from_static("http://evil"));
    assert_eq!(
        admit(&config(), &Method::POST, "/graphql", &h, 0)
            .err()
            .unwrap()
            .code,
        "invalid_origin"
    );
    h.insert("origin", HeaderValue::from_static("http://localhost:8787"));
    h.insert("x-noko-csrf", HeaderValue::from_static("wrong"));
    assert_eq!(
        admit(&config(), &Method::POST, "/graphql", &h, 0)
            .err()
            .unwrap()
            .code,
        "invalid_csrf"
    );
    h.remove("x-noko-csrf");
    h.insert("x-riela-csrf", HeaderValue::from_static("csrf-test"));
    assert!(admit(&config(), &Method::POST, "/graphql", &h, 0).is_ok());
    h.insert("x-noko-csrf", HeaderValue::from_static("csrf-test"));
    assert_eq!(
        admit(&config(), &Method::POST, "/graphql", &h, 0)
            .err()
            .unwrap()
            .code,
        "invalid_csrf"
    );
    h.remove("x-noko-csrf");
    h.insert("content-type", HeaderValue::from_static("text/plain"));
    assert_eq!(
        admit(&config(), &Method::POST, "/graphql", &h, 0)
            .err()
            .unwrap()
            .status,
        StatusCode::UNSUPPORTED_MEDIA_TYPE
    );
    let mut h = headers();
    h.insert("x-noko-csrf", HeaderValue::from_static("csrf-test"));
    assert_eq!(
        admit(&config(), &Method::POST, "/graphql", &h, 0)
            .err()
            .unwrap()
            .code,
        "invalid_origin"
    );
}
#[test]
fn duplicate_security_headers_rejected() {
    for (name, val, code) in [
        (
            "content-type",
            "application/json",
            "json_content_type_required",
        ),
        ("origin", "http://localhost:8787", "invalid_origin"),
        ("x-noko-csrf", "csrf-test", "invalid_csrf"),
        ("authorization", "Bearer a", "invalid_bearer"),
    ] {
        let mut h = headers();
        h.append(name, HeaderValue::from_str(val).unwrap());
        h.append(name, HeaderValue::from_str(val).unwrap());
        assert_eq!(
            admit(&config(), &Method::GET, "/", &h, 0)
                .err()
                .unwrap()
                .code,
            code
        );
    }
}
#[test]
fn worker_pairing_and_bearer_requirements() {
    let mut h = headers();
    assert_eq!(
        admit(&config(), &Method::POST, "/distributed/v1/worker", &h, 0)
            .err()
            .unwrap()
            .code,
        "json_content_type_required"
    );
    h.insert("content-type", HeaderValue::from_static("application/json"));
    assert_eq!(
        admit(&config(), &Method::POST, "/distributed/v1/worker", &h, 0)
            .err()
            .unwrap()
            .code,
        "invalid_bearer"
    );
    h.insert("authorization", HeaderValue::from_static("bEaReR abc"));
    assert_eq!(
        admit(&config(), &Method::POST, "/distributed/v1/worker", &h, 0)
            .unwrap()
            .bearer,
        Some("abc")
    );
    for (path, max) in [("/graphql", 256), ("/distributed/v1/worker", 263)] {
        h.insert(
            "authorization",
            HeaderValue::from_str(&format!("Bearer {}", "x".repeat(max - 7))).unwrap(),
        );
        assert!(admit(&config(), &Method::POST, path, &h, 0).is_ok());
        h.insert(
            "authorization",
            HeaderValue::from_str(&format!("Bearer {}", "x".repeat(max - 6))).unwrap(),
        );
        assert_eq!(
            admit(&config(), &Method::POST, path, &h, 0)
                .err()
                .unwrap()
                .code,
            "invalid_bearer"
        );
    }
    h.insert("origin", HeaderValue::from_static("http://localhost:8787"));
    assert_eq!(
        admit(&config(), &Method::POST, "/distributed/v1/worker", &h, 0)
            .err()
            .unwrap()
            .code,
        "invalid_origin"
    );
    h.remove("origin");
    h.remove("authorization");
    h.remove("content-type");
    assert_eq!(
        admit(&config(), &Method::POST, "/api/v1/pairing/redeem", &h, 0)
            .err()
            .unwrap()
            .status,
        StatusCode::UNSUPPORTED_MEDIA_TYPE
    );
}
#[test]
fn response_headers_cover_success_and_errors() {
    for (route, reject) in [
        (Some(Route::Auth), false),
        (Some(Route::Worker), false),
        (Some(Route::PairingRedeem), false),
        (Some(Route::Static), true),
    ] {
        let h = security_headers(route, reject);
        assert_eq!(h[header::CACHE_CONTROL], "no-store");
        assert_eq!(h[header::X_FRAME_OPTIONS], "DENY");
        assert_eq!(h[header::X_CONTENT_TYPE_OPTIONS], "nosniff");
        assert_eq!(h[header::REFERRER_POLICY], "no-referrer");
    }
    assert!(
        security_headers(Some(Route::Static), false).contains_key(header::CONTENT_SECURITY_POLICY)
    );
}
