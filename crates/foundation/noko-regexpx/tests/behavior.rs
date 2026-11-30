use noko_regexpx::{MatchRange, RegexError, RegexOptions, RegexProgramLimits, Regexpx, quote_meta};
use proptest::prelude::*;

fn compile(pattern: &str) -> Regexpx {
    Regexpx::compile(pattern, RegexOptions::default()).unwrap()
}

#[test]
fn lookaround_backreferences_and_captures() {
    assert_eq!(
        compile("foo(?=bar)").find_byte_range("foobar").unwrap(),
        Some(MatchRange { start: 0, end: 3 })
    );
    assert_eq!(
        compile("foo(?=bar)").find_byte_range("foobaz").unwrap(),
        None
    );
    assert!(compile("foo(?!bar)").is_match("foobaz").unwrap());
    assert!(!compile("foo(?!bar)").is_match("foobar").unwrap());
    assert_eq!(
        compile(r"(?<=@)\w+").find_byte_range("hi @noko").unwrap(),
        Some(MatchRange { start: 4, end: 8 })
    );
    assert!(!compile("(?<!@)noko").is_match("@noko").unwrap());
    let re = compile(r"(\w+)-\1");
    let captures = re.captures("abc-abc").unwrap().unwrap();
    assert_eq!(captures.as_str(1, "abc-abc"), Some("abc"));
    assert_eq!(captures.len(), 2);
    assert!(!captures.is_empty());
    assert_eq!(captures.get(3), None);
    assert!(!re.is_match("abc-def").unwrap());
}

#[test]
fn unicode_byte_ranges() {
    let text = "前日本語abc後";
    let range = compile(r"(?<=日本語)[a-z]+")
        .find_byte_range(text)
        .unwrap()
        .unwrap();
    assert!(text.is_char_boundary(range.start) && text.is_char_boundary(range.end));
    assert_eq!(&text[range.start..range.end], "abc");
}

#[test]
fn bounded_backtracking() {
    let re = Regexpx::compile(
        r"^(a|aa)+\1b",
        RegexOptions {
            backtrack_limit: 100,
            ..Default::default()
        },
    )
    .unwrap();
    assert_eq!(
        re.is_match(&"a".repeat(30)),
        Err(RegexError::BacktrackLimitExceeded)
    );
}

#[test]
fn bounded_compile_rejects_excess_vm_instructions() {
    let pattern = r"(?<=a)(b)\1";
    let options = RegexOptions::default();
    let limits = RegexProgramLimits {
        vm_instructions: 512,
        repetition_work: 1024,
        delegate_bytes: 128 * 1024,
        delegate_dfa_bytes: 128 * 1024,
    };
    let regex = Regexpx::compile_bounded(pattern, options, limits).unwrap();
    assert!(regex.is_match("abb").unwrap());
    assert!(matches!(
        Regexpx::compile_bounded(
            pattern,
            options,
            RegexProgramLimits {
                vm_instructions: 1,
                ..limits
            },
        ),
        Err(RegexError::Syntax { .. }),
    ));
}

#[test]
fn bounded_compile_checks_expanded_repetition_work() {
    let limits = RegexProgramLimits {
        vm_instructions: 512,
        repetition_work: 1024,
        delegate_bytes: 128 * 1024,
        delegate_dfa_bytes: 128 * 1024,
    };
    let options = RegexOptions::default();
    let tighter = RegexProgramLimits {
        repetition_work: 48,
        ..limits
    };
    for pattern in [
        r"(?<=x)((a?){8}){8}a",
        r"(?<=x)((?=a)){32}a",
        r"(?<=x)((?=a)){32,}a",
    ] {
        assert!(Regexpx::compile_bounded(pattern, options, limits).is_ok());
        assert!(matches!(
            Regexpx::compile_bounded(pattern, options, tighter),
            Err(RegexError::Syntax { message, .. })
                if message == "advanced regex repetition budget exceeded"
        ));
    }
    assert!(Regexpx::compile_bounded(r"(?<=x)\{32\}", options, tighter).is_ok());
    assert!(matches!(
        Regexpx::compile_bounded(r"(?<=x)(a+)+", options, limits),
        Err(RegexError::Syntax { message, .. })
            if message == "advanced regex repetition budget exceeded"
    ));
}

#[test]
fn rejects_icu_and_accepts_literal_controls() {
    for pattern in [
        r"\X",
        r"\N{LATIN SMALL LETTER A}",
        r"\Gfoo",
        r"\cA",
        r"(?w)\w+",
        "[[a-z]--[m-p]]",
        "[[a-z]&&[m-p]]",
        "a*+",
    ] {
        assert!(
            matches!(
                Regexpx::compile(pattern, RegexOptions::default()),
                Err(RegexError::UnsupportedIcuConstruct { .. })
            ),
            "{pattern}"
        );
    }
    assert!(compile(r"\\X").is_match(r"\X").unwrap());
    assert!(compile(r"\++").is_match("++").unwrap());
    assert!(compile(r"\Q\X[a]+\E").is_match(r"\X[a]+").unwrap());
}

#[test]
fn flags_and_quoted_literals() {
    let options = RegexOptions {
        case_insensitive: true,
        multiline: true,
        dot_all: true,
        ..Default::default()
    };
    let re = Regexpx::compile("^a.b$", options).unwrap();
    assert!(re.is_match("x\nA\nB\ny").unwrap());
    let literal = "a.b[0](c)+?";
    let re = compile(&quote_meta(literal));
    assert!(re.is_match(literal).unwrap());
    assert!(!re.is_match("axb0c").unwrap());
}

proptest! {
    #[test]
    fn escaped_literals_match_themselves(s in ".*") {
        let re = Regexpx::compile(&quote_meta(&s), RegexOptions::default()).unwrap();
        prop_assert!(re.is_match(&s).unwrap());
    }
}

#[test]
fn actual_fancy_backtracking_obeys_limit() {
    let re = Regexpx::compile(
        r"^(a|aa)+(?=\1b)",
        RegexOptions {
            backtrack_limit: 100,
            ..Default::default()
        },
    )
    .unwrap();
    assert_eq!(
        re.is_match(&"a".repeat(30)),
        Err(RegexError::BacktrackLimitExceeded)
    );
}
