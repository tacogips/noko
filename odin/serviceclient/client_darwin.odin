package serviceclient

import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:time"

@(private)
Delivery :: [69]u8

@(private)
Credentials :: struct {
	delivery: Delivery,
	human: Human,
}

@(private)
Read_Guard :: struct {
	request: Request,
	ticket: Ticket,
	credentials: ^Credentials,
	live: Live,
}

@(private)
ref_file :: proc(reference: Identifier) -> [33]u8 {
	name: [33]u8
	local := reference
	copy(name[:], local[:])
	return name
}

@(private)
session_file :: proc(reference: Identifier) -> [41]u8 {
	name: [41]u8
	n := copy(name[:], "session-")
	local := reference
	copy(name[n:], local[:])
	return name
}

@(private)
delivery_read :: proc(p: ^Profile, reference: Identifier, secret: ^Delivery) -> (File_ID, Error) {
	dir := open_at(p.dir, "credentials", {.DIRECTORY})
	if dir < 0 {return {}, .Missing_Credential if posix.errno() == .ENOENT else .Unsafe}
	id, safe := identity(dir, 0o40700)
	delivery: File_ID
	err: Error = .Unsafe
	if safe && named_identity(p.dir, "credentials", id) {
		name := ref_file(reference)
		delivery, err = read_private(dir, cstring(&name[0]), secret[:])
		if !named_identity(p.dir, "credentials", id) {err = .Unsafe}
	}
	closed := posix.close(dir) == .OK
	if !closed {return {}, .Unsafe}
	if err != .None {return {}, err}
	if string(secret[:4]) != "nk1_" || !hex_text(string(secret[4:68])) || secret[68] != '\n' {
		return {}, .Unsafe
	}
	return delivery, .None
}

@(private)
read_credentials :: proc(p: ^Profile, b: ^Binding, credentials: ^Credentials) -> Error {
	delivery, err := delivery_read(p, b.direct.reference, &credentials.delivery)
	if err != .None {return err}
	if delivery != b.delivery || !valid_tag(&p.key, credentials.delivery[:], &b.delivery_tag) {return .Stale}
	session := session_file(b.direct.reference)
	human_bytes := mem.ptr_to_bytes(&credentials.human)
	session_id, issue := read_private(p.dir, cstring(&session[0]), human_bytes)
	if issue != .None {return issue}
	if session_id != b.session || !valid_tag(&p.key, human_bytes, &b.session_tag) ||
	   !token_valid(string(credentials.human.token[:])) || !user_valid(human_user(&credentials.human)) {
		return .Stale
	}
	return .None
}

@(private)
status_current :: proc(p: ^Profile, guard: ^Read_Guard) -> Error {
	if !profile_current(p) || !current_ticket(&p.view, guard.request, guard.ticket) {return .Stale}
	b := &guard.ticket.binding
	probe: Credentials
	defer mem.zero_explicit(&probe, size_of(probe))
	if read_credentials(p, b, &probe) != .None || probe != guard.credentials^ ||
	   !pin_live(b.service) || !pin_live(b.auth) {return .Stale}
	return .None
}

@(private)
enroll_current :: proc(p: ^Profile, guard: ^Read_Guard) -> Error {
	t := &guard.ticket
	b := &t.binding
	if !profile_current(p) || p.id != t.profile || p.lock_id != t.lock ||
	   p.view.incarnation != t.incarnation || p.view.revision != t.revision ||
	   !pin_live(b.service) || !pin_live(b.auth) {return .Stale}
	probe: Delivery
	defer mem.zero_explicit(&probe, size_of(probe))
	id, err := delivery_read(p, b.direct.reference, &probe)
	if err != .None || id != b.delivery || probe != guard.credentials.delivery {return .Stale}
	return .None
}

@(private)
guard_profile :: proc(p: ^Profile, guard: ^Read_Guard, deadline: time.Tick) -> Error {
	err := load_profile_until(p, guard.request.profile, false, deadline)
	if err != .None {return err}
	return enroll_current(p, guard) if guard.request.verb == .Enroll else status_current(p, guard)
}

