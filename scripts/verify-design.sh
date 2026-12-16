#!/bin/sh
# Run from the Noko root in the pinned mise environment. Riela and the
# integrated package tests use the same precondition for implementation.
set -eu
case "${1-}" in
  adapter) name=Adapter ;;
  cliargs) name=Cliargs ;;
  aicli) name=Aicli ;;
  pdfcli) name=Pdfcli ;;
  flowgraph) name=Flowgraph ;;
  flowapi) name=Flowapi ;;
  flowrun) name=Flowrun ;;
  runstate) name=Runstate ;;
  runstore) name=Runstore ;;
  runhost) name=Runhost ;;
  flowplan) name=Flowplan ;;
  planhost) name=Planhost ;;
  catalog) name=Catalog ;;
  agentpolicy) name=Agentpolicy ;;
  codexturn) name=Codexturn ;;
  agentusage) name=Agentusage ;;
  *) echo "expected adapter, cliargs, aicli, pdfcli, flowgraph, flowapi or flowrun" >&2; exit 2 ;;
esac
pkg=odin/$1
# WorkflowStdioNodeExecutor exposes the workflow session in this variable.
# Standalone checks (including concurrent mise tasks) never create an approval.
mode=${2-check}
case "$mode" in
  check) ;;
  record|recheck)
    case "${RIELA_WORKFLOW_EXECUTION_ID-}" in
      ''|*[!a-zA-Z0-9._-]*) echo "Invalid workflow session" >&2; exit 2 ;;
    esac
    snapshot=".raven/design-$1-$RIELA_WORKFLOW_EXECUTION_ID.sha256"
    ;;
  *) echo "Expected check, record or recheck" >&2; exit 2 ;;
esac
review=$pkg/design-review.md
proof=$pkg/proofs/$name.lean
for path in "$pkg/design.md" "$review" "$proof"; do
  if ! test -s "$path"; then
    echo "Missing or empty $path" >&2
    exit 1
  fi
done
if ! awk 'NR == 1 && $0 == "APPROVED" { ok=1 }
          NR > 1 && /[^[:space:]]/ { reason=1 }
          END { exit !(ok && reason) }' "$review"; then
  echo "$review requires APPROVED on line one and a written rationale" >&2
  exit 1
fi
work=$(mktemp -d .raven/design-$1.XXXXXXXX)
# Reject a concurrent rewrite while the checker is running.
shasum -a 256 "$pkg/design.md" "$review" "$proof" > "$work/inputs"
compare_approval() {
  if ! cmp -s "$snapshot" "$work/inputs"; then
    echo "Missing or changed approval for $pkg in $RIELA_WORKFLOW_EXECUTION_ID" >&2
    exit 1
  fi
}
if test "$mode" = recheck; then
  compare_approval
fi
if ! .raven/raven lean prove "$proof" > "$work/audit" 2>&1; then
  cat "$work/audit" >&2
  exit 1
fi
cat "$work/audit"
if ! grep -Eq '^axiom audit ok: .*\([0-9]+ declarations, [1-9][0-9]* theorems?, only propext/Classical.choice/Quot.sound\)$' "$work/audit"; then
  echo "Expected a successful Raven audit with at least one theorem for $proof" >&2
  exit 1
fi
shasum -a 256 -c "$work/inputs"
if test "$mode" = record; then
  # Atomically publish only after a successful audit. On retry the same
  # session may reuse its original approval but cannot replace it.
  ln "$work/inputs" "$snapshot" 2>/dev/null || compare_approval
fi
