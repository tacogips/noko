package main

// Composition of the local profile commands: localconfig for admission and
// publication, runhost for the real read-only session receipt path. Reports
// use schema 1 with a fixed field order; JSON is a single escaped stdout
// object, including for operational failures.

import aicli "../../aicli"
import approot "../../approot"
import lc "../../localconfig"
import pdfcli "../../pdfcli"
import runhost "../../runhost"
import st "../../runstore"

Builder :: struct {
	buf:      [8192]u8,
	n:        int,
	overflow: bool,
}

b_put :: proc(b: ^Builder, s: string) {
	if b.n + len(s) > len(b.buf) {
		b.overflow = true
		return
	}
	copy(b.buf[b.n:], s)
	b.n += len(s)
}

b_str :: proc(b: ^Builder) -> string {
	return string(b.buf[:b.n])
}

HEX_DIGITS := "0123456789abcdef"

// JSON string with escapes; bytes >= 0x80 are validated UTF-8 inputs.
b_json :: proc(b: ^Builder, s: string) {
	b_put(b, "\"")
	for i in 0 ..< len(s) {
		c := s[i]
		switch {
		case c == '"': b_put(b, "\\\"")
		case c == '\\': b_put(b, "\\\\")
		case c < 0x20 || c == 0x7f:
			esc := [6]u8{'\\', 'u', '0', '0', HEX_DIGITS[c >> 4], HEX_DIGITS[c & 15]}
			b_put(b, string(esc[:]))
		case:
			one := [1]u8{c}
			b_put(b, string(one[:]))
		}
	}
	b_put(b, "\"")
}

b_u64_str :: proc(b: ^Builder, v: u64, quoted: bool) {
	digits: [20]u8
	if quoted {b_put(b, "\"")}
	b_put(b, lc.format_u64(&digits, v))
	if quoted {b_put(b, "\"")}
}

Report :: struct {
	data:     Builder, // JSON object body without braces
	text:     Builder, // success text, or the report for validate and doctor
	has_data: bool,
	// Failures print the report text on stdout (validate, doctor) when set.
	text_on_failure: bool,
}

reason_message :: proc(reason: string) -> string {
	switch reason {
	case "bad_locator": return "the profile directory must be an absolute canonical path"
	case "bad_profile": return "the profile name is not valid"
	case "bad_key": return "unknown setting key"
	case "bad_value": return "invalid setting value"
	case "bad_revision": return "invalid expected revision"
	case "bad_run_id": return "invalid session id"
	case "missing": return "profile or settings not found"
	case "invalid": return "settings are invalid"
	case "unsafe": return "profile storage is not private, or is linked"
	case "exists": return "profile settings already exist"
	case "stale_revision": return "expected revision does not match the stored revision"
	case "revision_exhausted": return "revision cannot be incremented"
	case "rollback": return "settings revision moved backwards or changed"
	case "busy": return "profile is locked by another writer"
	case "uncertain_durability": return "published, but durability is uncertain; reopen before retrying"
	case "not_ready": return "not ready; see the report"
	}
	return "input or output error"
}

write_stdout :: proc(s: string) -> bool {
	return pdfcli.write_all(.Out, s)
}

write_stderr :: proc(s: string) -> bool {
	return pdfcli.write_all(.Err, s)
}