@(private)
check_guard :: proc(guard: ^Read_Guard, deadline: time.Tick = {}) -> Error {
	if !live_ok(guard.live) {return .Stale}
	p: Profile
	return close_profile(&p, guard_profile(&p, guard, deadline))
}

@(private)
read_initial :: proc(p: ^Profile, r: Request, cred: ^Credentials) -> (Ticket, Error) {
	t, err := resolve(&p.view, r)
	if err != .None {
		if err == .Unenrolled {
			_, reason := delivery_read(p, r.direct.reference, &cred.delivery)
			if reason != .None {return {}, reason}
		}
		return {}, err
	}
	err = read_credentials(p, &t.binding, cred)
	if err != .None {return {}, err}
	return t, .None
}

@(private)
managed_status :: proc(w: ^Wire, g: ^Read_Guard) -> (Facts, Error) {
	b := &g.ticket.binding
	reply, err := exchange(w, .Managed, b.direct.port, b.service, b.direct.generation,
		string(g.credentials.delivery[:68]), g)
	if err != .None {return {}, err}
	return decode_status(reply, b.direct.run)
}

@(private)
human_status :: proc(w: ^Wire, g: ^Read_Guard) -> Error {
	b := &g.ticket.binding
	h := &g.credentials.human
	reply, err := exchange(w, .Auth, b.auth_port, b.auth, 0, string(h.token[:]), g)
	if err != .None {return err}
	return .None if decode_auth(reply, human_user(h)) else .Denied
}

@(private)
read_status :: proc(r: Request, result: ^Result, origin := "", user := "", live := Live{}, activate := false, expected: ^Result = nil, publish: proc(^Result) -> Error = nil) -> Error {
	credentials: Credentials
	wire: Wire
	defer {
		mem.zero_explicit(&credentials, size_of(credentials))
		mem.zero_explicit(&wire, size_of(wire))
	}
	p: Profile
	err := load_profile(&p, r.profile, false)
	t: Ticket
	if err == .None && expected != nil && !matches_view(expected, &p) {err = .Stale}
	if err == .None && activate && expected == nil {err = .Stale}
	if err == .None && origin != "" {
		if !live_enter(live) {err = .Stale}
		else {
			err = recover_pending(&p)
			live_leave(live)
		}
	}
	if err == .None {t, err = read_initial(&p, r, &credentials)}
	err = close_profile(&p, err)
	if err != .None {return err}

	g := Read_Guard{request = r, ticket = t, credentials = &credentials, live = live}
	if origin != "" && human_user(&credentials.human) != user {return .Denied}
	if !pin_live(t.binding.service) || !pin_live(t.binding.auth) {return .Stale}
	err = bound_human_status(&wire, &g, origin)
	if err != .None {return err}
	candidate, reason := managed_status(&wire, &g)
	if reason != .None {return reason}
	err = bound_human_status(&wire, &g, origin)
	if err != .None {return err}
	confirmed, final_reason := managed_status(&wire, &g)
	if final_reason != .None {return final_reason}
	if candidate != confirmed {return .Stale}
	if origin != "" {
		err = bound_human_status(&wire, &g, origin)
		if err != .None {return err}
	}

	err = load_profile(&p, r.profile, false)
	if err == .None {err = status_current(&p, &g)}
	if err == .None && !live_enter(live) {err = .Stale}
	if err == .None {
		if activate {
			use := r
			use.verb = .Use
			err = manage(&p, use, result)
			if err == .None {result.facts = confirmed}
		} else {
			result^ = {revision = t.revision, count = 1, facts = confirmed}
			result.entries[0] = entry_view(&t.binding, p.view.selected)
		}
		if err == .None {take_view(result, &p)}
		live_leave(live)
	}
	if err == .None && publish != nil {err = publish(result)}
	return close_profile(&p, err)
}

