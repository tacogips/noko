#+build darwin
package main

// Opt-in catalog mode of `noko workflow serve`:
//
//   noko workflow serve --catalog [--once] [--read] [--source] [--author] [--delete] [--allow-dependency ID ...]
//
// The independent --activate and --deactivate grants are accepted as well.
//
// The mode is selected only by the literal --catalog flag. Any argv that
// contains --catalog is parsed here and never falls back to the legacy serve
// route. The project is the explicit local one selected by the host
// environment (NOKO_CATALOG_CONFIG/STORE or their descriptors), never a path in
// a request. Order: signals and the absolute 60 second deadline, the stdin
// token, then the trusted root, then the listener. The token is the only
// identification and is compared in constant time. Grants come from the flags
// of the local operator and default to none. One transport call at a time,
// at most 64 attempts (one with --once). Every exit closes the listener and the
// root and clears the token.

import "base:intrinsics"
import "core:c"
import "core:mem"
import "core:net"
import "core:time"
import "core:sys/posix"
import catalog "../../catalog"
import flowapi "../../flowapi"
import ph "../../planhost"
import pdfcli "../../pdfcli"
import "../../../vendor/odin-graphql/graphql/transport"

@(private) SERVE_POLLIN :: c.short(1)

foreign import catalog_libc "system:c"

CATALOG_SERVE_TOKEN_BYTES :: 64
CATALOG_SERVE_RUN_NS :: i64(60) * 1_000_000_000
CATALOG_SERVE_POLL_MS :: 100
CATALOG_SERVE_MAX_ATTEMPTS :: 64

CATALOG_SERVE_USAGE :: "usage: noko workflow serve --catalog [--once] [--read] [--source] [--author] [--delete] [--allow-dependency ID ...]\n"
CATALOG_SERVE_HELP :: `usage: noko workflow serve --catalog [--once] [--read] [--source] [--author] [--delete] [--allow-dependency ID ...]
Serve the explicit local catalog on 127.0.0.1 over GraphQL. Grants default to
none: at least one of --read, --source, --author, --delete, --activate or
--deactivate is required, and --source needs --read. --activate exposes only
mutation activateWorkflow and --deactivate only deactivateWorkflow. Neither
implies the other or any other right. Both take input
SetWorkflowActivationInput with target (workflowId, scope USER, originId
AUTHORITY/ID), expectedDefinitionRevision AUTHORITY/ID/N and
expectedActivationState ACTIVE or DEACTIVATED. catalogShow of the current head
reports originId and activationState. Each --allow-dependency ID (up to 64, distinct) is only
an operator ceiling. A request still names its own subset of it and nothing
is inferred from source, history or the environment. NOKO_CATALOG_CONFIG and NOKO_CATALOG_STORE (or the
matching _FD variables) select the private project. stdin carries exactly 64
lowercase hex characters and one LF, then EOF; requests send it as
"Authorization: Bearer <secret>". On success stdout receives one line,
http://127.0.0.1:PORT/graphql. At most 64 requests are served, or one with
--once, and the server stops after 60 seconds.

The roots workflows and workflow need --read, registerMutableWorkflow and
updateMutableWorkflow need --author and deleteMutableWorkflow needs --author
with --delete. Selecting definition also needs --read and --source. Add
--run-store ROOT with --allow-run-read and --read to answer
workflowExecution(workflowExecutionId) { session { sessionId } } from that
absolute private run store.
`

@(private="file")
Sigaction :: struct {
 handler: uintptr,
 mask:    u32,
 flags:   c.int,
}

@(private="file")
Pollfd :: struct {
 fd:      c.int,
 events:  c.short,
 revents: c.short,
}

@(default_calling_convention = "c")
foreign catalog_libc {
 @(private="file", link_name = "__error")
 serve_errno_loc :: proc() -> ^c.int ---
 @(private="file", link_name = "sigaction")
 serve_sigaction :: proc(sig: c.int, act: ^Sigaction, old: ^Sigaction) -> c.int ---
 @(private="file", link_name = "sigprocmask")
 serve_sigprocmask :: proc(how: c.int, set: ^u32, old: ^u32) -> c.int ---
 @(private="file", link_name = "alarm")
 serve_alarm :: proc(seconds: c.uint) -> c.uint ---
 @(private="file", link_name = "_exit")
 serve_exit :: proc(code: c.int) ---
 @(private="file", link_name = "isatty")
 serve_isatty :: proc(fd: c.int) -> c.int ---
 @(private="file", link_name = "poll")
 serve_poll :: proc(fds: ^Pollfd, nfds: c.uint, timeout: c.int) -> c.int ---
 @(private="file", link_name = "read")
 serve_read :: proc(fd: c.int, buf: rawptr, n: uint) -> int ---
}

