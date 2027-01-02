package publication

import "core:encoding/json"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:strconv"
import "core:sys/posix"

import intent "../../../../odin/connectors/gmailwrite/intent"
import rh "../../../../odin/runhost"

DRAFT_FAMILY :: "gmail.draft_create"
DRAFT_TEST_ARG :: "-tests:main.gmail_draft_loopback_workflow"
DRAFT_NOW :: "GMAIL_DRAFT_WORKFLOW_NOW"
DRAFT_APPLIED :: DRAFT_NOW + "_APPLIED="
DRAFT_CONSUME :: "GMAIL_DRAFT_WORKFLOW_CONSUME_NOW="
DRAFT_EXIT :: "GMAIL_DRAFT_WORKFLOW_EXIT="

// Text borrows the observation arena for the whole trace. The plan is an
// authenticated value, with no open descriptors or key retained across rows.
Draft_Trace :: struct {
	app, id, confirmation, store: json.String,
	plan: intent.Plan,
	claim_owner: json.String,
	claim_seconds: i64,
}

check_draft_row :: proc(op: json.String, inp, raw, state, answer: json.Object, draft: ^Draft_Trace, d: Difference) -> bool {
	family, _ := state["family"].(json.String)
	approval_row := family == DRAFT_FAMILY && op == "approve"
	invocation_row := family == DRAFT_FAMILY && (op == "attempt" || op == "resume")
	for name, value in raw {
		if invocation_row && (name == "launch" || name == "invocation") do continue
		if draft_time_name(name) || has_draft_time(value) {
			return fail(d, "raw", "Gmail invocation time outside its clock and stderr fields")
		}
	}
	_, app_present := raw["draftApp"]
	physical, first_claim := raw["gmailClaim"]
	if app_present != approval_row || (first_claim && !invocation_row) {
		return fail(d, "raw", "misplaced Gmail approval or dispatch evidence")
	}
	if approval_row && !remember_draft(raw, draft, d) {
		return fail(d, "raw.approval", "Gmail preview does not match the authenticated private plan")
	}
	if family != DRAFT_FAMILY do return true
	if draft.app == "" do return fail(d, "raw.approval", "missing original Gmail preview")
	claim, _ := state["claim"].(json.Object)
	claim_owner, _ := claim["owner"].(json.String)
	claim_seconds, _ := claim["seconds"].(json.Integer)
	if invocation_row {
		if "unsupportedClock" in raw do return fail(d, "raw.unsupportedClock", "timed Gmail invocation requires receipts")
		owner, _ := inp["contender"].(json.String)
		proof, _ := inp["confirmation"].(json.String)
		seconds, _ := bigint(inp["seconds"])
		run_id: json.String
		switch owner {
		case "A": run_id = "101"
		case "B": run_id = "202"
		case: return fail(d, "inp.contender", "unknown Gmail run owner")
		}
		// intent.load verifies issued > 0 and issued <= max(i64) - TTL.
		// For -1 we also need a positive time for the wire encoding.
		issued := i64(draft.plan.issued)
		if (seconds != -1 && seconds != 0 && seconds != 299 && seconds != 300) ||
		   (seconds == -1 && issued == 1) {
			return fail(d, "inp.seconds", "Gmail invocation time is outside the wire contract")
		}
		now := issued + seconds
		if !draft_invocation(op, owner, run_id, proof, now, first_claim, raw, answer, draft, d) do return false
		if first_claim {
			if draft.claim_owner != "" || proof != "exact" || !intent.current(&draft.plan, now) ||
			   claim_owner != owner || i64(claim_seconds) != seconds {
				return fail(d, "st.claim.seconds", "first Gmail claim differs from its current witnessed invocation")
			}
			if !draft_claim_matches(physical, owner, run_id, raw, state, claim, draft, d) {
				return fail(d, "st.claim.key", "authenticated Gmail dispatch differs from its approval or physical journal")
			}
			draft.claim_owner, draft.claim_seconds = owner, seconds
		}
	}
	if claim_owner != draft.claim_owner || i64(claim_seconds) != draft.claim_seconds {
		return fail(d, "st.claim.seconds", "Gmail claim time or owner differs from the original witnessed claim")
	}
	return true
}

