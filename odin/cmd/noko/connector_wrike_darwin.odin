package main

import "core:crypto/cert_store"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"
import approot "../../approot"
import auth "../../connectors/auth"
import registry "../../connectors/registry"
import transport "../../connectors/transport"
import wrike "../../connectors/wrike"
import reader "../../connectors/wrike/reader"
import spec "../../connectors/wrike/spec"
import writer "../../connectors/wrike/writer"
import flowrun "../../flowrun"
import guides "../../guides"
import operator "../../operator"

@(init, private = "file")
register_wrike_cli :: proc "contextless" () {
	connector_cli_add({spec.FAMILY, connector_wrike_help, connector_wrike_run})
}

@(private = "file")
connector_wrike_help :: proc(args: []string) -> (int, bool) {
	if len(args) < 2 || args[0] != spec.FAMILY {return 0, false}
	if len(args) == 3 && args[1] == "--help" && args[2] == "--operations" {
		return wrike_operations_help(), true
	}
	if len(args) == 4 && args[2] == "--help" && args[3] == "--operation" {
		op := spec.resolve_cli(args[1])
		if op == .Invalid {return wrike_error("invalid operation"), true}
		flowrun.native_ignore_sigpipe()
		id := fmt.tprintf("noko.connector.wrike.%s", spec.get(op).name)
		buffer: [8192]u8
		page, ok := operator.render_service(id, buffer[:])
		return (help_write(string(page)) if ok else 1), true
	}
	if args[len(args)-1] != "--help" {return 0, false}
	op := spec.ID.Invalid
	if len(args) == 3 {
		op = spec.resolve_cli(args[1])
		if op == .Invalid && args[1] != "auth" && args[1] != "query" &&
		   args[1] != "query-file" && args[1] != "operation" {return 0, false}
	} else if len(args) != 2 && !(len(args) == 4 && args[1] == "auth" &&
	           (args[2] == "login" || args[2] == "status" || args[2] == "logout" || args[2] == "refresh")) {
		return 0, false
	}
	flowrun.native_ignore_sigpipe()
	buffer: [8192]u8
	guide, ok := guides.wrike_help(buffer[:], op)
	return (help_write(guide) if ok else 1), true
}

@(private = "file")
wrike_operations_help :: proc() -> int {
	flowrun.native_ignore_sigpipe()
	buffer: [8192]u8
	used := 0
	for i in 0..<spec.COUNT {
		row, ok := operator.service_at(i)
		if !ok || row.label != spec.get(spec.ID(i+1)).name ||
		   !strings.has_prefix(row.id, "noko.connector.wrike.") {return 1}
		for part in ([?]string{row.id, "  ", row.syntax, "\n"}) {
			if len(part) > len(buffer) - used {return 1}
			used += copy(buffer[used:], part)
		}
	}
	if len(guides.WRIKE_WORKFLOW_HELP) > len(buffer) - used {return 1}
	used += copy(buffer[used:], guides.WRIKE_WORKFLOW_HELP)
	return help_write(string(buffer[:used]))
}

@(private)
Wrike_Host :: struct {
	home: string,
	store: auth.Store,
	env: wrike.Env,
	app: posix.FD,
	fixture_time: i64,
}

@(private)
wrike_open_host :: proc(h: ^Wrike_Host, home: string, create: bool, cancel: ^transport.Cancel,
                       test: ^transport.Test_Setup, lifetime: time.Duration) -> bool {
	h^ = {home = home, app = -1}
	fd, opened := approot.open(home, .App, false)
	if opened != .Ready {return false}
	h.app = posix.FD(fd)
	success := false
	defer if !success {posix.close(h.app); h.app = -1}
	owner, known := wrike.owner_of(h.app)
	if !known {return false}
	path_buffer: [approot.MAX_PATH]u8
	root, located := approot.locate(home, .App, path_buffer[:])
	if !located {return false}
	path, path_error := strings.concatenate({root, "/credentials"}, context.temp_allocator)
	if path_error != nil {return false}
	store, stored := auth.open(path, create)
	if stored != .Ok {return false}
	h.store = store
	h.env = {store = &h.store, root = h.app, owner = owner, cancel = cancel, test = test,
	         deadline = time.tick_add(time.tick_now(), lifetime), live_ctx = h, live = wrike_home_live}
	when WRIKE_OFFLINE {
		if test != nil {
			h.env.fixture_cut = wrike_fixture_cut
			if text, exposed := os.lookup_env("NOKO_WRIKE_TEST_NOW", context.temp_allocator); exposed {
				now, ok := strconv.parse_i64(text, 10)
				if !ok || now <= 0 {auth.close(&h.store); return false}
				h.fixture_time = now
				h.env.now_ctx = h
				h.env.now = proc(ctx: rawptr) -> i64 {return (^Wrike_Host)(ctx).fixture_time}
			}
		}
	}
	if !wrike.active(&h.env) {auth.close(&h.store); return false}
	success = true
	return true
}

