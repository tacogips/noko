use noko_graphql::{
    AllRootScopePolicy, GRAPHQL_MAX_BODY_BYTES, GRAPHQL_MAX_DECODED_REPORT_BYTES,
    GRAPHQL_MAX_REPORT_BODY_BYTES, GraphqlError, GraphqlPreflight, HostSurfaceProfile, Scope,
    validate_decoded_report_size, validate_document,
};

fn preflight(
    document: &str,
    selected: Option<&str>,
    bytes: usize,
    scope: Scope,
) -> Result<(), GraphqlError> {
    validate_document(
        &GraphqlPreflight {
            raw_body_bytes: bytes,
            operation_name: selected.map(str::to_owned),
        },
        document,
        scope,
        &AllRootScopePolicy,
    )
}

#[test]
fn every_operation_and_original_root_name_constrain_scope() {
    let document = "
        query Selected { workflows { id } }
        mutation Other {
            ... Outer @skip(if: true)
            ... on Mutation @include(if: false) { standard: enablePlugin }
        }
        fragment Outer on Mutation { ... Inner }
        fragment Inner on Mutation { disguised: saveProviderInstance }
    ";
    assert_eq!(
        preflight(document, Some("Selected"), 300, Scope::Operate),
        Err(GraphqlError::ScopeInsufficient)
    );
    assert_eq!(
        preflight(document, Some("Selected"), 300, Scope::Admin),
        Ok(())
    );

    for forbidden in [
        "{ workflows: noSuchRoot }",
        "mutation { __typename notReallyAnAction: workflows }",
        "subscription { workflows }",
        "query Readable { workflows } subscription Other { plugin }",
        "{ ... on Obscured { undisclosed: remotes } }",
    ] {
        let selection = forbidden.contains("Readable").then_some("Readable");
        assert_eq!(
            preflight(forbidden, selection, 200, Scope::Read),
            Err(GraphqlError::ScopeInsufficient)
        );
    }
    assert_eq!(
        preflight(
            "query Selected { workflows } query Other { unknown }",
            Some("Selected"),
            200,
            Scope::Admin
        ),
        Err(GraphqlError::ScopeInsufficient)
    );
    assert_eq!(
        preflight(
            "{ workflows { pairingGrants unknownNested ... Nested } } fragment Nested on Workflow { remotes }",
            None,
            200,
            Scope::Read
        ),
        Ok(())
    );
    assert_eq!(
        validate_document(
            &GraphqlPreflight {
                raw_body_bytes: 100,
                operation_name: Some("Visible".to_owned())
            },
            "query Visible { workflow } query Hidden { configuration }",
            Scope::Admin,
            &HostSurfaceProfile::ServeMachine,
        ),
        Err(GraphqlError::ScopeInsufficient)
    );
}

#[test]
fn selected_operation_follows_graphql_name_rules() {
    let multiple = "query A { workflows } mutation B { reportAttempt }";
    assert_eq!(
        preflight(multiple, None, 100, Scope::Admin),
        Err(GraphqlError::OperationSelection)
    );
    assert_eq!(
        preflight(multiple, Some("a"), 100, Scope::Admin),
        Err(GraphqlError::OperationSelection)
    );
    assert_eq!(
        preflight("{ workflows }", Some("A"), 100, Scope::Admin),
        Err(GraphqlError::OperationSelection)
    );
    assert_eq!(
        preflight("query A { workflows }", None, 100, Scope::Read),
        Ok(())
    );
    assert_eq!(
        preflight("query A { workflows }", Some("A"), 100, Scope::Read),
        Ok(())
    );
    assert_eq!(preflight("{ workflows }", None, 100, Scope::Read), Ok(()));
    for malformed in [
        "",
        "query Same { workflows } query Same { plugins }",
        "{ workflows } query A { plugins }",
        "fragment Unit on Query { workflows }",
        "type Query { workflows: String }",
    ] {
        assert_eq!(
            preflight(malformed, None, 200, Scope::Admin),
            Err(GraphqlError::InvalidDocument)
        );
    }
}

#[test]
fn sole_selected_report_through_spread_gets_large_transport_allowance() {
    let document = "
        query Unselected { workflows }
        mutation Submit { ... Collect }
        fragment Collect on Mutation { ... on Mutation { receipt: reportAttempt } }
    ";
    assert_eq!(
        preflight(
            document,
            Some("Submit"),
            GRAPHQL_MAX_REPORT_BODY_BYTES,
            Scope::Operate
        ),
        Ok(())
    );
    assert_eq!(
        preflight(
            document,
            Some("Submit"),
            GRAPHQL_MAX_REPORT_BODY_BYTES + 1,
            Scope::Admin
        ),
        Err(GraphqlError::PayloadTooLarge)
    );
    assert_eq!(
        preflight(
            document,
            Some("Submit"),
            GRAPHQL_MAX_BODY_BYTES + 1,
            Scope::Read
        ),
        Err(GraphqlError::ScopeInsufficient)
    );
    assert_eq!(
        preflight(
            document,
            Some("Unselected"),
            GRAPHQL_MAX_BODY_BYTES,
            Scope::Operate
        ),
        Ok(())
    );
    assert_eq!(
        preflight(
            document,
            Some("Unselected"),
            GRAPHQL_MAX_BODY_BYTES + 1,
            Scope::Operate
        ),
        Err(GraphqlError::PayloadTooLarge)
    );
    assert_eq!(
        preflight(
            "mutation Submit { reportAttempt } query Unselected { remotes }",
            Some("Submit"),
            GRAPHQL_MAX_BODY_BYTES + 1,
            Scope::Operate
        ),
        Err(GraphqlError::ScopeInsufficient)
    );
}

