package main

// ITF replay for odin/specialistcatalog/model.qnt. Inputs op, arg and flag drive
// the public production decisions catalog.publishable, sort_cards and
// decide_publish. Every observable is compared at init and after each step.
// SPECIALIST_MUTANT builds one targeted fault which the traces must reject.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import catalog "../../catalog"
import sc ".."

MUTANT :: #config(SPECIALIST_MUTANT, "")

NAMES := [3]string{"a", "a.b", "b"}

Head :: struct { live, owned, claimed: bool, rev: int }
Cards :: struct { count: int, ids, revs: [3]int }
Machine :: struct {
 heads: [3]Head,
 commit, staged_commit, destination, observed, writes: int,
 fenced, complete, present: bool,
 staged, published, output: Cards,
 status: string,
}

visible :: proc(m: ^Machine) -> Cards {
 cards: [3]sc.Card
 count := 0
 // Collected in reverse so that only the production order can put them right.
 for offset in 0..<3 {
  i := 2 - offset
  h := m.heads[i]
  claimed := h.claimed
  if MUTANT == "claim" { claimed = false }
  if !catalog.publishable(catalog.Head{live = h.live, user_owned = h.owned, claimed = claimed}) { continue }
  revision := h.rev
  if MUTANT == "revision" && revision > 1 { revision -= 1 }
  cards[count] = {workflow_id = NAMES[i]}
  cards[count].revision[0] = u8(revision)
  count += 1
 }
 sc.sort_cards(cards[:count])
 result := Cards{count = count}
 for card, position in cards[:count] {
  target := position
  if MUTANT == "order" { target = count - 1 - position }
  for name, i in NAMES {
   if name == card.workflow_id { result.ids[target] = i + 1 }
  }
  result.revs[target] = int(card.revision[0])
 }
 return result
}

apply_step :: proc(m: ^Machine, op: string, arg: int, flag: bool) -> bool {
 m.status = "ok"
 switch op {
 case "author":
  if arg < 1 || arg > 3 { return false }
  m.heads[arg-1] = {live = true, owned = true, rev = 1}
  m.commit += 1
 case "update", "delete":
  if arg < 1 || arg > 3 { return false }
  m.heads[arg-1].rev += 1
  if op == "delete" { m.heads[arg-1].live = false }
  m.commit += 1
 case "reserve":
  if arg < 1 || arg > 3 { return false }
  m.heads[arg-1].claimed = true
 case "list":
  m.output = visible(m)
  if MUTANT == "listwrite" { m.writes += 1 }
 case "acquire":
  if m.fenced {
   m.status = "busy"
  } else {
   m.fenced = true
   m.complete = false
   m.observed = m.destination
  }
 case "stage":
  m.staged = visible(m)
  m.staged_commit = m.commit
  m.complete = flag
 case "drift":
  m.destination += 1
 case "refuse":
  m.fenced, m.complete = false, false
  m.status = "refused"
 case "restart":
  m.fenced, m.complete = false, false
 case "replace":
  current := visible(m)
  complete := m.complete
  if MUTANT == "earlyreplace" { complete = true }
  decision := sc.decide_publish(sc.Publish_Facts{
   refresh = true,
   fence_held = m.fenced,
   staged_complete = complete,
   destination_same = m.observed == m.destination,
   root_same = true,
   authority_same = true,
   commit_same = m.staged_commit == m.commit,
   heads_same = m.staged == current,
  })
  switch decision {
  case .Busy:
   m.status = "busy"
  case .Refuse:
   m.status = "refused"
   m.fenced = false
  case .Stale:
   m.status = "stale"
   m.fenced, m.complete = false, false
  case .Replace:
   m.fenced, m.complete = false, false
   m.present = true
   m.published = m.staged
   m.output = m.staged
   m.destination += 1
   m.writes += 1
  }
 case:
  return false
 }
 return true
}

integer :: proc(v: json.Value) -> (out: int, ok: bool) {
 object := v.(json.Object) or_return
 text := object["#bigint"].(json.String) or_return
 return strconv.parse_int(string(text))
}

