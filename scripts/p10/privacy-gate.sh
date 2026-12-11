#!/usr/bin/env bash
set -u
export LC_ALL=C
remote='' refs='' domain=''
while (($#)); do
  case "$1" in
    --private-domain-regex) (($# >= 2)) || exit 2; domain=$2; shift 2;;
    --remote) (($# >= 2)) || exit 2; remote=$2; shift 2;;
    --refs) (($# >= 2)) || exit 2; refs=$2; shift 2;;
    *) printf 'Invalid argument\n' >&2; exit 2;;
  esac
done
[[ -n $domain ]] || { printf 'Missing private domain pattern\n' >&2; exit 2; }
# Match normal, URL-encoded, and textual email forms without emitting content.
replacement='([.]|%2[eE]|[][[:space:](){}_-]*dot[][[:space:](){}_-]*)'
obdomain=${domain//\[.\]/$replacement}
obdomain=${obdomain//\\./$replacement}
pattern="[[:alnum:]._%+-]+([[:space:]]*(@|%40)[[:space:]]*|[][[:space:](){}_-]*at[][[:space:](){}_-]*)${obdomain}"
printf '' | grep -E -i -c "$pattern" >/dev/null 2>&1; rc=$?
((rc <= 1)) || { printf 'Invalid domain pattern\n' >&2; exit 2; }
found=0
check_text() {
  local label=$1 data=$2 n rc
  n=$(printf '%s\n' "$data" | grep -E -i -c "$pattern"); rc=$?
  ((rc <= 1)) || return 2
  if ((n)); then printf '%s\n' "$label"; found=1; fi
}
for role in AUTHOR COMMITTER; do
  identity=$(git var "GIT_${role}_IDENT" 2>/dev/null) || { printf 'Cannot resolve %s identity\n' "$role"; exit 2; }
  check_text "identity:$role" "$identity" || exit 2
done
paths=$(git grep --cached -I -l -i -E "$pattern" -- 2>/dev/null); rc=$?
((rc <= 1)) || { printf 'Staged scan failed\n' >&2; exit 2; }
if ((rc == 0)); then printf '%s\n' "$paths"; found=1; fi
binary_paths=$(git diff --cached --numstat | awk '$1 == "-" && $2 == "-" {print $3}') || exit 2
if [[ -n $binary_paths ]]; then
  printf 'Staged binary assets require separate inspection:\n%s\n' "$binary_paths" >&2
  exit 2
fi
if [[ -z $refs ]]; then
  git symbolic-ref -q --short HEAD >/dev/null || { printf 'Detached HEAD\n' >&2; exit 2; }
  refs=HEAD
  upstream=$(git rev-parse --symbolic-full-name '@{upstream}' 2>/dev/null || :)
  if [[ -n $upstream ]]; then baseline=$upstream
  else baseline=$(git merge-base HEAD main) || { printf 'Cannot resolve main merge-base\n' >&2; exit 2; }; fi
else
  [[ -n $remote ]] || { printf 'Explicit refs require remote\n' >&2; exit 2; }
  git remote get-url "$remote" >/dev/null 2>&1 || { printf 'Unknown remote\n' >&2; exit 2; }
  baseline=
fi
tmp=$(mktemp -d) || exit 2
trap 'rm -rf "$tmp"' EXIT
: > "$tmp/excludes"
if [[ -n $baseline ]]; then printf '^%s\n' "$baseline" >> "$tmp/excludes"
else
  if [[ -n $remote ]]; then
    git ls-remote --refs "$remote" > "$tmp/remote" || { printf 'Cannot inspect remote refs\n' >&2; exit 2; }
    while read -r oid _; do
      git cat-file -e "$oid^{object}" 2>/dev/null || { printf 'Remote object unavailable: %s\n' "$oid" >&2; exit 2; }
      printf '^%s\n' "$oid" >> "$tmp/excludes"
    done < "$tmp/remote"
  fi
fi
: > "$tmp/refs"
for ref in ${refs//,/ }; do
  oid=$(git rev-parse --verify "$ref" 2>/dev/null) || { printf 'Cannot resolve ref: %s\n' "$ref" >&2; exit 2; }
  printf '%s\n' "$oid" >> "$tmp/refs"
done
[[ -s $tmp/refs ]] || exit 2
printf 'Scanned ref OIDs:\n'; cat "$tmp/refs"
printf 'Exclusion baseline OIDs:\n'; sed 's/^\^//' "$tmp/excludes"
cat "$tmp/refs" "$tmp/excludes" | git rev-list --objects --no-object-names --stdin > "$tmp/objects" || exit 2
cat "$tmp/refs" >> "$tmp/objects"
sort -u "$tmp/objects" -o "$tmp/objects" || exit 2
while IFS= read -r oid; do
  type=$(git cat-file -t "$oid") || exit 2
  case "$type" in
    commit|tag)
      git cat-file "$type" "$oid" > "$tmp/object" || exit 2
      for field in author committer tagger; do
        line=$(grep -E "^[[:space:]]*${field} " "$tmp/object" || :)
        check_text "$oid:$field" "$line" || exit 2
      done
      message=$(sed '1,/^$/d' "$tmp/object")
      check_text "$oid:message" "$message" || exit 2
      ;;
    blob)
      # Inspect raw bytes as text for ASCII and encoded spellings.
      git cat-file blob "$oid" > "$tmp/blob" || exit 2
      count=$(grep -a -E -i -c "$pattern" "$tmp/blob"); rc=$?
      ((rc <= 1)) || exit 2
      if ((count)); then printf '%s:blob\n' "$oid"; found=1; fi
      ;;
  esac
done < "$tmp/objects"
exit "$found"
