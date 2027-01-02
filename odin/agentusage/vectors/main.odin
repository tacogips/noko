package main

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import au ".."
import agent "../../../vendor/miko/agent"

number :: proc(s: string) -> u64 {
 n, ok := strconv.parse_u64(s)
 if !ok { fmt.eprintln("invalid number:", s); os.exit(1) }
 return n
}

// Identify the containing ledger field, including padding following that field.
ledger_field :: proc(offset: uintptr) -> string {
 slots_end := offset_of(au.Ledger, slots) + size_of([au.MAX_SLOTS]au.Slot)
 if offset < slots_end {
  within := (offset - offset_of(au.Ledger, slots)) % size_of(au.Slot)
  if within >= offset_of(au.Slot, disposition) { return "slots.disposition" }
  if within >= offset_of(au.Slot, phase) { return "slots.phase" }
  if within >= offset_of(au.Slot, sequence) { return "slots.sequence" }
  if within >= offset_of(au.Slot, epoch) { return "slots.epoch" }
  if within >= offset_of(au.Slot, banked_known) { return "slots.banked_known" }
  if within >= offset_of(au.Slot, last) { return "slots.last" }
  if within >= offset_of(au.Slot, cur) { return "slots.cur" }
  if within >= offset_of(au.Slot, key) { return "slots.key" }
  return "slots.banked_sum"
 }
 if offset >= offset_of(au.Ledger, initialized) { return "initialized" }
 if offset >= offset_of(au.Ledger, run) { return "run" }
 return "slots.padding"
}

sample_value :: proc(s: au.Sample, i: int) -> (u64, bool) {
 values := [?]u64{s.input_tokens, s.output_tokens, s.cached_input_tokens, s.total_tokens, s.reasoning_output_tokens, s.cost_nano, s.context_used, s.context_window}
 bits := [?]agent.Usage_Field{.Input, .Output, .Cached_Input, .Total, .Reasoning_Output, .Cost_USD, .Context_Used, .Context_Window}
 return values[i], bits[i] in s.present
}

emit_optional :: proc(c, step, key: string, value: u64, present: bool) {
 if present { fmt.printf("%s\t%s\t%s\t%d\n", c, step, key, value) } else { fmt.printf("%s\t%s\t%s\tabsent\n", c, step, key) }
}

emit_sample :: proc(c, step, prefix: string, sample: au.Sample) {
 names := [?]string{"input", "output", "cachedInput", "total", "reasoningOutput", "costNano", "contextUsed", "contextWindow"}
 for name, i in names {
  v, present := sample_value(sample, i)
  emit_optional(c, step, fmt.tprintf("%s%s", prefix, name), v, present)
 }
}

