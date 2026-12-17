package agentquota

import "core:mem"
import "core:os"
import process "../../vendor/miko/process"

@(private)
Process_Scratch :: struct {
 bytes: [65537]u8,
 home: [1030]u8,
}
@(private)
Launch_Context :: struct { reader: ^Reader, index: int, ticket: Ticket, stop: Code }
@(private)
process_cancelled :: proc(ctx: rawptr) -> bool {
 c := (^Launch_Context)(ctx)
 c.stop = checkpoint(c.reader, c.index, c.ticket)
 return c.stop != .In_Progress
}
@(private)
route_name :: proc(route: Route) -> cstring {
 #partial switch route {
 case .Claude: return "claude"
 case .Codex: return "codex"
 case .Gemini: return "gemini"
 case .Antigravity: return "antigravity"
 case .Muse: return "muse"
 case .Kiro: return "kiro"
 }
 return nil
}
@(private)
source_name :: proc(source: Source) -> cstring {
 #partial switch source {
 case .OAuth: return "oauth"
 case .Wham: return "wham"
 case .Session: return "session"
 case .Status: return "status"
 case .Allowance: return "allowance"
 case .Text: return "text"
 }
 return nil
}

@(private)
process_exit_code :: proc(code: i64) -> Code {
 switch code {
 case 10: return .Missing_Auth
 case 11: return .Unauthorized
 case 12: return .Rate_Limited
 case 13: return .Unsupported
 }
 return .Temporary
}

// The physical child and its output remain owned by this invocation until
// shutdown has reaped or reported loss, even after selection is superseded.
@(private)
acquire_process :: proc(r: ^Reader, index: int, ticket: Ticket) -> Outcome {
 // Selection may change after acquire's entry check. Recheck immediately
 // before acquiring process scratch, then again at the launch boundary.
 stop := checkpoint(r, index, ticket)
 if stop != .In_Progress { return Outcome{code = stop} }
 scratch, err := new(Process_Scratch)
 if err != nil { return Outcome{code = .Out_Of_Memory} }
 defer {
  mem.zero_explicit(scratch, size_of(Process_Scratch))
  free(scratch)
 }
 slot := &r.slots[index]
 copy(scratch.home[:], "HOME=")
 copy(scratch.home[5:], slot.grant.home.bytes[:slot.grant.home.len])
 argv := [5]cstring{cstring(raw_data(slot.grant.executable.bytes[:])), "quota-read", route_name(ticket.key.route), source_name(ticket.key.source), nil}
 env := [3]cstring{cstring(raw_data(scratch.home[:])), "PATH=/usr/bin:/bin", nil}
 spec := process.Launch_Spec{exe = argv[0], argv = raw_data(argv[:]), envp = raw_data(env[:]), cwd = cstring(raw_data(slot.grant.cwd.bytes[:]))}
 child: process.Child
 process.child_init(&child)
 ctx := Launch_Context{reader = r, index = index, ticket = ticket, stop = .In_Progress}
 if process_cancelled(&ctx) { return Outcome{code = ctx.stop} }
 launched := process.launch(&child, spec, process_cancelled, &ctx)
 if launched.stage != .None {
  if launched.stage == .Cancelled { return Outcome{code = ctx.stop} }
  // Darwin reports ENOENT for both the executable and the chdir action.
  // Inspect only after the final admission callback and failed spawn; an
  // absent working directory is a temporary host failure, not a missing
  // provider executable. Filesystem changes can still race this diagnosis.
  if launched.stage == .Spawn && launched.err == process.ENOENT {
   cwd := string(slot.grant.cwd.bytes[:slot.grant.cwd.len])
   exe := string(slot.grant.executable.bytes[:slot.grant.executable.len])
   if os.exists(cwd) && !os.exists(exe) { return Outcome{code = .Unavailable} }
  }
  return Outcome{code = .Temporary}
 }
 process.close_stdin(&child)
 count := 0
 eof := false
 known := process.Exit_State.Running
 failure := Code.In_Progress
 for {
  failure = checkpoint(r, index, ticket)
  if failure != .In_Progress { break }
  info := process.inspect_exit(&child)
  known = info.state
  if known == .Lost { failure = .Temporary; break }
  if eof && known == .Exited {
   // The complete output and exit status are now known. Latch a failed
   // exit before shutdown so cancellation during cleanup cannot replace it.
   if !info.clean { failure = process_exit_code(info.code) }
   break
  }
  if !eof {
   n, status, _ := process.read_some(&child, scratch.bytes[count:min(count + 4096, len(scratch.bytes))])
   #partial switch status {
   case .Progress:
    count += n
    if count > 65536 { failure = .Oversize; break }
    continue
   case .Eof:
    eof = true
    process.close_stdout(&child)
    // Resample the child immediately: it may have exited since the
    // inspection above, and sleeping here can consume a short budget.
    continue
   case .Failed, .Broken_Pipe: failure = .Temporary
   }
   if failure != .In_Progress { break }
  }
  wait_ms := remaining_wait(r, index, ticket)
  if wait_ms == 0 { continue }
  ready := process.wait_ready(&child, false, !eof, wait_ms)
  if ready.failed { failure = .Temporary; break }
 }
 if failure != .In_Progress && failure != .Superseded { latch_failure(r, index, ticket, failure) }
 received: u64
 result := Outcome{}
 if failure == .In_Progress {
  received, failure = receipt_checkpoint(r, index, ticket)
  if failure == .In_Progress {
   // Decode immediately after the pre-decode sample, while the child is
   // still owned. Latch document failures before potentially slow cleanup.
   result = decode_at(r, index, ticket, scratch.bytes[:count], {}, received)
   if result.code != .Ok { latch_failure(r, index, ticket, result.code) }
  }
 }
 cleaned := process.shutdown(&child, known, process.Policy{grace_ms = 100, reap_ms = 1000}, {})
 cleanup := Cleanup{lost = cleaned.lost, overrun = cleaned.overrun, reap_failed = cleaned.reap_failed}
 if failure != .In_Progress { return Outcome{code = failure, cleanup = cleanup} }
 // A clean exit was already observed before shutdown. Preserve the decoded
 // candidate so settlement can distinguish cleanup uncertainty from a
 // transport or document failure, even when waitpid could not consume it.
 if !cleaned.reaped && !cleanup.lost && !cleanup.reap_failed { cleanup.reap_failed = true }
 if cleaned.reaped && !cleaned.clean {
  return Outcome{code = process_exit_code(cleaned.code), cleanup = cleanup}
 }
 result.cleanup = cleanup
 return result
}

#assert(size_of(Process_Scratch) <= 262144)
