#+test
#+build darwin
package aicli

import "core:c"
import "core:mem"
import "core:sys/posix"
import "../adapter"
import "core:testing"
import agent "../../vendor/miko/agent"

@(private = "file")
Publication_Script :: struct { now: u64, calls: int, bytes: [8]u8, count: int }
@(private = "file")
script_now :: proc(ctx: rawptr) -> u64 { return (^Publication_Script)(ctx).now }
@(private = "file")
script_write :: proc(ctx: rawptr, data: string) -> (int, c.int) {
 p := (^Publication_Script)(ctx)
 p.calls += 1
 copy(p.bytes[:2], data[:2])
 p.count = 2
 p.now = 1000
 return 2, 0
}
@(private = "file")
script_wait :: proc(ctx: rawptr, remaining: u64) -> bool { return false }

@(test)
test_publication_counts_write_returning_after_deadline :: proc(t: ^testing.T) {
 p: Publication_Script
 accepted, ok := publish_with_io(&p, "answer", script_now, script_write, script_wait)
 testing.expect_value(t, accepted, 2)
 testing.expect(t, !ok)
 testing.expect_value(t, p.calls, 1)
 testing.expect_value(t, string(p.bytes[:p.count]), "an")
}

@(private = "file")
Progress_Script :: struct { state: Progress_State, probe: ^Probe, calls: int }
@(private = "file")
short_progress_write :: proc(ctx: rawptr, data: string) -> int {
 s := (^Progress_Script)(ctx)
 s.calls += 1
 copy(s.probe.err[s.probe.err_n:], data[:8])
 s.probe.err_n += 8
 return 8
}
@(private = "file")
run_short_progress :: proc(ctx: rawptr) {
 p := (^Probe)(ctx)
 s := Progress_Script{probe = p}
 event := agent.Event{kind = .TextDelta}
 _ = progress_with_io(&s, event, short_progress_write)
 _ = progress_with_io(&s, event, short_progress_write)
 p.progress_calls = s.calls
}
@(private = "file")
partial_now :: proc(ctx: rawptr) -> u64 { return (^Probe)(ctx).now }
@(private = "file")
partial_write :: proc(ctx: rawptr, data: string) -> (int, c.int) {
 p := (^Probe)(ctx)
 p.publish_calls += 1
 copy(p.out[:], data[:2])
 p.out_n = 2
 p.now = 1000
 return 2, 0
}

@(private = "file")
fixture_order: [16]u8
@(private = "file")
fixture_order_n: int
@(private = "file")
fixture_progress_state: Progress_State
@(private = "file")
fixture_progress_write :: proc(ctx: rawptr, data: string) -> int {
 fixture_order[fixture_order_n] = 'p'; fixture_order_n += 1
 return short_progress_write(ctx, data)
}
@(private = "file")
fixture_progress :: proc(ctx: rawptr) {
 p := (^Probe)(ctx)
 s := Progress_Script{probe = p}
 event := agent.Event{kind = .TextDelta}
 _ = progress_with_io(&s, event, fixture_progress_write)
 _ = progress_with_io(&s, event, fixture_progress_write)
 fixture_progress_state = s.state
 p.progress_calls = s.calls
}
@(private = "file")
fixture_publish :: proc(ctx: rawptr, data: string) -> (int, bool) {
 fixture_order[fixture_order_n] = 'o'; fixture_order_n += 1
 return partial_publish(ctx, data)
}
@(private = "file")
fixture_partial :: proc(ctx: rawptr) -> bool { return host_partial_progress(&fixture_progress_state) }
@(private = "file")
fixture_write :: proc(ctx: rawptr, stream: Stream, data: string) -> bool {
 p := (^Probe)(ctx)
 if stream == .Err {
  fixture_order[fixture_order_n] = 'u' if p.err_writes == 0 else 's'
  fixture_order_n += 1
  p.err_writes += 1
  copy(p.err[p.err_n:], data)
  p.err_n += len(data)
  return true
 }
 copy(p.out[p.out_n:], data)
 p.out_n += len(data)
 return true
}

