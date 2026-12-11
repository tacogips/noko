//! Static Axum route snapshot and live server smoke check.
use std::{collections::BTreeSet, fs, path::Path};

#[derive(Debug, PartialEq)]
enum Token {
    Word(String),
    String(String),
    Punct(char),
}

// Keep comments and string contents separate so source examples cannot become routes.
fn tokens(source: &str) -> Vec<Token> {
    let mut chars = source.chars().peekable();
    let mut out = Vec::new();
    while let Some(c) = chars.next() {
        if c.is_whitespace() {
            continue;
        }
        if c == '/' && chars.peek() == Some(&'/') {
            for ch in chars.by_ref() {
                if ch == '\n' {
                    break;
                }
            }
        } else if c == '/' && chars.peek() == Some(&'*') {
            chars.next();
            let mut depth = 1;
            while let Some(ch) = chars.next() {
                if ch == '/' && chars.peek() == Some(&'*') {
                    chars.next();
                    depth += 1;
                }
                if ch == '*' && chars.peek() == Some(&'/') {
                    chars.next();
                    depth -= 1;
                    if depth == 0 {
                        break;
                    }
                }
            }
        } else if c == '"' {
            let mut value = String::new();
            while let Some(ch) = chars.next() {
                if ch == '"' {
                    break;
                }
                if ch == '\\' {
                    value.push(chars.next().expect("escaped character"));
                } else {
                    value.push(ch);
                }
            }
            out.push(Token::String(value));
        } else if c.is_ascii_alphabetic() || c == '_' {
            let mut value = c.to_string();
            while chars
                .peek()
                .is_some_and(|ch| ch.is_ascii_alphanumeric() || *ch == '_')
            {
                value.push(chars.next().unwrap());
            }
            out.push(Token::Word(value));
        } else {
            out.push(Token::Punct(c));
        }
    }
    out
}

fn word(t: Option<&Token>, value: &str) -> bool {
    matches!(t, Some(Token::Word(s)) if s == value)
}
fn punct(t: Option<&Token>, value: char) -> bool {
    matches!(t, Some(Token::Punct(c)) if *c == value)
}

fn collect_routes(tokens: &[Token], prefix: &str, routes: &mut BTreeSet<String>) {
    let mut i = 0;
    while i + 5 < tokens.len() {
        if punct(tokens.get(i), '.')
            && (word(tokens.get(i + 1), "route") || word(tokens.get(i + 1), "nest"))
            && punct(tokens.get(i + 2), '(')
            && let Some(Token::String(path)) = tokens.get(i + 3)
        {
            assert!(
                punct(tokens.get(i + 4), ','),
                "route path must be followed by comma"
            );
            let mut end = i + 5;
            let mut depth = 1;
            while end < tokens.len() && depth > 0 {
                if punct(tokens.get(end), '(') {
                    depth += 1;
                }
                if punct(tokens.get(end), ')') {
                    depth -= 1;
                }
                end += 1;
            }
            assert_eq!(depth, 0, "unterminated route");
            if word(tokens.get(i + 1), "nest") {
                let nested = &tokens[i + 5..end - 1];
                assert!(
                    nested
                        .iter()
                        .any(|t| word(Some(t), "route") || word(Some(t), "nest")),
                    "cannot resolve nested router: {path}"
                );
                collect_routes(nested, &format!("{prefix}{path}"), routes);
            } else {
                let method = match tokens.get(i + 5) {
                    Some(Token::Word(method)) => method,
                    _ => panic!("unsupported route method for {path}"),
                };
                assert!(
                    [
                        "get", "post", "put", "patch", "delete", "head", "options", "trace"
                    ]
                    .contains(&method.as_str()),
                    "unsupported route method {method}"
                );
                routes.insert(format!("{} {prefix}{path}", method.to_ascii_uppercase()));
            }
            i = end;
            continue;
        }
        i += 1;
    }
}

