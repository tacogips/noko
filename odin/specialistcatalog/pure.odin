// Package specialistcatalog projects the published heads of one local workflow
// catalog into specialist cards and publishes a verified snapshot of them.
package specialistcatalog

import "core:mem"
import "core:slice"
import "core:strings"
import catalog "../catalog"

SCOPE :: "user"
ORIGIN_PREFIX :: "db:"
MAX_REPLY_BYTES :: 16 * 1024 * 1024

Card :: struct {
 workflow_id: string,
 revision: [32]u8,
}

Identity :: struct { scope, origin_id, workflow_id: string }

// Bytewise lexicographic order of (scope, originId, workflowId).
compare_identity :: proc(a, b: Identity) -> int {
 order := strings.compare(a.scope, b.scope)
 if order == 0 { order = strings.compare(a.origin_id, b.origin_id) }
 if order == 0 { order = strings.compare(a.workflow_id, b.workflow_id) }
 return order
}

@(private)
card_less :: proc(a, b: Card) -> bool {
 // Scope and origin prefix are constant for local cards.
 return compare_identity({SCOPE, a.workflow_id, a.workflow_id}, {SCOPE, b.workflow_id, b.workflow_id}) < 0
}

sort_cards :: proc(cards: []Card) {
 slice.sort_by(cards, card_less)
}

Publish_Facts :: struct {
 refresh, fence_held, staged_complete: bool,
 destination_same, root_same, authority_same, commit_same, heads_same: bool,
}

Publish_Decision :: enum { Refuse, Busy, Stale, Replace }

decide_publish :: proc(f: Publish_Facts) -> Publish_Decision {
 if !f.refresh { return .Refuse }
 if !f.fence_held { return .Busy }
 if !f.staged_complete { return .Refuse }
 if !(f.destination_same && f.root_same && f.authority_same && f.commit_same && f.heads_same) { return .Stale }
 return .Replace
}

@(private) PART_OPEN :: `{"active":true,"card":{"domain":"","originId":"db:`
@(private) PART_SCOPE :: `","scope":"user","shortSummary":"","tags":[],"workflowId":"`
@(private) PART_REVISION :: `"},"revision":"sha256:`
@(private) PART_NAME :: `","source":"mutable","workflowName":"`
@(private) PART_CLOSE :: `"}`
@(private) REPLY_OPEN :: `{"cards":[`
@(private) REPLY_CLOSE :: "]}\n"

@(private)
put :: proc(out: []u8, at: ^int, text: string) {
 at^ += copy(out[at^:], text)
}

// One deterministic JSON line. Cards must be valid and strictly ascending, so a
// duplicate or unsorted input is refused. Text needs no escaping because a
// catalog ID holds only letters, digits, dot, underscore and dash. The catalog
// schema admits no summary, tags or domain, so those are always empty.
encode_reply :: proc(cards: []Card, a: mem.Allocator) -> ([]u8, Status) {
 size := len(REPLY_OPEN) + len(REPLY_CLOSE)
 for card, i in cards {
  if !catalog.valid_id(card.workflow_id) || (i > 0 && !card_less(cards[i-1], card)) { return nil, .Catalog_Refused }
  if i > 0 { size += 1 }
  size += len(PART_OPEN) + len(PART_SCOPE) + len(PART_REVISION) + len(PART_NAME) + len(PART_CLOSE) + 3*len(card.workflow_id) + 64
  if size > MAX_REPLY_BYTES { return nil, .Too_Large }
 }
 out, err := make([]u8, size, a)
 if err != nil { return nil, .Out_Of_Memory }
 digits := "0123456789abcdef"
 at := 0
 put(out, &at, REPLY_OPEN)
 for card, i in cards {
  if i > 0 { put(out, &at, ",") }
  put(out, &at, PART_OPEN); put(out, &at, card.workflow_id)
  put(out, &at, PART_SCOPE); put(out, &at, card.workflow_id)
  put(out, &at, PART_REVISION)
  for value in card.revision {
   out[at] = digits[int(value >> 4)]
   out[at+1] = digits[int(value & 15)]
   at += 2
  }
  put(out, &at, PART_NAME); put(out, &at, card.workflow_id)
  put(out, &at, PART_CLOSE)
 }
 put(out, &at, REPLY_CLOSE)
 return out, .Ok
}

// Why a path was not resolved. The zero value is a refusal, so that a result that
// was never set does not pass.
Path_Result :: enum u8 { Refused, Ok, Out_Of_Memory }

// Join path to an absolute base without touching the filesystem. Dot parts and
// repeated separators are dropped. Parent traversal and NUL are refused. The
// result is owned by a.
resolve_path :: proc(base, path: string, a: mem.Allocator) -> (string, bool) {
 resolved, result := resolve_path_checked(base, path, a)
 return resolved, result == .Ok
}

// resolve_path that tells a lack of memory from a refused path. The result is
// owned by a and empty unless Ok.
resolve_path_checked :: proc(base, path: string, a: mem.Allocator) -> (string, Path_Result) {
 if len(path) == 0 || len(base) == 0 || base[0] != '/' { return "", .Refused }
 joined := path
 if path[0] != '/' {
  text, failed := strings.concatenate({base, "/", path}, a)
  if failed != nil { return "", .Out_Of_Memory }
  joined = text
 }
 defer if path[0] != '/' { delete(joined, a) }
 out, err := make([]u8, len(joined) + 1, a)
 if err != nil { return "", .Out_Of_Memory }
 defer delete(out, a)
 used, start := 0, 0
 for i in 0..=len(joined) {
  if i < len(joined) && joined[i] != '/' {
   if joined[i] == 0 { return "", .Refused }
   continue
  }
  part := joined[start:i]
  start = i + 1
  if part == "" || part == "." { continue }
  if part == ".." { return "", .Refused }
  out[used] = '/'
  used += 1
  used += copy(out[used:], part)
 }
 if used == 0 { return "", .Refused }
 result, failed := strings.clone(string(out[:used]), a)
 if failed != nil { return "", .Out_Of_Memory }
 return result, .Ok
}
