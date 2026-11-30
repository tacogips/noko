use noko_session::outputschema::{
    OutputSchemaError, ValidationStatus, ValidatorOptions, grapheme, regex_engine, validate_output,
};
use serde_json::json;
use std::time::Duration;

#[test]
fn grapheme_boundaries_cover_combining_flags_and_emoji() {
    for text in ["e\u{301}", "🇯🇵", "👩\u{200d}💻", "👍🏽", "\r\n", "각", "क्ष"]
    {
        assert_eq!(grapheme::count(text), 1, "{text:?}");
        assert_eq!(
            grapheme::cluster_indices(text).collect::<Vec<_>>(),
            [(0, text)]
        );
    }
    let mixed = "a🇯🇵🇺👍🏽👩\u{200d}💻";
    let clusters = ["a", "🇯🇵", "🇺", "👍🏽", "👩\u{200d}💻"];
    let mut offset = 0;
    let expected: Vec<_> = clusters
        .into_iter()
        .map(|cluster| {
            let boundary = (offset, cluster);
            offset += cluster.len();
            boundary
        })
        .collect();
    assert_eq!(
        grapheme::cluster_indices(mixed).collect::<Vec<_>>(),
        expected
    );
    assert_eq!(grapheme::count(mixed), expected.len());
    assert_eq!(grapheme::count(""), 0);
}
#[test]
fn schema_checks_nested_values_and_composition() {
    let schema = json!({"type":"object","required":["name","count"],"additionalProperties":false,"properties":{
        "name":{"type":"string","minLength":1,"maxLength":2,"pattern":"^a"},
        "count":{"type":"integer","minimum":2,"multipleOf":2},
        "tags":{"type":"array","minItems":1,"uniqueItems":true,"items":{"enum":["a","b"]}}
    },"allOf":[{"properties":{"count":{"maximum":4}}}]});
    let options = ValidatorOptions::default();
    assert_eq!(
        validate_output(
            &schema,
            &json!({"name":"a", "count":2, "tags":["a"]}),
            true,
            &options
        )
        .unwrap(),
        ValidationStatus::Accepted
    );
    assert_eq!(
        validate_output(&schema, &json!({"name":"a", "count":3}), true, &options).unwrap(),
        ValidationStatus::Rejected
    );
    assert_eq!(
        validate_output(&schema, &json!({"name":"a", "count":2}), false, &options).unwrap(),
        ValidationStatus::Rejected
    );
}
#[test]
fn bounded_regex_separates_fast_and_advanced_paths() {
    let options = ValidatorOptions {
        pattern_match_timeout: Duration::from_secs(2),
        backtrack_limit: 100,
    };
    assert!(
        !regex_engine::matches("(a+)+b", &format!("{}!", "a".repeat(30)), "$.x", &options).unwrap()
    );
    for pattern in [r"^(a|aa)+\1b", r"^(a|aa)+(?=\1b)"] {
        assert!(
            matches!(regex_engine::matches(pattern, &"a".repeat(30), "$.x", &options), Err(OutputSchemaError::PatternMatchTimeout { path, pattern: original }) if path == "$.x" && original == pattern)
        );
    }
    for (pattern, value, expected) in [
        ("a.b", "a\rb", true),
        ("a.b", "a\nb", false),
        ("a{1,2}+a", "aaa", true),
        ("a{1,2}+a", "aa", false),
        ("a++b", "aaab", true),
        ("a*+a", "aaa", false),
        ("a?+a", "aa", true),
        ("a?+a", "a", false),
        ("(?>a+)b", "aaab", true),
        ("(?>a+)a", "aaa", false),
        (r"\++", "+++", true),
        ("[a++]", "+", true),
    ] {
        assert_eq!(
            regex_engine::matches(pattern, value, "$", &options).unwrap(),
            expected,
            "{pattern}"
        );
    }
}