// Emit one report. reason is the stable reason text; code the exit status.
emit :: proc(a: Local_Args, r: ^Report, reason: string, code: int) -> int {
	ok := code == 0
	out: Builder
	if a.json {
		b_put(&out, "{\"schema\":1,\"operation\":")
		b_json(&out, op_name(a.op))
		b_put(&out, ok ? ",\"ok\":true" : ",\"ok\":false")
		b_put(&out, ",\"reason\":")
		b_json(&out, reason)
		b_put(&out, ",\"data\":")
		if r.has_data {
			b_put(&out, "{")
			b_put(&out, b_str(&r.data))
			b_put(&out, "}")
		} else {
			b_put(&out, "null")
		}
		b_put(&out, "}\n")
		if out.overflow || r.data.overflow || !write_stdout(b_str(&out)) {
			_ = write_stderr("noko: error: writing the result failed\n")
			return 1
		}
		return code
	}
	if r.text.overflow {
		_ = write_stderr("noko: error: writing the result failed\n")
		return 1
	}
	if ok || r.text_on_failure {
		if !write_stdout(b_str(&r.text)) {
			_ = write_stderr("noko: error: writing the result failed\n")
			return 1
		}
	}
	if !ok {
		b_put(&out, "noko: error: ")
		b_put(&out, op_name(a.op))
		b_put(&out, ": ")
		b_put(&out, reason_message(reason))
		b_put(&out, "\n")
		_ = write_stderr(b_str(&out))
	}
	return code
}

fail_lc :: proc(a: Local_Args, r: lc.Reason) -> int {
	rep: Report
	return emit(a, &rep, lc.reason_text(r), lc.reason_exit(r))
}

fail_usage :: proc() -> int {
	_ = write_stderr("noko: error: usage (see --help)\n")
	return 2
}

local_main :: proc(group: string, args: []string) -> int {
	// The storage report has its own grammar. Every other doctor form keeps
	// the profile parser below.
	if group == "doctor" && len(args) > 0 && args[0] == "storage" {
		return doctor_storage_main(args[1:])
	}
	// Live status and reload are chosen before any local locator is resolved.
	if group == "environment" && environment_live_selected(args) {
		return environment_live_main(args)
	}
	// Without profile flags the config subcommands work on the default
	// config.toml. Every profile form keeps the parser below.
	if group == "config" && config_file_selected(args) {
		return config_file_main(args)
	}
	a, ok := parse_local(group, args)
	if !ok {return fail_usage()}
	if a.help {
		if !write_stdout(help_text(group)) {
			_ = write_stderr("noko: error: writing the result failed\n")
			return 1
		}
		return 0
	}
	rep: Report
	if a.op == .Version {
		b_put(&rep.text, "noko " + aicli.VERSION + " (odin)\n")
		b_put(&rep.data, "\"version\":")
		b_json(&rep.data, aicli.VERSION)
		rep.has_data = true
		return emit(a, &rep, "ok", 0)
	}
	loc: lc.Locator
	defaulted := a.op == .Doctor && !a.have_root
	if defaulted {
		home := process_home()
		if approot.choose(false, home) == .No_Home {return fail_lc(a, .Bad_Locator)}
		// A refused HOME leaves an invalid locator. do_doctor reports it.
		loc, _ = default_profile_locator(home, PROVIDER_DEFAULT_ACTOR)
	} else {
		lr: lc.Reason
		loc, lr = lc.resolve(a.root, a.name)
		if lr != .None {return fail_lc(a, lr)}
	}
	switch a.op {
	case .Path: return do_path(a, &loc)
	case .Init: return do_init(a, &loc)
	case .Show: return do_show(a, &loc)
	case .Validate: return do_validate(a, &loc)
	case .Set: return do_set(a, &loc)
	case .Status, .Reload: return do_environment(a, &loc)
	case .Session: return do_session(a, &loc)
	case .Doctor: return do_doctor(a, &loc, defaulted)
	case .None, .Version: return fail_usage()
	}
	return fail_usage()
}

put_revision_field :: proc(r: ^Report, rev: u64) {
	b_put(&r.data, "\"revision\":")
	b_u64_str(&r.data, rev, true)
}

do_path :: proc(a: Local_Args, loc: ^lc.Locator) -> int {
	rep: Report
	buf: [lc.MAX_PATH_BYTES + 1]u8
	path, ok := lc.join_path(buf[:], lc.locator_root(loc), lc.locator_name(loc), lc.SETTINGS_NAME)
	if !ok {return fail_lc(a, .Bad_Locator)}
	b_put(&rep.data, "\"settings\":")
	b_json(&rep.data, path)
	rep.has_data = true
	b_put(&rep.text, path)
	b_put(&rep.text, "\n")
	return emit(a, &rep, "ok", 0)
}

