"""Ordered fixture observations, independent of the launch implementation."""

from typing import NamedTuple


class Event(NamedTuple):
    kind: str
    target: int = 0
    result: str = "ok"
    returned_pid: int = 0


class LaunchCase(NamedTuple):
    role: str
    name: str
    events: tuple[Event, ...]
    outcome: str
    reaped: bool = False


# The recorder projects the acquired leader and its group to these fixture
# tokens. Returned PID 42 is demonstrably different from the owned leader.
PROBE = Event("probe")
SPAWN = Event("spawn_suspended_new_group", 41)
SETUP = Event("setup")
LIVE = Event("live_guest")
REBIND = Event("rebind")
CURRENT = Event("current_before_resume")
RESUME = Event("sigcont", 41)
ENTRY = Event("entry")
GROUP_TERM = Event("sigterm", -41)
GRACE = Event("grace")
GROUP_KILL = Event("sigkill", -41)
LEADER_KILL = Event("sigkill", 41)
CLOSE = Event("close_remaining")
REAP = Event("wait_terminal", 41, "terminal", 41)
DENIED_CLEANUP = (GROUP_KILL, LEADER_KILL, CLOSE, REAP)
START = (PROBE, SPAWN, SETUP, LIVE, REBIND, CURRENT)
STARTED = (*START, RESUME, ENTRY)
REPLY = Event("complete_reply")
STORAGE_REQUEST_CLOSE = Event("close_storage_request")
STORAGE_GRANT_CLOSE = Event("close_storage_grant")
STORAGE_READERS_CLOSE = Event("close_storage_readers")
VOICE_STDOUT_CLOSE = Event("close_voice_stdout")
VOICE_STDERR_CLOSE = Event("close_voice_stderr")
STORAGE_FINISH = (REAP, STORAGE_READERS_CLOSE, STORAGE_GRANT_CLOSE)
VOICE_FINISH = (VOICE_STDERR_CLOSE, GROUP_KILL, LEADER_KILL, REAP, VOICE_STDOUT_CLOSE)
APPLE_FINISH = (CLOSE, GROUP_KILL, REAP)
APPLE_STOP = (CLOSE, GROUP_TERM, GRACE, GROUP_KILL, REAP)
REQUEST = Event("request")
DISCLOSE = Event("disclose")

ROLES = {
    "voice": ("storage_get", "storage_put", "voice_inventory", "voice_listen"),
    "apple": ("storage_get", "storage_put", "apple_list", "apple_settings", "apple_dismiss"),
    "both": (
        "storage_get", "storage_put", "voice_inventory", "voice_listen",
        "apple_list", "apple_settings", "apple_dismiss",
    ),
}

# These are complete projected observations for the chosen fixture schedules.
# A normal listen stops with one synthetic WAV available for checked release.
VOICE_LISTEN_STOP = (Event("drain"),)
SUCCESS = {
    "storage_get": (
        *STARTED, Event("grant"), REQUEST, STORAGE_REQUEST_CLOSE, REPLY, *STORAGE_FINISH, DISCLOSE,
    ),
    "storage_put": (
        *STARTED, Event("grant"), REQUEST, STORAGE_REQUEST_CLOSE, Event("effect"), REPLY,
        *STORAGE_FINISH, DISCLOSE,
    ),
    "voice_inventory": (
        *STARTED, Event("inventory_request"), REPLY, *VOICE_FINISH, DISCLOSE,
    ),
    "voice_listen": (
        *STARTED, Event("listen_request"), REPLY, *VOICE_LISTEN_STOP, *VOICE_FINISH, DISCLOSE,
    ),
    "apple_list": (
        *STARTED, Event("current_before_request"), REQUEST, REPLY, *APPLE_FINISH,
        Event("current_before_disclosure"), DISCLOSE,
    ),
    "apple_settings": (
        *STARTED, Event("current_before_request"), REQUEST, REPLY, *APPLE_FINISH,
        Event("current_before_disclosure"), DISCLOSE,
    ),
    "apple_dismiss": (
        *STARTED, Event("current_before_request"), REQUEST, Event("prepare_exact"),
        Event("current_before_commit"), Event("commit"), Event("effect"), REPLY,
        *APPLE_FINISH, DISCLOSE,
    ),
}

