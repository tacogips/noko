// ITF replay of odin/pluginpolicy/model.qnt through the production store over a
// private fixture under .raven. Each row supplies one operation and inputs.
// Expected file and show bytes are rendered here from model values, and are
// compared with what production wrote and printed.
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import policy "../../../odin/pluginpolicy"
import store "../../../odin/pluginpolicy/local"
import q "../../../vendor/raven/quint-odin"

STATE_VARS := [?]string{"st", "inp"}
S_FIELDS := [?]string{"user", "project", "held", "hscope", "hver", "refusal", "mhas", "mrules", "mauto"}
LAYER_FIELDS := [?]string{"file", "has", "rules", "auto", "ver"}
INP_FIELDS := [?]string{"op", "kind", "scope", "rule", "on", "rel", "clear", "hosts"}

RULES := [?]string{"Bad Rule", "delete", "remove all", "reader digest"}
RELEASE :: "fixture@1.0.0+sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

Action :: struct {
	op, kind, scope:  string,
	rule, rel, hosts: int,
	on, clear:        bool,
}

Layer :: struct {
	file, has:   bool,
	rules:       [3]int,
	count, auto: int,
}

Expected :: struct {
	user, project, merged: Layer,
	refusal:               string,
}

State :: struct {
	root:    string, // owned
	base:    string, // owned
	work:    string, // owned
	held:    store.Snapshot,
	scope:   policy.Scope,
	holding: bool,
	refusal: string,
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

ranged :: proc(v: q.Value, hi: int, detail: string) -> (out: int, err: q.Decode_Error) {
	x := q.expect_int(v, i64) or_return
	if x < 0 || x > i64(hi) {return 0, fault(detail)}
	return int(x), nil
}

decode_layer :: proc(v: q.Value, out: ^Layer) -> (err: q.Decode_Error) {
	r := q.expect_record(v) or_return
	q.require_exact_fields(r, LAYER_FIELDS[:]) or_return
	out.file = q.expect_bool(q.field_value(r, "file")) or_return
	out.has = q.expect_bool(q.field_value(r, "has")) or_return
	out.auto = ranged(q.field_value(r, "auto"), 2, "auto") or_return
	decode_rules(q.field_value(r, "rules"), out) or_return
	return nil
}

decode_rules :: proc(v: q.Value, out: ^Layer) -> (err: q.Decode_Error) {
	list := q.expect_list(v) or_return
	if len(list) > len(out.rules) {return fault("too many rules")}
	for item, i in list {
		out.rules[i] = ranged(item, len(RULES) - 1, "rule") or_return
	}
	out.count = len(list)
	return nil
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (act: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	inp := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(inp, INP_FIELDS[:]) or_return
	act.op = q.expect_string(q.field_value(inp, "op")) or_return
	act.kind = q.expect_string(q.field_value(inp, "kind")) or_return
	act.scope = q.expect_string(q.field_value(inp, "scope")) or_return
	act.rule = ranged(q.field_value(inp, "rule"), len(RULES) - 1, "rule") or_return
	act.rel = ranged(q.field_value(inp, "rel"), 2, "rel") or_return
	act.hosts = ranged(q.field_value(inp, "hosts"), 2, "hosts") or_return
	act.on = q.expect_bool(q.field_value(inp, "on")) or_return
	act.clear = q.expect_bool(q.field_value(inp, "clear")) or_return
	if act.scope != "user" && act.scope != "project" {return act, fault("scope")}
	switch act.op {
	case "start", "hold", "show", "reload":
	case "edit", "commit":
		switch act.kind {
		case "deny", "allow", "auto", "sandbox", "egress", "config_dir":
		case:
			return act, fault("unknown kind")
		}
	case:
		return act, fault("unknown op")
	}
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	st := q.expect_record(q.field_value(row, "st")) or_return
	q.require_exact_fields(st, S_FIELDS[:]) or_return
	decode_layer(q.field_value(st, "user"), &e.user) or_return
	decode_layer(q.field_value(st, "project"), &e.project) or_return
	e.merged.has = q.expect_bool(q.field_value(st, "mhas")) or_return
	e.merged.auto = ranged(q.field_value(st, "mauto"), 2, "mauto") or_return
	decode_rules(q.field_value(st, "mrules"), &e.merged) or_return
	e.refusal = q.expect_string(q.field_value(st, "refusal")) or_return
	return
}

roots :: proc(s: ^State) -> store.Roots {
	// The home has no plugin store, so no release can be proven here.
	return {s.base, s.work, s.root}
}

apply_init :: proc(s: ^State, action: Action) -> bool {
	if action.op != "start" {return false}
	resolved: [posix.PATH_MAX + 1]u8
	got := posix.realpath(".raven", raw_data(resolved[:]))
	if got == nil {return false}
	template: [posix.PATH_MAX + 1]u8
	text := fmt.bprintf(template[:posix.PATH_MAX], "%s/policy replay-XXXXXX", string(got))
	if posix.mkdtemp(raw_data(template[:])) == nil {return false}
	s.root = strings.clone(string(template[:len(text)]))
	s.base = strings.concatenate({s.root, "/xdg"})
	s.work = strings.concatenate({s.root, "/work"})
	for dir in ([]string{s.base, s.work}) {
		c := strings.clone_to_cstring(dir, context.temp_allocator)
		if posix.mkdir(c, transmute(posix.mode_t)u16(0o700)) != .OK {return false}
	}
	s.refusal = "none"
	return true
}

refusal_name :: proc(r: policy.Refusal) -> string {
	switch r {
	case .None:
		return "none"
	case .Usage:
		return "usage"
	case .Project_Relax:
		return "project_relax"
	case .Bad_Plugin_ID:
		return "bad_id"
	case .Bad_Host:
		return "bad_host"
	case .Project_Shadow:
		return "project_shadow"
	case .Release_Changed:
		return "release_changed"
	case .Release_Conflict:
		return "release_conflict"
	case .Bad_Rule:
		return "bad_rule"
	case .Bad_Release:
		return "bad_release"
	case .Sandbox_Approval:
		return "sandbox_approval"
	case .Egress_Approval:
		return "egress_approval"
	case .Sandbox_Revocation:
		return "sandbox_revocation"
	case .Egress_Revocation:
		return "egress_revocation"
	}
	return "unknown"
}

// Commit one modelled request against the given snapshot.
commit :: proc(s: ^State, act: Action, scope: policy.Scope, snapshot: store.Snapshot) -> bool {
	hosts := [?]string{"b.example.test", "a.example.test"}
	r := policy.Request{scope = scope}
	switch act.kind {
	case "deny", "allow":
		r.op = act.kind == "deny" ? .Deny : .Allow
		r.operand = RULES[act.rule]
	case "auto":
		r.op = .Set_Auto_Install
		r.enabled = act.on
	case "sandbox", "egress":
		r.op = act.kind == "sandbox" ? .Set_Sandbox : .Set_Egress
		r.enabled = act.on
		r.has_release = act.rel != 0
		r.operand = act.rel == 1 ? RELEASE : "fixture@1+sha256:00"
		if act.kind == "egress" {
			r.clear = act.clear
			r.hosts = hosts[:act.hosts]
		}
	case "config_dir":
		r.op = .Config_Dir
		r.operand = act.rule == 0 ? "INVALID!" : "fixture"
	case:
		return false
	}
	// config-dir never edits a layer, so only the decision is replayed.
	if r.op == .Config_Dir {
		s.refusal = refusal_name(policy.admit(r))
		return true
	}
	refusal, err := store.commit(roots(s), r, snapshot, context.allocator)
	#partial switch err {
	case .None:
		s.refusal = refusal_name(refusal)
	case .Stale:
		s.refusal = "stale"
	case:
		return false
	}
	return true
}

release_held :: proc(s: ^State) {
	if s.holding {store.destroy_snapshot(&s.held)}
	s.holding = false
}

apply_step :: proc(s: ^State, act: Action) -> bool {
	scope: policy.Scope = act.scope == "user" ? .User : .Project
	switch act.op {
	case "edit":
		snapshot, e := store.prepare(roots(s), scope, context.allocator)
		if e != .None {return false}
		defer store.destroy_snapshot(&snapshot)
		return commit(s, act, scope, snapshot)
	case "hold":
		release_held(s)
		snapshot, e := store.prepare(roots(s), scope, context.allocator)
		if e != .None {return false}
		s.held, s.scope, s.holding = snapshot, scope, true
		s.refusal = "none"
	case "commit":
		if !s.holding || scope != s.scope {return false}
		return commit(s, act, scope, s.held)
	case "show":
		s.refusal = "none"
	case "reload":
		release_held(s)
		s.refusal = "none"
	case:
		return false
	}
	return true
}

// The expected layer bytes, written independently of the production renderer.
rendered :: proc(l: Layer) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "[plugin.exec]\n")
	if l.auto != 0 {
		strings.write_string(&b, l.auto == 1 ? "auto_install = true\n" : "auto_install = false\n")
	}
	if l.has {
		strings.write_string(&b, "denied_commands = [")
		for i in 0 ..< l.count {
			if i > 0 {strings.write_string(&b, ", ")}
			fmt.sbprintf(&b, "\"%s\"", RULES[l.rules[i]])
		}
		strings.write_string(&b, "]\n")
	}
	return strings.to_string(b)
}