#[test]
fn keyword_matrix_rejects_violations_and_accepts_values() {
    let options = ValidatorOptions::default();
    let cases = [
        (json!({"type":"object","required":["x"]}), json!({}), false),
        (
            json!({"type":"object","additionalProperties":false}),
            json!({"x":1}),
            false,
        ),
        (
            json!({"type":"object","properties":{"x":{"const":3}}}),
            json!({"x":2}),
            false,
        ),
        (
            json!({"type":"object","properties":{"x":{"enum":[1,2]}}}),
            json!({"x":2}),
            true,
        ),
        (
            json!({"type":"object","properties":{"x":{"type":"array","minItems":2}}}),
            json!({"x":[1]}),
            false,
        ),
        (
            json!({"type":"object","properties":{"x":{"type":"array","maxItems":1}}}),
            json!({"x":[1,2]}),
            false,
        ),
        (
            json!({"type":"object","properties":{"x":{"uniqueItems":true}}}),
            json!({"x":[1,1]}),
            false,
        ),
        (
            json!({"type":"object","properties":{"x":{"items":{"type":"integer"}}}}),
            json!({"x":[1,1.5]}),
            false,
        ),
        (
            json!({"type":"object","properties":{"x":{"type":"integer"}}}),
            json!({"x":1.0}),
            true,
        ),
        (
            json!({"type":"object","properties":{"x":{"type":"integer"}}}),
            json!({"x":1.5}),
            false,
        ),
        (
            json!({"type":"object","properties":{"x":{"minLength":2}}}),
            json!({"x":"e\u{301}"}),
            false,
        ),
        (
            json!({"type":"object","properties":{"x":{"maxLength":1}}}),
            json!({"x":"e\u{301}"}),
            true,
        ),
        (
            json!({"type":"object","properties":{"x":{"minimum":2,"maximum":3}}}),
            json!({"x":4}),
            false,
        ),
        (
            json!({"type":"object","properties":{"x":{"exclusiveMinimum":2}}}),
            json!({"x":2}),
            false,
        ),
        (
            json!({"type":"object","properties":{"x":{"exclusiveMaximum":2}}}),
            json!({"x":2}),
            false,
        ),
        (
            json!({"type":"object","properties":{"x":{"multipleOf":2}}}),
            json!({"x":3}),
            false,
        ),
        (
            json!({"type":"object","properties":{"x":{"anyOf":[{"const":1},{"const":2}]}}}),
            json!({"x":2}),
            true,
        ),
        (
            json!({"type":"object","properties":{"x":{"oneOf":[{"type":"number"},{"type":"integer"}]}}}),
            json!({"x":2}),
            false,
        ),
        (
            json!({"type":"object","properties":{"x":{"allOf":[{"minimum":2},{"maximum":3}]}}}),
            json!({"x":4}),
            false,
        ),
    ];
    for (schema, value, expected) in cases {
        assert_eq!(
            validate_output(&schema, &value, true, &options).unwrap() == ValidationStatus::Accepted,
            expected,
            "schema={schema} value={value}"
        );
    }
    assert!(matches!(
        validate_output(&json!({"type":"string"}), &json!({}), true, &options),
        Err(OutputSchemaError::InvalidSchema(_))
    ));
    assert!(matches!(
        validate_output(
            &json!({"type":"object","properties":{"x":{"minLength":-1}}}),
            &json!({}),
            true,
            &options
        ),
        Err(OutputSchemaError::InvalidSchema(_))
    ));
}

#[test]
fn possessive_unicode_property_applies_to_the_whole_atom() {
    let options = ValidatorOptions::default();
    assert!(regex_engine::matches(r"\p{Greek}++a", "αβa", "$", &options).unwrap());
    assert!(!regex_engine::matches(r"\p{Greek}++α", "αβα", "$", &options).unwrap());
}

#[test]
fn fast_and_fancy_engines_agree_on_the_eligible_subset() {
    let options = ValidatorOptions::default();
    for pattern in ["a.b", "^a+$", "(ab|a)+c", r"\p{Greek}+", "(?s)a.b"] {
        let fallback = fancy_regex::RegexBuilder::new(pattern)
            .backtrack_limit(100_000)
            .build()
            .unwrap();
        for value in ["", "abc", "a\rb", "a\nb", "aaaa!", "αβ", "abac"] {
            assert_eq!(
                regex_engine::matches(pattern, value, "$", &options).unwrap(),
                fallback.is_match(value).unwrap(),
                "{pattern:?} {value:?}"
            );
        }
    }
}

#[test]
fn numeric_equality_applies_in_enum_const_and_unique_items() {
    let options = ValidatorOptions::default();
    let schema = json!({"type":"object","properties":{"x":{"const":1},"y":{"enum":[1]},"z":{"uniqueItems":true}}});
    assert_eq!(
        validate_output(
            &schema,
            &json!({"x":1.0,"y":1.0,"z":[1, 1.0]}),
            true,
            &options
        )
        .unwrap(),
        ValidationStatus::Rejected
    );
    assert_eq!(
        validate_output(
            &schema,
            &json!({"x":1.0,"y":1.0,"z":[1, 2.0]}),
            true,
            &options
        )
        .unwrap(),
        ValidationStatus::Accepted
    );
}

#[test]
fn possessive_fixed_width_escapes_preserve_the_atom() {
    let options = ValidatorOptions::default();
    for pattern in [r"\x61++b", r"\u0061++b"] {
        assert!(regex_engine::matches(pattern, "aaab", "$", &options).unwrap());
    }
    for pattern in [r"\x61++a", r"\u0061++a"] {
        assert!(!regex_engine::matches(pattern, "aaa", "$", &options).unwrap());
    }
}

#[test]
fn integer_bounds_and_divisibility_are_exact_above_f64_precision() {
    let options = ValidatorOptions::default();
    let value = json!({"x":9007199254740993_u64});
    for schema in [
        json!({"type":"object","properties":{"x":{"maximum":9007199254740992_u64}}}),
        json!({"type":"object","properties":{"x":{"exclusiveMinimum":9007199254740993_u64}}}),
        json!({"type":"object","properties":{"x":{"multipleOf":2}}}),
        json!({"type":"object","properties":{"x":{"maximum":9007199254740992.0}}}),
    ] {
        assert_eq!(
            validate_output(&schema, &value, true, &options).unwrap(),
            ValidationStatus::Rejected,
            "{schema}"
        );
    }
}

