#+build darwin
package delegatestore

import delegate "../"
import tp "../../topics"
import topicstore "../../topics/store"
import wb "../../workboard"
import "core:time"

Topic_Observation :: struct {
	binding: delegate.Topic_Binding,
	life: tp.Lifecycle,
}

Topic_Result :: struct {
	reason: delegate.Topic_Reason,
	status: Status,
	observed: Topic_Observation,
	withdrawn: bool,
	transitioned: bool,
}

// Descriptors and callback data are borrowed synchronously. check_names
// revalidates names under the topic lock. check_grant rechecks local paths.
Topic_Scope :: struct {
	dir: i32,
	app, directory: delegate.Topic_File,
	bot: tp.MainBot_ID,
	data: rawptr,
	check_names: proc(data: rawptr) -> delegate.Topic_Reason,
	check_grant: proc(data: rawptr, r: Record, l: Launch, grant: Launch_Grant) -> bool,
}

@(private)
policy_reason :: proc(why: tp.Reason) -> delegate.Topic_Reason {
	#partial switch why {
	case .Wrong_Bot: return .Wrong_Owner
	case .Missing: return .Missing
	case .Invalid, .Invalid_Topic: return .Invalid_Grant
	case .Busy: return .Busy
	case .Unsafe: return .Unsafe
	case .Corrupt: return .Corrupt
	case .Out_Of_Memory: return .Out_Of_Memory
	}
	return .Unavailable
}

@(private)
storage_reason :: proc(status: Status, allocation := false) -> delegate.Topic_Reason {
	if allocation {return .Out_Of_Memory}
	#partial switch status {
	case .Busy: return .Busy
	case .Unsafe: return .Unsafe
	case .Foreign: return .Corrupt
	}
	return .Unavailable
}

@(private)
Fence :: struct {
	scope: Topic_Scope,
	action: proc(f: ^Fence),
	data: rawptr,
	result: Topic_Result,
	entered: bool,
}

@(private)
fenced :: proc(f: ^Fence, topic: string) {
	id, valid := wb.topic_make(topic)
	if !valid {f.result.reason = .Invalid_Grant; return}
	why := topicstore.with_local_policy(f.scope.dir, f.scope.bot, id, f, proc(ctx: rawptr, policy: topicstore.Scoped_Policy) {
		f := (^Fence)(ctx)
		f.result.reason = f.scope.check_names(f.scope.data)
		if f.result.reason != .Allowed {return}
		binding := delegate.Topic_Binding{
			app = f.scope.app, directory = {policy.device, policy.inode}, bot = u64(f.scope.bot),
			revision = u64(policy.revision), mode = .Pristine if policy.pristine else .Bound,
		}
		if binding.directory != f.scope.directory {
			f.result.reason = .Wrong_Owner
			return
		}
		f.result.observed = {binding, policy.life}
		f.entered = true
		f.action(f)
	})
	if why != .None {
		f.result.reason = policy_reason(why)
		if f.entered {f.result.status = .Io}
	}
}

@(private)
eligible :: proc(f: ^Fence, captured: delegate.Topic_Binding) -> delegate.Topic_Reason {
	ob := f.result.observed
	return delegate.decide_topic({ob.binding, ob.life == .Active}, captured, true)
}

// A short, bounded reservation under the topic lock. The connection
// belongs to this invocation until the timeout is restored.
@(private)
reserve_launch :: proc(s: ^Store) -> Status {
	if sqlite3_busy_timeout(s.db, 100) != SQLITE_OK {return .Io}
	status := begin(s)
	if status != .Ok {_ = sqlite3_busy_timeout(s.db, 2000)}
	return status
}

@(private)
end_launch :: proc(s: ^Store, status: Status, commit := true) -> Status {
	result := status
	if commit && result == .Ok {
		_, result = execute(s.db, "COMMIT")
	}
	if !commit || result != .Ok {
		_, rollback := execute(s.db, "ROLLBACK")
		// A failed rollback leaves the connection unsuitable for retry.
		if rollback != .Ok {result = .Io}
	}
	if sqlite3_busy_timeout(s.db, 2000) != SQLITE_OK {result = .Io}
	return result
}

@(private)
Insert_Authorized :: struct {
	s: ^Store,
	r: Record,
	l: Launch,
	state: delegate.State,
	grant: Launch_Grant,
	raw: string,
	shared: []string,
}

