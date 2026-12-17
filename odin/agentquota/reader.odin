package agentquota

import "core:sync"
import process "../../vendor/miko/process"

// All identity values are assigned by the host, never decoded from a response.
Route :: enum u8 { Invalid, Claude, Codex, Gemini, Antigravity, Muse, Kiro }
Source :: enum u8 { Invalid, OAuth, Wham, Session, Status, Allowance, Text }
Transport :: enum u8 { Invalid, Response, Process }
Code :: enum u8 { Invalid, Ok, Unsupported, Denied, Expired_Grant, Clock_Error, Exhausted, In_Progress, Cancelled, Superseded, Already_Claimed, Busy, Mismatched_Response, Timeout, Missing, Missing_Auth, Unauthorized, Rate_Limited, Temporary, Unavailable, Malformed, Oversize, Out_Of_Memory, Cleanup_Failed }
Key :: struct { route: Route, account, generation: u64, source: Source, transport: Transport }
Grant :: struct { key: Key, id, expiry_ms: u64, executable, cwd, home: string }
Request :: struct { key: Key, grant_id: u64, budget_ms, max_age_ms: u64 }
Ticket :: struct { owner, serial: u64, key: Key, grant_id: u64 }
Clock :: struct { ctx: rawptr, sample: proc(ctx: rawptr) -> (mono_ms, utc_ms: u64, ok: bool) }

// Fixed buffers keep authority independent of the caller's grant after begin.
Path :: struct { bytes: [1024]u8, len: u16 }
Stored_Grant :: struct { key: Key, id, expiry_ms: u64, executable, cwd, home: Path }
Phase :: enum u8 { Empty, Pending, Running, Terminal }
// Slots outlive selection: supersession cannot release a borrowed acquisition.
Slot :: struct {
 active: bool,
 ticket: Ticket,
 grant: Stored_Grant,
 request: Request,
 clock: Clock,
 start_ms, last_ms: u64,
}
Reader :: struct {
	mutex: sync.Atomic_Mutex,
	owner, serial: u64,
	ticket: Ticket,
	grant: Stored_Grant,
	request: Request,
	clock: Clock,
	start_ms, last_ms: u64,
	phase: Phase,
	claimed: bool,
	cause: Code,
	slots: [2]Slot,
	outcome: Outcome,
}

supported :: proc(key: Key) -> bool {
	#partial switch key.route {
	case .Claude: return key.source == .OAuth
	case .Codex: return key.source == .Wham || key.source == .Session
	case .Gemini, .Antigravity: return key.source == .Status
	case .Muse: return key.source == .Allowance
	case .Kiro: return key.source == .Text
	}
	return false
}

@(private)
valid_path :: proc(s: string) -> bool { return len(s) < 1024 && process.abs_clean(s) }
@(private)
store_path :: proc(s: string) -> Path {
	p: Path
	copy(p.bytes[:], transmute([]u8)s)
	p.len = u16(len(s))
	return p
}

// init requires fresh storage and a globally unique nonzero owner.
init :: proc(r: ^Reader, owner: u64) -> bool {
	if r == nil || owner == 0 { return false }
	r^ = Reader{owner = owner}
	return true
}

// begin validates everything before changing the selected ticket.
begin :: proc(r: ^Reader, request: Request, grant: Grant, clock: Clock) -> (Ticket, Code) {
	if r == nil { return {}, .Invalid }
	sync.atomic_mutex_lock(&r.mutex)
	defer sync.atomic_mutex_unlock(&r.mutex)
	k := request.key
	if r.owner == 0 || (k.route <= .Invalid || k.route > .Kiro) || (k.source <= .Invalid || k.source > .Text) || (k.transport != .Response && k.transport != .Process) || k.account == 0 || k.generation == 0 || request.grant_id == 0 || request.budget_ms == 0 || request.budget_ms > 30000 || request.max_age_ms > 86400000 {
		return {}, .Invalid
	}
	if !supported(k) { return {}, .Unsupported }
	if grant.key != k || grant.id != request.grant_id || grant.id == 0 || (k.transport == .Process && (!valid_path(grant.executable) || !valid_path(grant.cwd) || !valid_path(grant.home))) { return {}, .Denied }
	if clock.sample == nil { return {}, .Clock_Error }
	now, _, ok := clock.sample(clock.ctx)
	if !ok { return {}, .Clock_Error }
	if now >= grant.expiry_ms { return {}, .Expired_Grant }
	if r.serial == max(u64) { return {}, .Exhausted }
	stored := Stored_Grant{key = grant.key, id = grant.id, expiry_ms = grant.expiry_ms}
	if k.transport == .Process {
		stored.executable = store_path(grant.executable)
		stored.cwd = store_path(grant.cwd)
		stored.home = store_path(grant.home)
	}
	r.serial += 1
	r.ticket = Ticket{owner = r.owner, serial = r.serial, key = k, grant_id = grant.id}
	r.grant = stored
	r.request = request
	r.clock = clock
	r.start_ms = now
	r.last_ms = now
	r.phase = .Pending
	r.claimed = false
	r.cause = .In_Progress
	r.outcome = {}
	return r.ticket, .Ok
}

cancel :: proc(r: ^Reader, ticket: Ticket) -> bool {
	if r == nil { return false }
	sync.atomic_mutex_lock(&r.mutex)
	defer sync.atomic_mutex_unlock(&r.mutex)
	if ticket != r.ticket || (r.phase != .Pending && r.phase != .Running) || r.cause != .In_Progress { return false }
	r.cause = .Cancelled
	if r.phase == .Pending { r.phase = .Terminal }
	return true
}

revoke :: proc(r: ^Reader) -> bool {
	if r == nil { return false }
	sync.atomic_mutex_lock(&r.mutex)
	defer sync.atomic_mutex_unlock(&r.mutex)
	if r.phase == .Empty { return false }
	r.ticket = {}
	r.grant = {}
	r.outcome = {}
	r.phase = .Empty
	r.cause = .Superseded
	return true
}

#assert(size_of(Reader) <= 32768)
#assert(size_of(Outcome) <= 4096)
