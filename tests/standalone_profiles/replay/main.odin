package main

// Replays Select.qnt traces through the public production decisions of
// odin/flowrun. Nothing is computed from the expected side. Each parse step
// builds the argv of the operator row from the recorded input alone, calls
// decide_standalone, then standalone_admit with the agent nodes the input
// names, and each dispatch asks standalone_effect_ok. Decision, route, model and
// dispatch eligibility are compared after every step. Lifecycle fields are
// decoded and ignored here. check.py compares them with real host events.

import "core:mem"
import "core:os"

import q "../../../vendor/raven/quint-odin"
import fr "../../../odin/flowrun"

STORE_BYTES :: 160

Input :: struct {
	count:                                   int,
	route, launcher, model, grant_model:     string,
	complete:                                bool,
	paths, nodes, effect, kind:              string,
}

Action :: struct {
	op:    string,
	input: Input,
}

Observed :: struct {
	decision, route, model: string,
	dispatch_ok:            bool,
}

Store :: struct {
	buf: [STORE_BYTES]u8,
	n:   int,
}

// Copies s whole, or clears and fails. Never keeps a view into decoded memory.
store_set :: proc(st: ^Store, s: string) -> (string, bool) {
	st.n = 0
	if len(s) > len(st.buf) {
		return "", false
	}
	copy(st.buf[:len(s)], s)
	st.n = len(s)
	return string(st.buf[:st.n]), true
}

// State is replayed in place. The grant borrows from the stores and literals
// below, which stay valid until it is cleared.
State :: struct {
	actual:        Observed,
	grant:         fr.Grant,
	have_grant:    bool,
	route_s:       Store,
	launcher_s:    Store,
	model_s:       Store,
	grant_model_s: Store,
}

state_clear :: proc(s: ^State) {
	s^ = State{}
}

FIELDS := [?]string{
	"input", "op", "phase", "decision", "reason", "route", "model", "starts", "joins", "stopped", "published",
	"dispatch_ok",
}
INPUT_FIELDS := [?]string{
	"count", "route", "launcher", "model", "grant_model", "complete", "paths", "nodes", "effect", "kind",
}

str :: proc(r: q.Record, key: string) -> (string, q.Decode_Error) {
	return q.expect_string(q.field_value(r, key))
}

