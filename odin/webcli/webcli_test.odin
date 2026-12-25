#+test
#+build darwin
package webcli

import "core:strings"
import "core:sys/posix"
import "core:testing"

@(test)
host_options_take_separate_or_attached_values :: proc(t: ^testing.T) {
	a, am := parse([]string{})
	testing.expect(t, am == "" && a.command == .Host && a.port == 8787 && a.profile == "default")
	b, bm := parse([]string{"--host", "127.0.0.1", "--port=0", "--profile", "team"})
	testing.expect(t, bm == "" && b.port == 0 && b.profile == "team")
	c, cm := parse([]string{"--port", "65535", "--profile=a.b_c-1"})
	testing.expect(t, cm == "" && c.port == 65535 && c.profile == "a.b_c-1")
	check_public_graphql_options(t)
}

@(test)
bad_arguments_are_usage_errors :: proc(t: ^testing.T) {
	cases := [][]string {
		{"--host", "0.0.0.0"},
		{"--host", "localhost"},
		{"--port", "65536"},
		{"--port", "-1"},
		{"--port"},
		{"--port="},
		{"--profile", ".."},
		{"--profile", "bad/name"},
		{"--profile", "bad name"},
		{"--profile", "--port"},
		{"--session-store", "/x"},
		{"--pairing-address", "x"},
		{"--web-root", "x"},
		{"--before-snapshot"},
		{"--before-snapshot=true"},
		{"graphql", "extra"},
		{"graphql", "--port", "0"},
		{"graphql", "--help", "extra"},
		{"--port", "0", "graphql"},
		{"status", "extra"},
		{"unknown"},
		{""},
	}
	for args in cases {
		_, message := parse(args)
		testing.expectf(t, message != "", "accepted %v", args)
	}
}

@(test)
probes_and_help_are_exact :: proc(t: ^testing.T) {
	for name in ([]string{"status", "health", "overview"}) {
		probe, pm := parse([]string{name})
		testing.expect(t, pm == "" && probe.command == .Probe)
		help, hm := parse([]string{name, "--help"})
		testing.expect(t, hm == "" && help.command == .Help && help.help != "")
	}
	probe, pm := parse([]string{"graphql"})
	testing.expect(t, pm == "" && probe.command == .Probe && probe.target == .Graphql)
	for flag in ([]string{"--help", "-h"}) {
		help, hm := parse([]string{"graphql", flag})
		testing.expect(t, hm == "" && help.command == .Help && help.help == GRAPHQL_HELP)
	}
	host, message := parse([]string{"-h"})
	testing.expect(t, message == "" && host.command == .Help)
}

@(test)
editor_options_need_an_explicit_root_and_profile :: proc(t: ^testing.T) {
	mounted, message := parse([]string{"--profile", "team", "--editor-root", "/private/projects"})
	testing.expect(t, message == "" && mounted.editor.root == "/private/projects" && !mounted.editor.writable)
	writing, none := parse([]string{"--editor-write", "--editor-root=/p", "--profile=team"})
	testing.expect(t, none == "" && writing.editor.writable)
	cases := [][]string {
		{"--editor-root", "/p"},
		{"--profile", "team", "--editor-write"},
		{"--profile", "team", "--editor-root", "relative"},
		{"--profile", "team", "--editor-root", "/p", "--editor-root", "/p"},
		{"--profile", "team", "--profile", "team", "--editor-root", "/p"},
		{"--profile", "team", "--editor-root", "/p", "--editor-write", "--editor-write"},
		{"--profile", "a.b", "--editor-root", "/p"},
		{"--profile", "team", "--editor-root", "/p", "--editor-write=yes"},
		{"status", "--editor-root", "/p"},
	}
	for args in cases {
		_, refused := parse(args)
		testing.expectf(t, refused != "", "accepted %v", args)
	}
	check_editor_agent_options(t)
}

