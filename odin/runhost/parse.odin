package runhost

// Pure argv boundary for the durable prefix. `noko workflow run` without a
// leading --store never reaches here (cmd/noko keeps it on the standalone
// path, malformed tails included). Grant syntax, path/model checks, option
// order within a suffix, defaults and bounds are flowrun.decide's, reused
// verbatim for the run suffix and for grant-only parsing on resume.

import fr "../flowrun"
import ms "../modelswitch"
import rp "../runprogress"
import "core:unicode/utf8"

@(private)
no_nul :: proc(s: string) -> bool {
	for i in 0 ..< len(s) {
		if s[i] == 0 {
			return false
		}
	}
	return true
}

// Canonical unsigned decimal 1..max(u64): no leading zeros, no sign, and the
// multiply is guarded before it runs.
canonical_run_id :: proc(s: string) -> (u64, bool) {
	if len(s) == 0 || !no_nul(s) {
		return 0, false
	}
	if len(s) > 1 && s[0] == '0' {
		return 0, false
	}
	v: u64
	for i in 0 ..< len(s) {
		c := s[i]
		if c < '0' || c > '9' {
			return 0, false
		}
		d := u64(c - '0')
		if v > (max(u64) - d) / 10 {
			return 0, false
		}
		v = v * 10 + d
	}
	return v, v != 0
}

// ROOT spelling: absolute, at most 1023 UTF-8 bytes, no NUL, no empty, dot
// or dot-dot components, no trailing slash (except "/" itself, which is
// then refused as a store root by the private-directory checks).
root_spelling_ok :: proc(s: string) -> bool {
	if len(s) == 0 || len(s) > 1023 || s[0] != '/' || !no_nul(s) || !utf8.valid_string(s) {
		return false
	}
	if s == "/" {
		return true
	}
	if s[len(s) - 1] == '/' {
		return false
	}
	start := 1
	for start < len(s) {
		end := start
		for end < len(s) && s[end] != '/' {
			end += 1
		}
		comp := s[start:end]
		if len(comp) == 0 || comp == "." || comp == ".." {
			return false
		}
		start = end + 1
	}
	return true
}

@(private)
verb_operation :: proc(verb: string) -> (Operation, bool) {
	switch verb {
	case "run": return .Run, true
	case "status": return .Status, true
	case "cancel": return .Cancel, true
	case "resume": return .Resume, true
	case "reconcile": return .Reconcile, true
	}
	return .Run, false
}

// Exactly 64 lowercase hex digits. Nothing is partially filled on failure.
@(private)
hex32_parse :: proc(s: string) -> (out: [32]u8, ok: bool) {
	if len(s) != 64 {
		return {}, false
	}
	for i in 0 ..< 32 {
		hi, hok := hex_nibble(s[2 * i])
		lo, lok := hex_nibble(s[2 * i + 1])
		if !hok || !lok {
			return {}, false
		}
		out[i] = hi << 4 | lo
	}
	return out, true
}

// Fixed reconcile prefix after --store and --run-id. The order is exact and
// each flag appears once. Returns the number of tokens consumed.
@(private)
RECONCILE_FLAGS :: [6]string{"--revision", "--digest", "--operation", "--dispatch-revision", "--dispatch-digest", "--confirm-failure"}

@(private)
parse_reconcile_prefix :: proc(rest: []string, args: ^Reconcile_Args) -> (used: int, ok: bool) {
	flags := RECONCILE_FLAGS
	if len(rest) < 11 {
		return 0, false
	}
	for k in 0 ..< 5 {
		if rest[2 * k] != flags[k] {
			return 0, false
		}
	}
	if rest[10] != flags[5] {
		return 0, false
	}
	head_rev, rev_ok := canonical_run_id(rest[1])
	head_digest, hd_ok := hex32_parse(rest[3])
	operation, op_ok := hex32_parse(rest[5])
	dispatch_rev, dr_ok := canonical_run_id(rest[7])
	dispatch_digest, dd_ok := hex32_parse(rest[9])
	if !rev_ok || !hd_ok || !op_ok || !dr_ok || !dd_ok {
		return 0, false
	}
	args^ = {head_revision = head_rev, head_digest = head_digest, operation = operation, dispatch_revision = dispatch_rev, dispatch_digest = dispatch_digest}
	return 11, true
}

