package main

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import aicli "../../../odin/aicli"
import adapter "../../../odin/adapter"
import usage "../../../odin/agentusage"

Input :: struct {
 cancelled, commit, formatted, opted, partial: bool,
 presence, route: string,
 stderr_ok: bool `json:"stderrOk"`,
 stdout: string,
 value: i64,
 verified: bool,
}
Action :: struct { op: string, input: Input }
Expected :: struct {
 effects: []string,
 exit, launches: i64,
 phase, presence: string,
 row: bool,
 seals: i64,
 stop: string,
 value: i64,
}
Case :: struct { source: string, inputs: []Action, expected: []Expected }
Document :: struct { seed: string, directed, seeded: []Case }

// Observed values are retained for the comparison stage of replay.
Observed :: struct {
 machine: aicli.Machine,
 row: bool,
 presence: string,
 value: u128,
 seals: int,
}

Sink :: struct {
 effects: [8]string,
 count: int,
 partial, stderr_ok: bool,
 stdout: string,
 valid: bool,
 route: adapter.Route,
 presence: string,
 value: i64,
}
record :: proc(s: ^Sink, effect: string) {
 if s.count >= len(s.effects) { s.valid = false; return }
 s.effects[s.count] = effect
 s.count += 1
}
partial_progress :: proc(ctx: rawptr) -> bool { return (^Sink)(ctx).partial }
write_sink :: proc(ctx: rawptr, stream: aicli.Stream, data: string) -> bool {
 s := (^Sink)(ctx)
 if stream == .Err {
  prefix := "\n" if s.partial else ""
  carrier := "codex" if s.route == .Codex else "claude"
  input := fmt.tprintf("%d", s.value) if s.presence == "present" else "?"
  expected := fmt.tprintf("%snoko: %s usage serial=1 input=%s output=? cached=? total=? reasoning=? window=? cost_usd=?\n", prefix, carrier, input)
  if data != expected { s.valid = false }
  if s.partial { record(s, "usage-prefix") }
  record(s, "usage")
  return s.stderr_ok
 }
 if data == "ok" { record(s, "answer") } else if data != "\n" { s.valid = false }
 return s.stdout == "full"
}
publish_sink :: proc(ctx: rawptr, data: string) -> (int, bool) {
 s := (^Sink)(ctx)
 if data != "ok" { s.valid = false }
 record(s, "answer")
 if s.stdout == "full" { return len(data), true }
 if s.stdout == "partial" { return 1, false }
 return 0, false
}