remember_draft :: proc(raw: json.Object, draft: ^Draft_Trace, d: Difference) -> bool {
	app, app_ok := raw["draftApp"].(json.String)
	approval, approval_ok := raw["approval"].(json.Object)
	id, id_ok := approval["id"].(json.String)
	confirmation, confirmation_ok := approval["confirmation"].(json.String)
	expiry, expiry_ok := approval["expiresAt"].(json.Integer)
	digest: intent.Digest
	if draft.app != "" || !app_ok || !approval_ok || !id_ok || !confirmation_ok ||
	   !expiry_ok || expiry <= intent.TTL || !intent.hex_decode(string(confirmation), digest[:]) {
		return false
	}
	fd, dir, plan, key, opened := load_private_draft(string(app), string(id), d)
	defer mem.zero_explicit(&key, size_of(key))
	if !opened do return false
	dir_closed := posix.close(dir)
	app_closed := posix.close(fd)
	if dir_closed != .OK || app_closed != .OK || plan.confirmation != digest ||
	   i64(plan.issued) != i64(expiry) - intent.TTL || i64(plan.expires) != i64(expiry) {
		return false
	}
	draft.app, draft.id, draft.confirmation, draft.plan = app, id, confirmation, plan
	return true
}

// Reserve both marker names and the override, including malformed occurrences.
// JSON parsing has already bounded nesting before this traversal.
draft_time_name :: proc(text: string) -> bool {
	return strings.contains(text, DRAFT_NOW) || strings.contains(text, "GMAIL_DRAFT_WORKFLOW_CONSUME_NOW")
}

has_draft_time :: proc(value: json.Value) -> bool {
	#partial switch part in value {
	case json.String:
		return draft_time_name(string(part))
	case json.Array:
		for child in part {
			if has_draft_time(child) do return true
		}
	case json.Object:
		for name, child in part {
			if draft_time_name(name) || has_draft_time(child) do return true
		}
	}
	return false
}

draft_text :: proc(value: json.Value) -> json.String {
	text, _ := value.(json.String)
	return text
}

draft_invocation :: proc(op, owner, run_id, proof: json.String, now: i64, first_claim: bool,
                         raw, answer: json.Object, draft: ^Draft_Trace, d: Difference) -> bool {
	launches, _ := raw["launch"].(json.Object)
	launch, _ := launches[string(owner)].(json.Object)
	invocations, _ := raw["invocation"].(json.Object)
	invocation, _ := invocations[string(owner)].(json.Object)
	if len(launches) != 1 || len(launch) == 0 || len(invocations) != 1 || len(invocation) != 3 {
		return fail(d, "raw.invocation", "expected one launch and result for the input contender")
	}
	for name, value in launch {
		if name != "clock" && (draft_time_name(name) || has_draft_time(value)) {
			return fail(d, "raw.launch", "Gmail invocation time outside launch.clock")
		}
	}
	if !draft_launch_arguments(op, run_id, proof, launch, draft) {
		return fail(d, "raw.launch.workflowArgs", "expected selected Gmail test and exact workflow arguments")
	}
	clock, _ := launch["clock"].(json.Object)
	clock_text, clock_ok := clock[DRAFT_NOW].(json.String)
	if len(clock) != 1 || !clock_ok || !draft_time_is(string(clock_text), now) {
		return fail(d, "raw.launch.clock", "override differs from approval issue time plus input offset")
	}
	code, exit_ok := invocation["exit"].(json.Integer)
	reported, _ := answer["exitCode"].(json.Integer)
	stdout, stdout_ok := invocation["stdout"].(json.String)
	stderr, stderr_ok := invocation["stderr"].(json.String)
	if !exit_ok || code != reported || (code != 0 && code != 1 && code != 42) ||
	   !stdout_ok || !stderr_ok || draft_time_name(string(stdout)) || strings.contains(string(stdout), DRAFT_EXIT) ||
	   !draft_stderr(string(stderr), now, first_claim, code) {
		return fail(d, "raw.invocation.stderr", "invalid applied, consume or embedded exit receipt")
	}
	return true
}

