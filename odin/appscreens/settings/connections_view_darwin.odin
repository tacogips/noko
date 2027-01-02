#+build darwin
package settings_screen

import "core:fmt"
import "core:mem"
import "core:slice"
import appshell "../../appshell"
import lc "../../localconfig"
import sc "../../serviceclient"
import screenfence "../fence"
import ui "../../../vendor/emaki/odin/gekko/ui"
import window "../../../vendor/emaki/odin/gekko/window"

@(private)
CONNECTIONS_OPEN :: u8(48)
@(private)
CONNECTIONS_BACK :: u8(49)
@(private)
CONNECTIONS_EDIT :: u8(50)
@(private)
CONNECTIONS_DO :: u8(51)
@(private)
CONNECTIONS_CANCEL :: u8(52)
@(private)
CONNECTIONS_DISCONNECT :: u8(53)
@(private)
CONNECTIONS_ROW :: u8(54)

@(private)
Connections_Scene :: struct {
	opened, editing: bool,
	profile: Connection_Profile,
	form: Connection_Form,
	focused: sc.Name,
	list: appshell.List,
	offer, ticket, submitted: u64,
	action_ticket, action_key: u64,
	hide_detail: bool,
	note: string, // static messages only
}

@(private)
connection_labels := [Connection_Field]string{
	.Managed = "Managed endpoint", .Instance = "Managed instance", .Generation = "Managed generation",
	.Reference = "Private delivery reference", .Run = "Run ID", .Service_PID = "Managed service PID",
	.Auth = "Numeric auth origin", .Auth_PID = "Account service PID", .User = "Expected user",
	.Origin = "Account relying-party origin", .Name = "Saved connection name",
}

@(private)
connection_actions := [Connection_Op]string{
	.Device = "Start Device", .Passkey = "Sign in with passkey", .Direct = "Direct status",
	.Save = "Save as", .List = "List", .Show = "Show", .Use = "Use",
	.Selected = "Selected status", .Remove = "Remove",
}

@(private)
connection_is_busy :: proc(view: ^Connection_View) -> bool {
	return view.phase == .Working || view.phase == .Device || view.phase == .Passkey
}

@(private)
connection_button :: proc(v: ^appshell.View, f: ^appshell.Frame, x, y, width: f32, kind: u8, key: u64, label: string) {
	appshell.frame_button(f, {x, y, width, 29}, {kind, key}, label, 9, v.theme.subtle, v.theme.ink)
}

@(private)
connection_issue :: proc(err: sc.Error) -> string {
	#partial switch err {
	case .None: return "Completed."
	case .Usage, .Malformed_Reference: return "Check the connection fields and exact account origin."
	case .Missing_Credential: return "The private delivery is missing."
	case .Unenrolled: return "Enroll this exact direct target first."
	case .Stale: return "The operation was cancelled or its profile or peer changed."
	case .Missing_Name: return "The saved connection was not found."
	case .No_Selection: return "Choose a saved connection with Use first."
	case .Denied: return "A peer or the authenticator refused this operation."
	case .Unsafe: return "The private state needs inspection before continuing."
	case .Unavailable: return "The required peer or platform authenticator is unavailable."
	case .Conflict: return "This binding already exists or the profile is full."
	case: return "The connection operation failed."
	}
}

@(private)
connection_list_area :: proc(v: ^appshell.View) -> ui.Rect {
	return {v.area.left + 24, v.area.top + 328, v.area.width - 48, max(0, v.area.height - 366)}
}

@(private)
connection_open_allowed :: proc(s: ^Screen_State, data: ^Data) -> bool {
	return data.connections.available && screenfence.key_make(data.stamp, 0) != 0 &&
	       !create_blocks_profiles(s) && s.confirm.phase == .Idle &&
	       s.write_ticket == 0 && s.workers_ticket == 0 && s.local_ticket == 0
}

@(private)
connection_open_draw :: proc(s: ^Screen_State, v: ^appshell.View, f: ^appshell.Frame, data: ^Data) {
	if connection_open_allowed(s, data) {
		connection_button(v, f, v.area.left + v.area.width - 154, v.area.top + 15, 130,
			CONNECTIONS_OPEN, screenfence.key_make(data.stamp, 0), "Connections")
	}
}

