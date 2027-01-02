package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:sys/posix"
import "core:time"
import "../../../../odin/connectors/x"
import spec "../../../../odin/connectors/x/spec"
import soc "../../../../odin/connectors/soceffects"
import clock "../../../../odin/taskreconcile"

Digest_Fixture_Policy :: struct {
	capability: x.Local_Capability,
	path: string,
}

digest_fixture_authorize :: proc(user: rawptr, check: x.Digest_Check) -> bool {
	p := cast(^Digest_Fixture_Policy)user
	if check.generation != {0 = 2} || check.owner != {0 = 1} || check.account != "xr" {return false}
	if check.right == (spec.Right{75, "digest"}) {return true}
	return check.right == p.capability.right && check.capability == p.capability &&
	       (check.path == "" || check.path == p.path)
}

// An external local-state consumer with a fixed, exact synthetic policy.
// No auth store or transport is opened on this branch.
digest_fixture :: proc(root: x.File_Root, argv: []string, raw: []u8, a: mem.Allocator,
                       sink: ^os.File = nil) {
	output := sink if sink != nil else os.stdout
	if len(argv) < 4 || len(raw) == 0 {fail("expected fixture action, mode and digest arguments")}
	right: spec.Right
	switch argv[0] {
	case "read": right = {11, "digest.read-state"}
	case "normalize": right = {12, "digest.normalize-fetched-posts"}
	case "validate": right = {13, "digest.validate-summary-output"}
	case "persist": right = {14, "digest.persist-state"}
	case "no-output": right = {15, "digest.no-digest-output"}
	case: fail("unknown fixture digest action")
	}
	if argv[1] != "file" && argv[1] != "kv" {fail("expected fixture digest backend")}
	settings := x.Digest_Settings{file = "state.json", account_username = "@owner"}
	if argv[1] == "kv" {settings.backend, settings.scope = "kv", "x-fixture"}
	cmd, parsed := x.parse_input(argv[2:], raw, a)
	if !parsed {
		fmt.fprintln(output, 2, "Invalid", 0, false)
		return
	}
	input, valid := x.digest_input(string(raw), a)
	if !valid {fail("digest fixture input was not decoded")}
	policy := Digest_Fixture_Policy{capability = {
		right = right, account = "xr", root = root.path, generation = {0 = 2}, max_files = 2,
		limits = {request_bytes = spec.MAX_LOCAL_INPUT, response_bytes = spec.MAX_LOCAL_INPUT,
			file_bytes = 16 * 1024 * 1024, requests = 1, seconds = 30},
	}}
	// Capability is independently configured. The decoded target is checked
	// against the fixed backend coordinates before giving it to the consumer.
	if right.id == 11 || right.id == 14 {
		target, backing, resolved := x.digest_state_target(root.path, input, settings, a)
		expected: x.State_Target = x.State_File{"state.json"}
		if argv[1] == "kv" {expected = x.KV_State{"kv", "x-digest", "x-fixture", "digest-state"}}
		if !resolved || target != expected {
			fmt.fprintln(output, 2, "Denied", 0, false)
			return
		}
		policy.path, policy.capability.target = backing, expected
	}
	key: soc.Digest = {0 = 7}
	defer mem.zero_explicit(&key, size_of(key))
	current, clock_ok := clock.parse_rfc3339("2026-01-03T12:00:00Z")
	if !clock_ok {fail("fixture digest time")}
	ctx := x.Digest_Context{
		user = &policy, owner = {0 = 1}, generation = {0 = 2}, root = root, key = &key,
		now = current, settings = settings, capability = policy.capability,
		deadline = time.tick_add(time.tick_now(), 10*time.Second),
		live = live, wall_seconds = now, authorize = digest_fixture_authorize,
	}
	out: [32768]u8
	variant := os.get_env("NOKO_X_DRIVER_DIGEST_VARIANT", a)
	result: soc.Outcome
	n := 0
	if variant == "status" {
		if cmd.verb != .Apply {fail("fixture status requires an intent pair")}
		cmd.verb, cmd.operands, cmd.create_grants = .Status, {}, nil
		cmd.approval = {id = cmd.approval.id}
		result = x.digest_status(&ctx, cmd, a)
	} else if variant == "sync-cut" {
		ctx.fault = proc(_: rawptr, at: x.Digest_Cut) -> bool {return at == .Before_Directory_Sync}
		n, result = x.digest_run(&ctx, cmd, string(raw), {}, out[:], a)
	} else {
		n, result = x.digest_run(&ctx, cmd, string(raw), {}, out[:], a)
	}
	code := 1
	#partial switch result.category {
	case .Complete: code = 0
	case .Invalid, .Denied: code = 2
	}
	fmt.fprintln(output, code, result.category, result.confirmed, result.durable)
	if !fixture_write_output(posix.FD(os.fd(output)), out[:n]) {fail("fixture digest output")}
}