// Read exactly two newline-terminated fixed-width values and require EOF.
@(private)
device_frame :: proc(frame: ^[88]u8) -> bool {
	deadline := time.tick_add(time.tick_now(), LIMIT)
	buf: [89]u8
	defer mem.zero_explicit(&buf, size_of(buf))
	used := 0
	for used < len(buf) {
		if !pause_io(0, {.IN}, deadline) {return false}
		n := posix.read(0, &buf[used], uint(len(buf)) - uint(used))
		if n < 0 && (posix.errno() == .EINTR || posix.errno() == .EAGAIN) {continue}
		if n < 0 {return false}
		if n == 0 {
			if used != len(frame) || buf[43] != '\n' || buf[87] != '\n' ||
			   !token_valid(string(buf[:43])) || !token_valid(string(buf[44:87])) {return false}
			copy(frame[:], buf[:used])
			return true
		}
		used += int(n)
	}
	return false
}

@(private)
prepare_enroll :: proc(p: ^Profile, r: Request, delivery: ^Delivery) -> (Ticket, Error) {
	if p.view.count == len(p.view.bindings) || p.view.revision == max(u64) {return {}, .Conflict}
	name := session_file(r.direct.reference)
	if !absent(p.dir, cstring(&name[0])) {return {}, .Conflict}
	for i in 0..<p.view.count {
		if p.view.bindings[i].direct.reference == r.direct.reference {return {}, .Conflict}
	}
	id, err := delivery_read(p, r.direct.reference, delivery)
	if err != .None {return {}, err}
	runtime, valid := process_pin(r.pid)
	auth, auth_valid := process_pin(r.auth_pid)
	if !valid || !auth_valid {return {}, .Unavailable}
	return {
		profile = p.id, lock = p.lock_id, incarnation = p.view.incarnation, revision = p.view.revision,
		binding = {delivery = id, direct = r.direct, service = runtime, auth = auth, auth_port = r.auth_port},
	}, .None
}

@(private)
install_enrollment :: proc(p: ^Profile, g: ^Read_Guard, began: ^bool = nil) -> Error {
	err := enroll_current(p, g)
	if err != .None {return err}
	b := g.ticket.binding
	name := session_file(b.direct.reference)
	if !absent(p.dir, cstring(&name[0])) {return .Conflict}
	if began != nil {began^ = true}
	if p.view.incarnation == {} {
		p.view.version, p.view.profile, p.view.lock = VERSION, p.id, p.lock_id
		random_bytes(&p.view.incarnation, size_of(p.view.incarnation))
		random_bytes(&p.key, size_of(p.key))
		if p.view.incarnation == {} || p.key == {} {return .Unsafe}
		_, key_issue := replace_private(p.dir, KEY_FILE, p.key[:])
		if key_issue != .None {return key_issue}
		err = save_profile(p)
		if err != .None {return err}
	}
	random_bytes(&b.nonce, size_of(b.nonce))
	if b.nonce == {} {return .Unsafe}
	for i in 0..<p.view.count {
		if p.view.bindings[i].nonce == b.nonce {return .Unsafe}
	}
	human_bytes := mem.ptr_to_bytes(&g.credentials.human)
	err = mark_pending(p, b.direct.reference)
	if err != .None {return err}
	b.session, err = replace_private(p.dir, cstring(&name[0]), human_bytes)
	if err != .None {return err}
	b.delivery_tag = tag_bytes(&p.key, g.credentials.delivery[:])
	b.session_tag = tag_bytes(&p.key, human_bytes)
	p.view.bindings[p.view.count] = b
	p.view.count += 1
	p.view.revision += 1
	err = save_profile(p)
	if err != .None {return err}
	err = recover_pending(p)
	if err != .None {return err}
	return .None
}