do_init :: proc(a: Local_Args, loc: ^lc.Locator) -> int {
	s, r := lc.init(loc)
	rep: Report
	if s.revision != 0 {
		put_revision_field(&rep, s.revision)
		rep.has_data = true
	}
	if r == .None {
		b_put(&rep.text, "initialized profile at revision 1\n")
	}
	return emit(a, &rep, lc.reason_text(r), lc.reason_exit(r))
}

// Effective path of one data leaf as a report entry.
put_effective :: proc(rep: ^Report, loc: ^lc.Locator, s: ^lc.Settings, key: lc.Key) -> bool {
	leaf, source := lc.effective(s, key)
	buf, base_buf: [lc.MAX_PATH_BYTES + 1]u8
	base, based := lc.data_root(loc, base_buf[:])
	if !based {return false}
	path, ok := lc.join_path(buf[:], base, lc.locator_name(loc), leaf)
	if !ok {return false}
	name := lc.key_name(key)
	src := source == .Default ? "default" : "settings"
	b_put(&rep.data, "\"")
	b_put(&rep.data, name)
	b_put(&rep.data, "\":{\"value\":")
	b_json(&rep.data, leaf)
	b_put(&rep.data, ",\"source\":\"")
	b_put(&rep.data, src)
	b_put(&rep.data, "\",\"path\":")
	b_json(&rep.data, path)
	b_put(&rep.data, "}")
	b_put(&rep.text, "effective ")
	b_put(&rep.text, name)
	b_put(&rep.text, ": ")
	b_put(&rep.text, leaf)
	b_put(&rep.text, " (")
	b_put(&rep.text, src)
	b_put(&rep.text, ") ")
	b_put(&rep.text, path)
	b_put(&rep.text, "\n")
	return true
}

put_stored :: proc(rep: ^Report, s: ^lc.Settings) {
	b_put(&rep.data, "\"stored\":{")
	first := true
	for key in ([]lc.Key{.Run_Store, .Artifact_Root}) {
		leaf := s.run_store
		if key == .Artifact_Root {leaf = s.artifact_root}
		if leaf.n == 0 {continue}
		if !first {b_put(&rep.data, ",")}
		first = false
		b_put(&rep.data, "\"")
		b_put(&rep.data, lc.key_name(key))
		b_put(&rep.data, "\":")
		b_json(&rep.data, lc.leaf_string(&leaf))
		b_put(&rep.text, lc.key_name(key))
		b_put(&rep.text, ": ")
		b_put(&rep.text, lc.leaf_string(&leaf))
		b_put(&rep.text, "\n")
	}
	b_put(&rep.data, "}")
}

do_show :: proc(a: Local_Args, loc: ^lc.Locator) -> int {
	s, r := lc.inspect(loc)
	if r != .None {return fail_lc(a, r)}
	rep: Report
	b_put(&rep.data, "\"profile\":")
	b_json(&rep.data, lc.locator_name(loc))
	b_put(&rep.data, ",")
	put_revision_field(&rep, s.revision)
	b_put(&rep.data, ",")
	b_put(&rep.text, "profile: ")
	b_put(&rep.text, lc.locator_name(loc))
	b_put(&rep.text, "\nrevision: ")
	b_u64_str(&rep.text, s.revision, false)
	b_put(&rep.text, "\n")
	put_stored(&rep, &s)
	if a.effective {
		b_put(&rep.data, ",\"effective\":{")
		if !put_effective(&rep, loc, &s, .Run_Store) {return fail_lc(a, .Bad_Locator)}
		b_put(&rep.data, ",")
		if !put_effective(&rep, loc, &s, .Artifact_Root) {return fail_lc(a, .Bad_Locator)}
		b_put(&rep.data, "}")
	}
	rep.has_data = true
	return emit(a, &rep, "ok", 0)
}

