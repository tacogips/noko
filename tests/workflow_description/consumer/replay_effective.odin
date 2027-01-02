package main

import "core:fmt"
import "../../../odin/agentaccess"
import wd "../../../odin/workflowdescription"

REPLAY_PLAN :: `{"format":"noko-local-v1","id":"w","entryStepId":"s","requiredEnvironment":["A","a"],
"nodes":[{"id":"l","kind":"literal","text":"x"},{"id":"n","kind":"agent"}],
"steps":[{"id":"s","nodeId":"l"},{"id":"t","nodeId":"n"}],
"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"t"}}]}`

replay_effective :: proc(args: []string, a := context.allocator) {
	check(len(args) > 0, "effective replay operation")
	if args[0] == "init" {
		check(len(args) == 1, "effective init")
		fmt.println("false true")
		return
	}
	check(len(args) >= 6 && args[0] == "observe", "effective replay observation")
	access, valid := agentaccess.parse(args[3])
	supported, known := agentaccess.parse(args[4])
	check(valid && known, "effective replay access")
	patch := `{"n":{"agentSandbox":"read-only"}}` if access == .Read_Only else `{"n":{"agentSandbox":"workspace-write"}}`
	payload, err := make([]u8, len(REPLAY_PLAN), a)
	check(err == nil, "effective replay source")
	defer delete(payload, a)
	copy(payload, REPLAY_PLAN)
	digest := revision(payload)
	authority: [16]u8
	authority[0] = 1
	request := wd.Request{verb = .Validate, id = "w", has_patch = true, patch = patch,
	                      executable = true, strict_host = args[5] == "strict"}
	subject := wd.Subject{found = true, current = true, active = true, id = "w",
	                      authority = authority, bound_authority = authority, sequence = 2,
	                      digest = digest, source = payload}
	if args[1] == "file" {
		request.file, request.id = "definition", ""
		subject = {origin = .File, source = payload}
	}
	key := wd.Snapshot_Key{.Registered, authority, "w", 2, digest}
	if args[2] == "file" {key = {.File, {}, "w", 0, digest}}
	inventory := wd.Inventory{
		available = true, key = key, caps = {roles = {.Compute, .Assistant}, agent = true},
		agent = {backend = "claude-code-agent", default_model = key.id, access = {supported}},
		host = {available = true, names = args[6:]},
	}
	report, refusal := wd.describe_checked(request, {read = true, source = true}, subject, inventory, a)
	defer wd.release(&report)
	fmt.printfln("%t %t", refusal == .None, string(payload) == REPLAY_PLAN)
}
