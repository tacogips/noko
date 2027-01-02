"""Independent Inbox phase 2 ledger, frozen against inbox-frozen-8.json."""

from dataclasses import dataclass

from proof_dispatch import Producer, TraceSet


RAVEN_PIN = "9fb5bc05a5e8e5299daec843e15e59b1f72c0258"
CURRENT_RAVEN_PIN: str = "1527f16c09e639a89ab67aa9b432fdaf9ff3d124"
FILE_COUNT = 211
ROW_COUNT = 12_394
SIM_COUNT = 100
SIM_ROWS = 61
MAX_TRACE_BYTES = 8 * 1024 * 1024
RETENTION = "no_effect_retention_test"

# Historical descriptors are not acceptance hashes for regenerated ITF.
HISTORICAL_LOG = "3d9c2269ba75dd5fa7c34893277f934babda65719ab728df2c57e6f8cca6043f"
HISTORICAL_SIM_ZERO = "68fb9af999eb6241d8234c88d93741e4c276501433d43504fd0f4adb32c7e0eb"
MANIFEST_SHA256 = "9a559bf847dff19e7c9b385aed5a993bb416299ea64bb0eb97579e1157263eac"
AUDIT_SHA256 = "a41cc7da5b340efc053983b6e5eb0c8a2c2116348468f992af1a92408b1f930f"
AUDIT_OBLIGATIONS = ("origin-joins", "historical-logs", "typed-deltas", "native-prefixes", "portable-projection")

HISTORY = "inboxproof_history"
HISTORY_RUN = "torn_archived_inputs_test"
HISTORY_ORIGIN = "reply-history"
PRUNE = "reply/named/prune_run.itf.json"
TORN = "reply/sim/0.itf.json"
HISTORY_FILES = (
    (f"{HISTORY_RUN}.itf.json", 61),
    ("prune-12.itf.json", 12), ("prune-11.itf.json", 11),
    ("torn-21.itf.json", 21), ("torn-20.itf.json", 20),
)
HISTORY_DELTAS = {
    PRUNE: tuple((i, "s", "journalSettled", False, True) for i in range(11, 15)),
    TORN: ((20, "row", "result", "Uncertain", "Torn"),),
}


@dataclass(frozen=True)
class Archive:
    target: str
    prefix: int
    manifest: str
    original: str
    reproduction: str
    full: str
    minimum: str
    seed: int
    generator: str
    failure: str
    later_failure: str


TORN_FAILURE = f'{TORN} row 20 project field result expected "Uncertain" actual "Torn"'
ARCHIVES = {
    "iprun1": Archive(
        PRUNE, 12,
        "6bfd9e9635639788f9ea28f9f052a5d3cc77efb448b06dd916ffb1e9d8e52339",
        "b302dcf4d6d60f9aff2bfbe8a3d056452cf71476bf51e224bab2b12b5ef953e8",
        "598f24ccef9020003c7ba534b9343863c61d8fecb6acb7b99800d07fb47a2c7f",
        "3651f2002425d99c727f25593575090341e94cbc14fa08ef8a76cd3013791d6a",
        "10bc88660206b4ff927d38247f7daea556790c097d0b9ef7e23c1e50477e5305",
        432658166542500, "b5e2619b6c27fd9940c29aac76ff57180b660544",
        f"{PRUNE} row 11 prune field journalSettled expected false actual true", TORN_FAILURE,
    ),
    "iprun3": Archive(
        TORN, 21,
        "0ec4946e42f81c339fa2019f55107359e51d603f489c2b27bdad06d60f6c8e61",
        HISTORICAL_LOG,
        "8102c9d0593042ee51b679827aadcdf65636635caf287a9816634534f9f9c0d0",
        HISTORICAL_SIM_ZERO,
        "4a9854d581ebc105d018b4ff44f888cfe4d86cd632181220a2ce7fa83d72ddbb",
        435443253262750, "ddde9024fa56b8ab38eff71f045708bee55f2c6a",
        TORN_FAILURE, 'reply/sim/3.itf.json row 54 project field result expected "Uncertain" actual "Torn"',
    ),
}
OLD_PROBE_COMMIT = "9043ef83aec12cb9a7ae9745dfc86fcfaa6955b5"
OLD_PROBE_SHA256 = "15998cc163922082ba2948df8e6e06fc95463a4ea71ac924642c78e8443a5e9a"
PAIRED_SHA256 = "b62261d852ccc3eb3d77183e7ec0299986574de09e75f9db96ef76607b782ac9"
ALTERNATE_SHA256 = "5ef3cdb136dc86a5b245e96411aacd29bd835d3cb446173338eb8aea46111de4"


