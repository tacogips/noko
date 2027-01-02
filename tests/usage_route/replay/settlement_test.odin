package replay

import "core:testing"
import "core:mem"
import aicli "../../../odin/aicli"
import adapter "../../../odin/adapter"
import usage "../../../odin/agentusage"
import agent "../../../vendor/miko/agent"
import itf "../../../vendor/raven/quint-odin"

@(test)
settlement_presence_and_redelivery :: proc(t: ^testing.T) {
 cases := [2]bool{false, true}
 for present in cases {
  m := aicli.Machine{phase = .Ready}
  _, dispatched := aicli.machine_dispatch(&m, false, 100, 0)
  testing.expectf(t, dispatched && m.launches == 1, "dispatch mismatch: launches=%d", m.launches)
  ledger: usage.Ledger
  buffer: [514]u8
  outcome := adapter.Step_Outcome{turn_completed = true, stop = .Completed, evidence = adapter.ALL_EVIDENCE, result_text = "ok"}
  if present { outcome.usage = agent.Usage{present = {.Input}, input_tokens = 0} }
  line := aicli.settle(&m, &ledger, .Claude_Code, true, outcome, false, buffer[:])
  expected := "noko: claude usage serial=1 input=? output=? cached=? total=? reasoning=? window=? cost_usd=?\n"
  if present { expected = "noko: claude usage serial=1 input=0 output=? cached=? total=? reasoning=? window=? cost_usd=?\n" }
  testing.expect_value(t, line, expected)
  row, status := usage.read(&ledger, 1)
  testing.expect_value(t, status, usage.Status.Applied)
  known := row.known[int(usage.Add_Field.Input)]
  testing.expectf(t, known == u32(1 if present else 0), "outcome mismatch: input presence=%d, expected %d", known, u32(1 if present else 0))
  before := m
  testing.expect_value(t, aicli.settle(&m, &ledger, .Claude_Code, true, outcome, false, buffer[:]), "")
  testing.expect(t, m == before)
 }
}

@(test)
strict_itf_rejects_duplicate_keys :: proc(t: ^testing.T) {
 data: string = `{"states":[],"states":[]}`
 arena: mem.Dynamic_Arena
 mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
 defer mem.dynamic_arena_destroy(&arena)
 _, err := itf.json_parse(transmute([]byte) data, mem.dynamic_arena_allocator(&arena))
 testing.expect(t, err != nil)
}