do_validate :: proc(a: Local_Args, loc: ^lc.Locator) -> int {
	s, r := lc.inspect(loc)
	rep: Report
	present := r == .None || r == .Invalid || r == .Unsafe
	valid := r == .None
	b_put(&rep.data, "\"present\":")
	b_put(&rep.data, present ? "true" : "false")
	b_put(&rep.data, ",\"valid\":")
	b_put(&rep.data, valid ? "true" : "false")
	b_put(&rep.data, ",\"revision\":")
	if valid {
		b_u64_str(&rep.data, s.revision, true)
	} else {
		b_put(&rep.data, "null")
	}
	rep.has_data = true
	b_put(&rep.text, "present: ")
	b_put(&rep.text, present ? "yes\n" : "no\n")
	b_put(&rep.text, "valid: ")
	b_put(&rep.text, valid ? "yes\n" : "no\n")
	b_put(&rep.text, "reason: ")
	b_put(&rep.text, lc.reason_text(r))
	b_put(&rep.text, "\n")
	rep.text_on_failure = true
	return emit(a, &rep, lc.reason_text(r), lc.reason_exit(r))
}

do_set :: proc(a: Local_Args, loc: ^lc.Locator) -> int {
	key := lc.key_of(a.key)
	if key == .None {return fail_lc(a, .Bad_Key)}
	if !lc.valid_leaf(a.value) {return fail_lc(a, .Bad_Value)}
	expected, rok := lc.parse_revision(a.expected_text)
	if !rok {return fail_lc(a, .Bad_Revision)}
	s, r := lc.set(loc, key, a.value, expected)
	rep: Report
	if s.revision != 0 {
		b_put(&rep.data, "\"key\":")
		b_json(&rep.data, lc.key_name(key))
		b_put(&rep.data, ",")
		put_revision_field(&rep, s.revision)
		rep.has_data = true
	}
	if r == .None {
		b_put(&rep.text, "updated ")
		b_put(&rep.text, lc.key_name(key))
		b_put(&rep.text, "; revision ")
		b_u64_str(&rep.text, s.revision, false)
		b_put(&rep.text, "\n")
	}
	return emit(a, &rep, lc.reason_text(r), lc.reason_exit(r))
}

// Admit the local environment in this process. Reload additionally rereads
// once, which must be an identical, monotonic admission.
admit :: proc(loc: ^lc.Locator, again: bool) -> (state: lc.State, r: lc.Reason) {
	state = lc.open_state(loc^)
	r = lc.reload(&state)
	if r == .None && again {r = lc.reload(&state)}
	return
}

do_environment :: proc(a: Local_Args, loc: ^lc.Locator) -> int {
	state, r := admit(loc, a.op == .Reload)
	if r != .None {return fail_lc(a, r)}
	snap, _ := lc.current(&state)
	rep: Report
	b_put(&rep.data, "\"scope\":\"local\",\"live\":false,\"profile\":")
	b_json(&rep.data, lc.locator_name(loc))
	b_put(&rep.data, ",")
	put_revision_field(&rep, snap.settings.revision)
	for key in ([]lc.Key{.Run_Store, .Artifact_Root}) {
		leaf, source := lc.effective(&snap.settings, key)
		b_put(&rep.data, ",\"")
		b_put(&rep.data, lc.key_name(key))
		b_put(&rep.data, "\":{\"value\":")
		b_json(&rep.data, leaf)
		b_put(&rep.data, ",\"source\":\"")
		b_put(&rep.data, source == .Default ? "default" : "settings")
		b_put(&rep.data, "\"}")
	}
	if a.op == .Reload {b_put(&rep.data, ",\"reloaded\":true")}
	rep.has_data = true
	b_put(&rep.text, "scope: local (this process only; no daemon contacted)\nprofile: ")
	b_put(&rep.text, lc.locator_name(loc))
	b_put(&rep.text, "\nrevision: ")
	b_u64_str(&rep.text, snap.settings.revision, false)
	b_put(&rep.text, "\n")
	if a.op == .Reload {b_put(&rep.text, "reloaded: yes\n")}
	return emit(a, &rep, "ok", 0)
}

