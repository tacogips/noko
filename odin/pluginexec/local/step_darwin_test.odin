#+test
#+build darwin
package pluginexec_local

import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import px ".."

// All text of a test lives in context.temp_allocator.
@(private = "file")
World :: struct {
	root: string,
	env:  Env,
}

@(private = "file")
SCRIPT :: "#!/bin/sh\nexit 0\n"

@(private = "file")
manifest_of :: proc(id: string, extra := "") -> string {
	return strings.concatenate({"id = \"", id, "\"\nname = \"N\"\nversion = \"1.0.0\"\n",
		"[[actions]]\nname = \"send\"\nexecutable = \"run.sh\"\nworkflow_ids = [\"acme/send\"]\n", extra}, context.temp_allocator)
}

@(private = "file")
make_world :: proc(t: ^testing.T) -> World {
	base := string(posix.getenv("TMPDIR"))
	if base == "" {base = "/tmp"}
	template := make([]u8, 1024)
	copy(template, strings.concatenate({base, "/pluginstep.XXXXXXXX"}))
	testing.expect(t, posix.mkdtemp(raw_data(template)) != nil)
	root, ok := canonical(string(cstring(raw_data(template))))
	testing.expect(t, ok)
	for dir in ([]string{"home", "work"}) {testing.expect(t, private_dir(join(root, dir)))}
	return {root, {home = join(root, "home"), cwd = join(root, "work"), executable = "/usr/bin/true"}}
}

@(private = "file")
install_plugin :: proc(t: ^testing.T, w: World, id, manifest: string, scope := "user") {
	source := join(w.root, strings.concatenate({"source-", id, "-", scope}))
	testing.expect(t, private_dir(source))
	testing.expect(t, create_file(join(source, "noko-plugin.toml"), transmute([]u8)manifest, 0o600))
	testing.expect(t, create_file(join(source, "run.sh"), transmute([]u8)string(SCRIPT), 0o700))
	result := run_node_install({id, "--source", source, "--scope", scope}, w.env, context.temp_allocator)
	testing.expect_value(t, result.code, EXIT_OK)
}

// The answer for one id in a fresh target, which is released.
@(private = "file")
answer :: proc(w: World, want: px.Step_Want) -> px.Step_Refusal {
	target: Step_Target
	defer destroy_step_target(&target)
	return resolve_step(w.env, want, &target, context.allocator)
}

@(private = "file")
exists :: proc(path: string) -> bool {
	s: posix.stat_t
	return posix.lstat(cstr(path), &s) == .OK
}

@(private = "file")
overwrite :: proc(t: ^testing.T, path, text: string, mode: u16) {
	testing.expect(t, posix.unlink(cstr(path)) == .OK)
	testing.expect(t, create_file(path, transmute([]u8)text, mode))
}

@(test)
resolve_reads_two_stores_and_creates_nothing :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	context.allocator = context.temp_allocator
	w := make_world(t)
	defer _ = remove_tree(w.root)
	want := px.Step_Want{id = "acme/send"}
	testing.expect_value(t, answer(w, want), px.Step_Refusal.Missing)
	testing.expect(t, !exists(join(w.env.home, ".noko")) && !exists(join(w.env.cwd, ".noko")))

	install_plugin(t, w, "demo", manifest_of("demo"), "project")
	target: Step_Target
	defer destroy_step_target(&target)
	testing.expect_value(t, resolve_step(w.env, want, &target, context.allocator), px.Step_Refusal.None)
	store := join(w.env.cwd, ".noko/plugins")
	testing.expect(t, target.facts.store == store && target.facts.plugin == "demo" && target.facts.action == "send")
	testing.expect_value(t, target.program, join(store, "installed/demo/run.sh"))
	testing.expect_value(t, target.config, join(store, "config/demo"))
	testing.expect_value(t, target.state, join(store, "state/demo"))
	testing.expect(t, target.digest == px.step_digest(target.facts))
	testing.expect(t, !exists(target.config) && !exists(target.state))
	testing.expect(t, prepare_step_storage(&target) && exists(target.config) && exists(target.state))
	testing.expect(t, prepare_step_storage(&target))

	for id in ([?]string{"send", "demo/send"}) {
		testing.expect_value(t, answer(w, {id = id}), px.Step_Refusal.None)
	}
	// The same id in the other store is one too many.
	install_plugin(t, w, "demo", manifest_of("demo"), "user")
	testing.expect_value(t, answer(w, want), px.Step_Refusal.Ambiguous)
	// A store that cannot be collected is not an absent store.
	for at in ([?]int{1, 2}) {
		faults := Faults{collect_at = at}
		lost := w
		lost.env.fault = &faults
		testing.expect_value(t, answer(lost, want), px.Step_Refusal.Memory)
		testing.expect_value(t, faults.collected, at)
	}
}

