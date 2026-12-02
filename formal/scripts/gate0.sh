#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mise exec -- lake build Oracle.Audit NokoSpec
mise exec -- lake env lean --stdin <<'LEAN'
import NokoSpec
import Oracle.Audit
open Lean in
#eval Oracle.Audit.check (fun name => name.getRoot == `NokoSpec)
LEAN
