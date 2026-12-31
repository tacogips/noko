run_case cli-units units "$offline" odin/cmd/noko 3 \
    main.social_cli_routes_saved_x_preview_and_foreground_meta_broker,main.social_workflow_cli_selects_registered_head_before_preview,main.social_workflow_cli_refuses_preview_overrides_and_wrong_arms \
    -vet-packages:main

run_case plan-units units "$offline" odin/flowplan 4 \
    flowplan.native_x_saved_post_ids_borrow_owned_plan_storage,flowplan.native_social_saved_arm_owns_operands_and_round_trips,flowplan.native_social_saved_schema_refuses_duplicate_unknown_and_reused_sources,flowplan.native_social_saved_compile_releases_each_failed_allocation

run_case host-units units "$offline" odin/runhost 4 \
    runhost.native_social_file_grants_follow_the_selected_family_root,runhost.native_social_catalog_dispatch_resume_and_lost_reply,runhost.native_social_all_family_selectors_use_the_closed_arm,runhost.native_social_selectors_refuse_mixed_and_surplus_argv

run_case claims-units units "$offline" odin/connectors/soceffects 11 \
    soc_effects.saved_binding_inspects_unused_and_consumed_approval,soc_effects.meta_review_recovers_exact_anchor_and_allows_one_successor,soc_effects.meta_review_never_adjudicates_durable_unsent,soc_effects.instagram_locked_inspection_rejects_invalid_receipt,soc_effects.attempt_projection_matches_independent_framing,soc_effects.meta_review_binds_unknown_receipt_and_reopens_verified_effect,soc_effects.meta_review_preserves_direct_receipt_and_status_format,soc_effects.x_processing_status_folds_only_verified_receipt_parented_resolution,soc_effects.x_processing_reopen_rejects_wrong_resolution_and_keeps_terminal_semantics,soc_effects.x_processing_recovery_charges_status_budget_before_dial,soc_effects.x_processing_preserves_v1_claim_parented_stop_on_resolution
run_case claims-probe driver_probe soceffects-driver tests/soceffects/driver \
    tests/soceffects/probe.py "$bin/soceffects-driver" --work-root "$run"

run_case registry-units units "$offline" odin/connectors/registry 2 \
    connector_registry.shipped_table_is_valid,connector_registry.bad_tables_grant_nothing
run_case auth-units units "$loopback" tests/socialauth 5 \
    socialauth_consumer.google_loopback_and_private_token_inspection,socialauth_consumer.google_role_codes_are_disjoint,socialauth_consumer.eight_bound_auth_journeys,socialauth_consumer.refresh_replacement_and_index_fences,socialauth_consumer.canonical_policy_and_cli_preflight
run_case consumer-units units "$offline" "$suite/consumer" 2 \
    socialnative_consumer.social_projection_joins_the_production_registry,socialnative_consumer.social_discovery_excludes_aliases_and_schema_only_names

# The frozen adapter uses the existing consumer's own per-command Seatbelt rules.
frozen_discovery() {
    logged "$case_name" clean_env "$python" -B tests/native_completion/social/frozen.py "$cli" tests/native_completion/social/inventory.json
}
run_case frozen-discovery frozen_discovery
