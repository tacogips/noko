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
  agentquota) name=Agentquota ;;
  *) echo "unknown proof package: ${1-}" >&2; exit 2 ;;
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
exec .raven/raven builds run -- sh -eu -s -- "$pkg" "$review" "$proof" "$mode" "${snapshot-}" <<'BODY'
pkg=$1 review=$2 proof=$3 mode=$4 snapshot=${5-}
work=$RAVEN_RUN_DIR
for path in "$pkg/design.md" "$review" "$proof"; do
  if ! test -s "$path"; then
    echo "Missing or empty $path" >&2
    exit 1
  fi
  mkdir -p "$work/capture/$(dirname "$path")"
  cp "$path" "$work/capture/$path"
  if ! test -s "$work/capture/$path"; then
    echo "Missing or empty $path" >&2
    exit 1
  fi
done
if ! awk 'NR == 1 && $0 == "APPROVED" { ok=1 }
          NR > 1 && /[^[:space:]]/ { reason=1 }
          END { exit !(ok && reason) }' "$work/capture/$review"; then
  echo "$review requires APPROVED on line one and a written rationale" >&2
  exit 1
fi
(cd "$work/capture" && shasum -a 256 "$pkg/design.md" "$review" "$proof") > "$work/inputs"
compare_approval() {
  if ! cmp -s "$snapshot" "$work/inputs"; then
    echo "Missing or changed approval for $pkg in $RIELA_WORKFLOW_EXECUTION_ID" >&2
    exit 1
  fi
}
if test "$mode" = recheck; then compare_approval; fi
# Standalone gate fixtures have only the verifier and a Raven executable.
set -- .raven/raven
if test -f scripts/migration/formal.py; then
  set -- python3 -B scripts/migration/formal.py "$@"
fi
if RAVEN_LEAN_SRC="${RAVEN_LEAN_SRC:-$PWD}" "$@" lean prove "$work/capture/$proof" > "$work/audit" 2>&1; then
  audit_status=0
else
  audit_status=$?
fi
python3 - "$work/audit" "$work/capture/$proof" "$proof" <<'PYTHON'
import sys
with open(sys.argv[1], 'rb') as audit:
    sys.stdout.buffer.write(audit.read().replace(sys.argv[2].encode(), sys.argv[3].encode()))
PYTHON
if test "$audit_status" -ne 0; then exit "$audit_status"; fi
if ! grep -Eq '^axiom audit ok: .*\([0-9]+ declarations, [1-9][0-9]* theorems?, only propext/Classical.choice/Quot.sound\)$' "$work/audit"; then
  echo "Expected a successful Raven audit with at least one theorem for $proof" >&2
  exit 1
fi
shasum -a 256 -c "$work/inputs"
if test "$mode" = record; then
  ln "$work/inputs" "$snapshot" 2>/dev/null || compare_approval
fi
BODY