draft_launch_arguments :: proc(op, run_id, proof: json.String, launch: json.Object, draft: ^Draft_Trace) -> bool {
	argv, _ := launch["argv"].(json.Array)
	if len(argv) != 2 || draft_text(argv[1]) != DRAFT_TEST_ARG do return false
	binary, _ := argv[0].(json.String)
	if !filepath.is_abs(string(binary)) || strings.index_byte(string(binary), 0) >= 0 do return false
	args, _ := launch["workflowArgs"].(json.Array)
	start := op == "attempt"
	verb: json.String = "run" if start else "resume"
	rights_at := 7 if start else 5
	if len(args) != rights_at + 7 || draft_text(args[0]) != verb || draft_text(args[1]) != "--store" ||
	   draft_text(args[3]) != "--run-id" || draft_text(args[4]) != run_id {
		return false
	}
	store, _ := args[2].(json.String)
	if !filepath.is_abs(string(store)) || strings.index_byte(string(store), 0) >= 0 ||
	   (draft.store != "" && draft.store != store) {
		return false
	}
	if start {
		token, _ := args[6].(json.String)
		if draft_text(args[5]) != "--catalog-snapshot" || !draft_snapshot(token, &draft.plan) do return false
	}
	confirm_buffer: [64]byte
	confirmation := draft.confirmation
	switch proof {
	case "exact":
	case "foreign":
		copy(confirm_buffer[:], string(confirmation))
		confirm_buffer[0] = '1' if confirm_buffer[0] == '0' else '0'
		confirmation = json.String(string(confirm_buffer[:]))
	case: return false
	}
	for want, i in ([?]json.String{
		"--authorize-launch", "--connector-grant", DRAFT_FAMILY + "@draft-review",
		"--connector-apply", draft.id, "--connector-confirm", confirmation,
	}) {
		if draft_text(args[rights_at + i]) != want do return false
	}
	draft.store = store
	return true
}

draft_snapshot :: proc(token: json.String, plan: ^intent.Plan) -> bool {
	coord, ok := rh.catalog_token_parse(string(token))
	if !ok || coord.authority != plan.subject.snapshot_authority || u64(coord.sequence) != u64(plan.subject.sequence) {
		return false
	}
	variable_id: [128]u8
	copy(variable_id[:], coord.id)
	return variable_id == plan.subject.snapshot_id
}

draft_time_is :: proc(text: string, now: i64) -> bool {
	if len(text) < 1 || len(text) > 19 || text[0] == '0' do return false
	for i in 0 ..< len(text) {
		if text[i] < '0' || text[i] > '9' do return false
	}
	value, parsed := strconv.parse_i64(text, 10)
	return parsed && value == now
}

draft_stderr :: proc(stderr: string, now: i64, first_claim: bool, code: json.Integer) -> bool {
	remaining := stderr
	applied, consumed, exited := false, false, false
	for len(remaining) > 0 {
		line := remaining
		newline := strings.index_byte(remaining, '\n')
		terminated := newline >= 0
		remaining = ""
		if terminated {
			line, remaining = line[:newline], line[newline+1:]
		}
		switch {
		case strings.has_prefix(line, DRAFT_APPLIED):
			if !terminated || applied || exited || !draft_time_is(line[len(DRAFT_APPLIED):], now) do return false
			applied = true
		case strings.has_prefix(line, DRAFT_CONSUME):
			if !terminated || !applied || consumed || exited || !draft_time_is(line[len(DRAFT_CONSUME):], now) do return false
			consumed = true
		case strings.has_prefix(line, DRAFT_EXIT):
			value := line[len(DRAFT_EXIT):]
			if !terminated || !applied || exited || code == 42 ||
			   (value != "0" || code != 0) && (value != "1" || code != 1) {
				return false
			}
			exited = true
		case:
			if draft_time_name(line) || strings.contains(line, DRAFT_EXIT) do return false
		}
	}
	return applied && consumed == first_claim && exited == (code != 42)
}

