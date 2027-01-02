package main

// Separate consumer of the access level through public APIs only (T1 to T4 of
// docs/migration/noko-full-access.md). Argument: expected.tsv. Every expected
// value here is a literal from the design and Miko's document. No provider is
// reached: Miko's drivers are opened against a missing executable.

import "core:fmt"
import "core:os"
import "core:strings"

import "../../../odin/adapter"
import "../../../odin/agentaccess"
import fp "../../../odin/flowplan"
import fr "../../../odin/flowrun"
import "../../../vendor/miko/acp"
import "../../../vendor/miko/agent"
import "../../../vendor/miko/claude"
import "../../../vendor/miko/codex"
import "../../../vendor/miko/cursor"
import "../../../vendor/miko/pi_rpc"

expect :: proc(condition: bool, label: string, loc := #caller_location) {
	if !condition {
		fmt.eprintfln("FAIL %s at %v", label, loc)
		os.exit(1)
	}
}

resolver :: proc() {
	Row :: struct {text: string, present: bool, level: agentaccess.Level, source: agentaccess.Source, ok: bool}
	rows := [?]Row{
		{"", false, .Danger_Full_Access, .Default, true},
		{"read-only", true, .Read_Only, .Stated, true},
		{"workspace-write", true, .Workspace_Write, .Stated, true},
		{"danger-full-access", true, .Danger_Full_Access, .Stated, true},
		{"", true, .Locked, .None, false},
		{"no-tools", true, .Locked, .None, false},
		{"readOnly", true, .Locked, .None, false},
		{"READ-ONLY", true, .Locked, .None, false},
		{"read-only ", true, .Locked, .None, false},
	}
	for row in rows {
		got, ok := agentaccess.resolve(row.text, row.present)
		label := "T1-default" if !row.present else "T1-resolve"
		expect(ok == row.ok, label)
		if ok {
			expect(got.level == row.level && got.source == row.source, label)
		}
		if row.present {
			level, parsed := agentaccess.parse(row.text)
			expect(parsed == row.ok && (!parsed || level == row.level), "T1-parse")
		}
	}
	zero: agentaccess.Access
	expect(zero.level == .Locked, "T1-zero")
}

ROUTES := [?]struct {name: string, route: adapter.Route}{
	{"claude-code", .Claude_Code}, {"codex", .Codex}, {"cursor", .Cursor}, {"pi-rpc", .Pi_Rpc},
	{"antigravity", .Antigravity}, {"cursor-acp", .Cursor_Acp}, {"kiro-acp", .Kiro_Acp},
	{"opencode-acp", .OpenCode_Acp}, {"muse-acp", .Muse_Acp}, {"cursor-api", .Cursor_Api},
	{"openai", .OpenAi}, {"anthropic", .Anthropic}, {"gemini", .Gemini}, {"openrouter", .OpenRouter},
}
LEVELS := [?]agent.Access_Level{.Locked, .ReadOnly, .WorkspaceWrite, .DangerFullAccess}

// Fills supported[route][level] from the table and checks Noko against it.
route_table :: proc(path: string) -> (supported: [len(ROUTES)][4]bool) {
	data, err := os.read_entire_file(path, context.allocator)
	expect(err == nil, "T2-table")
	rows := 0
	text := string(data)
	for line in strings.split_lines_iterator(&text) {
		if line == "" || line[0] == '#' {
			continue
		}
		cells := strings.split(line, "\t")
		expect(len(cells) == 5 && rows < len(ROUTES) && cells[0] == ROUTES[rows].name, "T2-table")
		for level, i in LEVELS {
			supported[rows][i] = cells[i + 1] == "1"
			expect(adapter.access_supported(ROUTES[rows].route, level) == supported[rows][i], "T2-route")
		}
		rows += 1
	}
	expect(rows == len(ROUTES), "T2-table")
	return
}