@(private="file")
serve_on_sigint :: proc "c" (sig: c.int) { serve_exit(130) }
@(private="file")
serve_on_sigterm :: proc "c" (sig: c.int) { serve_exit(143) }
@(private="file")
serve_on_sigalrm :: proc "c" (sig: c.int) { serve_exit(124) }

// Cooperative stop of the control host. Zero or the signal number. Only the
// control host installs the handler that sets it.
@(private="file")
serve_stop_signal: c.int

@(private="file")
serve_on_stop :: proc "c" (sig: c.int) { intrinsics.atomic_store(&serve_stop_signal, sig) }

// The signal that asked for a cooperative stop, or zero.
catalog_serve_stopped :: proc() -> c.int { return intrinsics.atomic_load(&serve_stop_signal) }

// Like catalog_serve_signals, but SIGINT and SIGTERM only set the stop flag so
// the owner can cancel, drain and settle. SIGALRM stays the hard backstop.
catalog_serve_signals_cooperative :: proc() -> bool {
 if !catalog_serve_signals() { return false }
 hs := Sigaction{handler = transmute(uintptr)serve_on_stop}
 if serve_sigaction(c.int(posix.SIGINT), &hs, nil) != 0 { return false }
 return serve_sigaction(c.int(posix.SIGTERM), &hs, nil) == 0
}

// Restore the default dispositions of the cooperative signals on orderly exit.
catalog_serve_signals_restore :: proc() {
 dfl := Sigaction{handler = 0}
 _ = serve_sigaction(c.int(posix.SIGINT), &dfl, nil)
 _ = serve_sigaction(c.int(posix.SIGTERM), &dfl, nil)
}

// Handlers use only _exit; the kernel releases descriptors on those paths.
// Shared with the runtime host, which has the same signal and deadline contract.
catalog_serve_signals :: proc() -> bool {
 SIG_IGN :: uintptr(1)
 ign := Sigaction{handler = SIG_IGN}
 if serve_sigaction(c.int(posix.SIGPIPE), &ign, nil) != 0 { return false }
 hi := Sigaction{handler = transmute(uintptr)serve_on_sigint}
 if serve_sigaction(c.int(posix.SIGINT), &hi, nil) != 0 { return false }
 ht := Sigaction{handler = transmute(uintptr)serve_on_sigterm}
 if serve_sigaction(c.int(posix.SIGTERM), &ht, nil) != 0 { return false }
 ha := Sigaction{handler = transmute(uintptr)serve_on_sigalrm}
 if serve_sigaction(c.int(posix.SIGALRM), &ha, nil) != 0 { return false }
 empty: u32
 return serve_sigprocmask(posix.SIG_SETMASK, &empty, nil) == 0
}

Catalog_Serve_Options :: struct {
 once:   bool,
 caller: catalog.Caller,
 // Operator ceiling for dependency permissions. It borrows argv and grants
 // nothing by itself. Every request must name its own subset of it.
 ceiling: [ph.MAX_INPUT_DEPENDENCIES]string,
 ceiling_count: int,
}

// The operator ceiling in use, valid while the options are alive.
catalog_serve_ceiling :: proc(opts: ^Catalog_Serve_Options) -> []string {
 return opts.ceiling[:opts.ceiling_count]
}