@dataclass(frozen=True)
class Model:
    stem: str
    named: tuple[tuple[str, int], ...]
    directed: tuple[str, ...]
    refute: tuple[str, ...]

    @property
    def path(self):
        return f"tests/inboxproof/{self.stem}.qnt"


MODELS = (
    Model(
        "reply",
        (("race_run", 17), ("repair_run", 17), ("cancel_run", 14),
         ("lost_run", 16), ("prefix_run", 18), ("prune_run", 15)),
        (
            "fence_precedence_test",
            "abandon_posted_test", "abandon_silent_test", "abandon_pre_fence_test",
            "torn_committed_admission_test", "torn_archived_inputs_test",
            "archived_torn_boundary_test", "fenced_refusal_boundary_test",
            "reserve_old_image_test", "reserve_new_image_test",
            "project_resync_test", "project_lost_append_test",
            "activate_old_image_test", "activate_new_image_test",
            "fence_old_image_test", "fence_new_image_test",
            "settle_old_image_test", "settle_new_image_test",
            "recover_old_image_test", "recover_new_image_test",
            "abandon_old_image_test", "abandon_new_image_test",
            "prune_old_image_test", "prune_new_image_test",
            "seen_old_image_test", "seen_new_image_test",
            "save_old_image_test", "save_new_image_test",
        ),
        ("noWinner", "noRepair", "noSilentFence", "noLost", "noSeenGap", "noPrunedHead"),
    ),
    Model(
        "relay",
        (("fragment_run", 24), ("pending_run", 24), ("promotion_run", 25),
         ("collision_run", 18), ("room_run", 6)),
        (
            "stale_draft_after_cleanup_test", "stale_draft_before_cleanup_test",
            "room_identity_test", "room_ambiguous_commit_test", "retained_digest_comparison_test",
            "recovery_owner_mismatch_test", "seen_index_repair_test",
            "settlement_images_test", "prepare_refusals_test",
        ),
        ("noDraftLoss", "noPendingRetry", "noCleanupGap", "noCollision", "noRoomRetry"),
    ),
)

# Each source is checked against its ordered declaration roster. Peer mode
# identifies the command that owns each native selection.
NATIVE = (
    ("schema", "events_inboxproof_darwin", "", (
        "inboxproof_itf_rejects_invalid_actions", "inboxproof_itf_relay_schema",
    )),
    ("owner-publication", "events_inboxproof_owner_darwin", "", (
        "inboxproof_owner_checkpoint_publication_images",
        "inboxproof_owner_projection_sync_images",
        "inboxproof_owner_projection_refuses_changed_evidence",
    )),
    ("reply-base", "events_inboxproof_reply_darwin", "", (
        "inboxproof_reply_fence_survives_busy_settlement",
        "inboxproof_reply_fence_survives_failed_commit",
        "inboxproof_reply_retention_keeps_physical_proof",
        "inboxproof_reply_pruned_projection_blocks_dispatch",
    )),
    ("reply", "events_inboxproof_reply_controls_darwin", "", (
        "inboxproof_reply_native_admission_images",
        "inboxproof_reply_native_projection_images",
        "inboxproof_reply_native_live_abandon",
        "inboxproof_reply_native_effect_bounds",
        "inboxproof_reply_native_history_limit",
        "inboxproof_reply_native_retention_boundaries",
        "inboxproof_reply_native_composite_dispatch",
        "inboxproof_reply_native_send_precedence",
        "inboxproof_reply_native_discord_reopen",
        "inboxproof_reply_native_discord_seen",
        "inboxproof_reply_native_telegram_reopen_locks",
        "inboxproof_reply_native_commit_images",
        "inboxproof_reply_native_publication_images",
    )),
    ("draft", "gmail_draft_workflow_darwin", "", (
        "gmail_draft_fixture_clock_uses_canonical_i64_and_exact_receipts",
        "gmail_draft_fixture_expiry_preserves_the_reviewed_body",
    )),
    ("expiry", "events_inboxproof_relay_darwin", "tls", ("inboxproof_relay_exact_expiry",)),
    ("owner-recovery", "events_inboxproof_owner_darwin", "replay", (
        "inboxproof_owner_retained_digest_comparisons", "inboxproof_owner_recovered_page_exact",
        "inboxproof_owner_seen_and_cleanup_images", "inboxproof_owner_prepare_images",
    )),
    ("cleanup", "events_inboxproof_relay_regression_darwin", "replay", (
        "inboxproof_relay_commit_refusal_and_witnessed_cleanup",
        "inboxproof_relay_truncated_frames_leave_no_handoff",
    )),
    ("relay", "events_inboxproof_relay_regression_darwin", "replay", (
        "inboxproof_relay_checkpoint_and_seen_images",
        "inboxproof_relay_owner_recovery_and_settlement_images",
        "inboxproof_relay_draft_predecessor_ownership",
        "inboxproof_relay_candidate_refuses_changed_evidence",
        "inboxproof_relay_signed_profiles_and_skew",
        "inboxproof_relay_all_partial_frame_prefixes",
        "inboxproof_relay_retained_digest_and_clock_controls",
        "inboxproof_relay_room_identity_and_rollback",
        "inboxproof_relay_sqlite_lock_and_sync_cuts",
    )),
    ("transport", "events_relay_darwin", "transport", (
        "event_relay_descriptor_gate", "event_relay_tls_stream",
        "event_relay_tls_limits_and_cancel", "event_relay_signed_open_pins_registration",
        "event_relay_signed_reopen",
    )),
)
REPLAY = "inboxproof_replay"
INVENTORY = "inboxproof_itf_inventory"

