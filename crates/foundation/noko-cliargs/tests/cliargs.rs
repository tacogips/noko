use noko_cliargs::{
    CliArgsError, OutputFormat, RemoteSelector, Scanner, Scope, Token, classify_arg, scan_all,
    validate_remote_selector,
};
use proptest::prelude::*;
use std::str::FromStr;

fn args(values: &[&str]) -> Vec<String> {
    values.iter().map(|v| (*v).to_owned()).collect()
}

#[test]
fn short_flags_and_terminator_regression() {
    let tokens = scan_all(&args(&["-ab", "-h", "--", "-ab"]));
    assert_eq!(
        tokens,
        vec![
            Token::ShortFlag("ab".into()),
            Token::ShortFlag("h".into()),
            Token::Terminator,
            Token::Positional("-ab".into())
        ]
    );
    assert_eq!(
        tokens.iter().map(Token::is_help_token).collect::<Vec<_>>(),
        [false, true, false, false]
    );
    assert!(classify_arg("--help").is_help_token());
    assert!(!classify_arg("-help").is_help_token());
}

#[test]
fn classify_values_and_terminator() {
    assert_eq!(classify_arg("-"), Token::Positional("-".into()));
    for (input, expected) in [("--opt=a=b", "a=b"), ("--opt=-x", "-x"), ("--opt=", "")] {
        assert_eq!(
            classify_arg(input),
            Token::AttachedValue {
                flag: "opt".into(),
                value: expected.into()
            }
        );
    }
    let tokens = scan_all(&args(&["--output=json", "--", "--help", "-h"]));
    assert_eq!(
        tokens,
        vec![
            Token::AttachedValue {
                flag: "output".into(),
                value: "json".into()
            },
            Token::Terminator,
            Token::Positional("--help".into()),
            Token::Positional("-h".into())
        ]
    );
    assert!(tokens[2..].iter().all(|t| !t.is_help_token()));
}

#[test]
fn scanner_cursor_and_raw_rest() {
    let values = args(&["-val", "--", "--help", "tail"]);
    let mut scanner = Scanner::new(&values);
    assert_eq!(scanner.peek(), Some(Token::ShortFlag("val".into())));
    assert_eq!(
        scanner.consume_value(true),
        Err(CliArgsError::LeadingDashValue("-val".into()))
    );
    assert_eq!(scanner.peek(), Some(Token::ShortFlag("val".into())));
    assert_eq!(scanner.consume_value(false), Ok("-val".into()));
    assert_eq!(scanner.next_token(), Some(Token::Terminator));
    assert_eq!(scanner.consume_value(false), Ok("--help".into()));
    assert_eq!(scanner.peek(), Some(Token::Positional("tail".into())));
    assert_eq!(scanner.rest(), args(&["tail"]));
    assert_eq!(
        scanner.consume_value(false),
        Err(CliArgsError::MissingValue)
    );
    assert_eq!(scanner.next_token(), None);
}

#[test]
fn remote_validation() {
    use CliArgsError::*;
    assert_eq!(
        validate_remote_selector(Some("prod"), true),
        Err(RemoteMutuallyExclusive)
    );
    assert_eq!(
        validate_remote_selector(Some("*"), true),
        Err(RemoteMutuallyExclusive)
    );
    assert_eq!(
        validate_remote_selector(Some(""), true),
        Err(RemoteMutuallyExclusive)
    );
    assert_eq!(
        validate_remote_selector(Some("*"), false),
        Err(RemoteWildcardRejected)
    );
    assert_eq!(
        validate_remote_selector(Some(""), false),
        Err(RemoteEmptyName)
    );
    assert_eq!(
        validate_remote_selector(None, false),
        Ok(RemoteSelector::Local)
    );
    assert_eq!(
        validate_remote_selector(None, true),
        Ok(RemoteSelector::AllRemotes)
    );
    assert_eq!(
        validate_remote_selector(Some("prod"), false),
        Ok(RemoteSelector::Named("prod".into()))
    );
}

#[test]
fn common_values_parse_and_serialize() {
    for (s, v) in [
        ("jsonl", OutputFormat::Jsonl),
        ("json", OutputFormat::Json),
        ("text", OutputFormat::Text),
        ("table", OutputFormat::Table),
    ] {
        assert_eq!(OutputFormat::from_str(s), Ok(v));
        assert_eq!(serde_json::to_string(&v).unwrap(), format!("\"{s}\""));
        assert_eq!(
            serde_json::from_str::<OutputFormat>(&format!("\"{s}\"")).unwrap(),
            v
        );
    }
    for (s, v) in [
        ("auto", Scope::Auto),
        ("project", Scope::Project),
        ("user", Scope::User),
        ("all", Scope::All),
    ] {
        assert_eq!(Scope::from_str(s), Ok(v));
        assert_eq!(serde_json::to_string(&v).unwrap(), format!("\"{s}\""));
        assert_eq!(
            serde_json::from_str::<Scope>(&format!("\"{s}\"")).unwrap(),
            v
        );
    }
    assert_eq!(
        Scope::from_str("direct"),
        Err(CliArgsError::InvalidScope("direct".into()))
    );
    assert_eq!(
        OutputFormat::from_str("xml"),
        Err(CliArgsError::InvalidOutputFormat("xml".into()))
    );
}

proptest! {
    #[test]
    fn scan_length_and_post_terminator(values in proptest::collection::vec(".*", 0..100)) {
        let tokens = scan_all(&values);
        prop_assert_eq!(tokens.len(), values.len());
        if let Some(index) = values.iter().position(|v| v == "--") {
            for (token, value) in tokens[index + 1..].iter().zip(&values[index + 1..]) {
                prop_assert_eq!(token, &Token::Positional(value.clone()));
                prop_assert!(!token.is_help_token());
            }
        }
    }
    #[test]
    fn arbitrary_post_terminator(values in proptest::collection::vec(".*", 0..100)) {
        let mut input = vec!["--".to_owned()];
        input.extend(values.clone());
        let tokens = scan_all(&input);
        for (token, value) in tokens[1..].iter().zip(values) {
            prop_assert_eq!(token, &Token::Positional(value));
            prop_assert!(!token.is_help_token());
        }
    }
}
