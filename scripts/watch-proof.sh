#!/bin/sh
# Optional coordinator for design review sessions whose shell cannot run Raven.
# This supplies compiler diagnostics only. The two workflow gates still run.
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
  *) echo "Usage: sh scripts/watch-proof.sh adapter|cliargs|aicli|pdfcli|flowgraph|flowapi|flowrun [--once]" >&2; exit 2 ;;
esac
case "${2-}" in
  --once) once=true ;;
  '') once=false ;;
  *) echo "Expected --once or no flag" >&2; exit 2 ;;
esac
if ! test -x .raven/raven; then
  echo "Run mise run noko:raven first" >&2
  exit 1
fi

proof=odin/$1/proofs/$name.lean
work=.raven/noko-$1
mkdir -p "$work"
previous=
while :; do
  if test -f "$proof" && ! test -L "$proof" && sum=$(shasum -a 256 "$proof"); then
    if test "$sum" != "$previous"; then
      if ! "$once"; then
        sleep 4
        test "$sum" = "$(shasum -a 256 "$proof")" || continue
      fi
      attempt=$(mktemp -d "$work/prove.XXXXXXXX")
      echo "$sum" > "$attempt/hash"
      code=0
      mise exec -- .raven/raven lean prove "$proof" > "$attempt/audit" 2>&1 || code=$?
      if shasum -a 256 -c "$attempt/hash"; then
        {
          cat "$attempt/hash"
          echo "Command: mise exec -- .raven/raven lean prove $proof"
          cat "$attempt/audit"
          echo "exit $code"
        } > "$attempt/result"
        mv "$attempt/result" "$work/co-proof.log"
        cat "$work/co-proof.log"
        previous=$sum
        if "$once"; then exit "$code"; fi
      fi
    fi
  fi
  if "$once"; then echo "Missing or unstable proof $proof" >&2; exit 1; fi
  sleep 3
done
