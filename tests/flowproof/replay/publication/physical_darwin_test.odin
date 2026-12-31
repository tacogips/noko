package publication

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"

import intent "../../../../odin/connectors/gmailwrite/intent"
import gmailwrite "../../../../odin/connectors/gmailwrite"

@(test)
draft_publication_binds_physical_identity_and_approval_clock :: proc(t: ^testing.T) {
	a := context.allocator
	root := os.get_env("TMPDIR", a)
	defer delete(root, a)
	if !testing.expect(t, root != "") do return
	path, err := os.make_directory_temp(root, "gmail-flowproof-", a)
	if !testing.expect(t, err == nil) do return
	defer delete(path, a)
	defer testing.expect(t, os.remove_all(path) == nil)
	app_path, path_err := strings.concatenate({path, "/nokoapp"}, a)
	if !testing.expect(t, path_err == nil) do return
	defer delete(app_path, a)
	if !testing.expect(t, os.make_directory(app_path, {.Read_User, .Write_User, .Execute_User}) == nil) do return
	name, name_err := strings.clone_to_cstring(app_path, a)
	if !testing.expect(t, name_err == nil) do return
	defer delete(name, a)
	app := posix.open(name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if !testing.expect(t, app >= 0) do return
	defer testing.expect(t, posix.close(app) == .OK)
	if !testing.expect(t, posix.fchmod(app, {.IRUSR, .IWUSR, .IXUSR}) == .OK) do return
	dir := intent.open_at(app, true)
	if !testing.expect(t, dir >= 0) do return
	defer testing.expect(t, posix.close(dir) == .OK)
	key: intent.Key
	defer mem.zero_explicit(&key, size_of(key))
	if !testing.expect(t, intent.key_at(dir, true, &key)) do return
	mail :: `{"from":"sender@example.test","to":["reader@example.test"],"subject":"Review","text":"Synthetic"}`
	body, bad_mail := gmailwrite.prepare_reviewed(transmute([]u8)string(mail), a)
	if !testing.expect(t, bad_mail.problem == .None) do return
	defer delete(body, a)
	subject := intent.Subject{
		account = {0 = 'd'}, snapshot_id = {0 = 's'}, step = {0 = 'n'},
		snapshot_authority = {0 = 1}, login = {0 = 2}, sequence = 1, source = {0 = 3},
		instance = {0 = 4}, mail = ([32]u8)(intent.digest(transmute([]u8)string(mail))),
		store = {1, 2, 3, 4, 5, 6},
	}
	physical := intent.Physical{policy = {0 = 1}, device = 2, inode = 3, run = 101, step = 1, serial = 2}
	issued :: 1_800_000_000
	for offset, index in ([?]i64{-1, 0, 299, 300}) {
		physical := physical
		owner: json.String = "A"
		if offset == 299 {
			physical.run = 202
			owner = "B"
		}
		id := intent.ID{0 = u8(index + 1)}
		plan, signed := intent.sign(id, subject, intent.storage_at(dir), body, issued, &key)
		if !testing.expect(t, signed && intent.save(dir, &plan, &key, body)) do return
		substitute_id := intent.ID{0 = u8(index + 5)}
		substitute, substitute_signed := intent.sign(substitute_id, subject, intent.storage_at(dir), body, issued, &key)
		if !testing.expect(t, substitute_signed && intent.save(dir, &substitute, &key, body)) do return
		saved: intent.Plan
		if !testing.expect(t, intent.load(dir, id, &key, &saved) && saved == plan) do return
		allowed := offset == 0 || offset == 299
		testing.expect_value(t, intent.current(&saved, issued + offset), allowed)
		consumed := intent.consume(dir, &saved, &key, physical, body, issued + offset)
		if !testing.expect_value(t, consumed, allowed) do return
		if !consumed {
			_, state := intent.status(dir, &saved, &key, issued + offset)
			testing.expect_value(t, state, .Unavailable if offset < 0 else .Expired)
			testing.expect(t, intent.unused(dir, &saved))
			check_draft_fixture(t, app_path, &saved, &physical, substitute_id, owner, offset, false)
			continue
		}
		if !testing.expect(t, intent.dispatch_matches(dir, &saved, &key, physical)) do return
		for i in 0 ..< 5 {
			substitute := physical
			switch i {
			case 0: substitute.serial += 1
			case 1: substitute.policy[0] += 1
			case 2: substitute.step += 1
			case 3: substitute.run += 1
			case 4: substitute.inode += 1
			}
			testing.expect(t, !intent.dispatch_matches(dir, &saved, &key, substitute))
			testing.expect(t, !intent.finish(dir, &saved, &key, substitute, .Created, "foreign-draft"))
		}
		_, unknown := intent.status(dir, &saved, &key, issued + 300)
		testing.expect_value(t, unknown, .Outcome_Unknown)
		if offset == 299 {
			check_draft_fixture(t, app_path, &saved, &physical, substitute_id, owner, offset, true)
		}
		if !testing.expect(t, intent.finish(dir, &saved, &key, physical, .Created, "offline-draft")) do return
		receipt, created := intent.status(dir, &saved, &key, issued + 300)
		testing.expect_value(t, created, .Created)
		if !testing.expect(t, int(receipt.length) <= len(receipt.id)) do return
		testing.expect_value(t, string(receipt.id[:int(receipt.length)]), "offline-draft")
		if offset == 0 {
			check_draft_fixture(t, app_path, &saved, &physical, substitute_id, owner, offset, true)
		}
	}
}

// These are the raw Python wire fields. Preview and dispatch files above
// come from the real intent store. A completed dispatch can already be on
// disk when the comparator reads the earlier approval and interrupted row.
check_draft_fixture :: proc(t: ^testing.T, app: string, plan: ^intent.Plan, physical: ^intent.Physical,
                            substitute_id: intent.ID, owner: json.String, offset: i64, consumed: bool) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	d := Difference{"draft-clock-fixture", 1, a}
	id_buffer: [32]u8
	id := intent.hex_encode(plan.id[:], id_buffer[:])
	confirm_buffer, policy_buffer: [64]u8
	confirmation := intent.hex_encode(plan.confirmation[:], confirm_buffer[:])
	policy := intent.hex_encode(physical.policy[:], policy_buffer[:])
	snapshot :: "01000000000000000000000000000000/s/1"
	store, store_err := strings.concatenate({app, "/runs"}, a)
	if !testing.expect(t, store_err == nil) do return
	approval := draft_fixture_object(t, fmt.aprintf(
		`{{"draftApp":%q,"approval":{{"id":%q,"confirmation":%q,"expiresAt":%d}}}}`,
		app, id, confirmation, i64(plan.expires), allocator = a), a)
	state := draft_fixture_object(t, `{"family":"gmail.draft_create","claim":{"owner":"","seconds":0}}`, a)
	trace: Draft_Trace
	if !testing.expect(t, check_draft_row("approve", nil, approval, state, nil, &trace, d)) do return
	preview, _ := approval["approval"].(json.Object)
	preview["expiresAt"] = json.Integer(i64(plan.expires) + 1)
	substituted: Draft_Trace
	testing.expect(t, !check_draft_row("approve", nil, approval, state, nil, &substituted, d))
	preview["expiresAt"] = json.Integer(plan.expires)
	preview["confirmation"] = json.String("ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff")
	testing.expect(t, !check_draft_row("approve", nil, approval, state, nil, &substituted, d))
	preview["confirmation"] = json.String(confirmation)
	other_id := substitute_id
	other_id_buffer: [32]u8
	preview["id"] = json.String(intent.hex_encode(other_id[:], other_id_buffer[:]))
	testing.expect(t, !check_draft_row("approve", nil, approval, state, nil, &substituted, d))
	preview["id"] = json.String(id)
	testing.expect(t, check_draft_row("approve", nil, approval, state, nil, &substituted, d))

	now := i64(plan.issued) + offset
	at_dial := consumed && offset == 299
	code := 42 if at_dial else (0 if consumed else 1)
	input := draft_fixture_object(t, fmt.aprintf(
		`{{"contender":%q,"confirmation":"exact","seconds":{{"#bigint":%q}}}}`,
		owner, fmt.aprintf("%d", offset, allocator = a), allocator = a), a)
	answer := draft_fixture_object(t, fmt.aprintf(`{{"exitCode":%d}}`, code, allocator = a), a)
	cut := `{"GMAIL_DRAFT_CUT_AT_DIAL":"1"}` if at_dial else "{}"
	raw := draft_fixture_object(t, fmt.aprintf(
		`{{"launch":{{%q:{{"argv":["/private/noko-test","-tests:main.gmail_draft_loopback_workflow"],
		  "workflowArgs":["run","--store",%q,"--run-id",%q,"--catalog-snapshot",%q,
		   "--authorize-launch","--connector-grant","gmail.draft_create@draft-review",
		   "--connector-apply",%q,"--connector-confirm",%q],
		  "clock":{{"GMAIL_DRAFT_WORKFLOW_NOW":%q}},"cut":%s,"passFds":[],"driver":{{}}}}}},
		  "invocation":{{%q:{{"exit":%d,"stdout":"","stderr":""}}}}}}`,
		owner, store, fmt.aprintf("%d", u64(physical.run), allocator = a), snapshot,
		id, confirmation, fmt.aprintf("%d", now, allocator = a), cut, owner, code, allocator = a), a)
	launches, _ := raw["launch"].(json.Object)
	launch, _ := launches[string(owner)].(json.Object)
	clock, _ := launch["clock"].(json.Object)
	args, _ := launch["workflowArgs"].(json.Array)
	invocations, _ := raw["invocation"].(json.Object)
	invocation, _ := invocations[string(owner)].(json.Object)
	applied := fmt.aprintf(DRAFT_APPLIED + "%d\n", now, allocator = a)
	consume := fmt.aprintf(DRAFT_CONSUME + "%d\n", now, allocator = a)
	tail := DRAFT_EXIT + "1\n"
	if at_dial {
		tail = consume
	} else if consumed {
		tail = fmt.aprintf("%s%s0\n", consume, DRAFT_EXIT, allocator = a)
	}
	valid_stderr, stderr_err := strings.concatenate({applied, tail}, a)
	if !testing.expect(t, stderr_err == nil) do return
	invocation["stderr"] = json.String(valid_stderr)

	if consumed {
		claim := draft_fixture_object(t, fmt.aprintf(
			`{{"owner":%q,"seconds":%d,"exact":true,
			  "key":{{"owner":%q,"ordinal":1,"serial":"original-native","wave":0,"item":0}}}}`,
			owner, offset, owner, allocator = a), a)
		state["claim"] = claim
		journal_name := "journalA" if owner == "A" else "journalB"
		key_field := "activeKey" if at_dial else "receiptKey"
		state[journal_name] = draft_fixture_object(t, fmt.aprintf(
			`{{%q:{{"owner":%q,"ordinal":1,"serial":"original-native","wave":0,"item":0}}}}`,
			key_field, owner, allocator = a), a)
		raw["gmailClaim"] = draft_fixture_object(t, fmt.aprintf(
			`{{"app":%q,"id":%q,"policy":%q,"device":"2","inode":"3","run":%q,
			  "serial":2,"step":1,"wave":0,"item":0}}`,
			app, id, policy, fmt.aprintf("%d", u64(physical.run), allocator = a), allocator = a), a)
		active := `[{"phase":"dispatched","key":["2","1","0","0","2"]}]` if at_dial else "[]"
		receipts := "[]" if at_dial else `[{"disposition":"success","key":["2","1","0","0","2"]}]`
		raw["journal"] = draft_fixture_object(t, fmt.aprintf(
			`{{%q:{{"physical":["definition",%q,2,3],"view":{{"id":%q,"policy":%q,
			  "definition":"definition","snapshot":%q,"active":%s,"receipts":%s}}}}}}`,
			owner, policy, fmt.aprintf("%d", u64(physical.run), allocator = a), policy, snapshot,
			active, receipts, allocator = a), a)
	}
	d.step = 2
	for bad in ([?]string{"", DRAFT_APPLIED + "9223372036854775808\n", DRAFT_APPLIED + "0\n",
	                       DRAFT_APPLIED + "+1800000000\n", DRAFT_APPLIED + "01800000000\n",
	                       fmt.aprintf("%s%d\r\n%s", DRAFT_APPLIED, now, tail, allocator = a),
	                       fmt.aprintf("%s%s%s", applied, applied, tail, allocator = a),
	                       fmt.aprintf("%s%s%s", consume, applied, tail, allocator = a),
	                       fmt.aprintf("%s%s%s", applied, consume, tail, allocator = a),
	                       fmt.aprintf("%s%d\n%s", DRAFT_APPLIED, now + 1, tail, allocator = a),
	                       valid_stderr[:len(valid_stderr)-1]}) {
		invocation["stderr"] = json.String(bad)
		testing.expectf(t, !check_draft_row("attempt", input, raw, state, answer, &trace, d), "accepted stderr %q", bad)
	}
	invocation["stderr"] = json.String(valid_stderr)
	invocation["stdout"] = json.String(applied)
	testing.expect(t, !check_draft_row("attempt", input, raw, state, answer, &trace, d))
	invocation["stdout"] = json.String("")
	if consumed {
		invocation["stderr"] = json.String(fmt.aprintf("%s%s%d\n%s", applied, DRAFT_CONSUME, now + 1,
			"" if at_dial else DRAFT_EXIT + "0\n", allocator = a))
		testing.expect(t, !check_draft_row("attempt", input, raw, state, answer, &trace, d))
		invocation["stderr"] = json.String(valid_stderr)
	}
	clock[DRAFT_NOW] = json.String(fmt.aprintf("%d", now + 1, allocator = a))
	testing.expect(t, !check_draft_row("attempt", input, raw, state, answer, &trace, d))
	clock[DRAFT_NOW] = json.String(fmt.aprintf("%d", now, allocator = a))
	raw["unsupportedClock"] = json.Null{}
	testing.expect(t, !check_draft_row("attempt", input, raw, state, answer, &trace, d))
	delete_key(&raw, "unsupportedClock")
	run_arg := args[4]
	args[4] = json.String("101" if owner == "B" else "202")
	testing.expect(t, !check_draft_row("attempt", input, raw, state, answer, &trace, d))
	args[4] = run_arg
	if consumed {
		claim, _ := state["claim"].(json.Object)
		claim["seconds"] = json.Integer(offset + 1)
		testing.expect(t, !check_draft_row("attempt", input, raw, state, answer, &trace, d))
		claim["seconds"] = json.Integer(offset)
		physical_claim, _ := raw["gmailClaim"].(json.Object)
		physical_claim["serial"] = json.Integer(3)
		testing.expect(t, !check_draft_row("attempt", input, raw, state, answer, &trace, d))
		physical_claim["serial"] = json.Integer(2)
		physical_claim["id"] = json.String(intent.hex_encode(other_id[:], other_id_buffer[:]))
		testing.expect(t, !check_draft_row("attempt", input, raw, state, answer, &trace, d))
		physical_claim["id"] = json.String(id)
	} else {
		state["family"] = json.String("wrike.tasks_create")
		testing.expect(t, !check_draft_row("attempt", input, raw, state, answer, &trace, d))
		state["family"] = json.String(DRAFT_FAMILY)
	}
	if !testing.expect(t, check_draft_row("attempt", input, raw, state, answer, &trace, d)) do return
	if consumed {
		// A later terminal replay has a new applied sample and no new claim.
		delete_key(&raw, "gmailClaim")
		args[0] = json.String("resume")
		copy(args[5:], args[7:])
		pop(&args)
		pop(&args)
		launch["workflowArgs"] = args
		launch["cut"] = json.Object{}
		replay_code := json.Integer(1 if at_dial else 0)
		answer["exitCode"], invocation["exit"] = replay_code, replay_code
		input["seconds"] = draft_fixture_object(t, `{"#bigint":"300"}`, a)
		clock[DRAFT_NOW] = json.String(fmt.aprintf("%d", i64(plan.expires), allocator = a))
		invocation["stderr"] = json.String(fmt.aprintf(DRAFT_APPLIED + "%d\n" + DRAFT_EXIT + "%d\n",
			i64(plan.expires), i64(replay_code), allocator = a))
		d.step = 3
		testing.expect(t, check_draft_row("resume", input, raw, state, answer, &trace, d))
		claim, _ := state["claim"].(json.Object)
		claim["seconds"] = json.Integer(300)
		testing.expect(t, !check_draft_row("resume", input, raw, state, answer, &trace, d))
		claim["seconds"] = json.Integer(offset)
		testing.expect(t, check_draft_row("resume", input, raw, state, answer, &trace, d))
	}
}

draft_fixture_object :: proc(t: ^testing.T, text: string, a: mem.Allocator) -> json.Object {
	value, err := json.parse(transmute([]byte)text, .JSON, true, a)
	object, ok := value.(json.Object)
	if !testing.expectf(t, err == nil && ok, "invalid draft fixture (%v): %s", err, text) do testing.fail_now(t)
	return object
}
