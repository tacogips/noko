package aicli

import "core:mem"
import policy "../agentpolicy"
import "../httpturns"

@(private)
PUBLIC_DECISION_HELP :: `Usage: noko ai decide-public --authorize-public-decision --request-stdin
  --provider P --grant-provider P --route R --grant-route R
  --model M --grant-model M --endpoint B --grant-endpoint B
  --workspace-id W --generation G --grant-sha256 H
  --credential-fd C --grant-credential-fd C
  [--deadline-ms N] [--revoke-fd F]

P          R                        Exact HTTPS base B
openrouter decisions or extractions https://openrouter.ai/api
typesafe   decisions                https://api.typesafe.ai/v1

Supply matching request and independent grant options. W and G are positive
integers. H is the lowercase SHA-256 of one UTF-8 JSON request on nonterminal
stdin (up to 65536 bytes, including any final newline).
C is an inherited private read pipe. Supply 1–4096 visible ASCII bytes
excluding colon, then close the writer. F is a separate inherited private
read pipe whose data or closure revokes the invocation. FDs are 3–65535.
The deadline defaults to 60000 ms and covers input, exchange and publication.
One POST is permitted. Exit 0 returns one validated JSON line. Discard stdout
on every other exit.
`

// The two ends of an anonymous pipe have different handles. Compare both
// ends to reject aliases of stdio and of the other operator pipe.
@(private)
Decision_Pipe :: struct { handle, peer: u64, read_only: bool }

@(private)
decision_pipes_overlap :: proc(a, b: Decision_Pipe) -> bool {
 return a.handle == b.handle || a.handle == b.peer || a.peer == b.handle
}

@(private)
decision_pipe_matches :: proc(live: ^Decision_Live, fd: i32, sealed: Decision_Pipe) -> bool {
 current, ok := live.host.decision_io.pipe_identity(fd)
 // A peer may disappear at EOF. The read end must retain its own identity.
 return ok && current.read_only && current.handle == sealed.handle
}

@(private)
public_decision_pipe :: proc(io: Decision_IO, fd: i32) -> (Decision_Pipe, bool) {
 pipe, ok := io.pipe_identity(fd)
 if !ok || pipe.handle == 0 || !pipe.read_only { return {}, false }
 for stdio in i32(0) ..= 2 {
  if standard, found := io.pipe_identity(stdio); found && decision_pipes_overlap(pipe, standard) {
   return {}, false
  }
 }
 return pipe, true
}

@(private)
execute_public_decision :: proc(options: Decision_Args, host: Host, a: mem.Allocator) -> int {
 io := host.decision_io
 if io.revoked == nil || io.close_fd == nil ||
    io.pipe_identity == nil || io.secure_pipe == nil || io.read_credential == nil || io.read_public_stdin == nil {
  return decision_diagnostic(host, 1, "noko: public decision controls unavailable\n")
 }
 credential, valid := public_decision_pipe(io, options.credential_fd)
 if !valid { return decision_diagnostic(host, 2, "noko: invalid decision credential descriptor\n") }
 revoke: Decision_Pipe
 if options.fd >= 0 {
  revoke, valid = public_decision_pipe(io, options.fd)
  if !valid || decision_pipes_overlap(credential, revoke) {
   return decision_diagnostic(host, 2, "noko: invalid revocation descriptor\n")
  }
 }
 host_copy := host
 live := Decision_Live{
  host = &host_copy, public = true, fd = options.fd, credential_fd = options.credential_fd,
  credential_pipe = credential, revoke_pipe = revoke,
 }
 armed := false
 code := run_public_decision(&live, options, &armed, a)
 // The reader and settlement may have already consumed their respective
 // descriptors. Every pre-dispatch exit also returns through these checks.
 credential_closed := close_decision_credential(&live)
 revoke_closed := decision_cleanup(&live)
 if live.deadline.budget_ms != 0 { _, _ = decision_poll(&live) }
 if armed { host.disarm(host.ctx) }
 if !credential_closed || !revoke_closed {
  _ = decision_diagnostic(host, 1, "noko: decision cleanup failed\n")
  if live.cause == .None { return 1 }
 }
 if live.cause != .None && code != 3 && code != 124 && code != 130 {
  return decision_stop_exit(host, live.cause)
 }
 return code
}