main :: proc() {
 if len(os.args) != 2 { fmt.eprintln("expected inputs.tsv path"); os.exit(1) }
 data, err := os.read_entire_file(os.args[1], context.allocator)
 if err != nil { fmt.eprintln(err); os.exit(1) }
 defer delete(data)
 ledger: au.Ledger
 previous := ""
 for line in strings.split_lines(string(data), context.temp_allocator) {
  if line == "" || strings.has_prefix(line, "#") || strings.has_prefix(line, "case\t") { continue }
  x := strings.split(line, "\t", context.temp_allocator)
  if len(x) != 26 { fmt.eprintln("invalid TSV row"); os.exit(1) }
  if x[0] != previous { ledger = {}; previous = x[0] }
  k := au.Key{run=number(x[3]), generation=number(x[4]), route_id=number(x[5]), serial=u32(number(x[6])), step=u32(number(x[7])), wave=u32(number(x[8])), item=u32(number(x[9]))}
  switch x[10] { case "Claude_Code": k.provider = .Claude_Code; case "Codex": k.provider = .Codex }
  switch x[11] { case "Claude_Stream": k.transport = .Claude_Stream; case "Codex_App_Server": k.transport = .Codex_App_Server }
  u := agent.Usage{input_tokens=number(x[18]), output_tokens=number(x[19]), cached_input_tokens=number(x[20]), total_tokens=number(x[21]), reasoning_output_tokens=number(x[22]), context_used=number(x[23]), context_window=number(x[24]), cost_usd=transmute(f64)number(x[25])}
  mask := number(x[17])
  for i in 0..<8 { if mask & (u64(1) << uint(i)) != 0 { u.present += {agent.Usage_Field(i)} } }
  kind: au.Event_Kind
  switch x[14] { case "Patch": kind = .Patch; case "Replace": kind = .Replace; case "Reset": kind = .Reset }
  disposition: au.Disposition
  switch x[15] { case "Success": disposition = .Success; case "Failed": disposition = .Failed; case "Cancelled": disposition = .Cancelled; case "Timed_Out": disposition = .Timed_Out; case "Unknown": disposition = .Unknown }
  mode: au.Final_Mode
  switch x[16] { case "None": mode = .None; case "Patch": mode = .Patch; case "Replace": mode = .Replace; case "Discard": mode = .Discard }
  before: [size_of(au.Ledger)]byte
  copy(before[:], (cast([^]byte)&ledger)[:size_of(au.Ledger)])
  status: au.Status
  switch x[2] {
  case "init": status = au.init(&ledger, k.run)
  case "reserve": status = au.reserve(&ledger, k)
  case "observe": status = au.observe(&ledger, k, au.Event{sequence=u32(number(x[12])), epoch=u32(number(x[13])), kind=kind, usage=u})
  case "finish": status = au.finish(&ledger, k, au.Receipt{sequence=u32(number(x[12])), epoch=u32(number(x[13])), disposition=disposition, mode=mode, usage=u})
  case "read": _, status = au.read(&ledger, k.serial)
  case: fmt.eprintln("unknown operation:", x[2]); os.exit(1)
  }
  if status != .Applied {
   before_bytes := before[:]
   after_bytes := (cast([^]byte)&ledger)[:size_of(au.Ledger)]
   for i in 0..<len(before_bytes) {
    if before_bytes[i] != after_bytes[i] { fmt.eprintf("case %s operation %s (%s): refusal changed ledger field %s at byte %d\n", x[0], x[1], x[2], ledger_field(uintptr(i)), i); os.exit(1) }
   }
  }
  fmt.printf("%s\t%s\tstatus\t%v\n", x[0], x[1], status)
  for serial in 1..=au.MAX_SLOTS {
   snap, st := au.snapshot(&ledger, u32(serial))
   if st == .Applied && snap.phase != .Empty {
    row, read_status := au.read(&ledger, u32(serial))
    p := fmt.tprintf("slot.%d.", serial)
    fmt.printf("%s\t%s\t%sphase\t%v\n", x[0], x[1], p, snap.phase)
    key := snap.key
    key_names := [?]string{"run", "generation", "routeId", "serial", "step", "wave", "item"}
    key_values := [?]u64{key.run, key.generation, key.route_id, u64(key.serial), u64(key.step), u64(key.wave), u64(key.item)}
    for name, i in key_names { fmt.printf("%s\t%s\t%skey.%s\t%d\n", x[0], x[1], p, name, key_values[i]) }
    fmt.printf("%s\t%s\t%skey.provider\t%v\n", x[0], x[1], p, key.provider)
    fmt.printf("%s\t%s\t%skey.transport\t%v\n", x[0], x[1], p, key.transport)
    fmt.printf("%s\t%s\t%sread.status\t%v\n", x[0], x[1], p, read_status)
    if read_status == .Pending && row != (au.Row{}) { fmt.eprintln("pending read exposed a row"); os.exit(1) }
    if read_status == .Applied {
     rp := fmt.tprintf("%sread.", p)
     rk := row.key
     values := [?]u64{rk.run, rk.generation, rk.route_id, u64(rk.serial), u64(rk.step), u64(rk.wave), u64(rk.item)}
     for name, i in key_names { fmt.printf("%s\t%s\t%skey.%s\t%d\n", x[0], x[1], rp, name, values[i]) }
     fmt.printf("%s\t%s\t%skey.provider\t%v\n", x[0], x[1], rp, rk.provider)
     fmt.printf("%s\t%s\t%skey.transport\t%v\n", x[0], x[1], rp, rk.transport)
     fmt.printf("%s\t%s\t%sepoch\t%d\n", x[0], x[1], rp, row.epoch)
     fmt.printf("%s\t%s\t%sdisposition\t%v\n", x[0], x[1], rp, row.disposition)
     emit_optional(x[0], x[1], fmt.tprintf("%scontextUsed", rp), row.context_used, .Context_Used in row.gauge_present)
     emit_optional(x[0], x[1], fmt.tprintf("%scontextWindow", rp), row.context_window, .Context_Window in row.gauge_present)
    }
    last := snap.last
    fmt.printf("%s\t%s\t%slast.present\t%v\n", x[0], x[1], p, last.present)
    if last.present {
     typ := "Observe"
     if last.is_finish { typ = "Finish" }
     fmt.printf("%s\t%s\t%slast.type\t%s\n", x[0], x[1], p, typ)
     fmt.printf("%s\t%s\t%slast.seq\t%d\n", x[0], x[1], p, last.sequence)
     fmt.printf("%s\t%s\t%slast.epoch\t%d\n", x[0], x[1], p, last.epoch)
     if last.is_finish {
      fmt.printf("%s\t%s\t%slast.disposition\t%v\n", x[0], x[1], p, last.disposition)
      fmt.printf("%s\t%s\t%slast.mode\t%v\n", x[0], x[1], p, last.mode)
     } else { fmt.printf("%s\t%s\t%slast.kind\t%v\n", x[0], x[1], p, last.kind) }
     emit_sample(x[0], x[1], fmt.tprintf("%slast.sample.", p), last.sample)
    }
    fmt.printf("%s\t%s\t%sseq\t%d\n", x[0], x[1], p, snap.sequence)
    fmt.printf("%s\t%s\t%sepoch\t%d\n", x[0], x[1], p, snap.epoch)
    fmt.printf("%s\t%s\t%sdisposition\t%v\n", x[0], x[1], p, snap.disposition)
    field_names := [?]string{"input", "output", "cachedInput", "total", "reasoningOutput", "costNano"}
    for name, i in field_names {
     v, present := sample_value(snap.cur, i)
     sum := snap.banked_sum[i] + (u128(v) if present else 0)
     known := snap.banked_known[i] + (1 if present else 0)
     emit_optional(x[0], x[1], fmt.tprintf("%s%s.current", p, name), v, present)
     if read_status == .Applied {
      fmt.printf("%s\t%s\t%sread.%s.sum\t%d\n", x[0], x[1], p, name, row.sums[i])
      fmt.printf("%s\t%s\t%sread.%s.known\t%d\n", x[0], x[1], p, name, row.known[i])
     }
     fmt.printf("%s\t%s\t%s%s.bankedSum\t%d\n", x[0], x[1], p, name, snap.banked_sum[i])
     fmt.printf("%s\t%s\t%s%s.bankedKnown\t%d\n", x[0], x[1], p, name, snap.banked_known[i])
     fmt.printf("%s\t%s\t%s%s.sum\t%d\n", x[0], x[1], p, name, sum)
     fmt.printf("%s\t%s\t%s%s.known\t%d\n", x[0], x[1], p, name, known)
    }
    for i in 6..<8 {
     v, present := sample_value(snap.cur, i)
     name := "contextUsed" if i == 6 else "contextWindow"
     emit_optional(x[0], x[1], fmt.tprintf("%s%s", p, name), v, present)
    }
   }
  }
  names := [?]string{"all", "claude", "codex"}
  filters := [?]au.Filter{.All, .Claude_Code, .Codex}
  fields := [?]string{"input", "output", "cachedInput", "total", "reasoningOutput", "costNano"}
  for filter, i in filters {
   sum, st := au.summary(&ledger, filter)
   if st != .Applied { fmt.eprintln("summary failed:", st); os.exit(1) }
   fmt.printf("%s\t%s\tsummary.%s.pending\t%d\n", x[0], x[1], names[i], sum.pending)
   fmt.printf("%s\t%s\tsummary.%s.sealed\t%d\n", x[0], x[1], names[i], sum.sealed)
   dispositions := [?]au.Disposition{.Success, .Failed, .Cancelled, .Timed_Out, .Unknown}
   for d in dispositions { fmt.printf("%s\t%s\tsummary.%s.disposition.%v\t%d\n", x[0], x[1], names[i], d, sum.disp_counts[int(d)]) }
   for name, j in fields {
    f := sum.fields[j]
    prefix := fmt.tprintf("summary.%s.%s", names[i], name)
    fmt.printf("%s\t%s\t%s.sum\t%d\n", x[0], x[1], prefix, f.sum)
    fmt.printf("%s\t%s\t%s.known\t%d\n", x[0], x[1], prefix, f.known_intervals)
    fmt.printf("%s\t%s\t%s.intervals\t%d\n", x[0], x[1], prefix, f.total_intervals)
    fmt.printf("%s\t%s\t%s.fullRows\t%d\n", x[0], x[1], prefix, f.full_rows)
    fmt.printf("%s\t%s\t%s.class\t%v\n", x[0], x[1], prefix, au.classify_field(sum, au.Add_Field(j)))
   }
  }
 }
}