cards_of :: proc(v: json.Value) -> (out: Cards, ok: bool) {
 list := v.(json.Array) or_return
 if len(list) > 3 { return {}, false }
 out.count = len(list)
 for item, i in list {
  object := item.(json.Object) or_return
  out.ids[i] = integer(object["id"]) or_return
  out.revs[i] = integer(object["rev"]) or_return
 }
 return out, true
}

expected_of :: proc(state: json.Object) -> (m: Machine, ok: bool) {
 heads := state["heads"].(json.Object) or_return
 pairs := heads["#map"].(json.Array) or_return
 if len(pairs) != 3 { return {}, false }
 for pair in pairs {
  entry := pair.(json.Array) or_return
  if len(entry) != 2 { return {}, false }
  key := integer(entry[0]) or_return
  if key < 1 || key > 3 { return {}, false }
  head := entry[1].(json.Object) or_return
  m.heads[key-1] = {
   live = bool(head["live"].(json.Boolean) or_return),
   owned = bool(head["owned"].(json.Boolean) or_return),
   claimed = bool(head["claimed"].(json.Boolean) or_return),
   rev = integer(head["rev"]) or_return,
  }
 }
 m.commit = integer(state["commit"]) or_return
 m.staged_commit = integer(state["stagedCommit"]) or_return
 m.destination = integer(state["destination"]) or_return
 m.observed = integer(state["observed"]) or_return
 m.writes = integer(state["writes"]) or_return
 m.fenced = bool(state["fenced"].(json.Boolean) or_return)
 m.complete = bool(state["complete"].(json.Boolean) or_return)
 m.present = bool(state["present"].(json.Boolean) or_return)
 m.staged = cards_of(state["staged"]) or_return
 m.published = cards_of(state["published"]) or_return
 m.output = cards_of(state["output"]) or_return
 m.status = string(state["status"].(json.String) or_return)
 return m, true
}

// Returns the first differing observable or the empty string.
difference :: proc(actual, expected: Machine) -> string {
 if actual.status != expected.status { return "status" }
 if actual.output != expected.output { return "output" }
 if actual.published != expected.published { return "published" }
 if actual.staged != expected.staged { return "staged" }
 if actual.writes != expected.writes { return "writes" }
 if actual.present != expected.present { return "present" }
 if actual.fenced != expected.fenced { return "fenced" }
 if actual.complete != expected.complete { return "complete" }
 if actual.heads != expected.heads { return "heads" }
 if actual.commit != expected.commit || actual.staged_commit != expected.staged_commit { return "commit" }
 if actual.destination != expected.destination || actual.observed != expected.observed { return "destination" }
 return ""
}

fail :: proc(code: int, text: string) -> ! {
 fmt.println(text)
 os.exit(code)
}

main :: proc() {
 if len(os.args) != 2 { fail(2, "usage: replay TRACE") }
 data, read_error := os.read_entire_file(os.args[1], context.allocator)
 if read_error != nil { fail(2, "DECODE unreadable trace") }
 root, parse_error := json.parse(data)
 if parse_error != .None { fail(2, "DECODE bad JSON") }
 document, is_object := root.(json.Object)
 if !is_object { fail(2, "DECODE no object") }
 states, has_states := document["states"].(json.Array)
 if !has_states || len(states) == 0 { fail(2, "DECODE no states") }
 machine := Machine{status = "ok"}
 for row, index in states {
  object, row_ok := row.(json.Object)
  if !row_ok { fail(2, "DECODE row") }
  state, state_ok := object["s"].(json.Object)
  if !state_ok { fail(2, "DECODE state") }
  op, op_ok := state["op"].(json.String)
  arg, arg_ok := integer(state["arg"])
  flag, flag_ok := state["flag"].(json.Boolean)
  expected, expected_ok := expected_of(state)
  if !op_ok || !arg_ok || !flag_ok || !expected_ok { fail(2, "DECODE fields") }
  if index == 0 {
   if op != "init" { fail(2, "DECODE missing init") }
  } else if !apply_step(&machine, string(op), arg, bool(flag)) {
   fail(2, "DECODE unknown operation")
  }
  if field := difference(machine, expected); field != "" {
   fail(1, fmt.tprintf("STATE_MISMATCH step %d field %s", index, field))
  }
 }
 fmt.println("replay ok", len(states))
}