@(private)
run_public_decision :: proc(live: ^Decision_Live, options: Decision_Args, armed: ^bool, a: mem.Allocator) -> int {
 host := live.host^
 secure := host.decision_io.secure_pipe
 if !secure(live.credential_fd, true) || (live.fd >= 0 && !secure(live.fd, false)) {
  return decision_diagnostic(host, 1, "noko: securing decision descriptors failed\n")
 }
 if host.stdin_is_terminal(host.ctx) { return decision_diagnostic(host, 2, "noko: decision stdin is a terminal\n") }
 if !host.arm(host.ctx) { return decision_diagnostic(host, 1, "noko: decision controls unavailable\n") }
 armed^ = true
 authority := policy.Public_Decision_Authority{
  consent = true, credential_source_id = u64(options.credential_fd),
  generation = options.generation, reader_identity = live,
 }
 return run_bound_decision(options, live, authority, a)
}

@(private)
public_decision_clock :: proc(ctx: rawptr) -> u64 {
 live := (^Decision_Live)(ctx)
 _, _ = decision_poll(live)
 if live.cause == .Timeout { return live.deadline.start_ms + live.deadline.budget_ms }
 return live.deadline.last_ms
}

@(private)
public_decision_cancelled :: proc(ctx: rawptr) -> bool {
 live := (^Decision_Live)(ctx)
 _, _ = decision_poll(live)
 return live.cause == .Cancelled
}

@(private)
public_decision_revoked :: proc(ctx: rawptr) -> bool {
 live := (^Decision_Live)(ctx)
 _, _ = decision_poll(live)
 return live.cause == .Revoked
}

@(private)
close_decision_credential :: proc(live: ^Decision_Live) -> bool {
 fd := live.credential_fd
 if fd < 0 { return true }
 live.credential_fd = -1
 if !decision_pipe_matches(live, fd, live.credential_pipe) { return false }
 return live.host.decision_io.close_fd(fd)
}

@(private)
public_credential_stopped :: proc(ctx: rawptr) -> bool {
 live := (^Decision_Live)(ctx)
 _, ok := decision_poll(live)
 return !ok || !decision_pipe_matches(live, live.credential_fd, live.credential_pipe)
}

@(private)
read_public_decision_credential :: proc(ctx: rawptr, buf: []u8, ctl: httpturns.Public_Control) -> (int, httpturns.Decision_Credential_Status) {
 live := (^Decision_Live)(ctx)
 expiry := live.deadline.start_ms + live.deadline.budget_ms
 if live.credential_fd < 0 || ctl.deadline_ms != expiry ||
    len(buf) != httpturns.MAX_CREDENTIAL_BYTES + 1 || public_credential_stopped(ctx) {
  if len(buf) > 0 { _ = mem.zero_explicit(raw_data(buf), len(buf)) }
  return 0, .Denied
 }
 n, valid := live.host.decision_io.read_credential(
  live.credential_fd, buf, ctx, public_credential_stopped, public_decision_clock, expiry,
 )
 if !close_decision_credential(live) {
  live.credential_status = .Cleanup
 } else if !valid || n <= 0 || n > httpturns.MAX_CREDENTIAL_BYTES {
  live.credential_status = .Io
 } else if _, ok := decision_poll(live); ok {
  live.credential_status = .Ok
  return n, .Ok
 } else {
  live.credential_status = .Denied
 }
 _ = mem.zero_explicit(raw_data(buf), len(buf))
 return 0, live.credential_status
}