#[test]
fn mixed_duplicated_and_aliased_nonreport_roots_keep_the_ordinary_limit() {
    for document in [
        "mutation { reportAttempt heartbeatAttempt @skip(if: true) }",
        "mutation { reportAttempt __typename }",
        "mutation { reportAttempt duplicate: reportAttempt }",
        "mutation { ... Report ... Report } fragment Report on Mutation { reportAttempt }",
        "mutation { reportAttempt: heartbeatAttempt }",
        "query { workflows { reportAttempt } }",
    ] {
        assert_eq!(
            preflight(document, None, GRAPHQL_MAX_BODY_BYTES, Scope::Operate),
            Ok(())
        );
        assert_eq!(
            preflight(document, None, GRAPHQL_MAX_BODY_BYTES + 1, Scope::Operate),
            Err(GraphqlError::PayloadTooLarge)
        );
    }
    let oversized_document = " ".repeat(GRAPHQL_MAX_REPORT_BODY_BYTES + 1);
    assert_eq!(
        preflight(&oversized_document, None, 0, Scope::Admin),
        Err(GraphqlError::PayloadTooLarge)
    );
    assert_eq!(
        validate_decoded_report_size(GRAPHQL_MAX_DECODED_REPORT_BYTES),
        Ok(())
    );
    assert_eq!(
        validate_decoded_report_size(GRAPHQL_MAX_DECODED_REPORT_BYTES + 1),
        Err(GraphqlError::PayloadTooLarge)
    );
}

#[test]
fn malformed_fragment_graphs_fail_closed_without_echoing_authored_data() {
    for document in [
        "{ ... Missing }",
        "{ workflows { ... Missing } }",
        "{ workflows } fragment Unused on Query { ... Missing }",
        "{ ... Self } fragment Self on Query { ... Self }",
        "{ workflows } fragment A on Query { workflows { ... B } } fragment B on Query { ... A }",
        "{ ... Again } fragment Again on Query { workflows } fragment Again on Query { workflow }",
    ] {
        let err = preflight(document, None, 200, Scope::Admin).unwrap_err();
        assert_eq!(err, GraphqlError::InvalidDocument);
        assert_eq!(err.to_string(), "invalid GraphQL document");
    }
}

#[test]
fn parser_and_fragment_budgets_handle_adversarial_shapes_without_expansion() {
    let values = format!(
        "{{ workflows(argument: {}0{}) }}",
        "[".repeat(200),
        "]".repeat(200)
    );
    assert_eq!(
        preflight(&values, None, 0, Scope::Admin),
        Err(GraphqlError::DocumentTooComplex)
    );
    let flat = format!("{{ {} }}", "workflow ".repeat(65_536));
    assert_eq!(
        preflight(&flat, None, 0, Scope::Admin),
        Err(GraphqlError::DocumentTooComplex)
    );

    let adjacent_literals = format!("{{ workflows(argument: [{}]) }}", "0".repeat(65_536));
    assert_eq!(
        preflight(&adjacent_literals, None, 0, Scope::Admin),
        Err(GraphqlError::DocumentTooComplex)
    );

    let named = |levels, copies| {
        let mut doc = "query { ... F0 }".to_owned();
        for index in 0..levels {
            let spreads = format!("... F{} ", index + 1).repeat(copies);
            doc.push_str(&format!(" fragment F{index} on Query {{ {spreads} }}"));
        }
        doc.push_str(&format!(" fragment F{levels} on Query {{ workflows }}"));
        doc
    };
    assert_eq!(preflight(&named(12, 2), None, 0, Scope::Read), Ok(()));
    assert_eq!(
        preflight(&named(30, 2), None, 0, Scope::Read),
        Err(GraphqlError::DocumentTooComplex)
    );
    assert_eq!(
        preflight(&named(200, 1), None, 0, Scope::Read),
        Err(GraphqlError::DocumentTooComplex)
    );
}

#[test]
fn lexical_budget_respects_quoted_literals_and_comments() {
    let document = format!(
        "\u{feff}query {{ # {}\r\n workflows(arg:\"{}\") other: workflow(arg:\"\"\"{} \\\"\"\" tail\"\"\") }}",
        "{([\"".repeat(100),
        "[{(".repeat(100),
        "]})#".repeat(100),
    );
    assert_eq!(preflight(&document, None, 0, Scope::Read), Ok(()));
}

#[test]
fn large_report_literals_still_fit_the_supported_envelope() {
    let document = format!(
        "mutation {{ reportAttempt(value: \"{}\") }}",
        "a".repeat(GRAPHQL_MAX_BODY_BYTES)
    );
    assert_eq!(
        preflight(&document, None, document.len(), Scope::Operate),
        Ok(())
    );
}
