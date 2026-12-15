#!/bin/sh
set -eu
python scripts/check-workflow-roles.py
root=$PWD
work=$(mktemp -d "$root/.raven/design-test.XXXXXXXX")
cd "$work"
mkdir .raven
ln -s "$root/.raven/raven" .raven/raven
ln -s "$root/vendor/raven/lean-odin" lean-odin
gate=$root/scripts/verify-design.sh
reject() {
  if sh "$gate" "$pkg" "${3-check}" > "$work/out" 2>&1; then
    echo "Unexpected success for $pkg on $1" >&2
    exit 1
  fi
  grep -F "$2" "$work/out" >/dev/null || { cat "$work/out" >&2; exit 1; }
}
for pkg in adapter cliargs aicli pdfcli flowgraph; do
  case "$pkg" in
    adapter) name=Adapter ;;
    cliargs) name=Cliargs ;;
    aicli) name=Aicli ;;
    pdfcli) name=Pdfcli ;;
    flowgraph) name=Flowgraph ;;
  esac
  dir=odin/$pkg
  proof=$dir/proofs/$name.lean
  mkdir -p "$dir/proofs"
  reject absent "Missing or empty"
  echo 'Identity preserves the input.' > "$dir/design.md"
  echo 'theorem preserves (n : Nat) : id n = n := rfl' > "$proof"
  printf 'CHANGES REQUESTED\nFix the design\n' > "$dir/design-review.md"
  reject changes "requires APPROVED"
  printf 'APPROVED\n \n' > "$dir/design-review.md"
  reject reason "written rationale"
  printf 'APPROVED\nThe definition reduces to its argument.\n' > "$dir/design-review.md"
  export RIELA_WORKFLOW_EXECUTION_ID=first
  reject missing "Missing or changed approval" recheck
  sh "$gate" "$pkg" record
  sh "$gate" "$pkg" recheck
  (export RIELA_WORKFLOW_EXECUTION_ID=other; reject session "Missing or changed approval" recheck)
  (export RIELA_WORKFLOW_EXECUTION_ID=../invalid; reject path "Invalid workflow session" record)
  for approved in "$dir/design.md" "$dir/design-review.md" "$proof"; do
    cp "$approved" "$work/original"
    printf '\n' >> "$approved"
    reject mutation "Missing or changed approval" recheck
    mv "$work/original" "$approved"
  done
  echo 'An amended contract.' >> "$dir/design.md"
  reject overwrite "Missing or changed approval" record
  echo 'def ident (n : Nat) := n' > "$proof"
  reject empty "declares no theorems"
  echo 'theorem falseClaim : False := by sorry' > "$proof"
  reject sorry 'sorry'
done