// The real read-only action: resolve the admitted run store and read a
// confirmed session receipt through runhost with the native output.
do_session :: proc(a: Local_Args, loc: ^lc.Locator) -> int {
	id, idok := runhost.canonical_run_id(a.id)
	if !idok {
		rep: Report
		return emit(a, &rep, "bad_run_id", 2)
	}
	state, r := admit(loc, false)
	if r != .None {return fail_lc(a, r)}
	snap, _ := lc.current(&state)
	leaf, _ := lc.effective(&snap.settings, .Run_Store)
	pbuf, base_buf: [lc.MAX_PATH_BYTES + 1]u8
	base, based := lc.data_root(loc, base_buf[:])
	if !based {return fail_lc(a, .IO)}
	store, pok := lc.join_path(pbuf[:], base, lc.locator_name(loc), leaf)
	if !pok {return fail_lc(a, .Bad_Locator)}
	digits: [20]u8
	argv: [6]string
	argv[0], argv[1], argv[2], argv[3] = "status", lc.format_u64(&digits, id), "--store", store
	n := 4
	if a.json {
		argv[4], argv[5] = "--output", "json"
		n = 6
	}
	return runhost.session_main(argv[:n])
}

// The first provider change creates the default profile. config init would
// write config.toml instead.
DEFAULT_PROFILE_ADVICE :: "created by the first noko provider change"

advice :: proc(id: lc.Check_Id, status: lc.Check_Status, defaulted: bool) -> string {
	if defaulted && status == .Missing && (id == .Root || id == .Profile || id == .Settings) {
		return DEFAULT_PROFILE_ADVICE
	}
	switch id {
	case .Root:
		switch status {
		case .Ready: return "profile root is a private directory"
		case .Missing: return "create the profile root as an owner-only (0700) directory"
		case .Unsafe, .Invalid: return "correct the profile root: an owner-only (0700) directory without links, aliases or ACLs"
		case .Unchecked, .Unsupported, .Present, .Absent: return ""
		}
	case .Profile:
		switch status {
		case .Ready: return "profile directory is private"
		case .Missing: return "run: noko config init"
		case .Unsafe, .Invalid: return "make the profile directory owner-only (0700), not a link"
		case .Unchecked: return "fix the profile root first"
		case .Unsupported, .Present, .Absent: return ""
		}
	case .Settings:
		switch status {
		case .Ready: return "settings admitted"
		case .Missing: return "run: noko config init"
		case .Invalid: return "settings are malformed; fix or restore the file"
		case .Unsafe: return "settings must be a single-link owner-only (0600) regular file"
		case .Unchecked: return "fix the profile first"
		case .Unsupported, .Present, .Absent: return ""
		}
	case .Run_Store:
		switch status {
		case .Ready: return "run store directory is openable; journal health is not verified"
		case .Missing: return "create the configured run store directory as owner-only (0700); noko does not provision it"
		case .Unsafe, .Invalid: return "correct the run store path: an existing owner-only (0700) directory, not a link"
		case .Unchecked: return "fix the settings first"
		case .Unsupported, .Present, .Absent: return ""
		}
	case .Artifact_Root:
		switch status {
		case .Ready: return "artifact root is a private directory"
		case .Missing: return "optional: create the configured artifact root as owner-only (0700) before inspecting artifacts"
		case .Unsafe, .Invalid: return "correct the artifact root path: an owner-only (0700) directory, not a link"
		case .Unchecked: return "fix the settings first"
		case .Unsupported, .Present, .Absent: return ""
		}
	case .Platform:
		if status == .Ready {return "macOS"}
		return "only macOS is supported"
	case .Sandbox_Tool:
		if status == .Present {return "found by file metadata only; runtime availability is not verified"}
		return "advisory: not found at its fixed system location"
	case .Container_Tool:
		if status == .Present {return "found by file metadata only; runtime availability is not verified"}
		return "advisory: not found at fixed system locations"
	}
	return ""
}