@(private)
wrike_fixture_cut :: proc(point: string) {
	when WRIKE_OFFLINE {
		if os.get_env("NOKO_WRIKE_TEST_CUT", context.temp_allocator) == point {posix._exit(42)}
	}
}

@(private)
wrike_close_host :: proc(h: ^Wrike_Host) -> bool {
	if h.app < 0 {return true}
	auth.close(&h.store)
	closed := posix.close(h.app)
	h^ = {app = -1}
	return closed == .OK
}

@(private)
wrike_home_live :: proc(ctx: rawptr) -> bool {
	h := (^Wrike_Host)(ctx)
	opened, status := approot.open(h.home, .App, false)
	if status != .Ready {return false}
	owner, ok := wrike.owner_of(posix.FD(opened))
	closed := posix.close(posix.FD(opened))
	return ok && owner == h.env.owner && closed == .OK
}

@(private)
wrike_cancel: transport.Cancel

@(private = "file")
wrike_stop :: proc "c" (_: posix.Signal) {transport.cancel(&wrike_cancel)}

@(private)
wrike_error :: proc(message: string, exit := 2) -> int {
	service_error("noko connector wrike: ", exit)
	service_error(message, exit)
	return service_error("\n", exit)
}

// A test build requires its own trusted fixture CA and maps all permitted
// origins to one loopback TLS peer. This branch is absent in shipped builds.
@(private = "file")
WRIKE_OFFLINE :: #config(NOKO_WRIKE_OFFLINE, false)

@(private = "file")
wrike_test_setup :: proc(setup: ^transport.Test_Setup, roots: ^cert_store.Store,
                         grants: ^[len(spec.HOSTS)]transport.Test_Grant) -> bool {
	port, ok := strconv.parse_uint(os.get_env("NOKO_WRIKE_TEST_PORT", context.temp_allocator), 10)
	path := os.get_env("NOKO_WRIKE_TEST_CA", context.temp_allocator)
	if !ok || port == 0 || port > uint(max(u16)) {return false}
	ca, read := wrike.read_input(-1, path, 64 * 1024, false, context.temp_allocator)
	if !read || cert_store.append_pem(roots, ca) != nil {return false}
	for host, i in spec.HOSTS {grants[i] = {host, {127,0,0,1}, u16(port), false}}
	setup^ = {grants = grants[:], roots = roots}
	return true
}

@(private)
Wrike_Offline_Peer :: struct {
	setup: transport.Test_Setup,
	roots: cert_store.Store,
	grants: [len(spec.HOSTS)]transport.Test_Grant,
	open: bool,
}

@(private)
wrike_offline_open :: proc(peer: ^Wrike_Offline_Peer) -> (^transport.Test_Setup, bool) {
	when WRIKE_OFFLINE {
		cert_store.init(&peer.roots)
		peer.open = true
		if !wrike_test_setup(&peer.setup, &peer.roots, &peer.grants) {
			wrike_offline_close(peer)
			return nil, false
		}
		return &peer.setup, true
	} else {return nil, true}
}

@(private)
wrike_offline_close :: proc(peer: ^Wrike_Offline_Peer) {
	if peer.open {cert_store.destroy(&peer.roots)}
	peer^ = {}
}

