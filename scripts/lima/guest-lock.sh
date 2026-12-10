#!/usr/bin/env bash
# Source this file and call lima_lock_acquire; the owning shell holds the lock.
lima_lock_acquire() {
  local home=$1 instance=$2 slice=$3 lock pid
  lock="$home/$instance.noko-lock"
  if ! mkdir "$lock" 2>/dev/null; then
    pid=$(cat "$lock/pid" 2>/dev/null || :)
    if [[ ! $pid =~ ^[0-9]+$ ]] || kill -0 "$pid" 2>/dev/null; then
      echo "Lima lock is held or incomplete: $lock" >&2; return 1
    fi
    # Serialize stale-lock recovery, then recheck the holder before removal.
    mkdir "$lock.reap" 2>/dev/null || { echo "Lima lock recovery guard exists: $lock.reap" >&2; return 1; }
    pid=$(cat "$lock/pid" 2>/dev/null || :)
    if [[ ! $pid =~ ^[0-9]+$ ]] || kill -0 "$pid" 2>/dev/null; then
      rmdir "$lock.reap"; return 1
    fi
    rm -rf "$lock"
    if ! mkdir "$lock"; then rmdir "$lock.reap"; return 1; fi
    rmdir "$lock.reap"
  fi
  printf '%s\n' "$$" > "$lock/pid"
  printf '%s\n' "$slice" > "$lock/slice"
  date -u '+%Y-%m-%dT%H:%M:%SZ' > "$lock/timestamp"
  LIMA_LOCK_DIR=$lock
  trap 'lima_lock_release' EXIT
}
lima_lock_release() {
  if [[ -n ${LIMA_LOCK_DIR:-} && -f $LIMA_LOCK_DIR/pid ]] && [[ $(cat "$LIMA_LOCK_DIR/pid") == "$$" ]]; then
    rm -rf "$LIMA_LOCK_DIR"
  fi
}
