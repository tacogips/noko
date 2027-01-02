package main

import "core:crypto/sha2"
import "core:mem"
import "core:strings"
import wd "../../../odin/workflowdescription"

AGENT_SOURCE :: `{"format":"noko-plan-1","id":"w","entryStepId":"s","requiredEnvironment":["Z_FIXTURE","A_FIXTURE","A_FIXTURE"],"nodes":[{"id":"l","kind":"literal","text":"x"},{"id":"n","kind":"agent","requiredEnvironment":["a_FIXTURE"]},{"id":"p","kind":"pass"}],"steps":[{"id":"s","nodeId":"l"},{"id":"t","nodeId":"n"},{"id":"u","nodeId":"p"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"t","equals":"other"}},{"fromStepId":"s","target":{"kind":"local","toStepId":"u","otherwise":true}}]}`

revision :: proc(source: []u8) -> (digest: [32]u8) {
	hash: sha2.Context_256
	sha2.init_256(&hash)
	sha2.update(&hash, source)
	sha2.final(&hash, digest[:])
	return
}

check_effective :: proc(a: mem.Allocator) {
	payload, err := make([]u8, len(AGENT_SOURCE), a)
	check(err == nil, "agent source allocation")
	defer delete(payload, a)
	copy(payload, AGENT_SOURCE)
	subject := wd.Subject{found = true, current = true, active = true, id = "w", sequence = 7, source = payload}
	subject.authority[0] = 42
	subject.bound_authority = subject.authority
	subject.digest = revision(payload)
	bound := wd.Snapshot_Key{.Registered, subject.authority, subject.id, subject.sequence, subject.digest}
	request, parsed := wd.parse({"usage", "w", "--executable", "--output", "json"}, a)
	check(parsed == .Ok, "agent parse")
	local_names := []string{"A_FIXTURE", "a_FIXTURE", "Z_FIXTURE"}
	selection := wd.Sandbox_Selection{backend = .Container, selector = .Default}
	inventory := wd.Inventory{
		available = true, key = bound, caps = {roles = {.Compute, .Assistant}, agent = true},
		agent = {backend = "claude-code-agent", default_model = subject.id, access = {.Read_Only}},
		host = {available = true, names = local_names},
	}
	rights := wd.Rights{read = true, source = true}
	validate := proc(r: wd.Request, rights: wd.Rights, s: wd.Subject, inv: wd.Inventory, a: mem.Allocator,
	               expected: wd.Refusal, projected: string = "") {
		report, refusal := wd.describe_checked(r, rights, s, inv, a)
		defer wd.release(&report)
		check(refusal == expected, "effective admission")
		if refusal != .None {check(len(report.bytes) == 0, "refused report"); return}
		check(strings.contains(string(report.bytes[:]), projected), "effective projection")
	}

	// The agent is on the untaken branch. Both the original-plan check and an
	// implementation that ignores that branch give the wrong answer.
	validate(request, rights, subject, inventory, a, .Not_Executable)
	request.has_patch = true
	request.patch = `{"\u006e":{"agentSandbox":"read-only"}}`
	validate(request, rights, subject, inventory, a, .None, `"n":{"agentSandbox":"read-only","kind":"agent"`)
	wide := inventory
	wide.agent.access = {.Danger_Full_Access}
	validate(request, rights, subject, wide, a, .Not_Executable)
	norole := inventory
	norole.caps.roles = {.Compute}
	validate(request, rights, subject, norole, a, .Not_Executable)
	validate(request, rights, subject, {}, a, .Not_Executable)
	validate(request, {read = true}, subject, inventory, a, .Unauthorized)
	for i in 0 ..< 5 {
		stale := inventory
		switch i {
		case 0: stale.key.authority[0] += 1
		case 1: stale.key.sequence += 1
		case 2: stale.key.revision[0] = ~stale.key.revision[0]
		case 3: stale.key.origin = .File
		case 4: stale.key.id = "other"
		}
		validate(request, rights, subject, stale, a, .Hidden)
	}
	unverified := subject
	unverified.digest[0] = ~unverified.digest[0]
	validate(request, rights, unverified, inventory, a, .Hidden)

	request.patch = `{"n":{"agentSandbox":"read-only","sandbox":{"backend":"container","container":"default"}}}`
	validate(request, rights, subject, inventory, a, .Not_Executable)
	inventory.agent.sandboxes = {selection}
	validate(request, rights, subject, inventory, a, .None, `"container":{"runtime":"default"}`)
	inventory.agent.sandboxes = {selection, selection}
	validate(request, rights, subject, inventory, a, .Not_Executable)
	inventory.agent.sandboxes = {selection}
	request.strict_host = true
	validate(request, rights, subject, inventory, a, .None)
	missing := inventory
	missing.host.names = {"A_FIXTURE"}
	report, refusal := wd.describe_checked(request, rights, subject, missing, a)
	check(refusal == .Host_Missing && len(report.bytes) == 0, "strict host refusal")
	check(string(report.warning_bytes[:]) == "warning: missing required environment: Z_FIXTURE, a_FIXTURE\n", "sorted missing names")
	wd.release(&report)
	validate(request, rights, subject, {available = true, key = bound, caps = inventory.caps, agent = inventory.agent}, a, .Host_Unavailable)

	file, parsed_file := wd.parse({"validate", "--file", "workflow.json", "--executable", "--output", "json",
	                              "--node-patch", request.patch}, a)
	check(parsed_file == .Ok, "file parse")
	file_subject := wd.Subject{origin = .File, source = payload}
	validate(file, rights, subject, inventory, a, .Hidden)
	validate(file, rights, file_subject, inventory, a, .Hidden)
	inventory.key = {.File, {}, subject.id, 0, subject.digest}
	validate(file, rights, file_subject, inventory, a, .None, `{"valid":true,"diagnostics":[]}`)
	check(string(payload) == AGENT_SOURCE, "unchanged source")
	check_name_lookup(subject, a)
}

Name_Probe :: struct {calls: int}

read_names :: proc(ctx: rawptr, key: wd.Snapshot_Key, executable, agents, local_host: bool, required: []string) -> (wd.Inventory, wd.Refusal) {
	probe := (^Name_Probe)(ctx)
	probe.calls += 1
	check(!executable && agents && local_host, "local-only name lookup")
	check(len(required) == 3 && required[0] == "A_FIXTURE" && required[1] == "Z_FIXTURE" &&
	      required[2] == "a_FIXTURE", "only sorted declared names reach the adapter")
	return {key = key, host = {available = true, names = required}}, .None
}

check_name_lookup :: proc(subject: wd.Subject, a: mem.Allocator) {
	probe: Name_Probe
	source := wd.Inventory_Source{&probe, read_names}
	request := wd.Request{verb = .Usage, id = subject.id}
	rights := wd.Rights{read = true, source = true}
	for mode in 0 ..< 5 {
		if mode == 1 {
			request.has_host, request.host = true, "remote"
		} else if mode == 2 {
			request.host = "local"
			rights.source = false
		} else if mode == 3 {
			rights.source = true
			request.has_patch, request.patch = true, `{"missing":{}}`
		} else if mode == 4 {
			request.has_patch = false
		}
		report, result := wd.describe_with_source(request, rights, subject, source, a)
		defer wd.release(&report)
		expected := wd.Refusal.None
		if mode == 2 {expected = .Unauthorized}
		if mode == 3 {expected = .Unknown_Node}
		check(result == expected, "name lookup decision")
		check(probe.calls == (1 if mode == 4 else 0), "name lookup count")
	}
}
