package connector_calendar

import "core:crypto/sha2"
import "core:mem"
import "core:mem/virtual"
import "core:strings"
import "core:time"
import auth "../auth"
import google "../google"
import review "../productivityreview"
import registry "../registry"
import transport "../transport"
import spec "spec"

Prepared_Saved :: struct {
	plan: Plan,
	selection: spec.Selection,
}

// Borrows the selection and account strings through execution. The arena
// owns the compact, key-sorted body. Preparation keeps the supplied request
// ID so the request digest is deterministic. freeze_saved generates the ID
// for a typed create with an object at conferenceData.createRequest.
prepare_saved :: proc(s: spec.Selection, account: string, allocator: mem.Allocator) -> (Prepared_Saved, Status) {
	p, st := saved_plan(s, account, "", allocator)
	if st != .Ok {return {}, st}
	return {plan = p, selection = s}, .Ok
}

@(private)
saved_plan :: proc(s: spec.Selection, account: string, conference_id: Maybe(string), allocator: mem.Allocator) -> (Plan, Status) {
	if !spec.valid(s) || !auth.valid_name(account) {return {}, .Invalid_Request}
	args := s.args
	p: Plan
	st: Status
	switch s.id {
	case .Invalid: return {}, .Invalid_Request
	case .Calendars: p, st = word_plan({"calendars"}, allocator)
	case .Events: p, st = word_plan({"events", args[.Calendar]}, allocator)
	case .Event: p, st = word_plan({"event", args[.Calendar], args[.Event]}, allocator)
	case .Free_Busy: p, st = word_plan({"free-busy", args[.Body]}, allocator)
	case .Create:
		p, st = event_plan(.Create, {"calendars", args[.Calendar], "events"}, args[.Body], allocator, conference_id)
	case .Update: p, st = word_plan({"update", args[.Calendar], args[.Event], args[.Body]}, allocator)
	case .Delete: p, st = word_plan({"delete", args[.Calendar], args[.Event]}, allocator)
	case .Raw_Read, .Raw_Write, .Raw_Delete:
		words := [4]string{args[.Method], args[.Path], args[.Access], args[.Body]}
		p, st = raw_plan(words[:3 if args[.Body] == "" else 4], allocator)
	}
	if st != .Ok {return {}, st}
	if len(p.body) > spec.MAX_BODY || operation_id(p.op) != spec.get(s.id).name ||
	   is_change(&p) != (spec.get(s.id).effect != .Read) {return {}, .Invalid_Request}
	p.account = account
	return p, .Ok
}

// Exact request bytes for display and evidence. The returned body borrows
// the plan's arena and must be treated as read-only. Build the URL, method
// and account from the checked selection.
saved_request :: proc(p: ^Prepared_Saved) -> (method, uri: string, body: []u8) {
	methods := [Method]string{.Get = "GET", .Post = "POST", .Put = "PUT", .Patch = "PATCH", .Delete = "DELETE"}
	return methods[p.plan.method], p.plan.url, p.plan.body
}

saved_request_digest :: proc(p: ^Prepared_Saved) -> (digest: review.Digest) {
	method, url, body := saved_request(p)
	hash: sha2.Context_256
	sha2.init_256(&hash)
	for s in ([6]string{"noko/calendar/saved-request/v1", method, url, "application/json",
		"application/json" if body != nil else "", string(body)}) {
		n := u64be(len(s))
		sha2.update(&hash, (cast(^[8]u8)&n)[:])
		sha2.update(&hash, transmute([]u8)s)
	}
	sha2.final(&hash, digest[:])
	return
}

freeze_saved :: proc(input: ^Prepared_Saved, allocator: mem.Allocator) -> (Prepared_Saved, Status) {
	if input == nil || !is_change(&input.plan) {return {}, .Invalid_Request}
	if input.selection.id != .Create {return input^, .Ok}
	p, st := saved_plan(input.selection, input.plan.account, nil, allocator)
	if st != .Ok {return {}, st}
	return {plan = p, selection = input.selection}, .Ok
}

@(private)
conference_request :: proc(root: ^Value) -> (^Value, bool) {
	data, _ := json_get(root, "conferenceData")
	request, found := json_get(data, "createRequest")
	return request, found && request.kind == .Object
}

@(private)
valid_meet_id :: proc(id: string) -> bool {
	if len(id) != 36 || id[14] != '4' || strings.index_byte("89ab", id[19]) < 0 {return false}
	for c, i in transmute([]u8)id {
		if i == 8 || i == 13 || i == 18 || i == 23 {
			if c != '-' {return false}
		} else if strings.index_byte("0123456789abcdef", c) < 0 {return false}
	}
	return true
}