@(test)
test_codex_usage_after_short_progress :: proc(t: ^testing.T) {
 args := []string{"ai", "run", "--usage", "--authorize-launch", "--codex", "/c", "--workdir", "/w", "--home", "/w/h", "--model", "gpt-test-1", "--trusted-profile", "--", "p"}
 p := new_probe()
 p.outcome.usage = agent.Usage{present = {.Input}, input_tokens = 7}
 p.progress = fixture_progress
 fixture_order_n = 0
 fixture_progress_state = {}
 host := host_of(&p)
 host.write = fixture_write
 host.partial_progress = fixture_partial
 host.publish = fixture_publish
 code := execute(args, host, context.allocator)
 testing.expect_value(t, code, 1)
 testing.expect_value(t, out_of(&p), "an")
 testing.expect_value(t, p.progress_calls, 1)
 testing.expect_value(t, p.publish_calls, 1)
 testing.expect_value(t, p.err_writes, 2)
 testing.expect_value(t, string(fixture_order[:fixture_order_n]), "puos")
 testing.expect_value(t, err_of(&p), "noko cod\nnoko: codex usage serial=1 input=7 output=? cached=? total=? reasoning=? window=? cost_usd=?\n\nnoko codex status stop=Output_Failed turn=none publication=partial reason=None kind=None code=0 unknown_outcome=false cleanup=Unnecessary cleanup_kind=None cleanup_code=0 cleanup_failed=false\n")
}
@(private = "file")
partial_publish :: proc(ctx: rawptr, data: string) -> (int, bool) {
 return publish_with_io(ctx, data, partial_now, partial_write, script_wait)
}
@(test)
test_codex_partial_publication_and_short_progress_status :: proc(t: ^testing.T) {
 args := []string{"ai", "run", "--authorize-launch", "--codex", "/c", "--workdir", "/w", "--home", "/w/h", "--model", "gpt-test-1", "--trusted-profile", "--", "p"}
 p := new_probe()
 p.progress = run_short_progress
 host := host_of(&p)
 host.publish = partial_publish
 code := execute(args, host, context.allocator)
 testing.expect_value(t, code, 1)
 testing.expect_value(t, out_of(&p), "an")
 testing.expect_value(t, p.publish_calls, 1)
 testing.expect_value(t, p.progress_calls, 1)
 testing.expect_value(t, p.err_writes, 1)
 status := err_of(&p)
 testing.expect(t, contains(status, "noko cod\nnoko codex status "))
 testing.expect(t, contains(status, "publication=partial"))
 testing.expect(t, len(status) > 0 && status[len(status)-1] == '\n')
}

// The command's absolute cutoff must survive the handoff into the real adapter.
// Time advances after dispatch but before the adapter can open the driver.
@(private)
handoff_opens: u32

@(private)
deadline_handoff_run :: proc(ctx: rawptr, step: adapter.Step, auth: ^adapter.Authorization, launch: adapter.Launch, limits: adapter.Limits, cancel: agent.Cancel, a: mem.Allocator) -> adapter.Step_Outcome {
 p := (^Probe)(ctx)
 p.runs += 1
 p.now = 1010 // Independent of the cutoff supplied by the command.
 out := adapter.run_codex_step(step, auth, launch, limits, {}, cancel, a)
 handoff_opens = out.counts.opens
 return out
}

@(test)
test_codex_command_preserves_deadline_at_inner_open :: proc(t: ^testing.T) {
 p := new_probe()
 p.now = 1000
 handoff_opens = 999
 host := host_of(&p)
 host.run = deadline_handoff_run
 args := []string{"ai", "run", "--authorize-launch", "--codex", "/nonexistent-noko-test", "--workdir", "/w", "--home", "/w/h", "--model", "gpt-test-1", "--trusted-profile", "--deadline-ms", "10", "--", "p"}
 testing.expect_value(t, execute(args, host, context.allocator), 124)
 testing.expect_value(t, p.runs, 1)
 testing.expect_value(t, handoff_opens, u32(0))
 testing.expect_value(t, out_of(&p), "")
}

// Script only poll: the actual read and flag management remain the production path.
foreign import test_libc "system:c"
foreign test_libc {
 @(link_name = "pipe") test_pipe :: proc "c" (fds: ^[2]c.int) -> c.int ---
 @(link_name = "socketpair") test_socketpair :: proc "c" (domain, kind, protocol: c.int, fds: ^[2]c.int) -> c.int ---
 @(link_name = "close") test_close :: proc "c" (fd: c.int) -> c.int ---
}

@(private)
stale_fd: c.int
@(private)
stale_nonblock: bool
@(private)
stale_polls: int
@(private)
stale_test: ^testing.T