@(private)
draw_connections :: proc(s: ^Connections_Scene, v: ^appshell.View, f: ^appshell.Frame, data: ^Data) {
	x, y, width := v.area.left + 24, v.area.top, v.area.width - 48
	appshell.frame_label(f, "Connections", .Title, x, y + 30, width, v.theme.ink)
	connection_button(v, f, x + width - 92, y + 12, 92, CONNECTIONS_BACK, 0, "Settings")
	view := &data.connections
	if !view.available || view.profile != s.profile {
		appshell.frame_label(f, "Select an active private profile in Settings.", .Body, x, y + 64, width, v.theme.ink)
		return
	}
	form := &s.form
	line: [768]u8
	profile := lc.name_string(&s.profile.name)
	appshell.frame_label(f, fmt.bprintf(line[:], "Local profile %s", profile), .Strong, x, y + 58, width, v.theme.ink)
	appshell.frame_label(f, fmt.bprintf(line[:], "Managed %s · PID %s · run %s", field_text(form, .Managed),
		field_text(form, .Service_PID), field_text(form, .Run)), .Body, x, y + 81, width, v.theme.ink)
	appshell.frame_label(f, fmt.bprintf(line[:], "Account %s · PID %s · user %s", field_text(form, .Auth),
		field_text(form, .Auth_PID), field_text(form, .User)), .Body, x, y + 103, width, v.theme.ink)
	appshell.frame_label(f, fmt.bprintf(line[:], "Relying party %s", field_text(form, .Origin)), .Body, x, y + 125, width, v.theme.ink)
	appshell.frame_label(f, fmt.bprintf(line[:], "Instance %s · generation %s · saved name %s", field_text(form, .Instance),
		field_text(form, .Generation), field_text(form, .Name)), .Small, x, y + 146, width, v.theme.ink_secondary)

	key := screenfence.key_make(data.connections_stamp, 0)
	connection_button(v, f, x, y + 156, 130, CONNECTIONS_EDIT, key, "Edit connection")
	connection_button(v, f, x + 138, y + 156, 112, CONNECTIONS_DISCONNECT, key, "Disconnect")
	busy := connection_is_busy(view)
	if busy {
		connection_button(v, f, x + 258, y + 156, 92, CONNECTIONS_CANCEL, key, "Cancel")
		if view.phase == .Device {
			msg := fmt.bprintf(line[:], "Approval code %s · %d seconds remaining", string(view.code[:]), view.seconds)
			appshell.frame_label(f, msg, .Strong, x, y + 223, width, v.theme.ink)
		} else {
			appshell.frame_label(f, "Waiting for the connection operation…", .Body, x, y + 223, width, v.theme.ink)
		}
	} else {
		for op in Connection_Op {
			column, row := int(op) % 5, int(op) / 5
			w := min(153, (width - 24) / 5)
			connection_button(v, f, x + f32(column) * (w + 6), y + 191 + f32(row * 33), w,
				CONNECTIONS_DO, screenfence.key_make(data.connections_stamp, int(op)), connection_actions[op])
		}
	}
	if s.note != "" {
		appshell.frame_label(f, s.note, .Body, x, y + 274, width, v.theme.coral)
	} else if !s.hide_detail && view.phase == .Done {
		appshell.frame_label(f, connection_issue(view.error), .Body, x, y + 274, width, v.theme.ink)
	}
	if !s.hide_detail && view.cleanup != .None {
		msg := "The discarded server session was cleared." if view.cleanup == .Confirmed else "Server session state is unknown. Check with the account administrator."
		appshell.frame_label(f, msg, .Body, x, y + 295, width, v.theme.ink)
	} else if !s.hide_detail && view.detail.count != 0 {
		entry := &view.detail.entries[0]
		name := sc.name_text_native(&entry.name)
		instance := entry.instance
		msg := fmt.bprintf(line[:], "%s 127.0.0.1:%d · %s · generation %d · run %d", name, entry.port, string(instance[:]), entry.generation, entry.run)
		if view.detail.facts.run != 0 {
			facts := view.detail.facts
			cause := "running" if facts.cause == .Running else sc.cause_name(facts.cause)
			msg = fmt.bprintf(line[:], "%s 127.0.0.1:%d · run %d · revision %d · %s", name, entry.port, facts.run, facts.revision, cause)
		}
		appshell.frame_label(f, msg, .Body, x, y + 295, width, v.theme.ink)
	}
	appshell.frame_label(f, "Saved connections", .Strong, x, y + 322, width, v.theme.ink)
	area := connection_list_area(v)
	if !appshell.frame_push_clip(f, area) {return}
	first, end := appshell.list_range(&s.list, area, view.index.count, ROW)
	for i in first..<end {
		entry := &view.index.entries[i]
		r := appshell.list_row(&s.list, area, ROW, i)
		color := v.theme.subtle if entry.name == s.focused else ui.Color{}
		appshell.frame_target(f, r, {CONNECTIONS_ROW, screenfence.key_make(data.connections_stamp, i)}, color)
		label := fmt.bprintf(line[:], "%s · 127.0.0.1:%d · run %d", sc.name_text_native(&entry.name), entry.port, entry.run)
		appshell.frame_label(f, label, .Body, x + 8, r.top + 22, width - 16, v.theme.ink)
	}
	appshell.frame_pop_clip(f)
}