// Bind the exact stored bytes back to the checked original selection.
// The only permitted difference is the generated UUID in a typed create.
restore_saved :: proc(input: ^Prepared_Saved, body: []u8, a: mem.Allocator) -> (Prepared_Saved, Status) {
	if input == nil || !is_change(&input.plan) || len(body) > spec.MAX_BODY {return {}, .Invalid_Request}
	if input.selection.id != .Create {
		if string(body) != string(input.plan.body) {return {}, .Invalid_Request}
		return input^, .Ok
	}
	original, st := argument(input.selection.args[.Body], a)
	if st != .Ok {return {}, st}
	if _, generated := conference_request(&original); !generated {
		if string(body) != string(input.plan.body) {return {}, .Invalid_Request}
		return input^, .Ok
	}
	frozen, parsed := argument(string(body), a)
	if parsed != .Ok {return {}, parsed}
	req, found := conference_request(&frozen)
	id, present := json_string(req, "requestId")
	if !found || !present || !valid_meet_id(id) {return {}, .Invalid_Request}
	p, built := saved_plan(input.selection, input.plan.account, id, a)
	if built != .Ok {return {}, built}
	if string(p.body) != string(body) {return {}, .Invalid_Request}
	return {plan = p, selection = input.selection}, .Ok
}

saved_access :: proc(s: spec.Selection) -> google.Access {
	return .Writer if spec.role(s) == .Writer else .Reader
}

saved_scopes :: proc(s: spec.Selection, scopes: string) -> bool {
	want, ok := google.scopes_for({.Calendar, saved_access(s)})
	if !ok || len(want) != 3 {return false}
	seen: [3]bool
	given := scopes
	count := 0
	for {
		scope, space, rest := strings.partition(given, " ")
		found := false
		for x, i in want {
			if scope != x {continue}
			if seen[i] {return false}
			seen[i], found = true, true
			break
		}
		if !found {return false}
		count += 1
		if space == "" {return count == len(want)}
		given = rest
	}
}

saved_registry :: proc(s: spec.Selection) -> (^registry.Family, bool) {
	row := spec.get(s.id)
	f, found := registry.find(spec.FAMILY)
	if row.id == .Invalid || !found || len(f.hosts) != 1 || f.hosts[0] != spec.HOST ||
	   len(f.credential_hosts) != 1 || f.credential_hosts[0] != spec.HOST ||
	   f.credential_header != "Authorization" || f.credential_prefix != "Bearer " {return nil, false}
	scope := "https://www.googleapis.com/auth/calendar.events.readonly"
	effect: registry.Effect
	switch row.effect {
	case .Invalid: return nil, false
	case .Read:
		effect = .Read
		#partial switch s.id {
		case .Calendars: scope = "https://www.googleapis.com/auth/calendar.calendarlist.readonly"
		case .Free_Busy: scope = "https://www.googleapis.com/auth/calendar.freebusy"
		}
	case .Write: effect, scope = .Write, "https://www.googleapis.com/auth/calendar.events"
	case .Delete: effect, scope = .Delete, "https://www.googleapis.com/auth/calendar.events"
	}
	for entry in f.operations {
		if entry.id == row.name && entry.scope == scope && entry.effect == effect {
			return f, true
		}
	}
	return nil, false
}

Saved_Guard :: struct {
	ctx: rawptr,
	deadline: time.Tick,
	// All procedures borrow ctx only during synchronous execute_saved.
	active: proc(rawptr) -> bool,
	acquire: proc(rawptr, u64) -> (auth.Lease, google.Status),
	live: proc(rawptr, ^auth.Lease) -> bool,
	claim, may_send: transport.Live_Admission,
	claimed: bool,
}

Saved_Outcome :: struct {
	status: Status,
	claimed, admitted: bool,
	http: int,
}