// Read only the private, isolated approval prepared for this status probe.
// Running status at expiry discards the body only in that independent store.
draft_clock_status :: proc(row: json.Value, seconds: i64, draft: ^Draft_Trace, answer: ^json.Object, d: Difference) -> bool {
	probe, ok := row.(json.Object)
	if !ok || len(probe) != 3 do return false
	offset, offset_ok := probe["offset"].(json.Integer)
	if !offset_ok || offset != json.Integer(seconds) do return false
	app, has_app := probe["app"].(json.String)
	id_text, has_id := probe["id"].(json.String)
	if !has_app || !has_id || app == draft.app || draft.app == "" ||
	   (seconds != -1 && seconds != 299 && seconds != 300) {
		return false
	}
	fd, dir, plan, key, opened := load_private_draft(string(app), string(id_text), d)
	defer mem.zero_explicit(&key, size_of(key))
	if !opened do return false
	verified := plan.storage != draft.plan.storage && intent.unused(dir, &plan)
	receipt: intent.Receipt
	state: intent.Status
	if verified {
		receipt, state = intent.status(dir, &plan, &key, i64(plan.issued) + seconds)
	}
	dir_closed := posix.close(dir)
	fd_closed := posix.close(fd)
	if !verified || dir_closed != .OK || fd_closed != .OK || receipt != {} do return false
	code: json.Integer = 0
	label: json.String
	switch state {
	case .Unavailable: code, label = 3, "unavailable"
	case .Ready: label = "ready"
	case .Expired: label = "expired"
	case .Outcome_Unknown, .Rejected, .Created: return false
	}
	// All other answer fields come from the observer's empty status result.
	answer^["exitCode"] = code
	answer^["statusExit"] = code
	answer^["familyState"] = label
	return true
}

// Check the exact policy, device, inode and ticket obtained from workflow
// status against the authenticated dispatch at the actual Gmail boundary.
draft_claim_matches :: proc(row: json.Value, owner, run_id: json.String, raw, state, claim: json.Object,
                            draft: ^Draft_Trace, d: Difference) -> bool {
	witness, ok := row.(json.Object)
	if !ok || len(witness) != 10 do return false
	app, has_app := witness["app"].(json.String)
	id, has_id := witness["id"].(json.String)
	policy, has_policy := witness["policy"].(json.String)
	if !has_app || !has_id || app != draft.app || id != draft.id || !has_policy do return false
	run, _ := witness["run"].(json.String)
	if run != run_id do return false
	physical: intent.Physical
	if !intent.hex_decode(string(policy), physical.policy[:]) do return false
	for field in ([?]struct {name: string, target: ^u64be}{{"device", &physical.device}, {"inode", &physical.inode}, {"run", &physical.run}}) {
		s, text := witness[field.name].(json.String)
		n, parsed := strconv.parse_u64(string(s), 10)
		if !text || !parsed || n == 0 do return false
		field.target^ = u64be(n)
	}
	for field in ([?]struct {name: string, target: ^u32be}{
		{"serial", &physical.serial}, {"step", &physical.step}, {"wave", &physical.wave}, {"item", &physical.item},
	}) {
		n, present := witness[field.name].(json.Integer)
		if !present || n < 0 || n > i64(max(u32)) do return false
		field.target^ = u32be(n)
	}
	if !draft_journal_matches(owner, run_id, policy, physical, raw, state, claim, draft) do return false
	fd, dir, plan, key, opened := load_private_draft(string(app), string(id), d)
	defer mem.zero_explicit(&key, size_of(key))
	if !opened do return false
	matched := plan == draft.plan && intent.dispatch_matches(dir, &plan, &key, physical)
	dir_closed := posix.close(dir)
	app_closed := posix.close(fd)
	return matched && dir_closed == .OK && app_closed == .OK
}

draft_journal_matches :: proc(owner, run_id, policy: json.String, physical: intent.Physical,
                             raw, state, claim: json.Object, draft: ^Draft_Trace) -> bool {
	journals, _ := raw["journal"].(json.Object)
	journal, _ := journals[string(owner)].(json.Object)
	view, _ := journal["view"].(json.Object)
	facts, _ := journal["physical"].(json.Array)
	if len(facts) != 4 || draft_text(view["id"]) != run_id || draft_text(view["policy"]) != policy ||
	   draft_text(facts[1]) != policy {
		return false
	}
	device, device_ok := facts[2].(json.Integer)
	inode, inode_ok := facts[3].(json.Integer)
	if !device_ok || !inode_ok || device <= 0 || inode <= 0 ||
	   u64(device) != u64(physical.device) || u64(inode) != u64(physical.inode) ||
	   draft_text(facts[0]) == "" || draft_text(facts[0]) != draft_text(view["definition"]) {
		return false
	}
	snapshot, _ := view["snapshot"].(json.String)
	if !draft_snapshot(snapshot, &draft.plan) do return false
	observed_journal, _ := state["journalA" if owner == "A" else "journalB"].(json.Object)
	claim_key, _ := claim["key"].(json.Object)
	exact, _ := claim["exact"].(json.Boolean)
	if !exact || !draft_normalized_key(claim_key, owner, physical) do return false

	matches := 0
	for kind in ([?]string{"active", "receipts"}) {
		entries, ok := view[kind].(json.Array)
		if !ok do return false
		for value in entries {
			entry, _ := value.(json.Object)
			ticket, _ := entry["key"].(json.Array)
			if !draft_ticket_matches(ticket, physical) do continue
			if kind == "active" && draft_text(entry["phase"]) != "dispatched" do return false
			key_field := "activeKey" if kind == "active" else "receiptKey"
			journal_key, _ := observed_journal[key_field].(json.Object)
			if !draft_normalized_key(journal_key, owner, physical) do return false
			matches += 1
		}
	}
	return matches == 1
}