// Match the borrowed tail literally. help is true only for `--catalog --help`.
// Duplicate, unknown or positional arguments, no grant, or --source without
// --read are invalid. Each --allow-dependency ID adds one distinct ceiling ID.
catalog_serve_parse :: proc(tail: []string) -> (opts: Catalog_Serve_Options, help: bool, ok: bool) {
 if len(tail) == 2 && tail[0] == "--catalog" && tail[1] == "--help" { return {}, true, true }
 if len(tail) < 1 || len(tail) > 7 + 1 + 2*ph.MAX_INPUT_DEPENDENCIES || tail[0] != "--catalog" { return {}, false, false }
 seen: [7]bool
 for i := 1; i < len(tail); i += 1 {
  arg := tail[i]
  if arg == "--allow-dependency" {
   if i+1 >= len(tail) || opts.ceiling_count == len(opts.ceiling) { return {}, false, false }
   id := tail[i+1]
   // Syntax is flowplan's. A malformed ID can never match a request ID.
   if len(id) < 1 || len(id) > 128 { return {}, false, false }
   for previous in opts.ceiling[:opts.ceiling_count] { if previous == id { return {}, false, false } }
   opts.ceiling[opts.ceiling_count] = id
   opts.ceiling_count += 1
   i += 1
   continue
  }
  index := -1
  switch arg {
  case "--once": index = 0
  case "--read": index = 1
  case "--source": index = 2
  case "--author": index = 3
  case "--delete": index = 4
  case "--activate": index = 5
  case "--deactivate": index = 6
  case: return {}, false, false
  }
  if seen[index] { return {}, false, false }
  seen[index] = true
 }
 if !(seen[1] || seen[2] || seen[3] || seen[4] || seen[5] || seen[6]) || (seen[2] && !seen[1]) { return {}, false, false }
 opts.once = seen[0]
 opts.caller = catalog.Caller{principal = "local", read = seen[1], source = seen[2], author = seen[3], delete = seen[4], activate = seen[5], deactivate = seen[6]}
 return opts, false, true
}

// Capability-specific grants: exactly the union the local caller holds for the
// descriptors the host exposes. Nothing is derived from a request.
catalog_serve_grants :: proc(caller: ^catalog.Caller) -> flowapi.Catalog_Grants {
 grants: flowapi.Catalog_Grants
 for descriptor in catalog.cli_descriptors { grants |= catalog_server_grants(descriptor.name, caller) }
 grants |= catalog_server_grants("activate", caller) | catalog_server_grants("deactivate", caller)
 return grants
}

Catalog_Serve :: struct {
 server:        Catalog_Server,
 token:         [CATALOG_SERVE_TOKEN_BYTES]u8,
 authority:     [32]u8,
 authority_len: int,
}

catalog_serve_fold_equal :: proc(name, lower: string) -> bool {
 if len(name) != len(lower) { return false }
 for i in 0..<len(name) {
  b := name[i]
  if b >= 'A' && b <= 'Z' { b += 'a' - 'A' }
  if b != lower[i] { return false }
 }
 return true
}

// Exactly one Authorization header `Bearer <token>`, exactly one Host header
// equal to the bound loopback authority, constant-time token comparison.
// Shared by the catalog and runtime hosts: one contract, one implementation.
serve_bearer_ok :: proc(headers: []transport.Header, authority: string, token: ^[CATALOG_SERVE_TOKEN_BYTES]u8) -> bool {
 if len(authority) == 0 { return false }
 auth_count, host_count := 0, 0
 value, host: string
 for header in headers {
  if catalog_serve_fold_equal(header.name, "authorization") { auth_count += 1; value = header.value }
  else if catalog_serve_fold_equal(header.name, "host") { host_count += 1; host = header.value }
 }
 if auth_count != 1 || host_count != 1 || host != authority { return false }
 for len(value) > 0 && (value[0] == ' ' || value[0] == '\t') { value = value[1:] }
 for len(value) > 0 && (value[len(value)-1] == ' ' || value[len(value)-1] == '\t') { value = value[:len(value)-1] }
 if len(value) != 7 + CATALOG_SERVE_TOKEN_BYTES || value[:7] != "Bearer " { return false }
 diff: u8
 for i in 0..<CATALOG_SERVE_TOKEN_BYTES { diff |= value[7+i] ~ token[i] }
 return diff == 0
}

// The principal is the host-owned caller, never request supplied.
catalog_serve_identify :: proc(ctx: rawptr, headers: []transport.Header, arena: mem.Allocator) -> (rawptr, bool) {
 serve := cast(^Catalog_Serve)ctx
 if serve == nil || serve.server.caller == nil || serve.authority_len == 0 { return nil, false }
 if !serve_bearer_ok(headers, string(serve.authority[:serve.authority_len]), &serve.token) { return nil, false }
 return rawptr(serve.server.caller), true
}

