#+build darwin
package main

// Test-only harness. It is compiled only with -define:NOKO_CATALOG_PROBE=true;
// production builds carry none of its bindings, storage or procedures.
// Odin forbids imports inside `when`, so they stay at file scope; the anchor
// keeps them used (and -vet clean) when the probe is disabled.
import "core:c"
import "core:fmt"
import local "../../flowplan/local"
import fr "../../flowrun"
import pdfcli "../../pdfcli"

@(private) catalog_probe_imports_anchor :: proc() {
 _ = size_of(c.int)
 _ = size_of(local.Slot)
 _ = size_of(fr.Ticket)
 _ = fmt.bprintf
 _ = pdfcli.write_all
}

when #config(NOKO_CATALOG_PROBE, false) {

 @(private) Probe_Pollfd :: struct {fd: c.int, events, revents: c.short}
 foreign import probe_libc "system:c"
 @(default_calling_convention="c")
 foreign probe_libc {
  @(link_name="poll") probe_poll :: proc(^Probe_Pollfd, c.uint, c.int) -> c.int ---
  @(link_name="read") probe_read :: proc(c.int, rawptr, uint) -> int ---
  @(link_name="write") probe_write :: proc(c.int, rawptr, uint) -> int ---
  @(link_name="clock_gettime_nsec_np") probe_clock :: proc(c.int) -> u64 ---
 }

 @(private) Catalog_Probe :: struct {
  granted: bool,
  signal_fd, release_fd: c.int,
  slots: [2]^local.Slot,
  tickets: [2]fr.Ticket,
  inputs: [2][fr.MAX_JOINED_BYTES]u8,
  lengths: [2]int,
  starts, joins: int,
  released, failed: bool,
 }

 @(private) catalog_probe_signal :: proc(p: ^Catalog_Probe, data: string) -> bool {
  if len(data) == 0 || probe_write(p.signal_fd, raw_data(data), uint(len(data))) != len(data) { p.failed = true; return false }
  return true
 }

 @(private) catalog_probe_record :: proc(p: ^Catalog_Probe, kind: string, index: int, input: []u8) -> bool {
  buf: [1024]u8
  prefix := fmt.bprintf(buf[:], "%s %d ", kind, index)
  n := len(prefix)
  digits := "0123456789abcdef"
  // Emit in bounded chunks so the frame stays off a huge stack buffer.
  for b in input {
   if n + 3 > len(buf) {
    if !catalog_probe_signal(p, string(buf[:n])) { return false }
    n = 0
   }
   buf[n] = digits[int(b >> 4)]; buf[n+1] = digits[int(b & 15)]; n += 2
  }
  buf[n] = '\n'
  return catalog_probe_signal(p, string(buf[:n+1]))
 }

 @(private) catalog_probe_start :: proc(ctx: rawptr, slot: ^local.Slot) -> bool {
  p := (^Catalog_Probe)(ctx)
  if !p.granted || p.failed || p.starts >= 2 || slot == nil || len(slot.effect.input) > fr.MAX_JOINED_BYTES {return false}
  i := p.starts
  p.slots[i] = slot
  p.tickets[i] = slot.effect.ticket
  p.lengths[i] = copy(p.inputs[i][:], transmute([]u8)slot.effect.input)
  p.starts += 1
  if !catalog_probe_record(p, "S", i, p.inputs[i][:p.lengths[i]]) { return false }
  if i == 0 && !catalog_probe_signal(p, "I\n") { return false }
  return true
 }

 @(private) catalog_probe_wait :: proc(ctx: rawptr, ms: u64) {
  p := (^Catalog_Probe)(ctx)
  if p.released {return}
  if p.starts < 2 && !p.failed {return}
  ready := false
  if !p.failed {
   fd := Probe_Pollfd{fd=p.release_fd, events=1}
   if probe_poll(&fd, 1, 10000) > 0 && fd.revents & 1 != 0 {
    b: u8
    ready = probe_read(p.release_fd, &b, 1) == 1 && b == 'R'
   }
  }
  p.failed = !ready
  p.released = true
  for i := p.starts-1; i >= 0; i -= 1 {
   if ready && !catalog_probe_record(p, "C", i, p.inputs[i][:p.lengths[i]]) { ready = false }
   if ready {local.complete(p.slots[i], .Ok, p.inputs[i][:p.lengths[i]])} else {local.complete(p.slots[i], .Failed, nil)}
  }
 }
 @(private) catalog_probe_join :: proc(ctx: rawptr, slot: ^local.Slot) {
  p := (^Catalog_Probe)(ctx)
  p.joins += 1
 }
 @(private) catalog_probe_now :: proc(ctx: rawptr) -> u64 {return probe_clock(4)/1_000_000}
 @(private) catalog_probe_driver :: proc(p: ^Catalog_Probe, test_grant: bool) -> local.Driver {
  p.granted = test_grant
  if !test_grant {return {}}
  return {ctx=p, start=catalog_probe_start, join=catalog_probe_join, wait=catalog_probe_wait, now_ms=catalog_probe_now}
 }

 catalog_probe_host_driver :: proc(ctx: rawptr, grant: ^fr.Grant) -> local.Driver {
  return catalog_probe_driver((^Catalog_Probe)(ctx), true)
 }
 catalog_probe_host_arm :: proc(ctx: rawptr) -> bool { return true }
 catalog_probe_host_disarm :: proc(ctx: rawptr) {}
 catalog_probe_host_write :: proc(ctx: rawptr, stream: fr.Stream, data: string) -> bool {
  if stream == .Out { return pdfcli.write_all(.Out, data) }
  return pdfcli.write_all(.Err, data)
 }

}