// The draft agent options (docs/migration/noko-workflow-draft.md, section 3).
@(private = "file")
check_editor_agent_options :: proc(t: ^testing.T) {
	base := []string{"--profile", "team", "--editor-root", "/p", "--editor-write"}
	with :: proc(base: []string, more: ..string) -> []string {
		out := make([]string, len(base) + len(more), context.temp_allocator)
		copy(out, base)
		copy(out[len(base):], more)
		return out
	}
	granted, message := parse(with(base, "--editor-agent", "claude-code", "--editor-agent-executable=/x/claude",
		"--editor-agent-home", "/h", "--editor-agent-model=m-1", "--editor-agent-access", "read-only"))
	testing.expect_value(t, message, "")
	testing.expect_value(t, granted.draft.agent, "claude-code")
	testing.expect_value(t, granted.draft.executable, "/x/claude")
	testing.expect_value(t, granted.draft.home, "/h")
	testing.expect_value(t, granted.draft.model, "m-1")
	testing.expect_value(t, granted.draft.access, "read-only")
	testing.expect_value(t, granted.draft.deadline_ms, u64(600_000))
	short := with(base, "--editor-agent=codex", "--editor-agent-executable", "/x/codex")
	plain, none := parse(short)
	testing.expect(t, none == "" && plain.draft.agent == "codex" && plain.draft.access == "" && plain.draft.model == "")
	bare, quiet := parse(base)
	testing.expect(t, quiet == "" && bare.draft == {})
	for value in ([]u64{1_000, 86_399_000}) {
		text := "1000" if value == 1_000 else "86399000"
		timed, refused := parse(with(short, "--editor-agent-deadline-ms", text))
		testing.expect(t, refused == "" && timed.draft.deadline_ms == value)
	}
	cases := [][]string {
		with(short, "--editor-agent-deadline-ms", "999"),
		with(short, "--editor-agent-deadline-ms=86399001"),
		with(short, "--editor-agent-deadline-ms", "0"),
		with(short, "--editor-agent-deadline-ms", "1000", "--editor-agent-deadline-ms", "1000"),
		with(short, "--editor-agent", "codex"),
		with(short, "--editor-agent-executable", "/x/codex"),
		with(short, "--editor-agent-home", "/h", "--editor-agent-home", "/h"),
		with(short, "--editor-agent-model", "m", "--editor-agent-model", "m"),
		with(short, "--editor-agent-access", "read-only", "--editor-agent-access", "read-only"),
		with(base, "--editor-agent", "codex"),
		with(base, "--editor-agent-executable", "/x/codex"),
		with(base, "--editor-agent-home", "/h"),
		with(base, "--editor-agent-model", "m"),
		with(base, "--editor-agent-access", "read-only"),
		with(base, "--editor-agent-deadline-ms", "1000"),
		{"--profile", "team", "--editor-root", "/p", "--editor-agent", "codex", "--editor-agent-executable", "/x/codex"},
	}
	for args in cases {
		_, refused := parse(args)
		testing.expectf(t, refused != "", "accepted %v", args)
	}
}

// The public options select the profile and grant nothing. Some gates list the
// webcli tests exactly, so a listed test calls this.
@(private = "file")
check_public_graphql_options :: proc(t: ^testing.T) {
	check_public_console_options(t)
	bare, message := parse([]string{"--graphql-public"})
	testing.expect(t, message == "" && bare.graphql_public && !bare.graphql_write && bare.graphql_runs == "" && bare.store.root == "")
	full, none := parse([]string{"--store=/private/s", "--scope", "user", "--graphql-public", "--graphql-write", "--graphql-runs", "/private/r"})
	testing.expect(t, none == "" && full.graphql_write && full.graphql_runs == "/private/r")
	plain, quiet := parse([]string{})
	testing.expect(t, quiet == "" && !plain.graphql_public)
	cases := [][]string {
		{"--graphql-write"},
		{"--graphql-runs", "/private/r"},
		{"--graphql-public", "--graphql-public"},
		{"--graphql-public", "--graphql-write", "--graphql-write"},
		{"--graphql-public", "--graphql-runs", "relative"},
		{"--graphql-public", "--graphql-runs", "/a", "--graphql-runs", "/a"},
		{"--graphql-public", "--graphql-runs"},
		{"--graphql-public=yes"},
		{"status", "--graphql-public"},
	}
	for args in cases {
		_, refused := parse(args)
		testing.expectf(t, refused != "", "accepted %v", args)
	}
	check_public_owner_grants(t)
}

// The console roots need the public profile and an instance store.
@(private = "file")
check_public_console_options :: proc(t: ^testing.T) {
	granted, message := parse([]string{"--graphql-public", "--graphql-console", "--store", "/private/s", "--scope", "user",
		"--console-source", "/private/w/flow.json", "--console-runs", "/private/r", "--console-run", "7", "alpha"})
	testing.expect(t, message == "" && granted.graphql_console && !granted.graphql_write)
	testing.expect(t, granted.console.source_count == 1 && granted.console.run_count == 1)
	bare, quiet := parse([]string{"--graphql-public", "--store", "/private/s", "--scope", "user"})
	testing.expect(t, quiet == "" && !bare.graphql_console)
	cases := [][]string {
		{"--graphql-console"},
		{"--graphql-console", "--store", "/private/s", "--scope", "user"},
		{"--graphql-public", "--graphql-console"},
		{"--graphql-public", "--store", "/private/s", "--scope", "user", "--graphql-console", "--graphql-console"},
		{"--graphql-public", "--store", "/private/s", "--scope", "user", "--graphql-console=yes"},
		{"status", "--graphql-console"},
	}
	for args in cases {
		_, refused := parse(args)
		testing.expectf(t, refused != "", "accepted %v", args)
	}
	check_console_joins_the_other_grants(t)
}