DENIALS = {
    "before_launch_swap": ((PROBE, Event("static_binding", result="mismatch")), False),
    "spawn_failure": ((PROBE, SPAWN._replace(result="failed", target=0), CLOSE), False),
    "setup_close_failure": ((PROBE, SPAWN, SETUP._replace(result="close_failed"), *DENIED_CLEANUP), True),
    "setup_nonblocking_failure": (
        (PROBE, SPAWN, SETUP._replace(result="nonblocking_failed"), *DENIED_CLEANUP), True,
    ),
    "live_guest_swap": ((PROBE, SPAWN, SETUP, LIVE._replace(result="mismatch"), *DENIED_CLEANUP), True),
    "post_spawn_rebind_swap": (
        (PROBE, SPAWN, SETUP, LIVE, REBIND._replace(result="mismatch"), *DENIED_CLEANUP), True,
    ),
    "cancel_before_resume": ((*START[:-1], CURRENT._replace(result="cancelled"), *DENIED_CLEANUP), True),
    "expiry_before_resume": ((*START[:-1], CURRENT._replace(result="expired"), *DENIED_CLEANUP), True),
    "failed_resume": ((*START, RESUME._replace(result="failed"), *DENIED_CLEANUP), True),
    "cleanup_failures_and_eintr": (
        (
            PROBE, SPAWN, SETUP, LIVE._replace(result="mismatch"),
            GROUP_KILL._replace(result="failed"), LEADER_KILL._replace(result="failed"),
            CLOSE._replace(result="failed"), REAP._replace(result="eintr", returned_pid=0), REAP,
        ),
        True,
    ),
    "second_stop_after_reap": (
        (PROBE, SPAWN, SETUP, LIVE._replace(result="mismatch"), *DENIED_CLEANUP), True,
    ),
}
UNCONFIRMED = {
    "lost_wait": REAP._replace(result="lost", returned_pid=0),
    "wrong_wait_pid": REAP._replace(result="terminal", returned_pid=42),
    "wait_budget": REAP._replace(result="exhausted", returned_pid=0),
}
ABSENT_ROLES = {
    "voice": ("apple_list", "apple_settings", "apple_dismiss"),
    "apple": ("voice_inventory", "voice_listen"),
    "both": (),
}
PRE_DISCOVERY = {
    "help": "help",
    "invalid_arguments": "usage",
    "unsupported_platform": "platform_refusal",
}
REJECT_DISCOVERY = ("bad_role", "alternate_role", "bad_manifest", "scratch_host")
SCRIPT_CONTROL = (
    LaunchCase("apple_post", "helper_absent", (Event("post_script"),), "ok"),
    LaunchCase("apple_post", "helper_damaged", (Event("post_script"),), "ok"),
    LaunchCase("apple_post", "helper_present", (Event("post_script"),), "ok"),
    LaunchCase("apple_post", "invalid_post", (), "usage"),
)
APPLE_REQUEST = (*STARTED, Event("current_before_request"), REQUEST)
APPLE_PREPARED = (*APPLE_REQUEST, Event("prepare_exact"))
APPLE_COMMITTED = (*APPLE_PREPARED, Event("current_before_commit"), Event("commit"), Event("effect"))
APPLE_AUTHORITY = (
    LaunchCase("apple_dismiss", "missing_grant", (PROBE, Event("admit", result="denied")), "not_dispatched"),
    LaunchCase(
        "apple_list", "delayed_read_revoked",
        (*APPLE_REQUEST, REPLY, *APPLE_FINISH, Event("current_before_disclosure", result="revoked")),
        "refused", True,
    ),
    LaunchCase(
        "apple_dismiss", "prepared_grant_revoked",
        (*APPLE_PREPARED, Event("current_before_commit", result="revoked"), *APPLE_STOP),
        "not_dispatched", True,
    ),
    LaunchCase(
        "apple_dismiss", "lost_commit_ack",
        (*APPLE_COMMITTED, Event("reply", result="lost"), *APPLE_STOP),
        "unknown", True,
    ),
)
RESUMED_FAILURES = (
    LaunchCase(
        "storage_put", "lost_reply_after_effect",
        (*STARTED, Event("grant"), REQUEST, STORAGE_REQUEST_CLOSE, Event("effect"),
         Event("reply", result="lost"), STORAGE_GRANT_CLOSE, GRACE, GROUP_KILL, LEADER_KILL,
         REAP, STORAGE_READERS_CLOSE),
        "unknown", True,
    ),
    LaunchCase(
        "voice_inventory", "partial_reply_timeout",
        (*STARTED, Event("inventory_request"), Event("reply", result="partial"),
         VOICE_STDOUT_CLOSE, GROUP_TERM, GRACE, GROUP_KILL, LEADER_KILL, REAP, VOICE_STDERR_CLOSE),
        "refused", True,
    ),
)