@(private = "file")
connector_wrike_run :: proc(args: []string) -> (int, bool) {
	if len(args) == 0 || args[0] != spec.FAMILY {return 0, false}
	if _, present := registry.find(spec.FAMILY); !present {return wrike_error("connector unavailable", 1), true}
	if tracker_connector_selected(args[1:]) {return tracker_connector_main(args[1:]), true}
	selection, parsed := spec.parse(args[1:])
	if !parsed {return wrike_error("invalid arguments"), true}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	context.temp_allocator = a
	home := os.get_env("HOME", a)
	flowrun.native_ignore_sigpipe()

	q: wrike.Query_Options
	m: wrike.Mutation
	id: wrike.Intent_ID
	tag: wrike.Digest
	#partial switch selection.mode {
	case .Read, .Query:
		built := false
		q, built = wrike_query_args(&selection, a)
		if !built || !wrike.validate_query(q) {return wrike_error("invalid query or missing root grant"), true}
	case .Plan, .Apply:
		if selection.seen[.Snapshot] {break}
		ok := false
		m, ok = wrike.mutation_from(&selection, a)
		if !ok {return wrike_error("invalid change or target confirmation"), true}
		if selection.mode == .Apply &&
		   (!wrike.parse_hex(selection.options[.Apply], id[:]) || !wrike.parse_hex(selection.options[.Confirm], tag[:])) {
			return wrike_error("invalid intent ID or confirmation"), true
		}
	case .Status:
		if !wrike.parse_hex(selection.options[.Status], id[:]) ||
		   selection.seen[.Reader_Grant] && spec.get(spec.resolve(selection.options[.Reader_Grant])).role != .Reader {
			return wrike_error("invalid intent ID or reconciliation grant"), true
		}
	}

	posix.signal(.SIGINT, wrike_stop)
	posix.signal(.SIGTERM, wrike_stop)
	if selection.seen[.Snapshot] {return wrike_snapshot_command(home, &selection), true}

	offline: Wrike_Offline_Peer
	test, fixture_ready := wrike_offline_open(&offline)
	if !fixture_ready {return wrike_error("offline TLS fixture required", 1), true}
	defer wrike_offline_close(&offline)
	host: Wrike_Host
	lifetime := 180 * time.Second if selection.mode == .Login else 120 * time.Second
	// Validate the login file against its owner before creating credentials.
	p: wrike.Policy
	login: wrike.Login_Request
	if selection.mode == .Login {
		root, opened := approot.open(home, .App, false)
		if opened != .Ready {return wrike_error("private application root required", 3), true}
		defer posix.close(posix.FD(root))
		valid := false
		p, login, valid = wrike_login_args(posix.FD(root), &selection, a)
		if !valid {return wrike_error("invalid account policy or login settings"), true}
		if selection.seen[.Token_File] {
			raw, read := wrike.read_input(posix.FD(root), selection.options[.Token_File], spec.MAX_TOKEN_RECORD, true, a)
			if !read {return wrike_error("token record refused", 3), true}
			login.token_record = string(raw)
		}
		login.policy = &p
	}
	defer {
		if login.token_record != "" {mem.zero_explicit(raw_data(login.token_record), len(login.token_record))}
		if login.oauth.client_secret != "" {mem.zero_explicit(raw_data(login.oauth.client_secret), len(login.oauth.client_secret))}
		if login.token != "" && !selection.seen[.Access_Token] {
			mem.zero_explicit(raw_data(login.token), len(login.token))
		}
	}
	if !wrike_open_host(&host, home, selection.mode == .Login, &wrike_cancel, test, lifetime) {
		return wrike_error("account store unavailable", 3), true
	}
	defer wrike_close_host(&host)

	o := selection.options
	switch selection.mode {
	case .Login:
		generation, result := wrike.login(&host.env, login)
		if result == .Ok {return wrike_print_generation(generation), true}
		if result == .Denied {return wrike_error("authorization denied", 3), true}
		if result == .Callback {return wrike_error("OAuth callback refused or timed out", 3), true}
		if result == .Exchange {return wrike_error("OAuth token exchange refused", 3), true}
		return wrike_error("login unavailable", 3), true
	case .Account_Status, .Refresh, .Read, .Query:
		binding, state, inspected := wrike.inspect(&host.env, selection.account, o[.Host], a)
		if inspected != .Ok {return wrike_error("account unavailable", 3), true}
		if selection.mode == .Account_Status {
			login_hex: [32]u8
			return help_write(fmt.tprintf("{{\"state\":\"%s\",\"role\":\"%s\",\"host\":\"%s\",\"login\":\"%s\",\"generation\":%d}}\n",
				wrike_account_state(state), spec.role_name(binding.policy.role), binding.policy.host, wrike.hex(binding.auth.login[:], login_hex[:]),
				binding.auth.generation)), true
		}
		if state != .Active {return wrike_error("account requires login", 3), true}
		if selection.mode == .Refresh {
			generation, refreshed := wrike.refresh_profile(&host.env, &binding)
			if !refreshed {return wrike_error("refresh unavailable", 3), true}
			return wrike_print_generation(generation), true
		}
		answer, result := wrike.query(&host.env, &binding, q, a)
		if result == .Publication_Unknown {return wrike_error("file publication outcome unknown", 4), true}
		if result != .Ok {return wrike_error("query unavailable", 3), true}
		return help_write(wrike_line(string(answer))), true
	case .Logout:
		if wrike.logout(&host.env, selection.account, o[.Host], a) != .Ok {return wrike_error("logout unavailable", 3), true}
		return help_write("{\"state\":\"revoked\"}\n"), true
	case .Plan:
		saved, result := wrike.preview(&host.env, &m)
		if result != .Planned {return wrike_error("preview refused", 3), true}
		return wrike_print_preview(&saved, &m), true
	case .Apply:
		receipt := wrike.apply(&host.env, &m, id, tag)
		return wrike_print_receipt(&receipt), true
	case .Status:
		receipt := wrike.status(&host.env, {selection.op, selection.account, o[.Host], id, o[.Reader],
		                                   spec.resolve(o[.Reader_Grant])})
		return wrike_print_receipt(&receipt), true
	case .Invalid: return wrike_error("invalid operation"), true
	}
	return wrike_error("invalid operation"), true
}