// Uses the same read and change decisions as the direct connector, with a
// bound lease on every send and a durable first-write gate for mutations.
execute_saved :: proc(env: ^Env, p: ^Prepared_Saved, guard: ^Saved_Guard, allocator: mem.Allocator, out: ^[dynamic]u8) -> Saved_Outcome {
	if p == nil || guard == nil || env == nil || env.google_env == nil || out == nil ||
	   guard.active == nil || guard.acquire == nil || guard.live == nil || guard.deadline == {} ||
	   guard.claimed {return {status = .Invalid_Request}}
	family, known := saved_registry(p.selection)
	change := is_change(&p.plan)
	if !known || p.plan.url == "" || change != (guard.claim.allowed != nil) {return {status = .Invalid_Request}}
	if !guard.active(guard.ctx) {return {status = .Cancelled}}
	worker := env^
	worker.saved = guard
	lease, acquired := guard.acquire(guard.ctx, 0)
	defer auth.lease_destroy(&lease)
	if acquired != .Ok {
		#partial switch acquired {
		case .Cancelled: return {status = .Cancelled}
		case .Busy, .Network, .Memory, .Bad_Response: return {status = .Sign_In, admitted = true}
		}
		return {status = .Sign_In}
	}
	if !guard.live(guard.ctx, &lease) {return {status = .Cancelled}}
	st: Status
	if change {
		st = change_loop(&worker, &p.plan, family, &lease, allocator, out)
	} else {
		st = read_loop(&worker, &p.plan, family, &lease, allocator, out)
	}
	if st == .Ok && !guard.live(guard.ctx, &lease) {st = .Applied_Unread if change else .Cancelled}
	if st != .Ok {clear(out)}
	return {st, guard.claimed, true, worker.http}
}

// Store a safe returned event identifier when present, plus the complete
// published byte count and digest. The response itself belongs to the journal.
saved_receipt :: proc(p: ^Prepared_Saved, output: []u8, a: mem.Allocator) -> (receipt: review.Receipt) {
	if p == nil || !is_change(&p.plan) || len(output) == 0 || len(output) > CHANGE_LIMIT {
		return {state = .Accepted_Unread, count = 1}
	}
	receipt.state, receipt.count, receipt.bytes = .Applied, 1, u64be(len(output))
	receipt.result = saved_bytes_digest(output)
	value, parsed := json_parse(output, a, MAX_RESPONSE_MEMBERS)
	id, ok := json_string(&value, "id")
	if parsed != .None || !ok || len(id) > len(receipt.id) {return}
	for c in transmute([]u8)id {
		if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '_' || c == '-') {return}
	}
	copy(receipt.id[:], id)
	return
}

// Private preview metadata. Expose affected fields and recognizable event
// details, including invitees and notification settings, with JSON escaping.
// The caller owns the returned array and releases it with delete.
saved_summary :: proc(p: ^Prepared_Saved, a: mem.Allocator) -> ([dynamic]u8, bool) {
	if p == nil {return {}, false}
	if p.plan.body == nil {return {}, true}
	scratch: virtual.Arena
	if virtual.arena_init_growing(&scratch) != nil {return {}, false}
	defer virtual.arena_destroy(&scratch)
	root, st := argument(string(p.plan.body), virtual.arena_allocator(&scratch))
	if st != .Ok {return {}, false}
	out: [dynamic]u8
	out.allocator = a
	if !write_saved_summary(&out, &root) {
		delete(out)
		return {}, false
	}
	return out, true
}

@(private)
write_saved_summary :: proc(out: ^[dynamic]u8, root: ^Value) -> bool {
	if root.kind != .Object {
		return put(out, "  Body is a JSON value.\n")
	}
	for &field in root.members {
		if !put(out, "  ") {return false}
		if json_write(out, {kind = .String, text = field.key}, nil) != .None {return false}
		if !put(out, ": ") {return false}
		switch field.key {
		case "summary", "start", "end", "recurrence", "status", "visibility", "sendUpdates", "sendNotifications",
		     "conferenceData", "transparency", "guestsCanInviteOthers", "guestsCanModify", "guestsCanSeeOtherGuests":
			if json_write(out, field.value, nil) != .None {return false}
		case "attendees":
			if field.value.kind != .Array {
				if json_write(out, field.value, nil) != .None {return false}
				break
			}
			if !put(out, "[") {return false}
			for &member, i in field.value.members {
				if i != 0 {
					if !put(out, ",") {return false}
				}
				address, ok := json_string(&member.value, "email")
				if !ok {address = "(email omitted)"}
				if json_write(out, {kind = .String, text = address}, nil) != .None {return false}
			}
			if !put(out, "]") {return false}
		case:
			if !put(out, "(included)") {return false}
		}
		if !put(out, "\n") {return false}
	}
	return true
}

saved_bytes_digest :: proc(bytes: []u8) -> (digest: review.Digest) {
	hash: sha2.Context_256
	sha2.init_256(&hash)
	sha2.update(&hash, bytes)
	sha2.final(&hash, digest[:])
	return
}