// Miko itself agrees: opening a driver at a level it cannot express reports an
// unsupported capability, and any other level gets as far as the executable.
drivers :: proc(supported: [len(ROUTES)][4]bool) {
	missing :: "/nonexistent/noko-full-access-launcher"
	work, made := os.make_directory_temp("", "noko-fa-*", context.allocator)
	expect(made == nil, "T3-dir")
	defer os.remove_all(work)
	dirs: [3]string
	for name, i in ([]string{"w", "h", "t"}) {
		dirs[i] = fmt.aprintf("%s/%s", work, name)
		expect(os.make_directory(dirs[i]) == nil, "T3-dir")
	}
	cwd, home, scratch := dirs[0], dirs[1], dirs[2]
	for entry, row in ROUTES {
		for level, i in LEVELS {
			claude_options := claude.Options{timeout_ms = 2000, grace_ms = 100, reap_ms = 500}
			codex_options := codex.Options{trusted_profile = level == .Locked, turn_ms = 2000, grace_ms = 100, reap_ms = 500}
			cursor_options := cursor.Options{executable = missing, working_dir = cwd, home = home, tmp_dir = scratch, timeout_ms = 2000}
			acp_options := acp.Options{allocator = context.allocator, scratch_root = scratch, turn_ms = 2000, grace_ms = 100, reap_ms = 500}
			tools := [?]string{"bash", "edit", "find", "grep", "ls", "read", "write"}
			pi_options := pi_rpc.Options{executable = missing, working_dir = cwd, scratch_root = scratch, turn_ms = 2000, grace_ms = 100, reap_ms = 500}
			switch level {
			case .Locked:
			case .ReadOnly:
				pi_options.allowed_tools = []string{"find", "grep", "ls", "read"}
			case .WorkspaceWrite, .DangerFullAccess:
				pi_options.allowed_tools = tools[:]
			}
			d: agent.Driver
			config: agent.Session_Config
			env := [2]agent.Env_Entry{{"HOME", home}, {"CODEX_HOME", home}}
			#partial switch entry.route {
			case .Claude_Code:
				d, config = claude.driver(&claude_options), agent.default_config(.ClaudeCode)
				config.env = env[:1]
			case .Codex:
				d, config = codex.driver(&codex_options), agent.default_config(.Codex)
				config.env = env[:]
			case .Cursor:
				d, config = cursor.driver(&cursor_options), agent.default_config(.Cursor)
			case .Cursor_Acp:
				d, config = acp.driver(&acp_options), agent.default_config(.CursorAcp)
			case .Kiro_Acp:
				d, config = acp.driver(&acp_options), agent.default_config(.KiroAcp)
			case .OpenCode_Acp:
				d, config = acp.driver(&acp_options), agent.default_config(.OpenCodeAcp)
			case .Muse_Acp:
				d, config = acp.driver(&acp_options), agent.default_config(.MuseAcp)
			case .Pi_Rpc:
				d, config = pi_rpc.driver(&pi_options), agent.default_config(.PiRpc)
				config.retry = {max_attempts = 1}
			case:
				continue // no Miko CLI driver: Antigravity and HTTP are Noko routes
			}
			config.working_dir, config.access = cwd, level
			if entry.route != .Pi_Rpc {
				config.executable = missing // Pi's launcher is pinned in its options
			}
			out := agent.run_turn(d, config, {prompt = "hello"}, {}, {}, context.allocator)
			label := fmt.aprintf("T3 %s %v: %v", entry.name, level, out.err.kind)
			expect(out.err.kind != .None, label)
			expect((out.err.kind == .UnsupportedCapability) == !supported[row][i], label)
		}
	}
}

document :: proc(format, kind, field: string) -> string {
	return fmt.aprintf(`{{"format":"%s","id":"t","entryStepId":"s","nodes":[{{"id":"s","kind":"literal","text":"x"}},{{"id":"a","kind":"%s"%s}}],"steps":[{{"id":"s","nodeId":"s"}},{{"id":"a","nodeId":"a"}}],"transitions":[{{"fromStepId":"s","target":{{"kind":"local","toStepId":"a"}}}}]}}`, format, kind, field)
}

// Both compilers give the same Access, and refuse the key off agent nodes.
compilers :: proc() {
	fields := [?]struct {field: string, level: agentaccess.Level, source: agentaccess.Source}{
		{"", .Danger_Full_Access, .Default},
		{`,"agentSandbox":"read-only"`, .Read_Only, .Stated},
		{`,"agentSandbox":"workspace-write"`, .Workspace_Write, .Stated},
		{`,"agentSandbox":"danger-full-access"`, .Danger_Full_Access, .Stated},
	}
	for row in fields {
		source := document("noko-local-v1", "agent", row.field)
		run_plan, code := fr.plan_compile(transmute([]u8)source, context.allocator)
		expect(code == .None, "T4-flowrun")
		graph, diagnostic := fp.compile(transmute([]u8)source, nil, context.allocator)
		expect(diagnostic.code == .None, "T4-flowplan")
		node, found := fp.node(&graph, 1)
		want := agentaccess.Access{row.level, row.source}
		expect(found && node.access == want && run_plan.nodes[1].access == want, "T4-equal")
		fr.plan_release(&run_plan)
		fp.release(&graph)
	}
	for bad in ([?]string{`,"agentSandbox":""`, `,"agentSandbox":"full"`, `,"agentSandbox":1`, `,"agentSandbox":null`}) {
		source := document("noko-local-v1", "agent", bad)
		_, code := fr.plan_compile(transmute([]u8)source, context.allocator)
		_, diagnostic := fp.compile(transmute([]u8)source, nil, context.allocator)
		expect(code != .None && diagnostic.code != .None, "T4-value")
	}
	for kind in ([?]string{"literal", "pass", "fail"}) {
		text := `,"text":"x"` if kind == "literal" else ""
		source := document("noko-local-v1", kind, strings.concatenate({text, `,"agentSandbox":"read-only"`}))
		_, code := fr.plan_compile(transmute([]u8)source, context.allocator)
		_, diagnostic := fp.compile(transmute([]u8)source, nil, context.allocator)
		expect(code != .None && diagnostic.code != .None, "T4-kind")
	}
}

main :: proc() {
	expect(len(os.args) == 2, "usage: consumer expected.tsv")
	resolver()
	drivers(route_table(os.args[1]))
	compilers()
	fmt.println("full access consumer ok")
}