@(private)
wrike_line :: proc(text: string) -> string {
	line, err := strings.concatenate({text, "\n"}, context.temp_allocator)
	return line if err == nil else ""
}

@(private = "file")
wrike_account_state :: proc(state: auth.State) -> string {
	switch state {
	case .Absent: return "absent"
	case .Active: return "active"
	case .Rejected: return "rejected"
	case .Revoked: return "revoked"
	}
	return "absent"
}

@(private = "file")
wrike_print_generation :: proc(generation: u64) -> int {
	return help_write(fmt.tprintf("{{\"generation\":%d}}\n", generation))
}

@(private)
wrike_receipt_text :: proc(r: ^wrike.Receipt) -> string {
	state := ""
	switch r.state {
	case .Invalid: state = "invalid"
	case .Planned: state = "planned"
	case .Expired: state = "expired"
	case .Refused: state = "refused"
	case .Authentication: state = "authentication"
	case .Pre_Send: state = "pre_send_failure"
	case .Rejected: state = "rejected"
	case .Pending: state = "accepted_pending"
	case .Completed: state = "completed"
	case .Outcome_Unknown: state = "outcome_unknown"
	case .Already_Consumed: state = "already_consumed"
	case .Stopped: state = "stopped"
	}
	if r.id_size == 0 {return fmt.tprintf("{{\"state\":\"%s\"}}\n", state)}
	if r.id_size < 0 || r.id_size > len(r.id) || !spec.identifier(string(r.id[:r.id_size])) {return ""}
	return fmt.tprintf("{{\"state\":\"%s\",\"id\":\"%s\"}}\n", state, string(r.id[:r.id_size]))
}

@(private)
wrike_print_receipt :: proc(r: ^wrike.Receipt) -> int {
	if help_write(wrike_receipt_text(r)) != 0 {return 1}
	#partial switch r.state {
	case .Completed, .Pending, .Planned: return 0
	case .Outcome_Unknown: return 4
	case .Stopped: return 130
	}
	return 3
}

@(private)
wrike_print_preview :: proc(p: ^wrike.Preview, m: ^wrike.Mutation) -> int {
	id: [32]u8
	tag: [64]u8
	change, _ := m.effect.(writer.Change)
	description, _ := change.description.?
	result, err := json.marshal(struct {
		id, confirmation, operation, role, account, host, target, correlation: string,
		reader_account, reader_grant: string,
		expires: i64,
		effects, added_members, removed_members: int,
		title, description, status, importance, custom_status: string,
		has_description: bool,
		responsibles, followers, add_responsibles, remove_responsibles, shares, add_shares, remove_shares: []string,
	}{
		id = wrike.hex(p.id[:], id[:]), confirmation = wrike.hex(p.confirmation[:], tag[:]),
		operation = spec.get(p.operation).name, role = spec.role_name(p.role),
		account = m.account, host = p.host, target = p.target.id, correlation = p.correlation,
		reader_account = m.reader_account, reader_grant = spec.get(m.reader_grant).name,
		expires = p.expires, effects = 1,
		added_members = len(change.responsibles) + len(change.followers) + len(change.add_responsibles) +
		                len(change.shares) + len(change.add_shares),
		removed_members = len(change.remove_responsibles) + len(change.remove_shares),
		title = change.title, description = description, status = change.status, importance = change.importance,
		custom_status = change.custom_status, has_description = change.description != nil,
		responsibles = change.responsibles, followers = change.followers,
		add_responsibles = change.add_responsibles, remove_responsibles = change.remove_responsibles,
		shares = change.shares, add_shares = change.add_shares, remove_shares = change.remove_shares,
	}, {}, context.temp_allocator)
	if err != nil {return 1}
	return help_write(wrike_line(string(result)))
}