parse_request :: proc(verb: string, tail: []string) -> (Request, Parse_Kind) {
	if media_selected(tail) {
		if len(tail) < 4 || tail[0] != "--store" || (verb != "run" && verb != "resume") {
			return {}, .Usage
		}
		op := Operation.Run if verb == "run" else .Resume
		selection := Request{op = op}
		buffer: [40]string
		rest, ok := strip_media(&selection, tail[4:], buffer[4:])
		if !ok || selection.media_grant == "" {return {}, .Usage}
		copy(buffer[:4], tail[:4])
		req, kind := parse_request_ordinary(verb, buffer[:4 + len(rest)])
		if kind != .Ok {return {}, .Usage}
		req.media_grant = selection.media_grant
		if !media_request_ok(req) {return {}, .Usage}
		return req, .Ok
	}
	return parse_request_ordinary(verb, tail)
}

@(private)
parse_request_ordinary :: proc(verb: string, tail: []string) -> (Request, Parse_Kind) {
	// The durable window flag is claimed here (window_admit.odin). It is the
	// only hook, and the rewritten tail comes back through this same parser.
	if win, win_kind, taken := parse_window_flag(verb, tail); taken {
		// This return bypasses the catalog checks below, so refuse its fields here.
		if win_kind == .Ok && (win.has_snapshot || win.inputs.n_pairs != 0 || win.inputs.n_dependencies != 0) {
			return {}, .Usage
		}
		return win, win_kind
	}
	if verb == "continue" {
		return parse_continue_request(tail)
	}
	op, known := verb_operation(verb)
	if !known {
		return {}, .Usage
	}
	req := Request{op = op, verb = verb, max_steps = fr.MAX_BUDGET, deadline_ms = fr.DEFAULT_DEADLINE_MS}
	// Sole --help for each new verb; run --store --help keeps its own form.
	if len(tail) == 1 && tail[0] == "--help" && op != .Run {
		return req, .Help
	}
	if op == .Run && len(tail) == 2 && tail[0] == "--store" && tail[1] == "--help" {
		return req, .Help
	}
	if len(tail) < 4 || tail[0] != "--store" {
		return {}, .Usage
	}
	root := tail[1]
	if len(root) == 0 || root[0] == '-' || !root_spelling_ok(root) {
		return {}, .Usage
	}
	req.root = root
	if tail[2] != "--run-id" {
		return {}, .Usage
	}
	id, id_ok := canonical_run_id(tail[3])
	if !id_ok {
		return {}, .Usage
	}
	req.run_id = id
	rest := tail[4:]
	if social_tail_selected(rest) {
		if !parse_social_tail(&req, rest) {return {}, .Usage}
		return req, .Ok
	}
	// The version two contract is chosen only here, at creation, and only as
	// the first token after the run id. Reopen never reads argv for it.
	if op == .Run && len(rest) > 0 && rest[0] == "--pause-uncertain" {
		req.pause_uncertain = true
		rest = rest[1:]
	}
	if watch_kind, taken := parse_watch(&req, rest); taken {
		if watch_kind != .Ok {return {}, watch_kind}
		return req, watch_kind
	}
	disabled_buf: [WATCH_TAIL_MAX]string
	if op == .Run {
		stripped, ok := strip_watch_disabled(rest, &disabled_buf)
		if !ok {return {}, .Usage}
		rest = stripped
	}
	prompt_buf: [32]string
	if op == .Run || op == .Resume {
		stripped, options, pok := strip_prompt(op, rest, &prompt_buf)
		if !pok {
			return {}, .Usage
		}
		rest = stripped
		req.prompt = options
	}
	progress_buf: [32]string
	if op == .Run {
		stripped, pr, pok := strip_progress(rest, &progress_buf)
		if !pok {
			return {}, .Usage
		}
		rest = stripped
		req.progress = pr
		// Monitored runs and the pause-uncertain contract never combine.
		if req.progress.enabled && req.pause_uncertain {
			return {}, .Usage
		}
	}
	// Before the catalog options, whose buffer is smaller than the longest
	// command with every state allowance.
	state_buf: [STATE_TOKENS]string
	if op == .Run || op == .Resume {
		stripped, grant, found, sok := strip_state(rest, &state_buf)
		if !sok {
			return {}, .Usage
		}
		rest = stripped
		req.state, req.state_grant = found, grant
	}
	cat_buf: [32]string
	if op == .Run || op == .Resume {
		stripped, cok := catalog_options(&req, rest, &cat_buf)
		if !cok {
			return {}, .Usage
		}
		rest = stripped
		if req.progress.enabled && req.has_snapshot {
			return {}, .Usage // monitored and catalog routes are exclusive
		}
		// A catalog binding never carries the version two contract, and a
		// prompt repair never carries a catalog or its inputs.
		has_inputs := req.inputs.n_pairs != 0 || req.inputs.n_dependencies != 0
		if (req.pause_uncertain && req.has_snapshot) || (req.prompt != {} && (req.has_snapshot || has_inputs)) {
			return {}, .Usage
		}
	}
	native_buf: [32]string
	stripped_native, native_ok := strip_native(&req, rest, &native_buf)
	if !native_ok {return {}, .Usage}
	rest = stripped_native
	// The order is fixed (docs/migration/noko-step-union.md section 5.5): each
	// selector decides whether --authorize-launch stays for a later one.
	workflow_buf: [32]string
	if op == .Run || op == .Resume {
		stripped, dir, found, wok := strip_workflows(rest, &workflow_buf)
		// Resume never reads definitions: they are frozen with the run.
		if !wok || found && op != .Run {
			return {}, .Usage
		}
		if found {
			if !selector_modes_ok(&req, stripped) {return {}, .Usage}
			req.workflows, req.workflow_dir = true, dir
		}
		rest = stripped
	}
	// Git options go first: the later selectors count the tokens that remain.
	git_buf: [32]string
	if op == .Run || op == .Resume {
		stripped, g, gok := strip_git(rest, &git_buf)
		if !gok {
			return {}, .Usage
		}
		if g.on {
			if !selector_modes_ok(&req, stripped) {return {}, .Usage}
			req.git = g
		}
		rest = stripped
	}
	container_buf: [32]string
	if op == .Run || op == .Resume {
		stripped, found, cok := strip_containers(rest, &container_buf)
		if !cok {
			return {}, .Usage
		}
		if found {
			if !selector_modes_ok(&req, stripped) {return {}, .Usage}
			req.containers = true
		}
		rest = stripped
	}
	// Before the command selector: it decides who keeps --authorize-launch.
	plugin_buf: [32]string
	if op == .Run || op == .Resume {
		stripped, dir, found, pok := strip_plugins(rest, &plugin_buf)
		if !pok {
			return {}, .Usage
		}
		if found {
			if !selector_modes_ok(&req, stripped) {return {}, .Usage}
			req.plugins, req.plugin_dir = true, dir
		}
		rest = stripped
	}
	command_buf: [32]string
	if op == .Run || op == .Resume {
		stripped, dir, found, cok := strip_commands(rest, &command_buf)
		if !cok {
			return {}, .Usage
		}
		if found {
			if !selector_modes_ok(&req, stripped) {return {}, .Usage}
			req.commands, req.command_dir = true, dir
		}
		rest = stripped
	}
	if req.state && !selector_modes_ok(&req, rest) {
		return {}, .Usage
	}
	if op == .Reconcile {
		used, prefix_ok := parse_reconcile_prefix(rest, &req.reconcile)
		if !prefix_ok {
			return {}, .Usage
		}
		rest = rest[used:]
	}
	if (op == .Run || op == .Resume) && contains_profile_flag(rest) {
		if req.progress.enabled || req.pause_uncertain || req.prompt != {} {
			return {}, .Usage // profiles are an unsupported opt-in combination
		}
		return parse_profile_grants(req, rest)
	}
	// The one authorized alternate model is carried by --allow-model and
	// stripped before flowrun's grant grammar sees the remaining tokens.
	strip_buf: [32]string
	allow: string
	if op == .Run || op == .Resume {
		stripped, a, sok := strip_allow(rest, &strip_buf)
		if !sok {
			return {}, .Usage
		}
		rest = stripped
		allow = a
		// Model switching is not part of the version two contract.
		if req.pause_uncertain && len(allow) != 0 {
			return {}, .Usage
		}
	}
	// The prompt opt-in excludes model switching, and a repair needs its grant.
	if req.prompt != {} && (len(allow) != 0 || len(rest) == 0) {
		return {}, .Usage
	}
	switch op {
	case .Model_Inspect, .Model_Set, .Continue:
		return {}, .Usage
	case .Status, .Cancel:
		if len(rest) != 0 {
			return {}, .Usage
		}
		return req, .Ok
	case .Resume, .Reconcile:
		// Grant-only: reject budget overrides, help and operands before
		// delegating the grant grammar to flowrun.decide with a fixed
		// dummy operand that is never opened.
		for tok in rest {
			if tok == "--max-steps" || tok == "--deadline-ms" || tok == "--help" {
				return {}, .Usage
			}
			if len(tok) == 0 || !no_nul(tok) {
				return {}, .Usage
			}
		}
		dummy: [1]string
		args: []string
		if len(rest) == 0 {
			dummy[0] = "resume-dummy"
			args = dummy[:]
		} else {
			// Copy pointers only: appending the dummy without mutating the
			// caller's argv slice storage is impossible in general, so use
			// a small fixed stack extension when it fits.
			if len(rest) + 1 > 16 {
				return {}, .Usage
			}
			ext: [16]string
			copy(ext[:], rest)
			ext[len(rest)] = "resume-dummy"
			dec, code := fr.decide(ext[:len(rest) + 1])
			if code != .None || dec.help {
				return {}, .Usage
			}
			req.has_grant = dec.has_grant
			req.grant = dec.grant
			if len(allow) != 0 {
				if !req.has_grant || !allow_ok(req.grant, allow) {
					return {}, .Usage
				}
				req.allow_model = allow
			}
			return req, .Ok
		}
		dec, code := fr.decide(args)
		if code != .None || dec.help {
			return {}, .Usage
		}
		req.has_grant = dec.has_grant
		req.grant = dec.grant
		if len(allow) != 0 {
			if !req.has_grant || !allow_ok(req.grant, allow) {
				return {}, .Usage
			}
			req.allow_model = allow
		}
		return req, .Ok
	case .Run:
		// A catalog start has no FILE. A fixed operand stands in so the grant
		// grammar is the same, and a user operand then leaves two and fails.
		ext: [33]string
		args := rest
		if req.has_snapshot {
			copy(ext[:], rest)
			ext[len(rest)] = "catalog-dummy"
			args = ext[:len(rest) + 1]
		}
		dec, code := fr.decide(args)
		if code != .None || dec.help {
			return {}, .Usage
		}
		if !req.has_snapshot {
			req.file = dec.path
		}
		req.max_steps = dec.max_steps
		req.deadline_ms = dec.deadline_ms
		req.has_grant = dec.has_grant
		req.grant = dec.grant
		if len(allow) != 0 {
			if !req.has_grant || !allow_ok(req.grant, allow) {
				return {}, .Usage
			}
			req.allow_model = allow
		}
		if req.prompt != {} && !req.progress.enabled {
			return {}, .Usage
		}
		if req.progress.enabled {
			// A monitored agent turn needs a grant. Model switching is unsupported.
			if !req.has_grant || len(allow) != 0 {
				return {}, .Usage
			}
			if _, st := rp.request_policy(req.progress.stall_s, req.progress.replacements, req.deadline_ms); st != .Ok {
				return {}, .Usage
			}
		}
		return req, .Ok
	}
	return {}, .Usage
}