@(private)
connections_dismiss :: proc(s: ^Connections_Scene, v: ^appshell.View, disconnect: bool) {
	appshell.passkey_cancel(v, s.ticket)
	s.ticket, s.offer = 0, 0
	s.action_ticket, s.action_key = 0, 0
	connection_cancel((^Connections)(appshell.connection_services(v)), disconnect)
	s.note = ""
	s.hide_detail = disconnect
	if disconnect {
		mem.zero_explicit(&s.form, size_of(s.form))
		s.focused = {}
	}
}

@(private)
connections_passkey :: proc(s: ^Connections_Scene, v: ^appshell.View, view: ^Connection_View, completion: u64 = 0) {
	c := (^Connections)(appshell.connection_services(v))
	if c == nil {return}
	request: sc.Passkey_Request
	defer mem.zero_explicit(&request, size_of(request))
	if view.phase != .Passkey || view.serial != s.submitted ||
	   !connection_passkey_offer(c, view.serial, &request) {
		appshell.passkey_cancel(v, s.ticket)
		s.ticket = 0
		return
	}
	if completion == 0 && s.offer != view.serial {
		appshell.passkey_cancel(v, s.ticket)
		s.offer = view.serial
		s.ticket = appshell.passkey_start(v, &request)
		if s.ticket == 0 {
			connection_passkey_answer(c, view.serial, .Unavailable, nil)
			return
		}
	}
	if completion != 0 && completion == s.ticket && s.offer == view.serial {
		assertion: sc.Assertion
		defer mem.zero_explicit(&assertion, size_of(assertion))
		err, ready := appshell.passkey_take(v, s.ticket, &assertion)
		if ready {
			connection_passkey_answer(c, view.serial, err, &assertion)
			s.ticket = 0
		}
	}
}

@(private)
screen_passkey_ready :: proc(state: rawptr, v: ^appshell.View, ticket: u64) -> bool {
	s := &((^Screen_State)(state)).connections
	if !s.opened || ticket != s.ticket {return false}
	data, ready := data_of(v)
	if !ready || data.connections.profile != s.profile {
		connections_dismiss(s, v, true)
		s.opened = false
		return true
	}
	connections_passkey(s, v, &data.connections, ticket)
	return false
}

@(private)
connections_post :: proc(s: ^Connections_Scene, v: ^appshell.View, data: ^Data, op: Connection_Op, key: u64) -> bool {
	c := (^Connections)(appshell.connection_services(v))
	if c == nil || s.action_ticket != 0 || connection_is_busy(&data.connections) {return false}
	if !data.connections.index.observed && (op == .Save || op == .Show || op == .Use || op == .Selected || op == .Remove) {
		s.note = "Open List to review the current saved connections."
		return true
	}
	if op == .Passkey && !appshell.passkey_available(v, field_text(&s.form, .Origin)) {
		s.note = "Passkey sign-in is unavailable for this signed app and origin."
		return true
	}
	intent := Connection_Intent{
		form = s.form, op = op, key = key, profile = s.profile, expected = data.connections.index,
	}
	defer mem.zero_explicit(&intent.form, size_of(intent.form))
	id := connection_reserve(c, &intent)
	if id == 0 {
		s.note = "The connection is busy. Try again after it settles."
		return true
	}
	ticket, posted := appshell.connection_post(v, VERB_CONNECTION, key, mem.ptr_to_bytes(&id))
	if !posted {
		connection_abandon(c, id)
		s.note = "The connection action could not be queued."
		return true
	}
	s.action_ticket, s.action_key = ticket, key
	s.submitted, s.hide_detail, s.note = id, true, ""
	return true
}