#[test]
fn decimal_multiples_are_exact_without_tolerance() {
    let options = ValidatorOptions::default();
    for (value, divisor, expected) in [
        (json!(0.3), json!(0.1), true),
        (json!(1.000000000001), json!(1), false),
        (json!(1e-100), json!(1e-101), true),
        (json!(1e-101), json!(1e-100), false),
        (json!(0.0), json!(0.001), true),
    ] {
        let schema = json!({"type":"object","properties":{"x":{"multipleOf":divisor}}});
        assert_eq!(
            validate_output(&schema, &json!({"x":value}), true, &options).unwrap()
                == ValidationStatus::Accepted,
            expected
        );
    }
}

#[test]
fn adversarial_possessive_normalization_and_schema_validation() {
    let options = ValidatorOptions {
        pattern_match_timeout: Duration::from_secs(2),
        backtrack_limit: 100_000,
    };
    let cases = [
        (r"[]++]", "]", true),
        (r"[^]++]", "x", true),
        (r"[^^]++!", "abc!", false),
        (r"[]a]++b", "]ab", true),
        (r"[^]a]++b", "xxb", false),
        (r"^{x}+$", "{x}", true),
        ("(?x)a # {comment\n", "a", true),
        (r"(a++)+b", "aaab", true),
        (r"(?>a+)+b", "aaab", true),
        (r"a+?+b", "aaaab", true),
        (r"[[:alpha:]]++!", "abc!", true),
        (r"([a-z])\1++b", "aaab", true),
        (r"a{1,2}+a", "aaa", true),
        (r"\++", "+", true),
        (r"[a++]", "+", true),
        (r"\pL++!", "αβ!", true),
        ("(?x:a # {comment\n)b", "ab", true),
        (r"(?x)a\#b", "a#b", true),
        (r"(?x)a ++ b", "aaab", true),
        (r"(?x)a ++a", "aaa", false),
        ("(?x)a\u{a0}++b", "aaab", true),
        (r"(?x)[ ]a]++b", "]ab", true),
        (r"(a+)+b", "aaaaaaaa!", false),
    ];
    for (pattern, value, expected) in cases {
        let actual = regex_engine::matches(pattern, value, "$.x", &options)
            .unwrap_or_else(|error| panic!("{pattern:?}: {error}"));
        assert_eq!(actual, expected, "{pattern:?}");
        let schema = json!({"type":"object","properties":{"x":{"pattern":pattern}}});
        assert_eq!(
            validate_output(&schema, &json!({"x":value}), true, &options)
                .unwrap_or_else(|error| panic!("{pattern:?}: {error}")),
            if expected {
                ValidationStatus::Accepted
            } else {
                ValidationStatus::Rejected
            },
            "{pattern:?}"
        );
    }
    for pattern in [
        "a+++",
        "a*++",
        "a?++",
        "a{1,2}++",
        "a++?",
        "a*+?",
        "a?+?",
        "a{1,2}+?",
        "a++{2}",
        "a*+{1,2}",
        "a++*",
        "a*+*",
        "(?x)a++ +",
        "(?x)a++\u{a0}+",
        "(?x)a++ # comment\n +",
    ] {
        assert!(
            matches!(
                regex_engine::matches(pattern, "aaa", "$.x", &options),
                Err(OutputSchemaError::InvalidSchema(_))
            ),
            "{pattern:?}"
        );
        let schema = json!({"type":"object","properties":{"x":{"pattern":pattern}}});
        assert!(
            matches!(
                validate_output(&schema, &json!({"x":"aaa"}), true, &options),
                Err(OutputSchemaError::InvalidSchema(_))
            ),
            "{pattern:?}"
        );
    }
}

#[test]
fn adversarial_fast_path_matches_fancy_engine() {
    let options = ValidatorOptions::default();
    for pattern in [
        r"[]++]",
        r"[^]++]",
        r"^{x}+$",
        "(?x)a # {comment\n",
        r"(?x)a\#b",
        r"[[:alpha:]]",
    ] {
        let fancy = fancy_regex::Regex::new(pattern).unwrap();
        for value in ["]", "+", "x", "{x}", "a", "a#b", "!", ""] {
            assert_eq!(
                regex_engine::matches(pattern, value, "$.x", &options).unwrap(),
                fancy.is_match(value).unwrap(),
                "{pattern:?} {value:?}"
            );
        }
    }
}

#[test]
fn extended_mode_fast_and_normalized_bounded_paths_agree() {
    let options = ValidatorOptions::default();
    for (fast, advanced, value) in [
        ("(?x)[ ]a]+b", "(?x)[ ]a]++b", "]ab"),
        ("(?x)a\u{a0}+b", "(?x)a\u{a0}++b", "aaab"),
    ] {
        assert_eq!(
            regex_engine::matches(fast, value, "$.x", &options).unwrap(),
            regex_engine::matches(advanced, value, "$.x", &options).unwrap()
        );
    }
}