def launch_cases(selection: str) -> tuple[LaunchCase, ...]:
    cases = []
    for role in ROLES[selection]:
        cases.append(LaunchCase(role, "verified_success", SUCCESS[role], "ok", True))
        refusal_outcome = "not_dispatched" if role in ("storage_put", "apple_dismiss") else "refused"
        for name, (events, reaped) in DENIALS.items():
            cases.append(LaunchCase(role, name, events, refusal_outcome, reaped))
        for name, wait in UNCONFIRMED.items():
            events = (*DENIALS["live_guest_swap"][0][:-1], wait)
            cases.append(LaunchCase(role, name, events, "cleanup_unconfirmed"))
        for name, outcome in PRE_DISCOVERY.items():
            cases.append(LaunchCase(role, name, (), outcome))
        for name in REJECT_DISCOVERY:
            cases.append(LaunchCase(role, name, (PROBE._replace(result=name),), refusal_outcome))
    cases.extend(
        LaunchCase(role, "absent_role", (PROBE._replace(result="absent"),), "unavailable")
        for role in ABSENT_ROLES[selection]
    )
    if selection in ("apple", "both"):
        cases.extend(APPLE_AUTHORITY)
    cases.extend(case for case in RESUMED_FAILURES if case.role in ROLES[selection])
    return (*cases, *SCRIPT_CONTROL)


class LaunchControl(NamedTuple):
    name: str
    clean_case: str
    anchor: Event
    replacement: tuple[Event, ...]
    role: str | None = None