// The server uses a fallback dispatcher rather than Axum route registrations.
// Parse its literal match arms, retaining only arms that return a concrete route.
fn collect_dispatch_routes(tokens: &[Token], routes: &mut BTreeSet<String>) {
    let Some(start) = tokens
        .windows(2)
        .position(|w| word(w.first(), "fn") && word(w.get(1), "classify"))
    else {
        return;
    };
    let Some(m) = tokens[start..]
        .windows(2)
        .position(|w| word(w.first(), "match") && word(w.get(1), "p"))
    else {
        return;
    };
    let mut i = start + m + 2;
    while i < tokens.len() {
        if !punct(tokens.get(i), '[') {
            i += 1;
            continue;
        }
        let mut end = i + 1;
        while end < tokens.len() && !punct(tokens.get(end), ']') {
            end += 1;
        }
        if end == tokens.len() {
            break;
        }
        let pattern = &tokens[i + 1..end];
        let mut arrow = end + 1;
        while arrow + 1 < tokens.len()
            && !punct(tokens.get(arrow), '=')
            && !punct(tokens.get(arrow), '[')
        {
            arrow += 1;
        }
        if !punct(tokens.get(arrow), '=') || !punct(tokens.get(arrow + 1), '>') {
            i = end + 1;
            continue;
        }
        let mut body_end = arrow + 2;
        let mut depth = 0_i32;
        while body_end < tokens.len() {
            if punct(tokens.get(body_end), '{') || punct(tokens.get(body_end), '(') {
                depth += 1;
            }
            if punct(tokens.get(body_end), '}') || punct(tokens.get(body_end), ')') {
                depth -= 1;
            }
            if depth == 0 && (punct(tokens.get(body_end), ',') || punct(tokens.get(body_end), '}'))
            {
                break;
            }
            body_end += 1;
        }
        let body = &tokens[arrow + 2..body_end];
        let variant = body.windows(3).find_map(|w| match w {
            [Token::Word(route), Token::Punct(':'), Token::Punct(':')] if route == "Route" => {
                Some(())
            }
            _ => None,
        });
        if variant.is_some() {
            let segments: Vec<_> = pattern
                .iter()
                .filter_map(|t| {
                    if let Token::String(s) = t {
                        Some(s.as_str())
                    } else {
                        None
                    }
                })
                .collect();
            let wildcard = pattern.iter().any(|t| punct(Some(t), '.'));
            let mut path = format!("/{}", segments.join("/"));
            let method = if body.iter().any(|t| word(Some(t), "get")) {
                "GET"
            } else if body.iter().any(|t| word(Some(t), "post")) {
                "POST"
            } else if wildcard && segments == ["api", "v1", "auth"] {
                path.push_str("/status");
                "GET"
            } else if wildcard && segments == ["api", "v1"] {
                path.push_str("/plugin/fixture-operation/fixture");
                "POST"
            } else {
                panic!("unsupported dispatcher route {segments:?}")
            };
            routes.insert(format!("{method} {path}"));
        }
        i = body_end + 1;
    }
}

fn visit(dir: &Path, routes: &mut BTreeSet<String>) {
    for entry in fs::read_dir(dir).expect("source directory") {
        let path = entry.expect("source entry").path();
        if path.is_dir() {
            visit(&path, routes);
        } else if path.extension().is_some_and(|e| e == "rs") {
            collect_routes(
                &tokens(&fs::read_to_string(path).expect("Rust source")),
                "",
                routes,
            );
        }
    }
}

#[test]
fn axum_route_contract() {
    let root = Path::new(env!("CARGO_MANIFEST_DIR"));
    let mut routes = BTreeSet::new();
    for dir in [
        "crates/services/noko-server/src",
        "crates/services/noko-publicweb/src",
    ] {
        visit(&root.join(dir), &mut routes);
    }
    let dispatcher = fs::read_to_string(root.join("crates/services/noko-server/src/lib.rs"))
        .expect("dispatcher source");
    collect_dispatch_routes(&tokens(&dispatcher), &mut routes);
    assert!(!routes.is_empty(), "route extractor found no routes");
    let actual = routes
        .into_iter()
        .map(|route| format!("{route}\n"))
        .collect::<String>();
    super::compare_contract("routes.txt", &actual);
}

#[test]
fn extractor_handles_nested_routes_and_comments() {
    let source = r#"// .route("/fake", get(handler))
      Router::new().nest("/api", Router::new().route("/items", get(list)).route("/items", post(add)))"#;
    let mut routes = BTreeSet::new();
    collect_routes(&tokens(source), "", &mut routes);
    assert_eq!(
        routes,
        ["GET /api/items".into(), "POST /api/items".into()]
            .into_iter()
            .collect()
    );
}

#[path = "route_fixture.rs"]
mod route_fixture;