replay_case :: proc(c: Case) -> bool {
 m := aicli.machine_init()
 ledger: usage.Ledger
 buffer: [514]u8
 observed: Observed
 sink := Sink{valid = true}
 host := aicli.Host{ctx = &sink, write = write_sink, publish = publish_sink, partial_progress = partial_progress}
 route := adapter.Route.Claude_Code
 outcome: adapter.Step_Outcome
 for action, step in c.inputs {
  i := action.input
  switch action.op {
  case "init":
   if !aicli.machine_decide(&m, aicli.Decision{kind = .Run, request = aicli.Request{consent = .Granted, source = .Literal}}) { return false }
  case "dispatch":
   _, go := aicli.machine_dispatch(&m, false, 100, 0)
   if !go || m.launches == 0 { return false }
  case "redeliver":
   line := aicli.settle(&m, &ledger, route, i.opted, outcome, i.cancelled, buffer[:])
   aicli.usage_report(host, &m, line, buffer[:])
   if m.phase == .Done { _ = aicli.answer_report(host, &m, route, outcome) }
  case "outcome":
   route = .Claude_Code
   if i.route == "codex" { route = .Codex }
   outcome = adapter.Step_Outcome{turn_completed = i.verified, stop = .Completed, evidence = adapter.ALL_EVIDENCE, result_text = "ok"}
   if i.presence == "present" {
    if i.value < 0 { return false }
    outcome.usage.present += {.Input}
    outcome.usage.input_tokens = u64(i.value)
   }
   if !i.commit { outcome.usage.present += {.Cost_USD}; outcome.usage.cost_usd = -1 }
   buf := buffer[:]
   if i.opted && !i.formatted { buf = buffer[:0] }
   sink.partial, sink.stderr_ok, sink.route, sink.presence, sink.value = i.partial, i.stderr_ok, route, i.presence, i.value
   line := aicli.settle(&m, &ledger, route, i.opted, outcome, i.cancelled, buf)
   aicli.usage_report(host, &m, line, buffer[:])
   if m.phase == .Report && m.stop != .Completed { _ = aicli.answer_report(host, &m, route, outcome) }
  case "write":
   sink.stdout = i.stdout
   _ = aicli.answer_report(host, &m, route, outcome)
  case:
   return false
  }
  observed.machine = m
  observed.presence = "unknown"
  row, status := usage.read(&ledger, 1)
  observed.row = status == .Applied
  observed.seals = 0
  observed.value = 0
  if observed.row {
   observed.seals = 1
   if row.known[int(usage.Add_Field.Input)] > 0 {
    observed.presence = "present"
    observed.value = row.sums[int(usage.Add_Field.Input)]
   }
  }
  e := c.expected[step]
  phase := "ready"
  #partial switch m.phase { case .Running: phase = "running"; case .Report: phase = "report"; case .Done: phase = "done"; case: }
  stop := "none"
  #partial switch m.stop { case .Completed: stop = "completed"; case .Cancelled: stop = "cancelled"; case .Unverified: stop = "unverified"; case .Output_Failed: stop = "output_failed"; case: }
  exit := 0
  if m.phase == .Done { exit, _ = aicli.machine_exit(&m) } else if m.phase == .Report && m.stop != .Completed { exit = 1 }
  if !sink.valid { fmt.eprintf("step %d output mismatch\n", step); return false }
  if phase != e.phase { fmt.eprintf("step %d phase mismatch: got %s expected %s\n", step, phase, e.phase); return false }
  if stop != e.stop { fmt.eprintf("step %d stop mismatch: got %s expected %s\n", step, stop, e.stop); return false }
  if i64(m.launches) != e.launches { fmt.eprintf("step %d launches mismatch: got %d expected %d\n", step, m.launches, e.launches); return false }
  if observed.row != e.row { fmt.eprintf("step %d row mismatch: got %v expected %v\n", step, observed.row, e.row); return false }
  if observed.presence != e.presence { fmt.eprintf("step %d %s mismatch: got %s expected %s\n", step, "presence", observed.presence, e.presence); return false }
  if e.value < 0 || observed.value != u128(e.value) { fmt.eprintf("step %d value mismatch: got %v expected %d\n", step, observed.value, e.value); return false }
  if i64(observed.seals) != e.seals { fmt.eprintf("step %d seals mismatch: got %d expected %d\n", step, observed.seals, e.seals); return false }
  if i64(exit) != e.exit { fmt.eprintf("step %d exit mismatch: got %d expected %d\n", step, exit, e.exit); return false }
  if sink.count != len(e.effects) { fmt.eprintf("step %d %s mismatch: got %v expected %v\n", step, "effects", sink.effects[:sink.count], e.effects); return false }
  for effect, j in e.effects { if sink.effects[j] != effect { fmt.eprintf("step %d %s mismatch: got %v expected %v\n", step, "effects", sink.effects[:sink.count], e.effects); return false } }
 }
 return true
}

run :: proc() -> bool {
 if len(os.args) != 2 { fmt.eprintln("usage: replay_runner replay.json"); return false }
 arena: mem.Dynamic_Arena
 mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
 defer mem.dynamic_arena_destroy(&arena)
 allocator := mem.dynamic_arena_allocator(&arena)
 f, open_err := os.open(os.args[1])
 if open_err != nil { fmt.eprintln("cannot open replay"); return false }
 defer os.close(f)
 // One extra byte detects oversized input without an unbounded file read.
 buffer := make([]byte, 16*1024*1024+1, allocator)
 used := 0
 for used < len(buffer) {
  n, err := os.read(f, buffer[used:])
  used += n
  if err != nil || n == 0 { break }
 }
 if used == len(buffer) { fmt.eprintln("replay too large"); return false }
 doc: Document
 err := json.unmarshal(buffer[:used], &doc, allocator=allocator, flags={.Disallow_Unknown_Fields, .Disallow_Integer_Wrap})
 if err != nil { fmt.eprintln("invalid replay JSON"); return false }
 if len(doc.directed) == 0 || len(doc.seeded) == 0 || doc.seed == "" { fmt.eprintln("missing replay cases"); return false }
 groups := [2][]Case{doc.directed, doc.seeded}
 for group in groups {
  for c in group {
   if c.source == "" || len(c.inputs) == 0 || len(c.inputs) != len(c.expected) || c.inputs[0].op != "init" {
    fmt.eprintln("invalid replay case or missing init"); return false
   }
   if !replay_case(c) { fmt.eprintln("invalid replay action"); return false }
  }
 }
 return true
}
main :: proc() { if !run() { os.exit(1) } }