@(private)
enroll :: proc(r: Request) -> Error {
	frame: [88]u8
	credentials: Credentials
	wire: Wire
	defer {
		mem.zero_explicit(&frame, size_of(frame))
		mem.zero_explicit(&credentials, size_of(credentials))
		mem.zero_explicit(&wire, size_of(wire))
	}
	p: Profile
	err := load_profile(&p, r.profile, true)
	t: Ticket
	if err == .None {err = recover_pending(&p)}
	if err == .None {t, err = prepare_enroll(&p, r, &credentials.delivery)}
	err = close_profile(&p, err)
	if err != .None {return err}
	if !device_frame(&frame) {return .Denied}

	g := Read_Guard{request = r, ticket = t, credentials = &credentials}
	reply, poll_err := exchange(&wire, .Poll, r.auth_port, t.binding.auth, 0, string(frame[:]), &g)
	if poll_err != .None {return poll_err}
	if !decode_auth(reply, r.user, &credentials.human) {return .Denied}
	err = human_status(&wire, &g)
	if err != .None {return err}
	_, result := managed_status(&wire, &g)
	if result != .None {return result}

	err = load_profile(&p, r.profile, false)
	if err == .None {err = install_enrollment(&p, &g)}
	if err == .None {
		entry := &p.view.bindings[p.view.count - 1]
		err = publish_entry(&p.view, entry)
	}
	return close_profile(&p, err)
}

@(private)
manage :: proc(p: ^Profile, r: Request, result: ^Result) -> Error {
	if !profile_current(p) {return .Unsafe}
	if r.verb == .List {
		result^ = {revision = p.view.revision}
		order, count := list_order(&p.view)
		for i in 0..<count {
			result.entries[i] = entry_view(&p.view.bindings[order[i]], p.view.selected)
		}
		result.count = count
		return .None
	}
	index, err := named_index(&p.view, r.name)
	if r.verb == .Save {
		if err == .None {return .Conflict}
		t, reason := resolve(&p.view, r)
		if reason != .None {return reason}
		if t.binding.name != {} {return .Conflict}
		for i in 0..<p.view.count {
			if p.view.bindings[i].direct == r.direct {
				index, err = int(i), .None
				break
			}
		}
	}
	if err != .None {return err}
	entry := p.view.bindings[index]
	if r.verb == .Show {
		result^ = {revision = p.view.revision, count = 1}
		result.entries[0] = entry_view(&entry, p.view.selected)
		return .None
	}
	if p.view.revision == max(u64) {return .Conflict}
	err = recover_pending(p)
	if err != .None {return err}
	if r.verb == .Remove {
		err = mark_pending(p, entry.direct.reference)
		if err != .None {return err}
	}
	p.view.revision += 1
	#partial switch r.verb {
	case .Save:
		entry.name = r.name
		p.view.bindings[index] = entry
	case .Use:
		p.view.selected = r.name
	case .Remove:
		if p.view.selected == r.name {p.view.selected = {}}
		p.view.count -= 1
		for i in index..<int(p.view.count) {p.view.bindings[i] = p.view.bindings[i+1]}
		p.view.bindings[p.view.count] = {}
	case: return .Invalid
	}
	err = save_profile(p)
	if err != .None {return err}
	if r.verb == .Remove {
		err = recover_pending(p)
		if err != .None {return err}
	}
	result^ = {revision = p.view.revision, count = 1}
	result.entries[0] = entry_view(&entry, p.view.selected)
	return .None
}

execute :: proc(request: Request) -> Error {
	result: Result
	switch request.verb {
	case .Enroll: return enroll(request)
	case .Status:
		return read_status(request, &result, publish = publish_status)
	case .Save, .List, .Show, .Use, .Remove:
		p: Profile
		err := load_profile(&p, request.profile, false)
		if err == .None {err = manage(&p, request, &result)}
		if err == .None {
			if request.verb == .List {err = publish_list(&result)}
			else {err = render_entry(result.revision, &result.entries[0])}
		}
		return close_profile(&p, err)
	}
	return .Invalid
}

@(private)
stdout_line :: proc(b: ^strings.Builder) -> Error {
	text := strings.to_string(b^)
	flags := posix.fcntl(1, .GETFL)
	if flags < 0 || posix.fcntl(1, .SETFL, transmute(posix.O_Flags)flags + {.NONBLOCK}) != 0 {return .Output}
	written := write_deadline(1, transmute([]u8)text, time.tick_add(time.tick_now(), LIMIT))
	restored := posix.fcntl(1, .SETFL, flags) == 0
	return .None if written && restored else .Output
}