boolean :: proc(r: q.Record, key: string) -> (bool, q.Decode_Error) {
	return q.expect_bool(q.field_value(r, key))
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (x: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, FIELDS[:]) or_return
	x.op = str(row, "op") or_return
	r := q.expect_record(q.field_value(row, "input")) or_return
	q.require_exact_fields(r, INPUT_FIELDS[:]) or_return
	x.input.count = q.expect_int(q.field_value(r, "count"), int) or_return
	x.input.route = str(r, "route") or_return
	x.input.launcher = str(r, "launcher") or_return
	x.input.model = str(r, "model") or_return
	x.input.grant_model = str(r, "grant_model") or_return
	x.input.complete = boolean(r, "complete") or_return
	x.input.paths = str(r, "paths") or_return
	x.input.nodes = str(r, "nodes") or_return
	x.input.effect = str(r, "effect") or_return
	x.input.kind = str(r, "kind") or_return
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (x: Observed, err: q.Decode_Error) {
	x.decision = str(row, "decision") or_return
	x.route = str(row, "route") or_return
	x.model = str(row, "model") or_return
	x.dispatch_ok = boolean(row, "dispatch_ok") or_return
	return
}

init :: proc(s: ^State, x: Action) -> bool {
	if x.op != "init" {
		return false
	}
	state_clear(s)
	return true
}

cleanup :: proc(s: ^State) {
	state_clear(s)
}

route_name :: proc(r: fr.Grant_Route) -> string {
	switch r {
	case .Claude_Code:   return "claude"
	case .Codex:         return "codex"
	case .Antigravity:   return "agy"
	case .Pi_Rpc:        return "pi-rpc"
	case .Cursor_Acp:    return "cursor-acp"
	case .Kiro_Acp:      return "kiro-acp"
	case .OpenCode_Acp:  return "opencode-acp"
	case .Muse_Acp:      return "muse-acp"
	case .Http_Turn:     return "http-turn"
	}
	return ""
}

grant_route_of :: proc(name: string) -> (fr.Grant_Route, bool) {
	switch name {
	case "codex": return .Codex, true
	case "agy":   return .Antigravity, true
	}
	return fr.parse_grant_profile(name)
}

// The production rule is checked against these two fixed node names.
BOUND_NODE :: "n"
OTHER_NODE :: "zz"

nodes_for :: proc(kind: string) -> (nodes: []string, ok: bool) {
	@(static) same := [2]string{BOUND_NODE, BOUND_NODE}
	@(static) later := [2]string{BOUND_NODE, OTHER_NODE}
	@(static) other := [1]string{OTHER_NODE}
	switch kind {
	case "same":  return same[:], true
	case "none":  return nil, true
	case "later": return later[:], true
	case "other": return other[:], true
	}
	return nil, false
}

// Rebuild the operator argv of one input. Strings come from the state stores
// and literals only, so the parsed grant stays valid.
build_args :: proc(s: ^State, i: Input, out: ^[dynamic]string) -> bool {
	route, ok1 := store_set(&s.route_s, i.route)
	launcher, ok2 := store_set(&s.launcher_s, i.launcher)
	model, ok3 := store_set(&s.model_s, i.model)
	grant_model, ok4 := store_set(&s.grant_model_s, i.grant_model)
	if !(ok1 && ok2 && ok3 && ok4) {
		return false
	}
	if i.count == 0 {
		append(out, "/f.json")
		return true
	}
	scratch := "/s"
	if i.paths == "overlap" {
		scratch = "/w/s"
	}
	append(out, "--authorize-launch")
	switch i.route {
	case "codex":
		append(out, "--codex", "/x/codex", "--trusted-profile", "--home", "/w/h")
	case "agy":
		append(out, "--antigravity", "/x/agy", "--scratch-root", scratch)
	case:
		append(out, "--protocol", route, "--grant-launcher", launcher, "--executable", "/x/p",
			"--scratch-root", scratch, "--grant-model", grant_model)
	}
	append(out, "--workdir", "/w", "--model", model)
	if i.complete {
		append(out, "--node", BOUND_NODE)
	}
	if i.count == 2 {
		if i.route == "codex" {
			append(out, "--antigravity", "/x/agy")
		} else {
			append(out, "--codex", "/x/codex")
		}
	}
	append(out, "/f.json")
	return true
}

parse :: proc(s: ^State, i: Input) -> bool {
	nodes, nodes_ok := nodes_for(i.nodes)
	if !nodes_ok || i.count < 0 || i.count > 2 {
		return false
	}
	args := make([dynamic]string, context.temp_allocator)
	if !build_args(s, i, &args) {
		return false
	}
	req, code := fr.decide_standalone(args[:])
	admit := code == .None && req.has_grant && req.grant.standalone.active
	if admit {
		g := req.grant
		admit = fr.standalone_admit(&g, nodes)
	}
	if i.count == 2 {
		// Two operator offers go to the production selection itself. The first
		// one must never win.
		route, known := grant_route_of(i.route)
		if known {
			one := fr.Offer {
				route       = route,
				complete    = i.complete,
				launcher    = string(s.launcher_s.buf[:s.launcher_s.n]),
				model       = string(s.model_s.buf[:s.model_s.n]),
				grant_model = string(s.grant_model_s.buf[:s.grant_model_s.n]),
				node_id     = BOUND_NODE,
			}
			offers := [2]fr.Offer{one, one}
			_, picked := fr.standalone_select(offers[:], nodes)
			admit = admit || picked
			if picked {
				req.grant = fr.Grant{route = route, standalone = fr.Standalone{active = true, node_id = BOUND_NODE, model = one.model}}
			}
		}
	}
	a := &s.actual
	a.dispatch_ok = false
	if admit {
		s.grant, s.have_grant = req.grant, true
		a.decision = "admit"
		a.route = route_name(req.grant.route)
		a.model = req.grant.standalone.model if len(req.grant.standalone.model) > 0 else req.grant.model
	} else {
		s.grant, s.have_grant = {}, false
		a.decision, a.route, a.model = "deny", "", ""
	}
	return true
}

dispatch :: proc(s: ^State, effect: string) -> bool {
	node := BOUND_NODE if effect == "bound" else OTHER_NODE
	if !s.have_grant {
		return false
	}
	s.actual.dispatch_ok = fr.standalone_effect_ok(&s.grant, fr.Effect{kind = .Agent, node_id = node})
	return true
}

step :: proc(s: ^State, x: Action) -> bool {
	switch x.op {
	case "parse":
		return parse(s, x.input)
	case "dispatch":
		return dispatch(s, x.input.effect)
	case "cancel", "settle", "join":
		// Lifecycle events change no production decision.
		return true
	}
	return false
}

compare :: proc(s: ^State, e: Observed, diffs: ^[dynamic]q.Field_Diff) -> bool {
	a := s.actual
	ok := q.check_field(diffs, "decision", e.decision, a.decision)
	ok = q.check_field(diffs, "route", e.route, a.route) && ok
	ok = q.check_field(diffs, "model", e.model, a.model) && ok
	ok = q.check_field(diffs, "dispatch_ok", e.dispatch_ok, a.dispatch_ok) && ok
	return ok
}

action_name :: proc(a: Action) -> string {
	return a.op
}

main :: proc() {
	os.exit(q.run_cli(q.Driver(State, Observed, Action){
		name            = "standalone-select",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = init,
		apply_step      = step,
		compare         = compare,
		cleanup         = cleanup,
		action_name     = action_name,
	}))
}