// Exactly 64 lowercase hex characters, one LF, then EOF; never a terminal.
catalog_serve_secret :: proc(out: ^[CATALOG_SERVE_TOKEN_BYTES]u8) -> bool {
 if serve_isatty(0) != 0 { return false }
 stage: [CATALOG_SERVE_TOKEN_BYTES + 2]u8
 defer mem.zero_explicit(raw_data(stage[:]), len(stage))
 total := 0
 for {
  got := serve_read(0, rawptr(&stage[total]), uint(len(stage) - total))
  if got > 0 {
   total += got
   if total > CATALOG_SERVE_TOKEN_BYTES + 1 { return false }
   continue
  }
  if got == 0 { break }
  e := serve_errno_loc()^
  if e == c.int(posix.Errno.EINTR) { continue }
  if e == c.int(posix.Errno.EAGAIN) { pfd := Pollfd{fd = 0, events = SERVE_POLLIN}; _ = serve_poll(&pfd, 1, CATALOG_SERVE_POLL_MS); continue }
  return false
 }
 if total != CATALOG_SERVE_TOKEN_BYTES + 1 || stage[CATALOG_SERVE_TOKEN_BYTES] != '\n' { return false }
 for b in stage[:CATALOG_SERVE_TOKEN_BYTES] { if !((b >= '0' && b <= '9') || (b >= 'a' && b <= 'f')) { return false } }
 copy(out[:], stage[:CATALOG_SERVE_TOKEN_BYTES])
 return true
}

// The whole private stdin up to EOF into out, never a terminal. Filling out is
// an overflow, so callers pass one byte more than their longest record.
catalog_serve_read_all :: proc(out: []u8) -> (int, bool) {
 if len(out) == 0 || serve_isatty(0) != 0 { return 0, false }
 total := 0
 for {
  if total == len(out) { return 0, false }
  left := len(out) - total
  got := serve_read(0, rawptr(&out[total]), uint(left))
  if got > 0 { total += got; continue }
  if got == 0 { return total, true }
  e := serve_errno_loc()^
  if e == c.int(posix.Errno.EINTR) { continue }
  if e == c.int(posix.Errno.EAGAIN) { pfd := Pollfd{fd = 0, events = SERVE_POLLIN}; _ = serve_poll(&pfd, 1, CATALOG_SERVE_POLL_MS); continue }
  return 0, false
 }
}

catalog_serve_fail :: proc(text: string, code: int) -> int {
 _ = pdfcli.write_all(.Err, "noko: workflow serve: ")
 _ = pdfcli.write_all(.Err, text)
 _ = pdfcli.write_all(.Err, "\n")
 return code
}

// Entry for argv after `workflow serve` when it contains --catalog. The
// transport executor is catalog_server_execute_proc, the typed production
// catalog executor.
catalog_serve_main :: proc(tail: []string) -> int {
 // The shared lifecycle endpoint is selected only by this second word.
 if len(tail) >= 2 && tail[0] == "--catalog" && tail[1] == "--lifecycle" { return lifecycle_serve_main(tail) }
 // The consolidation grant has its own parser and never combines with others.
 if consolidate_serve_selected(tail) { return consolidate_serve_main(tail) }
 // The execution binding is split off first, so the grant parser is unchanged.
 words: [8 + 2*ph.MAX_INPUT_DEPENDENCIES]string
 rest, run_store, bound := catalog_run_store_split(tail, words[:])
 opts, help, ok := catalog_serve_parse(rest)
 // A run store needs the read grant, and help takes no binding.
 if !bound || !ok || (len(run_store) != 0 && (help || !opts.caller.read)) {
  _ = pdfcli.write_all(.Err, CATALOG_SERVE_USAGE)
  return 2
 }
 if help { return 0 if pdfcli.write_all(.Out, CATALOG_SERVE_HELP) else 1 }
 start := time.tick_now()
 if !catalog_serve_signals() { return catalog_serve_fail("signal", 1) }
 catalog_serve_arm_backstop()
 return catalog_serve_run(opts, run_store, start)
}

// The hard alarm behind blocking reads; the loop enforces the 60 second lifetime.
catalog_serve_arm_backstop :: proc() { _ = serve_alarm(61) }

Serve_Wait :: enum u8 { Ready, Idle, Expired, Failed }

