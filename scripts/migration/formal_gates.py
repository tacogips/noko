"""Reviewed formal operations selected at their owning call sites."""

# (kind, path) is the required primary part. Raven supplies its dependency
# closure, which the dispatcher checks before executing the selection.
GROUPS = {
    "test": (".",),
    "test:agentusage": (("proof", "tests/agent_usage_settlement/Settlement.lean"),),
    "test:codex-route": (("proof", "tests/codex_route/Selection.lean"),),
    "verify:discovery": (("proof", "odin/operator/proofs/Operator.lean"),),
    "verify:google-service": (
        ("proof", "tests/google_service/Intent.lean"),
        ("model", "tests/google_service/intent.qnt"),
    ),
    "verify:media-speech": (("proof", "tests/media_speech/Authority.lean"),),
}

MODELS = {
    "tests/google_service/intent.qnt": {
        "main": "intent", "init": "init", "step": "step", "invariant": "safety",
        "samples": 1000, "steps": 24, "seed": 1,
    },
}

# Original commands, output contracts and products for the remaining direct
# operations at changed call sites. Shell and Python consumers still own the
# corresponding comparisons, controls and build modes.
DIRECT = {
    "model": (
        ("bin/raven-quint verify specs/counter.qnt --invariant safe", "holds safe", ()),
    ),
    "verify:gmail-write": (
        ("lean --run odin/connectors/gmailwrite/proofs/Upload.lean",
         "exit 0 and exact native comparison, 352 rows per selected Odin mode", ("lean.txt",)),
    ),
    "verify:prompt-receipt": (
        ('"$lean" "$work/vectors/Vectors.lean"',
         "exit 0 and exact V-row comparison, 280 rows", ("lean.log", "lean.txt")),
    ),
    "verify:prompt-turns": (
        ('"$lean" "$work/vectors/Vectors.lean"',
         "exit 0 and exact V-row comparison, 3466 rows", ("lean.log", "lean.txt")),
    ),
}
