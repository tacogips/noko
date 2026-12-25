#+test
#+build darwin
package pluginexec_local

import "core:strings"
import "core:sys/posix"
import "core:testing"

@(private = "file")
World :: struct {
	root: string,
	env:  Env,
}

@(private = "file")
MANIFEST :: "id = \"demo\"\nname = \"Demo\"\nversion = \"1.0.0\"\n[[commands]]\nname = \"hello\"\nexecutable = \"run.sh\"\nstdin = \"stream\"\n"

@(private = "file")
make_world :: proc(t: ^testing.T) -> World {
	context.allocator = context.temp_allocator
	base := string(posix.getenv("TMPDIR"))
	if base == "" {base = "/tmp"}
	template := make([]u8, 1024)
	copy(template, strings.concatenate({base, "/pluginexec.XXXXXXXX"}))
	testing.expect(t, posix.mkdtemp(raw_data(template)) != nil)
	root, ok := canonical(string(cstring(raw_data(template))))
	testing.expect(t, ok)
	for dir in ([]string{"home", "work", "source"}) {
		testing.expect(t, private_dir(join(root, dir)))
	}
	testing.expect(t, create_file(join(root, "source/noko-plugin.toml"), transmute([]u8)string(MANIFEST), 0o600))
	script := "#!/bin/sh\nexit 7\n"
	testing.expect(t, create_file(join(root, "source/run.sh"), transmute([]u8)script, 0o700))
	return {root, {home = join(root, "home"), cwd = join(root, "work"), executable = "/usr/bin/true"}}
}

@(private = "file")
remove_world :: proc(w: World) {
	context.allocator = context.temp_allocator
	_ = remove_tree(w.root)
}

@(private = "file")
expect :: proc(t: ^testing.T, result: Result, code: int, text: string) {
	r := result
	defer destroy_result(&r)
	testing.expect_value(t, r.code, code)
	testing.expect(t, strings.contains(r.out, text) || strings.contains(r.diagnostic, text), r.diagnostic)
}

@(private = "file")
installed :: proc(t: ^testing.T, w: World) {
	source := strings.concatenate({w.root, "/source"}, context.temp_allocator)
	expect(t, run_node_install({"demo", "--source", source}, w.env), EXIT_OK, "")
}

@(test)
install_lists_launches_and_refuses_duplicates :: proc(t: ^testing.T) {
	w := make_world(t)
	defer remove_world(w)
	installed(t, w)
	expect(t, run_plugin({"exec", "--list"}, w.env), EXIT_OK, "hello\n")
	expect(t, run_plugin({"exec", "hello"}, w.env), 7, "")
	source := strings.concatenate({w.root, "/source"}, context.temp_allocator)
	expect(t, run_node_install({"demo", "--source", source}, w.env), EXIT_FAILURE, "already installed")
	expect(t, run_plugin({"exec", "absent"}, w.env), EXIT_USAGE, "plugin command not found")
}

@(test)
drifted_executable_is_refused_before_launch :: proc(t: ^testing.T) {
	w := make_world(t)
	defer remove_world(w)
	installed(t, w)
	context.allocator = context.temp_allocator
	path := join(w.env.home, ".noko/plugins/installed/demo/run.sh")
	testing.expect(t, posix.unlink(cstr(path)) == .OK)
	changed := "#!/bin/sh\nexit 0\n"
	testing.expect(t, create_file(path, transmute([]u8)changed, 0o700))
	expect(t, run_plugin({"exec", "hello"}, w.env, context.temp_allocator), EXIT_FAILURE, "executable changed")
}

@(test)
project_catalog_and_unconfigured_download_refuse :: proc(t: ^testing.T) {
	w := make_world(t)
	defer remove_world(w)
	expect(t, run_plugin({"download", "demo"}, w.env), EXIT_FAILURE, "endpoint is not configured")
	context.allocator = context.temp_allocator
	testing.expect(t, private_dir(join(w.env.cwd, ".noko")))
	config := "[plugin.catalog]\nregistry_id = \"local\"\n"
	testing.expect(t, create_file(join(w.env.cwd, ".noko/config.toml"), transmute([]u8)config, 0o600))
	expect(t, run_plugin({"download", "demo"}, w.env, context.temp_allocator), EXIT_FAILURE, "user-only")
}