// The console, registry and passkey grants parse as one launch, and a console
// root may overlap none of the roots the other grants name.
@(private = "file")
check_console_joins_the_other_grants :: proc(t: ^testing.T) {
	all, message := parse([]string{"--graphql-public", "--store", "/private/s", "--scope", "user", "--graphql-runs", "/private/runs",
		"--graphql-console", "--console-source", "/private/w/flow.json", "--console-runs", "/private/r", "--console-run", "7", "alpha",
		"--graphql-catalog", "/private/catalog", "--graphql-catalog-config", "/private/catalog-config", "--graphql-catalog-registry",
		"--profile-dir", "/private/c", "--graphql-config", "configuration",
		"--auth-root", "/private/auth", "--auth-origin", "http://localhost:8787"})
	testing.expect(t, message == "" && all.graphql_console && all.graphql_registry.registry && all.auth.root == "/private/auth")
	testing.expect(t, all.graphql_config_count == 1 && all.console.run_count == 1)

	template: [1024]u8
	temporary := string(posix.getenv("TMPDIR"))
	resolved: [1024]u8
	if !testing.expect(t, posix.realpath(strings.clone_to_cstring(temporary, context.temp_allocator), raw_data(resolved[:])) != nil) {return}
	n := copy(template[:], string(cstring(raw_data(resolved[:]))))
	n += copy(template[n:], "/console-apart.XXXXXX")
	if !testing.expect(t, posix.mkdtemp(raw_data(template[:])) != nil) {return}
	base := string(template[:n])
	dirs: [3]string
	for name, i in ([]string{"/console", "/other", "/console/nested"}) {
		dirs[i] = strings.concatenate({base, name}, context.temp_allocator)
		testing.expect(t, posix.mkdir(strings.clone_to_cstring(dirs[i], context.temp_allocator), {.IRUSR, .IWUSR, .IXUSR}) == .OK)
	}
	defer {
		#reverse for dir in dirs {_ = posix.rmdir(strings.clone_to_cstring(dir, context.temp_allocator))}
		_ = posix.rmdir(strings.clone_to_cstring(base, context.temp_allocator))
	}
	console, other, nested := dirs[0], dirs[1], dirs[2]

	request: Request
	request.console.runs_root = console
	request.auth.root, request.graphql_registry.project, request.graphql_registry.local_root = other, other, other
	testing.expect(t, console_roots_ok(request, nil))
	for overlap in ([]string{console, nested, base}) {
		for slot in 0 ..< 4 {
			changed := request
			switch slot {
			case 0: changed.auth.root = overlap
			case 1: changed.graphql_registry.project = overlap
			case 2: changed.graphql_registry.project_config = overlap
			case: changed.graphql_registry.local_root = overlap
			}
			testing.expectf(t, !console_roots_ok(changed, nil), "slot %d accepted %s", slot, overlap)
		}
	}

	// The directory of a console source is held to the same rule.
	sourced: Request
	sourced.console.sources[0] = strings.concatenate({console, "/flow.json"}, context.temp_allocator)
	sourced.console.source_count = 1
	sourced.auth.root = other
	testing.expect(t, console_roots_ok(sourced, nil))
	sourced.auth.root = console
	testing.expect(t, !console_roots_ok(sourced, nil))
}

