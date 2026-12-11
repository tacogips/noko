#!/usr/bin/env bash
set -uo pipefail
cd "$(dirname "$0")/.."
group=${1:-all}
if [[ $# -gt 1 || ! "$group" =~ ^(all|Common|Foundation|Core|Runtime|AgentsProtocol|ServicesAdmission|ServicesPlatform|PluginsGP|PluginsSWA|PluginsPdf|PluginsApple|PluginsStorage|PluginsSocial|PluginsMessaging|PluginsWeb)$ ]]; then
  echo 'usage: coverage.sh [Group|all]' >&2
  exit 2
fi
output=$(mktemp)
trap 'rm -f "$output"' EXIT
printf 'import Oracle.Coverage\nrun_cmd Lean.Elab.Command.liftTermElabM (Oracle.Coverage.check "%s")\n' "$group" | mise exec -- lake env lean --stdin > "$output" 2>&1
status=$?
cat "$output"
if [[ "$group" == all ]]; then
  mkdir -p .lake
  { printf 'group\tmodule\tfn\tstatus\n'; sed -n $'s/^INVENTORY\t//p' "$output" | LC_ALL=C sort; } > .lake/oracle-coverage-inventory.tsv
fi
exit "$status"