@(private)
connections_event :: proc(parent: ^Screen_State, v: ^appshell.View, event: appshell.Event) -> bool {
	s := &parent.connections
	data, ready := data_of(v)
	if !s.opened {
		if event.kind == .Click && event.target.kind == CONNECTIONS_OPEN &&
		   ready && connection_open_allowed(parent, data) && appshell.view_presented(v) &&
		   event.target.key == screenfence.key_make(data.stamp, 0) {
			s.opened = true
			s.profile = data.connections.profile
			return true
		}
		return false
	}
	if event.kind == .Hidden || !ready || data.connections.profile != s.profile {
		connections_dismiss(s, v, true)
		s.opened = false
		return true
	}
	#partial switch event.kind {
	case .Data, .Shown:
		if data.connections.serial != 0 && data.connections.serial == s.submitted {
			s.hide_detail = false
		}
		connections_passkey(s, v, &data.connections)
		return event.kind == .Data
	case .Outcome:
		if event.outcome.ticket != s.action_ticket || event.outcome.key != s.action_key || event.outcome.section != v.section {return false}
		s.action_ticket, s.action_key = 0, 0
		if event.outcome.code != u8(Code.Done) {
			s.note = "The connection action was refused. Review the active profile and target."
		}
		return true
	case .Scroll:
		return appshell.list_scroll(&s.list, connection_list_area(v), data.connections.index.count, ROW, event)
	case .Key:
		if event.key == window.KEY_ESCAPE && !event.repeat {
			connections_dismiss(s, v, false)
			return true
		}
	case .Click:
		if s.editing || !appshell.view_presented(v) {return false}
		t := event.target
		switch t.kind {
		case CONNECTIONS_BACK:
			connections_dismiss(s, v, true)
			s.opened = false
		case CONNECTIONS_DISCONNECT:
			if t.key != screenfence.key_make(data.connections_stamp, 0) {return false}
			connections_dismiss(s, v, true)
		case CONNECTIONS_CANCEL:
			if t.key != screenfence.key_make(data.connections_stamp, 0) {return false}
			connections_dismiss(s, v, false)
		case CONNECTIONS_EDIT:
			if t.key != screenfence.key_make(data.connections_stamp, 0) {return false}
			connections_dismiss(s, v, false)
			form := s.form
			defer mem.zero_explicit(&form, size_of(form))
			for field in Connection_Field {form[field].label = connection_labels[field]}
			profile := s.profile
			s.editing = true
			ok := appshell.connection_input(v, slice.enumerated_array(&form))
			s.editing = false
			current, has := data_of(v)
			if ok && has && s.opened && current.connections.profile == profile {
				s.form = form
				s.hide_detail, s.submitted = true, 0
				s.focused, _ = sc.name_from_text(field_text(&form, .Name))
			}
		case CONNECTIONS_ROW:
			i, ok := screenfence.key_open(t.key, data.connections_stamp, data.connections.index.count)
			if !ok || connection_is_busy(&data.connections) {return false}
			s.focused = data.connections.index.entries[i].name
			name := sc.name_text_native(&s.focused)
			field := &s.form[.Name]
			field.bytes = {}
			field.n = copy(field.bytes[:], name)
			s.hide_detail, s.submitted = true, 0
		case CONNECTIONS_DO:
			i, ok := screenfence.key_open(t.key, data.connections_stamp, len(Connection_Op))
			if !ok {return false}
			return connections_post(s, v, data, Connection_Op(i), t.key)
		case: return false
		}
		return true
	case .Open_Key:
	}
	return false
}