// The caller holds the run lock for a direct insertion. A queued insertion
// never needs a run lock. The returned evidence borrows the temporary arena.
authorized_insert :: proc(s: ^Store, scope: Topic_Scope, r: Record, l: Launch, state: delegate.State, grant: Launch_Grant) -> ([]string, string, Topic_Result) {
	args := Insert_Authorized{s = s, r = r, l = l, state = state, grant = grant}
	// Only the first locked read captures authority. SQLite can contend
	// with other submissions, progress writes or readers during commit.
	// Release the topic fence between attempts so edits can proceed.
	args.grant.binding = {}
	start := time.tick_now()
	for {
		fence := Fence{scope = scope, data = &args, action = insert_authorized_locked}
		fenced(&fence, r.topic)
		if fence.result.reason == .Allowed {return args.shared, args.raw, fence.result}
		if fence.result.status != .Busy || time.tick_since(start) >= 2 * time.Second {
			return nil, "", fence.result
		}
		time.sleep(10 * time.Millisecond)
	}
}

@(private)
insert_authorized_locked :: proc(f: ^Fence) {
	a := (^Insert_Authorized)(f.data)
	if a.grant.binding.mode == .Invalid {a.grant.binding = f.result.observed.binding}
	f.result.reason = eligible(f, a.grant.binding)
	if f.result.reason != .Allowed {return}
	if !a.grant.explicit || a.s.version != SCHEMA_VERSION ||
	   !(a.state == .Starting && a.grant.mode == .Direct ||
	     a.state == .Queued && (a.grant.mode == .Hosted || a.grant.mode == .Detached)) ||
	   !f.scope.check_grant(f.scope.data, a.r, a.l, a.grant) {
		f.result.reason = .Invalid_Grant
		return
	}
	a.raw, f.result.reason = encode_grant(a.r, a.l, a.grant)
	if f.result.reason != .Allowed {return}
	status := reserve_launch(a.s)
	if status == .Ok {
		a.shared, status = insert_row(a.s, a.r, a.l, a.state)
		if status == .Ok {
			_, status = execute(a.s.db, "INSERT INTO launch_evidence VALUES(?,?)", a.r.id, transmute([]u8)a.raw)
		}
		status = end_launch(a.s, status)
		f.result.transitioned = status == .Ok
	}
	if status != .Ok {f.result.reason = storage_reason(status)}
	f.result.status = status
}

// Evidence is selected before taking any policy lock. All authoritative
// launch columns and that exact selection are reread inside the reservation.
@(private)
match_grant :: proc(s: ^Store, id, selected: string, r: Record, l: Launch, grant: Launch_Grant) -> (delegate.Topic_Reason, Status) {
	allocation := false
	actual, got := read_grant(s, id, &allocation)
	if got == .Not_Found || got == .Ok && actual != selected {return .Invalid_Grant, .Ok}
	if got != .Ok {return storage_reason(got, allocation), got}
	expected, why := encode_grant(r, l, grant)
	if why != .Allowed {return why, .Ok}
	return .Allowed if actual == expected else .Invalid_Grant, .Ok
}

@(private)
Claim_Authorized :: struct {
	s: ^Store,
	id, raw, topic: string,
	now: i64,
	grant: Launch_Grant,
	r: Record,
	l: Launch,
}

// The caller holds the run lock. Definitive refusals withdraw only from
// Queued; a concurrent cancellation is preserved by the same state CAS.
authorized_claim :: proc(s: ^Store, scope: Topic_Scope, id: string, now_ms: i64) -> (Record, Launch, string, Topic_Result) {
	allocation := false
	row, found := get_record(s, id, &allocation)
	if found != .Ok {return {}, {}, "", {reason = storage_reason(found, allocation), status = found}}
	if row.state != .Queued {return {}, {}, "", {status = .Stale}}
	raw, got := read_grant(s, id, &allocation)
	if got != .Ok && got != .Not_Found {return {}, {}, "", {reason = storage_reason(got, allocation), status = got}}
	grant, valid := decode_grant(raw)
	fence := Fence{scope = scope}
	if valid && grant.mode != .Direct {
		args := Claim_Authorized{s = s, id = id, raw = raw, topic = row.topic, now = now_ms, grant = grant}
		fence.action, fence.data = claim_authorized_locked, &args
		if grant.binding.app != scope.app || grant.binding.directory != scope.directory || grant.binding.bot != u64(scope.bot) {
			fence.result.reason = .Wrong_Owner
		} else {
			fenced(&fence, row.topic)
		}
		if fence.result.reason == .Allowed && fence.result.status == .Ok {return args.r, args.l, raw, fence.result}
	} else {
		fence.result.reason = .Invalid_Grant
	}
	if !fence.entered {
		switch fence.result.reason {
		case .Invalid_Grant, .Wrong_Owner, .Missing, .Stale, .Inactive, .Unsafe, .Corrupt:
			fence.result.status = withdraw(s, id, delegate.topic_reason(fence.result.reason))
			fence.result.withdrawn = fence.result.status == .Ok
		case .Busy, .Allowed, .Unavailable, .Out_Of_Memory, .Cancelled, .Paths_Refused, .Thread_Unavailable:
		}
	}
	return {}, {}, "", fence.result
}