@(private)
stale_poll :: proc "c" (pfd: ^Pollfd, count: c.uint, timeout: c.int) -> c.int {
 stale_polls += 1
 stale_nonblock = posix.fcntl(posix.FD(pfd.fd), .GETFL) & O_NONBLOCK != 0
 return 1
}

@(private)
stale_production_read :: proc(ctx: rawptr, buf: []u8, deadline: u64) -> (int, Read_Status) {
 p := (^Probe)(ctx)
 p.reads += 1
 n, status := read_stdin_with_poll(nil, stale_fd, buf, host_now_ms(nil) + 1000, stale_poll)
 testing.expect_value(stale_test, n, 0)
 testing.expect_value(stale_test, status, Read_Status.Again)
 p.now = deadline
 return n, status
}

@(test)
test_stale_readiness_uses_production_reader :: proc(t: ^testing.T) {
 for socket in ([2]bool{false, true}) {
  fds: [2]c.int
  rc: c.int
  if socket { rc = test_socketpair(1, 1, 0, &fds) } else { rc = test_pipe(&fds) }
  if !testing.expect_value(t, rc, c.int(0)) { continue }
  stale_fd = fds[0]
  original := posix.fcntl(posix.FD(stale_fd), .GETFL)
  testing.expect(t, original >= 0 && original & O_NONBLOCK == 0)
  stale_nonblock = false
  stale_polls = 0
  stale_test = t
  p := new_probe()
  p.now = 1000
  host := host_of(&p)
  host.read_stdin = stale_production_read
  args := []string{"ai", "run", "--authorize-launch", "--codex", "/c", "--workdir", "/w", "--home", "/w/h", "--model", "gpt-test-1", "--trusted-profile", "--deadline-ms", "10", "--prompt-stdin"}
  testing.expect_value(t, execute(args, host, context.allocator), 124)
  testing.expect_value(t, stale_polls, 1)
  testing.expect(t, stale_nonblock)
  testing.expect_value(t, posix.fcntl(posix.FD(stale_fd), .GETFL), original)
  testing.expect_value(t, out_of(&p), "")
  testing.expect_value(t, p.runs, 0)
  _ = test_close(fds[0])
  _ = test_close(fds[1])
 }
}

@(private = "file")
fixture_publish_complete :: proc(ctx: rawptr, data: string) -> (int, bool) {
 p := (^Probe)(ctx)
 p.log[p.log_n] = 'o'; p.log_n += 1
 copy(p.out[p.out_n:], data)
 p.out_n += len(data)
 return len(data), true
}

@(private = "file")
status_order_write :: proc(ctx: rawptr, stream: Stream, data: string) -> bool {
 p := (^Probe)(ctx)
 if stream == .Err {
  p.log[p.log_n] = 'e'; p.log_n += 1
  copy(p.err[p.err_n:], data); p.err_n += len(data)
 }
 return true
}

@(test)
test_codex_success_status_and_usage_order :: proc(t: ^testing.T) {
 cases := [2]bool{false, true}
 for usage in cases {
  args := []string{"ai", "run", "--authorize-launch", "--codex", "/c", "--workdir", "/w", "--home", "/w/h", "--model", "gpt-test-1", "--trusted-profile", "--", "p"}
  usage_args := []string{"ai", "run", "--usage", "--authorize-launch", "--codex", "/c", "--workdir", "/w", "--home", "/w/h", "--model", "gpt-test-1", "--trusted-profile", "--", "p"}
  if usage { args = usage_args }
  p := new_probe()
  p.outcome.usage = agent.Usage{present = {.Input}, input_tokens = 7}
  host := host_of(&p)
  host.write = status_order_write
  host.publish = fixture_publish_complete
  code := execute(args, host, context.allocator)
  testing.expect_value(t, code, 0)
  status :: "\nnoko codex status stop=Completed turn=none publication=complete reason=None kind=None code=0 unknown_outcome=false cleanup=Unnecessary cleanup_kind=None cleanup_code=0 cleanup_failed=false\n"
  if usage {
   testing.expect_value(t, string(p.log[p.log_n-4:p.log_n-1]), "eoe")
   testing.expect_value(t, err_of(&p), "noko: codex usage serial=1 input=7 output=? cached=? total=? reasoning=? window=? cost_usd=?\n" + status)
  } else {
   testing.expect_value(t, string(p.log[p.log_n-3:p.log_n-1]), "oe")
   testing.expect_value(t, err_of(&p), status)
  }
 }
}