// Each operand belongs to the grant before it and only to its own family.
@(private = "file")
check_public_owner_grants :: proc(t: ^testing.T) {
	granted, message := parse([]string{"--graphql-public", "--profile-dir", "/private/c",
		"--graphql-config", "configuration", "--graphql-config", "updateWorkflowStorageConfiguration", "--storage", "/private/s",
		"--graphql-provider", "add", "--actor", "one", "--expected-revision", "2"})
	testing.expect(t, message == "" && granted.graphql_config_count == 2 && granted.graphql_provider_count == 1)
	testing.expect(t, granted.graphql_config[0].name == "configuration" && granted.graphql_config[0].count == 0)
	testing.expect(t, granted.graphql_config[1].count == 2 && granted.graphql_config[1].operands[1] == "/private/s")
	testing.expect(t, granted.graphql_provider[0].name == "add" && granted.graphql_provider[0].count == 4)
	testing.expect(t, !granted.graphql_write)
	cases := [][]string {
		{"--graphql-public", "--graphql-config", "configuration"},
		{"--profile-dir", "/private/c", "--graphql-config", "configuration"},
		{"--profile-dir", "/private/c", "--graphql-provider", "list"},
		{"--graphql-public", "--profile-dir", "/private/c", "--graphql-config"},
		{"--graphql-public", "--profile-dir", "/private/c", "--storage", "/private/s"},
		{"--graphql-public", "--profile-dir", "/private/c", "--graphql-config", "configuration", "--actor", "one"},
		{"--graphql-public", "--profile-dir", "/private/c", "--graphql-provider", "list", "--storage", "/private/s"},
		{"--graphql-public", "--profile-dir", "/private/c", "--graphql-config", "configuration",
			"--graphql-config", "configuration", "--graphql-config", "configuration"},
	}
	for args in cases {
		_, refused := parse(args)
		testing.expectf(t, refused != "", "accepted %v", args)
	}
}

@(test)
store_selectors_are_paired :: proc(t: ^testing.T) {
	request, message := parse([]string{"--store", "/private/store", "--scope=project", "--port", "0"})
	testing.expect(t, message == "" && request.store.root == "/private/store" && request.store.scope == .Project)
	plain, none := parse([]string{})
	testing.expect(t, none == "" && plain.store.root == "")
	cases := [][]string {
		{"--store", "/private/store"},
		{"--scope", "user"},
		{"--store", "relative", "--scope", "user"},
		{"--store", "/a", "--store", "/a", "--scope", "user"},
		{"--store", "/a", "--scope", "user", "--scope", "user"},
		{"--store", "/a", "--scope", "team"},
		{"status", "--store", "/a"},
	}
	for args in cases {
		_, refused := parse(args)
		testing.expectf(t, refused != "", "accepted %v", args)
	}
}

@(test)
configuration_grant_needs_one_absolute_root :: proc(t: ^testing.T) {
	spaced, message := parse([]string{"--profile", "team", "--profile-dir", "/private/config", "--port", "0"})
	testing.expect(t, message == "" && spaced.profile_dir == "/private/config" && spaced.port == 0)
	attached, none := parse([]string{"--profile-dir=/private/config"})
	testing.expect(t, none == "" && attached.profile_dir == "/private/config")
	plain, quiet := parse([]string{})
	testing.expect(t, quiet == "" && plain.profile_dir == "" && plain.auth.root == "" && plain.auth.origin == "")
	passkeys, silent := parse([]string{"--auth-root", "/private/auth", "--auth-origin=http://localhost:8787"})
	testing.expect(t, silent == "" && passkeys.auth.root == "/private/auth" && passkeys.auth.origin == "http://localhost:8787")
	cases := [][]string {
		{"--auth-root", "/private/auth"},
		{"--auth-origin", "http://localhost:8787"},
		{"--auth-root", "relative", "--auth-origin", "http://localhost:8787"},
		{"--auth-root", "/a", "--auth-origin", "http://example.test"},
		{"--auth-root", "/a", "--auth-root", "/a", "--auth-origin", "http://localhost"},
		{"--auth-root", "/a", "--auth-origin", "http://localhost", "--auth-origin", "http://localhost"},
		{"status", "--auth-root", "/a"},
		{"--profile-dir"},
		{"--profile-dir="},
		{"--profile-dir", "relative"},
		{"--profile-dir", "--port"},
		{"--profile-dir", "/a", "--profile-dir", "/a"},
		{"status", "--profile-dir", "/a"},
		{"--profile-dir", "/a", "status"},
	}
	for args in cases {
		_, refused := parse(args)
		testing.expectf(t, refused != "", "accepted %v", args)
	}
	check_combined_passkey_grants(t)
	check_environment_opt_ins(t)
}

