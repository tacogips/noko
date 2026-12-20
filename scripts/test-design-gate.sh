#!/bin/sh
set -eu
python scripts/check-workflow-roles.py
root=$PWD
raven=$root/.raven/raven
gate=$root/scripts/verify-design.sh
exec "$raven" builds run -- sh -eu -s -- "$root" "$raven" "$gate" <<'BODY'
root=$1 raven=$2 gate=$3
work=$(mktemp -d "$RAVEN_RUN_DIR/design fixture.XXXXXXXX")
mkdir "$work/checkout" "$work/build | root"
export RAVEN_BUILD_ROOT="$work/build | root"
cd "$work/checkout"
"$raven" builds prepare
home=$("$raven" home)
test -L .raven
test "$(cd .raven && pwd -P)" = "$(cd "$home" && pwd -P)"
case "$home/" in "$RAVEN_BUILD_ROOT"/*) ;; *) exit 1 ;; esac
ln -s "$raven" .raven/raven
ln -s "$root/vendor/raven/lean-odin" lean-odin
mkdir -p Fixture
printf 'def fixtureIdentity (n : Nat) : Nat := n\n' > Fixture/Identity.lean
reject() {
  if sh "$gate" "$pkg" "${3-check}" > "$work/out" 2>&1; then
    echo "Unexpected success for $pkg on $1" >&2
    exit 1
  fi
  grep -F "$2" "$work/out" >/dev/null || { cat "$work/out" >&2; exit 1; }
  if test "$1" = empty; then
    retained=$(sed -n 's/^Retained verification output: //p' "$work/out" | tail -n 1)
    case "$retained/" in "$home"/*/) ;; *) cat "$work/out" >&2; exit 1 ;; esac
    test -s "$retained/audit"
    test -s "$retained/inputs"
  fi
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
  printf 'import Fixture.Identity\ntheorem preserves (n : Nat) : fixtureIdentity n = n := rfl\n' > "$proof"
  printf 'CHANGES REQUESTED\nFix the design\n' > "$dir/design-review.md"
  reject changes "requires APPROVED"
  printf 'APPROVED\n \n' > "$dir/design-review.md"
  reject reason "written rationale"
  printf 'APPROVED\nThe definition reduces to its argument.\n' > "$dir/design-review.md"
  # Interpose only the fixture checksum command, at the two race boundaries.
  mkdir -p "$work/bin"
  real_shasum=$(command -v shasum)
  cat > "$work/bin/shasum" <<'SHASUM'
#!/bin/sh
case " $* " in
  *' -c '*)
    exec "$REAL_SHASUM" "$@" ;;
  *)
    if test "$MUTATE_AT" = manifest; then printf 'CHANGES REQUESTED\nFix the design\n' > "$LIVE_REVIEW"; fi
    "$REAL_SHASUM" "$@"
    status=$?
    if test "$MUTATE_AT" = live; then printf 'theorem falseClaim : False := by sorry\n' > "$LIVE_PROOF"; fi
    exit "$status" ;;
esac
SHASUM
  chmod +x "$work/bin/shasum"
  for race in manifest live; do
    cp "$dir/design-review.md" "$work/review-original"
    cp "$proof" "$work/proof-original"
    session="race-$pkg-$race"
    if (export PATH="$work/bin:$PATH" REAL_SHASUM="$real_shasum" MUTATE_AT="$race" LIVE_REVIEW="$PWD/$dir/design-review.md" LIVE_PROOF="$PWD/$proof" RIELA_WORKFLOW_EXECUTION_ID="$session"; sh "$gate" "$pkg" record) > "$work/race-out" 2>&1; then
      echo "Unexpected success for $race mutation" >&2; exit 1
    fi
    grep -F 'axiom audit ok:' "$work/race-out" >/dev/null
    case "$race" in manifest) changed="$dir/design-review.md" ;; live) changed="$proof" ;; esac
    grep -F "$changed: FAILED" "$work/race-out" >/dev/null
    test ! -e ".raven/design-$pkg-$session.sha256"
    cp "$work/review-original" "$dir/design-review.md"
    cp "$work/proof-original" "$proof"
  done
  export RIELA_WORKFLOW_EXECUTION_ID=first
  reject missing "Missing or changed approval" recheck
  sh "$gate" "$pkg" record
  sh "$gate" "$pkg" recheck
  cp ".raven/design-$pkg-first.sha256" "$work/approval-original"
  sh "$gate" "$pkg" record
  cmp "$work/approval-original" ".raven/design-$pkg-first.sha256"
  (export RIELA_WORKFLOW_EXECUTION_ID=other; reject session "Missing or changed approval" recheck)
  (export RIELA_WORKFLOW_EXECUTION_ID=../invalid; reject path "Invalid workflow session" record)
  for approved in "$dir/design.md" "$dir/design-review.md" "$proof"; do
    cp "$approved" "$work/original"
    printf '\n' >> "$approved"
    reject mutation "Missing or changed approval" recheck
    mv "$work/original" "$approved"
  done
  cp "$dir/design.md" "$work/original"
  echo 'An amended contract.' >> "$dir/design.md"
  reject overwrite "Missing or changed approval" record
  cmp "$work/approval-original" ".raven/design-$pkg-first.sha256"
  mv "$work/original" "$dir/design.md"
  sh "$gate" "$pkg" recheck
  echo 'def ident (n : Nat) := n' > "$proof"
  reject empty "declares no theorems"
  echo 'theorem falseClaim : False := by sorry' > "$proof"
  reject sorry 'sorry'
done

BODY