LAUNCH_CONTROLS = (
    LaunchControl("guest_swap_accepted", "live_guest_swap", LIVE._replace(result="mismatch"), (LIVE, RESUME)),
    LaunchControl("old_teardown_sigcont", "live_guest_swap", GROUP_KILL, (RESUME, GROUP_KILL)),
    LaunchControl("skip_rebind", "post_spawn_rebind_swap", REBIND._replace(result="mismatch"), (RESUME,)),
    LaunchControl("denied_term", "live_guest_swap", GROUP_KILL, (Event("sigterm", -41), GROUP_KILL)),
    LaunchControl("denied_grace", "live_guest_swap", GROUP_KILL, (Event("grace"), GROUP_KILL)),
    LaunchControl("skip_group_kill", "live_guest_swap", GROUP_KILL, ()),
    LaunchControl("skip_leader_kill", "live_guest_swap", LEADER_KILL, ()),
    LaunchControl("skip_denied_close", "live_guest_swap", CLOSE, ()),
    LaunchControl("skip_wait_after_failed_close", "cleanup_failures_and_eintr", REAP, ()),
    LaunchControl("failed_resume_retry", "failed_resume", GROUP_KILL, (RESUME, GROUP_KILL)),
    LaunchControl("fallback_probe", "bad_role", PROBE._replace(result="bad_role"),
                  (PROBE._replace(result="bad_role"), Event("probe", result="alternate"))),
    LaunchControl("suspended_request", "live_guest_swap", GROUP_KILL, (REQUEST, GROUP_KILL)),
    LaunchControl("reused_signal_target", "second_stop_after_reap", REAP, (REAP, LEADER_KILL)),
    LaunchControl("foreign_pid_credited", "wrong_wait_pid", UNCONFIRMED["wrong_wait_pid"], (REAP,)),
    LaunchControl("stale_commit", "prepared_grant_revoked",
                  Event("current_before_commit", result="revoked"),
                  (Event("current_before_commit", result="revoked"), Event("commit")), "apple_dismiss"),
    LaunchControl("duplicate_commit", "verified_success", Event("commit"),
                  (Event("commit"), Event("commit")), "apple_dismiss"),
    LaunchControl("stale_read", "delayed_read_revoked", Event("current_before_disclosure", result="revoked"),
                  (Event("current_before_disclosure", result="revoked"), DISCLOSE), "apple_list"),
    LaunchControl("skip_apple_stop_term", "prepared_grant_revoked", GROUP_TERM, (), "apple_dismiss"),
    LaunchControl("skip_apple_stop_grace", "lost_commit_ack", GRACE, (), "apple_dismiss"),
    LaunchControl("skip_apple_stop_kill", "lost_commit_ack", GROUP_KILL, (), "apple_dismiss"),
    LaunchControl("skip_apple_finish_kill", "verified_success", GROUP_KILL, (), "apple_list"),
    LaunchControl("apple_finish_kills_leader_only", "verified_success", GROUP_KILL,
                  (LEADER_KILL,), "apple_settings"),
    LaunchControl("wait_targets_group", "live_guest_swap", REAP, (REAP._replace(target=-41),)),
    LaunchControl("nonterminal_status_credited", "live_guest_swap", REAP, (REAP._replace(result="stopped"),)),
    LaunchControl("apple_stop_resumes_again", "lost_commit_ack", GROUP_TERM,
                  (GROUP_TERM, RESUME), "apple_dismiss"),
    LaunchControl("skip_apple_stop_close", "lost_commit_ack", CLOSE, (), "apple_dismiss"),
    LaunchControl("storage_skip_request_close", "verified_success", STORAGE_REQUEST_CLOSE, (), "storage_get"),
    LaunchControl("storage_skip_grant_close", "verified_success", STORAGE_GRANT_CLOSE, (), "storage_put"),
    LaunchControl("storage_skip_readers_close", "verified_success", STORAGE_READERS_CLOSE, (), "storage_get"),
    LaunchControl("storage_skip_stop_grace", "lost_reply_after_effect", GRACE, (), "storage_put"),
    LaunchControl("storage_stop_kills_leader_twice", "lost_reply_after_effect", GROUP_KILL,
                  (LEADER_KILL,), "storage_put"),
    LaunchControl("storage_stop_skips_leader_kill", "lost_reply_after_effect", LEADER_KILL, (), "storage_put"),
    LaunchControl("voice_stop_skip_term", "partial_reply_timeout", GROUP_TERM, (), "voice_inventory"),
    LaunchControl("voice_stop_skip_grace", "partial_reply_timeout", GRACE, (), "voice_inventory"),
    LaunchControl("voice_stop_skip_stderr_close", "partial_reply_timeout", VOICE_STDERR_CLOSE, (), "voice_inventory"),
    *(
        LaunchControl(f"{role}_{name}", "verified_success", anchor, replacement, role)
        for role in ("voice_inventory", "voice_listen")
        for name, anchor, replacement in (
            ("skip_group_kill", GROUP_KILL, ()),
            ("skip_leader_kill", LEADER_KILL, ()),
            ("kill_group_twice", LEADER_KILL, (GROUP_KILL,)),
            ("skip_stderr_close", VOICE_STDERR_CLOSE, ()),
            ("skip_tail_close", VOICE_STDOUT_CLOSE, ()),
        )
    ),
)


def assert_observed(expected: LaunchCase, observed: LaunchCase) -> None:
    if observed != expected:
        raise AssertionError(f"expected {expected!r}, observed {observed!r}")