// Remove at most one `--allow-model NAME` pair. NAME never starts with a dash.
@(private)
strip_allow :: proc(rest: []string, buf: ^[32]string) -> (out: []string, allow: string, ok: bool) {
	if len(rest) > len(buf) {
		return nil, "", false
	}
	n := 0
	i := 0
	for i < len(rest) {
		if rest[i] == "--allow-model" {
			if len(allow) != 0 || i + 1 >= len(rest) {
				return nil, "", false
			}
			v := rest[i + 1]
			if len(v) == 0 || v[0] == '-' || !no_nul(v) {
				return nil, "", false
			}
			allow = v
			i += 2
			continue
		}
		buf[n] = rest[i]
		n += 1
		i += 1
	}
	return buf[:n], allow, true
}

// The alternate needs an explicit, different base and the same token grammar.
@(private)
allow_ok :: proc(g: fr.Grant, allow: string) -> bool {
	if len(g.model) == 0 || allow == g.model {
		return false
	}
	alt := g
	alt.model = allow
	return fr.grant_valid(&alt)
}

@(private)
model_token_ok :: proc(s: string) -> bool {
	if len(s) == 0 || len(s) > fr.MAX_MODEL_BYTES || !no_nul(s) {
		return false
	}
	g := fr.Grant{executable = "/x", working_dir = "/x", home = "/x", model = s}
	return fr.grant_valid(&g)
}

