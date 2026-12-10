use noko_work::error::WorkStoreError;
use noko_work::handover::answer_schema::{ValidatorOptions, validate_handover_answer};
use serde_json::{Value, json};

fn validate(schema: &Value, answer: &Value) -> Result<(), WorkStoreError> {
    validate_handover_answer(schema, answer, &ValidatorOptions::default())
}

#[test]
fn permissive_schemas_still_require_object_answers() {
    for schema in [json!({}), json!(true)] {
        for answer in [json!(null), json!(true), json!(42), json!("ok"), json!([1])] {
            assert!(matches!(
                validate(&schema, &answer),
                Err(WorkStoreError::AnswerMustBeObject)
            ));
        }
        assert!(validate(&schema, &json!({})).is_ok());
    }
}

#[test]
fn local_defs_reference_applies_required_constraint() {
    let schema = json!({
        "type": "object",
        "$defs": {"approval": {"required": ["approved"]}},
        "$ref": "#/$defs/approval"
    });
    assert!(validate(&schema, &json!({})).is_err());
    assert!(validate(&schema, &json!({"approved": true})).is_ok());
}

#[test]
fn invalid_references_and_unsupported_keywords_fail_closed() {
    for schema in [
        json!({"$ref": "https://example.invalid/schema"}),
        json!({"$ref": "#/$defs/missing"}),
        json!({"$defs": {"cycle": {"$ref": "#/$defs/cycle"}}, "$ref": "#/$defs/cycle"}),
        json!({"type": 42}),
        json!({"unevaluatedProperties": false}),
        json!({"$dynamicRef": "#foo"}),
    ] {
        assert!(validate(&schema, &json!({})).is_err(), "accepted {schema}");
    }
}

#[test]
fn composition_and_nested_constraints_are_applied() {
    let schema = json!({
        "type": "object",
        "properties": {"name": {"type": "string", "minLength": 2}},
        "required": ["name"],
        "additionalProperties": false,
        "allOf": [{"properties": {"name": {"maxLength": 3}}}]
    });
    assert!(validate(&schema, &json!({"name": "ab"})).is_ok());
    for answer in [
        json!({"name": "a"}),
        json!({"name": "abcd"}),
        json!({"name": "ab", "extra": 1}),
    ] {
        assert!(validate(&schema, &answer).is_err(), "accepted {answer}");
    }
}

#[test]
fn numeric_constraints_preserve_large_integer_precision() {
    let minimum = json!({"properties": {"n": {"minimum": 9007199254740993_u64}}});
    assert!(validate(&minimum, &json!({"n": 9007199254740993_u64})).is_ok());
    assert!(validate(&minimum, &json!({"n": 9007199254740992_u64})).is_err());

    let maximum = json!({"properties": {"n": {"maximum": 9007199254740992_u64}}});
    assert!(validate(&maximum, &json!({"n": 9007199254740992_u64})).is_ok());
    assert!(validate(&maximum, &json!({"n": 9007199254740993_u64})).is_err());

    let exclusive = json!({"properties": {"n": {
        "exclusiveMinimum": 9007199254740992_u64,
        "exclusiveMaximum": 9007199254740994_u64
    }}});
    assert!(validate(&exclusive, &json!({"n": 9007199254740993_u64})).is_ok());
    assert!(validate(&exclusive, &json!({"n": 9007199254740992_u64})).is_err());
    assert!(validate(&exclusive, &json!({"n": 9007199254740994_u64})).is_err());

    for keyword in ["const", "enum"] {
        let constraint = if keyword == "const" {
            json!({"const": 9007199254740993_u64})
        } else {
            json!({"enum": [9007199254740993_u64]})
        };
        let schema = json!({"properties": {"n": constraint}});
        assert!(validate(&schema, &json!({"n": 9007199254740993_u64})).is_ok());
        assert!(validate(&schema, &json!({"n": 9007199254740992_u64})).is_err());
    }
}

#[test]
fn decimal_multiples_and_numeric_equality_follow_json_schema() {
    let multiple = json!({"properties": {"n": {"multipleOf": 0.1}}});
    assert!(validate(&multiple, &json!({"n": 0.3})).is_ok());
    assert!(validate(&multiple, &json!({"n": 0.31})).is_err());
    let wide = json!({"properties": {"n": {"multipleOf": 999}}});
    assert!(validate(&wide, &json!({"n": 0})).is_ok());
    assert!(validate(&wide, &json!({"n": 9990})).is_ok());
    assert!(validate(&wide, &json!({"n": 9991})).is_err());

    let enumeration = json!({"properties": {"n": {"enum": [1]}}});
    assert!(validate(&enumeration, &json!({"n": 1.0})).is_ok());
    let unique = json!({"properties": {"values": {"uniqueItems": true}}});
    assert!(validate(&unique, &json!({"values": [1, 1.0]})).is_err());
}

#[test]
fn integral_float_count_keyword_is_valid() {
    let schema = json!({"properties": {"items": {"minItems": 1.0}}});
    assert!(validate(&schema, &json!({"items": [1]})).is_ok());
    assert!(validate(&schema, &json!({"items": []})).is_err());
}

#[test]
fn malformed_prefix_and_typed_annotations_are_rejected() {
    for schema in [
        json!({"prefixItems": []}),
        json!({"readOnly": 1}),
        json!({"title": false}),
    ] {
        assert!(validate(&schema, &json!({})).is_err(), "accepted {schema}");
    }
}
