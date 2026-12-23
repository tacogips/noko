#+build darwin
package webhost

// The key settings adapter beside the other HTTP handlers. Authority stays in
// localweb, decisions in websettings and storage in websettings/local.

import "core:mem"
import "core:sys/posix"
import "core:time"
import lw "../localweb"
import ws "../websettings"
import wsl "../websettings/local"

// The explicit startup opt-in. Disabled keeps the historical replies.
Settings :: struct {
	enabled, writable: bool,
}

// Beside the inventory scope, so the overview scan is unaffected.
@(private)
SETTINGS_DIR :: "web-settings"
@(private)
SETTINGS_FORBIDDEN :: `{"error":"settings_forbidden"}`
@(private)
F_GETPATH :: 50

@(private)
Settings_Host :: struct {
	config:  Settings,
	store:   wsl.Store,
	port:    u16,
	control: ^Control, // borrowed for the serving lifetime
}

// Open or create the profile's private store below ~/.noko. state is that
// directory already opened privately.
@(private)
settings_mount :: proc(settings: ^Settings_Host, state: i32, profile: string) -> bool {
	parent := open_dir(state, SETTINGS_DIR, true)
	if parent < 0 {return false}
	defer close_fd(parent)
	dir := open_dir(parent, profile, true)
	if dir < 0 {return false}
	defer close_fd(dir)
	path: [1024]u8
	if posix.fcntl(posix.FD(dir), transmute(posix.FCNTL_Cmd)i32(F_GETPATH), &path) != 0 {return false}
	n := 0
	for n < len(path) && path[n] != 0 {n += 1}
	if n == len(path) {return false}
	store, err := wsl.open(string(path[:n]))
	settings.store = store
	return err == .None
}

@(private)
settings_refusal :: proc(code: ws.Code) -> lw.Reply {
	return gate_reply(ws.code_status[code], ws.code_body[code])
}

// One completely framed, authorized request. buf receives the document and may
// hold the one-time token, so the caller wipes it.
@(private)
settings_reply :: proc(settings: ^Settings_Host, route: lw.Settings_Route, body: []u8, buf: []u8) -> lw.Reply {
	if !control_authority(settings.control) {return gate_reply(403, SETTINGS_FORBIDDEN)}
	now := time.time_to_unix(time.now())
	switch route {
	case .None:
	case .Api_Keys_Read:
		if len(body) != 0 {return settings_refusal(.Invalid)}
		state: ws.State
		if wsl.read(&settings.store, &state) != .None {return settings_refusal(.Unavailable)}
		return gate_reply(200, ws.render_list(buf, &state))
	case .Api_Keys_Issue:
		request, ok := ws.parse_issue(body, now)
		if !ok {return settings_refusal(.Invalid)}
		token: [ws.TOKEN_LEN]u8
		defer mem.zero_explicit(&token, size_of(token))
		record, revision, code := wsl.issue(&settings.store, request, now, &token)
		if code != .Created {return settings_refusal(code)}
		return gate_reply(ws.code_status[code], ws.render_issued(buf, record, string(token[:]), revision))
	case .Api_Keys_Policy:
		require, ok := ws.parse_policy(body)
		if !ok {return settings_refusal(.Invalid)}
		revision, code := wsl.set_policy(&settings.store, require)
		if code != .Ok {return settings_refusal(code)}
		return gate_reply(200, ws.render_policy(buf, require, revision))
	case .Api_Keys_Revoke:
		id, ok := ws.parse_revoke(body)
		if !ok {return settings_refusal(.Invalid)}
		record, revision, code := wsl.revoke(&settings.store, ws.text_of(&id), now)
		if code != .Ok {return settings_refusal(code)}
		return gate_reply(200, ws.render_revoked(buf, record, revision))
	case .Server_Open:
		status, code := ws.project_server_open(body, settings.config.enabled, settings.port)
		if code != .Ok {return settings_refusal(code)}
		return gate_reply(200, ws.render_server_open(buf, status))
	}
	return gate_reply(500, `{"error":"internal"}`)
}

// Stage the reply from an owned document that is wiped before release. True
// when the connection is finished.
@(private)
settings_answer :: proc(host: ^Host, c: ^Connection) -> bool {
	buf, err := make([]u8, ws.DOCUMENT_MAX, host.allocator)
	if err != nil {
		respond(c, gate_reply(503, UNAVAILABLE))
		return true
	}
	defer {
		mem.zero_explicit(raw_data(buf), len(buf))
		delete(buf, host.allocator)
	}
	reply := settings_reply(&host.settings, c.settings_route, c.body[:], buf)
	return stage_reply(c, reply, len(reply.body) + RESPONSE_HEAD_MAX, UNAVAILABLE, host.allocator)
}

// Settings authority and the smaller body cap, settled before 100 Continue.
// True when finished.
@(private)
settings_gate :: proc(host: ^Host, c: ^Connection, head: ^Head, gate: lw.Gate) -> bool {
	verdict := lw.settings_authorized(
		gate,
		host.profile,
		host.settings.config.writable,
		c.settings_route,
		head.headers[:head.count],
	)
	switch verdict {
	case .Allowed:
	case .Invalid_Csrf:
		refuse(c, .Invalid_Csrf)
		return true
	case .Forbidden:
		respond(c, gate_reply(403, SETTINGS_FORBIDDEN))
		return true
	}
	if c.remaining > lw.SETTINGS_BODY_MAX {
		refuse(c, .Body_Too_Large)
		return true
	}
	c.cap = lw.SETTINGS_BODY_MAX
	return !reserve_body(c, c.cap if c.chunked else c.remaining, host.allocator)
}
