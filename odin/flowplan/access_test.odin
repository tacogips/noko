#+test
package flowplan

import "core:fmt"
import "core:testing"
import "../agentaccess"

// A base entry literal feeding one agent node "w". `base` and `root` are the
// extra members of that agent node; root "-" means the root does not redeclare it.
@(private = "file")
derived_source :: proc(base, root: string, root_kind := "agent") -> string {
	nodes := ""
	if root != "-" {nodes = fmt.tprintf(`"nodes":[{{"id":"w","kind":"%s"%s}}],`, root_kind, root)}
	return fmt.tprintf(
		`{{"format":"noko-plan-1","id":"root","extends":"mid",%s"bases":[{{"id":"mid","extends":"base"}},{{"id":"base","entryStepId":"seed","nodes":[{{"id":"seed","kind":"literal","text":"x"}},{{"id":"w","kind":"agent"%s}}],"steps":[{{"id":"seed","nodeId":"seed"}},{{"id":"w","nodeId":"w"}}],"transitions":[{{"fromStepId":"seed","target":{{"kind":"local","toStepId":"w"}}}}]}}]}}`,
		nodes, base)
}

@(private = "file")
access_of :: proc(t: ^testing.T, source: string) -> (agentaccess.Access, Code) {
	input := make([]u8, len(source), context.temp_allocator)
	copy(input, source)
	p, d := compile(input, nil, context.allocator)
	if d.code != .None {return {}, d.code}
	defer release(&p)
	i, ok := find_node(&p, "w")
	testing.expect(t, ok)
	v, vok := node(&p, i)
	testing.expect(t, vok)
	s, sok := find_node(&p, "seed")
	testing.expect(t, sok)
	seed, _ := node(&p, s)
	testing.expect_value(t, seed.access, agentaccess.Access{})
	return v.access, .None
}

// T5. A silent derived node keeps the nearest stated level; a stated one wins.
@(test)
test_access_inheritance :: proc(t: ^testing.T) {
	rows := []struct {
		base, root: string,
		want:       agentaccess.Access,
	} {
		{"", "-", {.Danger_Full_Access, .Default}},
		{`,"agentSandbox":"read-only"`, "-", {.Read_Only, .Stated}},
		{`,"agentSandbox":"read-only"`, "", {.Read_Only, .Stated}},
		{"", "", {.Danger_Full_Access, .Default}},
		{`,"agentSandbox":"read-only"`, `,"agentSandbox":"danger-full-access"`, {.Danger_Full_Access, .Stated}},
		{`,"agentSandbox":"danger-full-access"`, `,"agentSandbox":"read-only"`, {.Read_Only, .Stated}},
		{"", `,"agentSandbox":"workspace-write"`, {.Workspace_Write, .Stated}},
	}
	for row in rows {
		got, code := access_of(t, derived_source(row.base, row.root))
		testing.expect_value(t, code, Code.None)
		testing.expectf(t, got == row.want, "T5-inherit base=%q root=%q got=%v", row.base, row.root, got)
	}
}

@(test)
test_access_refused :: proc(t: ^testing.T) {
	bad := []struct {
		extra, kind: string,
		code:        Code,
	} {
		{`,"agentSandbox":"full"`, "agent", .Unsupported},
		{`,"agentSandbox":""`, "agent", .Unsupported},
		{`,"agentSandbox":"no-tools"`, "agent", .Unsupported},
		{`,"agentSandbox":1`, "agent", .Wrong_Type},
		{`,"agentSandbox":null`, "agent", .Wrong_Type},
		{`,"agentSandbox":"read-only","agentSandbox":"read-only"`, "agent", .Duplicate_Key},
		{`,"agentSandbox":"read-only"`, "pass", .Unsupported},
		{`,"agentSandbox":"read-only"`, "fail", .Unsupported},
		{`,"text":"x","agentSandbox":"read-only"`, "literal", .Unsupported},
	}
	for row in bad {
		_, code := access_of(t, derived_source("", row.extra, row.kind))
		testing.expectf(t, code == row.code, "%s on %s gave %v", row.extra, row.kind, code)
	}
}