@(private)
claim_authorized_locked :: proc(f: ^Fence) {
	a := (^Claim_Authorized)(f.data)
	status := reserve_launch(a.s)
	if status != .Ok {
		f.result.status, f.result.reason = status, storage_reason(status)
		return
	}
	allocation := false
	r, l, got := grant_row(a.s, a.id, &allocation)
	f.result.reason = eligible(f, a.grant.binding)
	switch {
	case got == .Not_Found: f.result.reason = .Invalid_Grant
	case got != .Ok: status, f.result.reason = got, storage_reason(got, allocation)
	case r.state != .Queued: status = .Stale
	case r.cancel_requested: f.result.reason = .Cancelled
	case r.topic != a.topic: f.result.reason = .Invalid_Grant
	case f.result.reason == .Allowed:
		f.result.reason, status = match_grant(a.s, a.id, a.raw, r, l, a.grant)
		if f.result.reason == .Allowed && !f.scope.check_grant(f.scope.data, r, l, a.grant) {
			f.result.reason = .Invalid_Grant
		}
	}
	if status == .Ok {
		if f.result.reason == .Allowed {
			a.r, a.l, status = claim_row(a.s, a.id, a.now)
		} else if f.result.reason != .Out_Of_Memory {
			status = withdraw_row(a.s, a.id, delegate.topic_reason(f.result.reason))
			f.result.withdrawn = status == .Ok
		}
	}
	f.result.status = end_launch(a.s, status)
	f.result.transitioned = f.result.status == .Ok && a.r.id != ""
	if f.result.status != .Ok {
		f.result.withdrawn = false
		if f.result.reason == .Allowed {f.result.reason = storage_reason(f.result.status)}
	}
}

Start_Launch :: proc(data: rawptr, grant: Launch_Grant) -> delegate.Topic_Reason

@(private)
Start_Authorized :: struct {
	s: ^Store,
	r: Record,
	l: Launch,
	raw: string,
	grant: Launch_Grant,
	data: rawptr,
	start: Start_Launch,
}

// The caller owns the run lock and the prepared turn. The callback may
// create one worker and must return immediately. Even if releasing the
// reservation fails, ownership of any worker remains with the caller.
authorized_start :: proc(s: ^Store, scope: Topic_Scope, r: Record, l: Launch, raw: string, data: rawptr, start: Start_Launch) -> Topic_Result {
	grant, valid := decode_grant(raw)
	if !valid {return {reason = .Invalid_Grant}}
	if grant.binding.app != scope.app || grant.binding.directory != scope.directory || grant.binding.bot != u64(scope.bot) {
		return {reason = .Wrong_Owner}
	}
	args := Start_Authorized{s, r, l, raw, grant, data, start}
	fence := Fence{scope = scope, data = &args, action = start_authorized_locked}
	fenced(&fence, r.topic)
	return fence.result
}

@(private)
start_authorized_locked :: proc(f: ^Fence) {
	a := (^Start_Authorized)(f.data)
	status := reserve_launch(a.s)
	if status != .Ok {
		f.result.status, f.result.reason = status, storage_reason(status)
		return
	}
	allocation := false
	r, l, got := grant_row(a.s, a.r.id, &allocation)
	f.result.reason = eligible(f, a.grant.binding)
	switch {
	case got == .Not_Found: f.result.reason = .Invalid_Grant
	case got != .Ok: status, f.result.reason = got, storage_reason(got, allocation)
	case r.cancel_requested: f.result.reason = .Cancelled
	case r.state != .Starting: f.result.reason = .Invalid_Grant
	case f.result.reason == .Allowed:
		f.result.reason, status = match_grant(a.s, r.id, a.raw, r, l, a.grant)
		if f.result.reason == .Allowed {
			prepared, why := encode_grant(a.r, a.l, a.grant)
			f.result.reason = why
			if why == .Allowed {
				if prepared != a.raw || !f.scope.check_grant(f.scope.data, r, l, a.grant) {
					f.result.reason = .Invalid_Grant
				} else {
					f.result.reason = f.scope.check_names(f.scope.data)
					if f.result.reason == .Allowed {f.result.reason = a.start(a.data, a.grant)}
				}
			}
		}
	}
	f.result.status = end_launch(a.s, status, false)
	if f.result.status != .Ok && f.result.reason == .Allowed {
		f.result.reason = storage_reason(f.result.status)
	}
}

// When the named topic directory cannot be opened, a legacy row still
// reports missing launch evidence. No failed evidence read grants authority.
refuse_claim :: proc(s: ^Store, id: string, why: delegate.Topic_Reason) -> Topic_Result {
	allocation := false
	raw, got := read_grant(s, id, &allocation)
	if got != .Ok && got != .Not_Found {return {reason = storage_reason(got, allocation), status = got}}
	_, valid := decode_grant(raw)
	reason := why if valid else .Invalid_Grant
	settled := withdraw(s, id, delegate.topic_reason(reason))
	return {reason = reason, status = settled, withdrawn = settled == .Ok}
}