# (Selector, exact first diagnostic, target for the enclosing failure).
MUTANTS = (
    ("duplicate_send", "reply/named/lost_run.itf.json row 11 reopen field posts expected 1 actual 2",
     "reply/named/lost_run.itf.json"),
    ("early_promotion",
     'reply/named/prefix_run.itf.json row 10 seen field cursor expected "Prior" actual "Candidate"',
     "reply/named/prefix_run.itf.json"),
    ("dropped_pending",
     "relay/named/pending_run.itf.json row 5 op prepare field pending expected present actual absent",
     "relay/named/pending_run.itf.json"),
    ("nonexistent", "unknown inboxproof mutant", None),
)


def formal_plan():
    """Keep the predecessor's literal signature, including option spellings."""
    plan = []
    for model in MODELS:
        stem, path = model.stem, model.path
        plan.extend((
            Producer(f"{stem}-check", ("raven", "quint", "check", path)),
            Producer(f"{stem}-named",
                     ("quint", "test", path, "--match", "_run$", "--backend", "rust",
                      "--seed=12345", "--out-itf", "{output}/{test}.itf.json"),
                     TraceSet(("row", "s"), model.named, 12345, MAX_TRACE_BYTES), destination=f"T/{stem}/named"),
        ))
        if stem == "reply":
            plan.append(Producer("reply-retention", ("quint", "test", path, "--match",
                                                     "^no_effect_retention_test$", "--backend", "rust", "--seed=12345")))
        match = "^(" + "|".join(model.directed) + ")$"
        plan.extend((
            Producer(f"{stem}-directed", ("quint", "test", path, "--match", match,
                                          "--backend", "rust", "--seed=12345")),
            Producer(f"{stem}-sim",
                     ("quint", "run", path, "--backend", "rust", "--invariant", "safe",
                      "--max-samples", "1000", "--n-traces", "100", "--max-steps", "60",
                      "--seed", "12345", "--out-itf", "{output}/{seq}.itf.json"),
                     TraceSet(("row", "s"), ((None, SIM_ROWS),) * SIM_COUNT, 12345, MAX_TRACE_BYTES),
                     destination=f"T/{stem}/sim"),
        ))
    for model in MODELS:
        plan.append(Producer(f"{model.stem}-safe", ("raven", "quint", "verify", model.path, "--invariant", "safe")))
        for predicate in model.refute:
            plan.append(Producer(f"{model.stem}-{predicate}",
                                 ("raven", "quint", "refute", model.path, predicate,
                                  "--seed", "42", "--sim-samples", "20000", "--sim-steps", "60")))
    plan.append(Producer(HISTORY_ORIGIN,
                         ("quint", "test", MODELS[0].path, "--match", f"^{HISTORY_RUN}$",
                          "--backend", "rust", "--seed=12345", "--out-itf", "{output}/{test}.itf.json"),
                         TraceSet(("row", "s"), ((HISTORY_RUN, 61),), 12345, MAX_TRACE_BYTES),
                         destination="history"))
    return tuple(plan)


def trace_rows():
    return tuple(
        (f"{model.stem}/{kind}/{stem}.itf.json", count)
        for model in MODELS
        for kind, cases in (("named", model.named), ("sim", tuple((i, SIM_ROWS) for i in range(SIM_COUNT))))
        for stem, count in cases
    )


def archived_rows():
    return tuple((path, 21 if path == "relay/named/fragment_run.itf.json" else count)
                 for path, count in trace_rows())