@(private)
number :: proc(b: ^strings.Builder, v: u64) {
	strings.write_uint(b, uint(v))
}

@(private)
json_name :: proc(b: ^strings.Builder, name: ^Name) {
	if name^ == {} {
		strings.write_string(b, "null")
		return
	}
	strings.write_byte(b, '"')
	strings.write_string(b, name_text(name))
	strings.write_byte(b, '"')
}

@(private)
entry_json :: proc(b: ^strings.Builder, entry: ^Entry) {
	strings.write_string(b, `{"name":`)
	json_name(b, &entry.name)
	selected := entry.selected
	strings.write_string(b, `,"selected":`)
	strings.write_string(b, "true" if selected else "false")
	strings.write_string(b, `,"endpoint":"http://127.0.0.1:`)
	number(b, u64(entry.port))
	strings.write_string(b, `/graphql","instance":"`)
	strings.write_string(b, string(entry.instance[:]))
	strings.write_string(b, `","generation":"`)
	number(b, entry.generation)
	strings.write_string(b, `","runId":"`)
	number(b, entry.run)
	strings.write_string(b, `"}`)
}

@(private)
publish_entry :: proc(s: ^Snapshot, entry: ^Binding) -> Error {
	view := entry_view(entry, s.selected)
	return render_entry(s.revision, &view)
}

@(private)
render_entry :: proc(revision: u64, entry: ^Entry) -> Error {
	line: [512]u8
	b := strings.builder_from_bytes(line[:])
	strings.write_string(&b, `{"viewRevision":"`)
	number(&b, revision)
	strings.write_string(&b, `","entry":`)
	entry_json(&b, entry)
	strings.write_string(&b, "}\n")
	return stdout_line(&b)
}

@(private)
list_order :: proc(s: ^Snapshot) -> ([32]u32, int) {
	order: [32]u32
	count := 0
	for i in 0..<s.count {
		if s.bindings[i].name == {} {continue}
		j := count
		for j > 0 && strings.compare(name_text(&s.bindings[order[j-1]].name), name_text(&s.bindings[i].name)) > 0 {
			order[j] = order[j-1]
			j -= 1
		}
		order[j] = i
		count += 1
	}
	return order, count
}

@(private)
publish_list :: proc(result: ^Result) -> Error {
	line: [32 * 320 + 64]u8
	b := strings.builder_from_bytes(line[:])
	strings.write_string(&b, `{"viewRevision":"`)
	number(&b, result.revision)
	strings.write_string(&b, `","entries":[`)
	for i in 0..<result.count {
		if i > 0 {strings.write_byte(&b, ',')}
		entry_json(&b, &result.entries[i])
	}
	strings.write_string(&b, "]}\n")
	return stdout_line(&b)
}

@(private)
publish_status :: proc(result: ^Result) -> Error {
	entry := &result.entries[0]
	facts := result.facts
	line: [512]u8
	b := strings.builder_from_bytes(line[:])
	strings.write_string(&b, `{"instance":"`)
	strings.write_string(&b, string(entry.instance[:]))
	strings.write_string(&b, `","generation":"`)
	number(&b, entry.generation)
	strings.write_string(&b, `","viewRevision":"`)
	number(&b, result.revision)
	strings.write_string(&b, `","name":`)
	json_name(&b, &entry.name)
	strings.write_string(&b, `,"sessionStatus":{"sessionId":"`)
	number(&b, facts.run)
	strings.write_string(&b, `","revision":"`)
	number(&b, facts.revision)
	strings.write_string(&b, `","terminal":`)
	if facts.cause == .Running {
		strings.write_string(&b, "null")
	} else {
		strings.write_string(&b, `{"cause":"`)
		strings.write_string(&b, cause_name(facts.cause))
		strings.write_string(&b, `"}`)
	}
	strings.write_string(&b, "}}\n")
	return stdout_line(&b)
}