@(test)
resolve_refuses_every_drift :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	context.allocator = context.temp_allocator
	w := make_world(t)
	defer _ = remove_tree(w.root)
	manifest := manifest_of("demo")
	install_plugin(t, w, "demo", manifest)
	digest := hex_of(transmute([]u8)manifest)
	want := px.Step_Want{id = "acme/send", version = "1.0.0", integrity = digest}
	testing.expect_value(t, answer(w, want), px.Step_Refusal.None)

	// An executable that could not be read for lack of memory is not drift.
	for at in 1 ..= 4 {
		faults := Faults{lost_pin = 1, lost_pin_at = at}
		starved := w
		starved.env.fault = &faults
		testing.expect_value(t, answer(starved, want), px.Step_Refusal.Memory)
		testing.expect_value(t, faults.pin_losses, 1)
	}

	testing.expect_value(t, answer(w, {id = "acme/other"}), px.Step_Refusal.Missing)
	testing.expect_value(t, answer(w, {id = "kaiba/send"}), px.Step_Refusal.Missing)
	testing.expect_value(t, answer(w, {id = "acme/send", version = "2.0.0"}), px.Step_Refusal.Version)
	zeros := strings.repeat("0", 64)
	testing.expect_value(t, answer(w, {id = "acme/send", integrity = zeros}), px.Step_Refusal.Version)

	installed := join(w.env.home, ".noko/plugins/installed/demo")
	program, stated := join(installed, "run.sh"), join(installed, "noko-plugin.toml")
	overwrite(t, program, "#!/bin/sh\nexit 1\n", 0o700)
	testing.expect_value(t, answer(w, want), px.Step_Refusal.Changed)
	overwrite(t, program, SCRIPT, 0o700)
	testing.expect_value(t, answer(w, want), px.Step_Refusal.None)

	overwrite(t, stated, strings.concatenate({manifest, "# edited\n"}), 0o600)
	testing.expect_value(t, answer(w, want), px.Step_Refusal.Changed)
	overwrite(t, stated, manifest, 0o600)

	index := join(w.env.home, ".noko/plugins", INDEX_NAME)
	text, _, status := read_file(index, 1 << 20)
	testing.expect_value(t, status, Read_Status.Ok)
	disabled, _ := strings.replace(string(text), `"enabled":true`, `"enabled":false`, 1)
	testing.expect(t, disabled != string(text) && replace_file(join(w.env.home, ".noko/plugins"), INDEX_NAME, transmute([]u8)disabled) == .Durable)
	testing.expect_value(t, answer(w, want), px.Step_Refusal.Disabled)
}

@(test)
resolve_refuses_what_a_step_cannot_confine :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	context.allocator = context.temp_allocator
	Row :: struct {id, extra: string, want: px.Step_Refusal}
	rows := [?]Row {
		{"a", "host_scopes = [\"files:read\"]\n", .Scopes},
		{"b", "host_scopes = [\"files:write\"]\n", .Untrusted},
		{"c", "sandbox = \"container\"\n", .Sandbox},
		{"d", "timeout_seconds = 0\n", .Sandbox},
		{"e", "sandbox = \"seatbelt\"\ntimeout_seconds = 3600\n", .None},
	}
	for row in rows {
		w := make_world(t)
		install_plugin(t, w, row.id, manifest_of(row.id, row.extra))
		testing.expectf(t, answer(w, {id = "acme/send"}) == row.want, "%s: %v", row.id, answer(w, {id = "acme/send"}))
		_ = remove_tree(w.root)
	}
}

@(private = "file")
Failing :: struct {
	backing:        mem.Allocator,
	requests, fail: int, // fail: the request that returns an error; 0 none
	live:           int,
}

@(private = "file")
failing_proc :: proc(
	data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location,
) -> ([]u8, mem.Allocator_Error) {
	f := (^Failing)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if size > 0 {
			f.requests += 1
			if f.requests == f.fail {return nil, .Out_Of_Memory}
		}
	}
	out, err := f.backing.procedure(f.backing.data, mode, size, alignment, old, old_size, loc)
	if err != nil {return out, err}
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		f.live += 1
	case .Resize, .Resize_Non_Zeroed:
		if old == nil && size > 0 {f.live += 1}
		if old != nil && size == 0 {f.live -= 1}
	case .Free:
		if old != nil {f.live -= 1}
	}
	return out, err
}

@(test)
resolve_releases_all_when_memory_fails :: proc(t: ^testing.T) {
	heap := context.allocator
	defer free_all(context.temp_allocator)
	context.allocator = context.temp_allocator
	w := make_world(t)
	defer _ = remove_tree(w.root)
	// 256 arguments and one above the out-of-band size.
	b := strings.builder_make()
	strings.write_string(&b, "args = [\"")
	for _ in 0 ..< 2000 {strings.write_byte(&b, 'x')}
	strings.write_byte(&b, '"')
	for _ in 1 ..< px.MAX_STEP_ARGS {strings.write_string(&b, ",\"a\"")}
	strings.write_string(&b, "]\n")
	install_plugin(t, w, "demo", manifest_of("demo", strings.to_string(b)))

	succeeded := false
	for fail in 1 ..= 400 {
		f := Failing{backing = heap, fail = fail}
		a := mem.Allocator{failing_proc, &f}
		target: Step_Target
		refusal := resolve_step(w.env, {id = "acme/send"}, &target, a)
		if refusal == .None {
			testing.expect(t, f.requests < fail && len(target.facts.args) == px.MAX_STEP_ARGS && len(target.facts.args[0]) == 2000)
			destroy_step_target(&target)
			destroy_step_target(&target)
			testing.expect_value(t, f.live, 0)
			succeeded = true
			break
		}
		testing.expectf(t, refusal == .Memory, "request %d: %v", fail, refusal)
		testing.expectf(t, target.arena == nil && target.program == "" && f.live == 0, "request %d leaves %d", fail, f.live)
	}
	testing.expect(t, succeeded)
}