draft_normalized_key :: proc(key: json.Object, owner: json.String, physical: intent.Physical) -> bool {
	ordinal, ordinal_ok := key["ordinal"].(json.Integer)
	wave, wave_ok := key["wave"].(json.Integer)
	item, item_ok := key["item"].(json.Integer)
	return len(key) == 5 && draft_text(key["owner"]) == owner && draft_text(key["serial"]) == "original-native" &&
	       ordinal_ok && ordinal == json.Integer(physical.step) && wave_ok && wave == json.Integer(physical.wave) &&
	       item_ok && item == json.Integer(physical.item)
}

draft_ticket_matches :: proc(ticket: json.Array, physical: intent.Physical) -> bool {
	if len(ticket) != 5 do return false
	for value, i in ([?]u32{u32(physical.serial), u32(physical.step), u32(physical.wave), u32(physical.item)}) {
		text, _ := ticket[i].(json.String)
		decoded, ok := strconv.parse_u64(string(text), 10)
		if !ok || decoded != u64(value) do return false
	}
	attempt, _ := ticket[4].(json.String)
	attempt_id, ok := strconv.parse_u64(string(attempt), 10)
	return ok && attempt_id > 0 && attempt_id <= u64(max(u32))
}

load_private_draft :: proc(app, id: string, d: Difference) -> (posix.FD, posix.FD, intent.Plan, intent.Key, bool) {
	path, safe := private_app(app, d)
	if !safe || strings.index_byte(app, 0) >= 0 do return -1, -1, {}, {}, false
	variables: intent.ID
	if !intent.hex_decode(id, variables[:]) {
		return -1, -1, {}, {}, false
	}
	fd := open_draft_app(path, d)
	if fd < 0 do return -1, -1, {}, {}, false
	dir := intent.open_at(fd, false)
	if dir < 0 {
		_ = posix.close(fd)
		return -1, -1, {}, {}, false
	}
	key: intent.Key
	defer mem.zero_explicit(&key, size_of(key))
	plan: intent.Plan
	if intent.key_at(dir, false, &key) && intent.load(dir, variables, &key, &plan) {
		return fd, dir, plan, key, true
	}
	_ = posix.close(dir)
	_ = posix.close(fd)
	return -1, -1, {}, {}, false
}

// private_app checked the exact TMPDIR prefix. Traverse below that trusted
// root without following links, including for the isolated status cleanup.
open_draft_app :: proc(path: string, d: Difference) -> posix.FD {
	root := os.get_env("TMPDIR", d.arena)
	if root == "" || len(path) <= len(root) do return -1
	encoded, alloc_err := strings.clone_to_cstring(root, d.arena)
	if alloc_err != nil do return -1
	fd := posix.open(encoded, {.DIRECTORY, .CLOEXEC})
	if fd < 0 do return -1
	relative := path[len(root)+1:]
	for len(relative) > 0 {
		component := relative
		slash := strings.index_byte(relative, '/')
		relative = ""
		if slash >= 0 {
			component, relative = component[:slash], component[slash+1:]
		}
		name, name_err := strings.clone_to_cstring(component, d.arena)
		if name_err != nil {
			_ = posix.close(fd)
			return -1
		}
		next := posix.openat(fd, name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
		closed := posix.close(fd)
		if next < 0 do return -1
		if closed != .OK {
			_ = posix.close(next)
			return -1
		}
		fd = next
	}
	return fd
}