@(private)
step_token_ok :: proc(s: string) -> bool {
	return len(s) >= 1 && len(s) <= 128 && s[0] != '-' && no_nul(s) && utf8.valid_string(s)
}

// Durable model verbs. `sub` is "inspect" or "set"; tail follows it. Pure:
// nothing is opened and every extra, duplicate or oversized input is usage.
parse_model_request :: proc(sub: string, tail: []string) -> (Request, Parse_Kind) {
	op: Operation
	switch sub {
	case "inspect": op = .Model_Inspect
	case "set": op = .Model_Set
	case: return {}, .Usage
	}
	req := Request{op = op, verb = operation_name(op)}
	if len(tail) == 1 && tail[0] == "--help" {
		return req, .Help
	}
	i := 0
	have_store, have_id, have_rev, have_model, have_profile := false, false, false, false, false
	for i < len(tail) {
		name := tail[i]
		if i + 1 >= len(tail) {
			return {}, .Usage
		}
		v := tail[i + 1]
		if len(v) == 0 || !no_nul(v) {
			return {}, .Usage
		}
		switch name {
		case "--store":
			if have_store || v[0] == '-' || !root_spelling_ok(v) {
				return {}, .Usage
			}
			have_store = true
			req.root = v
		case "--run-id":
			id, ok := canonical_run_id(v)
			if have_id || !ok {
				return {}, .Usage
			}
			have_id = true
			req.run_id = id
		case "--if-revision":
			if op != .Model_Set || have_rev || len(v) > 2 || (len(v) == 2 && v[0] == '0') {
				return {}, .Usage
			}
			n := 0
			for k in 0 ..< len(v) {
				if v[k] < '0' || v[k] > '9' {
					return {}, .Usage
				}
				n = n * 10 + int(v[k] - '0')
			}
			if n > 64 {
				return {}, .Usage
			}
			have_rev = true
			req.if_revision = u32(n)
		case "--model":
			if op != .Model_Set || have_model || !model_token_ok(v) {
				return {}, .Usage
			}
			have_model = true
			req.model = v
		case "--profile":
			pid, pok := ms.profile_parse(v)
			if op != .Model_Set || have_profile || !pok {
				return {}, .Usage
			}
			have_profile = true
			req.profile = pid
		case "--step":
			if op != .Model_Set || !step_token_ok(v) || req.step_count >= MAX_MODEL_STEPS {
				return {}, .Usage
			}
			for k in 0 ..< req.step_count {
				if req.steps[k] == v {
					return {}, .Usage
				}
			}
			req.steps[req.step_count] = v
			req.step_count += 1
		case:
			return {}, .Usage
		}
		i += 2
	}
	if !have_store || !have_id {
		return {}, .Usage
	}
	if op == .Model_Set && have_model == have_profile {
		return {}, .Usage // exactly one of --model (legacy) or --profile
	}
	if op == .Model_Set && (!have_rev || req.step_count == 0) {
		return {}, .Usage
	}
	return req, .Ok
}

// false for a run mode that no step selector combines with. rest is what remains
// after the selector took its own tokens.
@(private)
selector_modes_ok :: proc(req: ^Request, rest: []string) -> bool {
	if req.pause_uncertain || req.progress.enabled || req.prompt != {} || req.has_snapshot ||
	   req.inputs.n_pairs != 0 || req.inputs.n_dependencies != 0 || contains_profile_flag(rest) {
		return false
	}
	for token in rest {
		if token == "--allow-model" {return false}
	}
	return true
}