// The layer file as it is on disk, or "absent".
on_disk :: proc(path: string) -> string {
	c := strings.clone_to_cstring(path, context.temp_allocator)
	fd := posix.open(c, {})
	if fd < 0 {return "absent"}
	defer posix.close(fd)
	buf := make([]u8, 4096, context.temp_allocator)
	n := posix.read(fd, raw_data(buf), uint(len(buf)))
	if n < 0 {return "unreadable"}
	return string(buf[:n])
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	user := on_disk(strings.concatenate({s.base, "/noko/config.toml"}, context.temp_allocator))
	project := on_disk(strings.concatenate({s.work, "/.noko/config.toml"}, context.temp_allocator))
	ok := q.check_field(diffs, "st.user", e.user.file ? rendered(e.user) : "absent", user)
	ok = q.check_field(diffs, "st.project", e.project.file ? rendered(e.project) : "absent", project) && ok
	text, err := store.show(roots(s), context.allocator)
	defer delete(text)
	want := strings.concatenate({rendered(e.merged), "\n"}, context.temp_allocator)
	ok = q.check_field(diffs, "st.merged", want, text) && ok
	ok = q.check_field(diffs, "st.error", store.Error.None, err) && ok
	ok = q.check_field(diffs, "st.refusal", e.refusal, s.refusal) && ok
	return ok
}

cleanup :: proc(s: ^State) {
	release_held(s)
	delete(s.root)
	delete(s.base)
	delete(s.work)
}

action_name :: proc(a: Action) -> string {
	return a.op
}

main :: proc() {
	driver := q.Driver(State, Expected, Action) {
		name            = "plugin-owner-policy",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
		cleanup         = cleanup,
	}
	os.exit(q.run_cli(driver))
}