required_check :: proc(id: lc.Check_Id) -> bool {
	switch id {
	case .Root, .Profile, .Settings, .Run_Store, .Platform: return true
	case .Artifact_Root, .Sandbox_Tool, .Container_Tool: return false
	}
	return false
}

do_doctor :: proc(a: Local_Args, loc: ^lc.Locator, defaulted: bool) -> int {
	d := lc.diagnose(loc)
	// An unsafe component above the profile root is never reported as missing.
	if defaulted {
		switch approot.admit(process_home(), .Profiles, false) {
		case .Ready, .Absent:
		case .No_Home: return fail_lc(a, .Bad_Locator)
		case .IO: return fail_lc(a, .IO)
		case .Unsafe:
			d.status[.Root] = .Unsafe
			for id in ([]lc.Check_Id{.Profile, .Settings, .Run_Store, .Artifact_Root}) {d.status[id] = .Unchecked}
			d.has_settings = false
			d.ready = false
		}
	}
	// Cross-check the run store with the real runhost walk criteria. A
	// missing session is expected; a policy or I/O refusal is not ready.
	if d.status[.Run_Store] == .Ready && d.has_settings {
		leaf, _ := lc.effective(&d.settings, .Run_Store)
		pbuf, base_buf: [lc.MAX_PATH_BYTES + 1]u8
		base, based := lc.data_root(loc, base_buf[:])
		store, pok := lc.join_path(pbuf[:], base, lc.locator_name(loc), leaf)
		if !based || !pok {
			d.status[.Run_Store] = .Unsafe
		} else {
			_, sr := runhost.session_read(store, 1)
			if sr == st.Reason.Policy || sr == st.Reason.IO {d.status[.Run_Store] = .Unsafe}
		}
		d.ready = d.ready && d.status[.Run_Store] == .Ready
	}
	rep: Report
	b_put(&rep.data, "\"scope\":\"local\",\"ready\":")
	b_put(&rep.data, d.ready ? "true" : "false")
	b_put(&rep.data, ",\"checks\":[")
	b_put(&rep.text, d.ready ? "doctor: ready\n" : "doctor: not ready\n")
	b_put(&rep.text, "scope: local (no daemon, network, account or provider contacted)\n")
	first := true
	for id in lc.Check_Id {
		status := d.status[id]
		if !first {b_put(&rep.data, ",")}
		first = false
		b_put(&rep.data, "{\"id\":\"")
		b_put(&rep.data, lc.check_name(id))
		b_put(&rep.data, "\",\"status\":\"")
		b_put(&rep.data, lc.status_name(status))
		b_put(&rep.data, "\",\"required\":")
		b_put(&rep.data, required_check(id) ? "true" : "false")
		b_put(&rep.data, ",\"advice\":")
		b_json(&rep.data, advice(id, status, defaulted))
		b_put(&rep.data, "}")
		b_put(&rep.text, lc.check_name(id))
		b_put(&rep.text, ": ")
		b_put(&rep.text, lc.status_name(status))
		b_put(&rep.text, " - ")
		b_put(&rep.text, advice(id, status, defaulted))
		b_put(&rep.text, "\n")
	}
	b_put(&rep.data, "]")
	rep.has_data = true
	rep.text_on_failure = true
	if d.ready {return emit(a, &rep, "ok", 0)}
	return emit(a, &rep, "not_ready", 1)
}