@(private = "file")
wrike_setting :: proc(canonical, legacy: string, allocator: mem.Allocator) -> string {
	if value, present := os.lookup_env(canonical, allocator); present {return value}
	return os.get_env(legacy, allocator)
}

@(private = "file")
wrike_login_args :: proc(root: posix.FD, s: ^spec.Selection, a: mem.Allocator) -> (wrike.Policy, wrike.Login_Request, bool) {
	owner, known := wrike.owner_of(root)
	raw, read := wrike.read_input(root, s.options[.Policy], 16 * 1024, true, a)
	if !known || !read {return {}, {}, false}
	p, valid := wrike.decode_policy(string(raw), owner, a)
	if !valid || p.account != s.account || p.host != s.options[.Host] ||
	   spec.role_name(p.role) != s.options[.Role] {return {}, {}, false}
	r := wrike.Login_Request{}
	base := wrike_setting("WRIKE_API_BASE_URL", "WRIKE_GATEWAY_API_BASE_URL", a)
	expected, joined := strings.concatenate({"https://", p.host, "/api/v4"}, a)
	if joined != nil || base != "" && base != expected {return {}, {}, false}
	if p.kind == .Token {
		if !s.seen[.Token_File] {
			r.token = s.options[.Access_Token]
			if r.token == "" {r.token = wrike_setting("WRIKE_ACCESS_TOKEN", "WRIKE_GATEWAY_ACCESS_TOKEN", a)}
			if r.token == "" {return {}, {}, false}
		}
	} else {
		if s.seen[.Token_File] || s.seen[.Access_Token] {return {}, {}, false}
		port_text := wrike_setting("WRIKE_OAUTH_CALLBACK_PORT", "WRIKE_GATEWAY_OAUTH_CALLBACK_PORT", a)
		port: uint
		if port_text != "" {
			ok := false
			port, ok = strconv.parse_uint(port_text, 10)
			if !ok || port > uint(max(u16)) {return {}, {}, false}
		}
		client := wrike_setting("WRIKE_API_CLIENT_ID", "WRIKE_GATEWAY_API_CLIENT_ID", a)
		if client != p.client {return {}, {}, false}
		r.oauth = {
			host = p.host, client = client,
			client_secret = wrike_setting("WRIKE_API_CLIENT_SECRET", "WRIKE_GATEWAY_API_CLIENT_SECRET", a),
			callback_port = u16(port),
		}
		r.open_url = proc(_: rawptr, url: string) -> bool {return help_write(wrike_line(url)) == 0}
	}
	return p, r, true
}

@(private = "file")
wrike_query_file :: proc(path: string, a: mem.Allocator) -> (string, bool) {
	if !strings.has_prefix(path, "/") {
		cwd, err := os.get_working_directory(a)
		if err != nil {return "", false}
		full, joined := strings.concatenate({cwd, "/", path}, a)
		if joined != nil {return "", false}
		bytes, loaded := wrike.read_input(-1, full, spec.MAX_DOCUMENT, false, a)
		return string(bytes), loaded
	}
	bytes, loaded := wrike.read_input(-1, path, spec.MAX_DOCUMENT, false, a)
	return string(bytes), loaded
}

@(private)
wrike_query_args :: proc(s: ^spec.Selection, a: mem.Allocator) -> (wrike.Query_Options, bool) {
	o := s.options
	q := wrike.Query_Options{grants = s.grants, sink_grant = o[.Sink_Grant]}
	if s.mode == .Read {
		direct, typed := wrike.direct_request(s)
		if !typed {return {}, false}
		doc, vars, built := reader.direct(direct, o[.Select], a)
		if !built {return {}, false}
		q.document, q.variables, q.single = doc, vars, true
		return q, true
	}
	q.operation, q.variables = o[.Operation], o[.Variables]
	if s.seen[.Variables_File] {
		vars, read := wrike_query_file(o[.Variables_File], a)
		if !read {return {}, false}
		q.variables = vars
	}
	if s.seen[.Destination] && o[.Destination] != q.sink_grant {return {}, false}
	if s.op != .Invalid {
		doc, built := wrike.operation_document(s.op, o[.Select], q.variables, a)
		if !built {return {}, false}
		q.document, q.single = doc, true
	} else if s.seen[.Query_File] {
		doc, read := wrike_query_file(o[.Query_File], a)
		if !read {return {}, false}
		q.document = doc
	} else {q.document = o[.Select]}
	return q, true
}