// One bounded wait for a connection: the lifetime check, then a poll slice.
// Shared by both hosts so their deadline and accept behavior cannot drift.
catalog_serve_wait :: proc(listener: net.TCP_Socket, start: time.Tick) -> Serve_Wait {
 if i64(time.tick_since(start)) >= CATALOG_SERVE_RUN_NS || catalog_serve_stopped() != 0 { return .Expired }
 pfd := Pollfd{fd = c.int(listener), events = SERVE_POLLIN}
 ready := serve_poll(&pfd, 1, CATALOG_SERVE_POLL_MS)
 if ready < 0 { return .Idle if serve_errno_loc()^ == c.int(posix.Errno.EINTR) else .Failed }
 if ready == 0 { return .Idle }
 return .Ready if pfd.revents & SERVE_POLLIN != 0 else .Failed
}

@(private="file")
catalog_serve_run :: proc(opts: Catalog_Serve_Options, run_store: string, start: time.Tick) -> int {
 return catalog_serve_with_work(opts, run_store, start, nil)
}

// The embedding supervisor owns work and joins it after listener return. HTTP
// dispatch has no reference to the Work ingress.
@(private)
catalog_serve_with_work :: proc(opts: Catalog_Serve_Options, run_store: string, start: time.Tick, work: ^Task_Run_Host) -> int {
 defer if work != nil {task_run_host_close(work)}
 serve: Catalog_Serve
 defer mem.zero_explicit(&serve, size_of(serve))
 if !catalog_serve_secret(&serve.token) { return catalog_serve_fail("secret", 1) }

 root, valid_root := catalog_read_root()
 if !valid_root { return catalog_serve_fail("root", 1) }
 defer catalog_close_root(root)
 options := opts
 caller := options.caller
 grants := catalog_serve_grants(&caller)
 if grants == {} { return catalog_serve_fail("grants", 1) }
 // The ceiling borrows argv and options, which outlive the server loop.
 serve.server = Catalog_Server{root = &root, caller = &caller, grants = grants, ceiling = catalog_serve_ceiling(&options), run_store = run_store}
 defer catalog_server_destroy(&serve.server)

 listener, port, lerr := transport.listen(0)
 if lerr != nil { return catalog_serve_fail("bind", 1) }
 defer transport.close_listener(listener)
 ep, eerr := net.bound_endpoint(listener)
 addr, is4 := ep.address.(net.IP4_Address)
 if eerr != nil || !is4 || addr != net.IP4_Loopback || ep.port != port || port < 1 || port > 65535 { return catalog_serve_fail("bind", 1) }
 serve.authority_len = catalog_serve_authority(serve.authority[:], port)
 line: [64]u8
 n := 0
 for s in ([]string{"http://", string(serve.authority[:serve.authority_len]), "/graphql\n"}) { copy(line[n:], s); n += len(s) }
 if !pdfcli.write_all(.Out, string(line[:n])) { return catalog_serve_fail("announce", 1) }

 limits := flowapi.service_limits()
 attempts := CATALOG_SERVE_MAX_ATTEMPTS
 if opts.once { attempts = 1 }
 code := 0
 for served := 0; served < attempts; {
  if work != nil && task_run_host_closing(work) {return code}
  switch catalog_serve_wait(listener, start) {
  case .Expired: return 124
  case .Failed: return catalog_serve_fail("accept", 1)
  case .Idle: continue
  case .Ready:
  }
  _, serr := transport.serve_one_with_executor(listener, catalog_server_execute_proc, rawptr(&serve.server), catalog_serve_identify, rawptr(&serve), limits, context.allocator)
  if serr != .None && serr != .Io { return catalog_serve_fail("serve", 1) }
  code = 1 if serr == .Io else 0
  served += 1
 }
 return code
}

// "127.0.0.1:PORT" into buf; returns its length.
@(private)
catalog_serve_authority :: proc(buf: []u8, port: int) -> int {
 prefix := "127.0.0.1:"
 copy(buf, prefix)
 tmp: [8]u8
 i := len(tmp)
 v := port
 for {
  i -= 1
  tmp[i] = u8('0' + v % 10)
  v /= 10
  if v == 0 { break }
 }
 copy(buf[len(prefix):], tmp[i:])
 return len(prefix) + len(tmp) - i
}