// The settings and device opt-ins come from the environment, not argv. Each is
// off by default, judged alone, and refused before the host does any I/O. The
// prior values are restored.
@(private = "file")
check_environment_opt_ins :: proc(t: ^testing.T) {
	names := [?]cstring{"NOKO_SETTINGS_PROFILE", "NOKO_SETTINGS_WRITE_PROFILE", "NOKO_DEVICE_AUTH_ROOT"}
	prior: [len(names)]cstring
	for name, i in names {
		if value := posix.getenv(name); value != nil {
			prior[i] = strings.clone_to_cstring(string(value), context.temp_allocator)
		}
		_ = posix.unsetenv(name)
	}
	defer for name, i in names {
		if prior[i] == nil {
			_ = posix.unsetenv(name)
		} else {
			_ = posix.setenv(name, prior[i], true)
		}
	}

	off, quiet := settings_config("team")
	testing.expect(t, quiet && !off.enabled && !off.writable)
	unmounted, silent := device_config()
	testing.expect(t, silent && unmounted == "")

	_ = posix.setenv("NOKO_SETTINGS_PROFILE", "team", true)
	read, read_ok := settings_config("team")
	testing.expect(t, read_ok && read.enabled && !read.writable)
	_, other_ok := settings_config("default")
	testing.expect(t, !other_ok)
	_ = posix.setenv("NOKO_SETTINGS_WRITE_PROFILE", "team", true)
	write, write_ok := settings_config("team")
	testing.expect(t, write_ok && write.enabled && write.writable)
	_ = posix.setenv("NOKO_SETTINGS_WRITE_PROFILE", "other", true)
	_, mismatched := settings_config("team")
	testing.expect(t, !mismatched)
	_ = posix.unsetenv("NOKO_SETTINGS_PROFILE")
	_ = posix.setenv("NOKO_SETTINGS_WRITE_PROFILE", "team", true)
	_, write_alone := settings_config("team")
	testing.expect(t, !write_alone)

	_ = posix.setenv("NOKO_DEVICE_AUTH_ROOT", "/private/device", true)
	root, rooted := device_config()
	testing.expect(t, rooted && root == "/private/device")
	for value in ([]cstring{"", "relative"}) {
		_ = posix.setenv("NOKO_DEVICE_AUTH_ROOT", value, true)
		_, accepted := device_config()
		testing.expectf(t, !accepted, "accepted %q", value)
	}

	// The host itself exits with a usage error for each bad opt-in. The home does
	// not exist, so a lost refusal cannot publish server state.
	request, message := parse([]string{"--profile", "team", "--port", "0"})
	testing.expect(t, message == "")
	// The write grant is still set without its read grant.
	testing.expect_value(t, run_host("/nonexistent-noko-home", request), 2)
	_ = posix.unsetenv("NOKO_SETTINGS_WRITE_PROFILE")
	// The device root is still relative.
	testing.expect_value(t, run_host("/nonexistent-noko-home", request), 2)
}

// Passkey options compose with every public GraphQL grant and relax none of
// their refusals.
@(private = "file")
check_combined_passkey_grants :: proc(t: ^testing.T) {
	all, message := parse([]string{"--auth-root", "/private/auth", "--auth-origin", "http://localhost:8787",
		"--graphql-public", "--graphql-catalog", "/private/catalog", "--graphql-catalog-config=/private/catalog-config",
		"--profile-dir", "/private/c", "--graphql-config", "configuration", "--graphql-config",
		"updateWorkflowStorageConfiguration", "--storage", "/private/s", "--graphql-provider", "add", "--actor", "one"})
	testing.expect(t, message == "" && all.auth.root == "/private/auth" && all.auth.origin == "http://localhost:8787")
	testing.expect(t, all.graphql_public && all.graphql_catalog == "/private/catalog" && all.graphql_catalog_config == "/private/catalog-config")
	testing.expect(t, all.profile_dir == "/private/c" && all.graphql_config_count == 2 && all.graphql_config[1].count == 2)
	testing.expect(t, all.graphql_provider_count == 1 && all.graphql_provider[0].count == 2)
	cases := [][]string {
		{"--graphql-public", "--auth-root", "/private/auth"},
		{"--auth-root", "/private/auth", "--auth-origin", "http://localhost", "--graphql-public", "--graphql-catalog", "/private/catalog"},
		{"--auth-root", "/private/auth", "--auth-origin", "http://localhost", "--graphql-catalog", "/a", "--graphql-catalog-config", "/b"},
		{"--auth-root", "/private/auth", "--auth-origin", "http://localhost", "--profile-dir", "/a", "--graphql-config", "configuration"},
	}
	for args in cases {
		_, refused := parse(args)
		testing.expectf(t, refused != "", "accepted %v", args)
	}
	for option in ([]string{"--graphql-catalog", "--graphql-config", "--graphql-provider", "--auth-root", "--auth-origin"}) {
		testing.expectf(t, strings.contains(HELP, option), "help omits %s", option)
	}
}
