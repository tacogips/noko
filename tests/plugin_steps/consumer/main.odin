// Test consumer of odin/pluginrun for tests/plugin_steps/check.py. It owns no
// rule: it runs exactly what the spec file says, and is its own guard.
package main

import "core:encoding/hex"
import "core:encoding/json"
import "core:fmt"
import "core:os"

import pr "../../../odin/pluginrun"

Spec :: struct {
	home, program, digest, working_dir, stdin_file, out_file, cancel_file: string,
	args, writes: []string,
	env: [][2]string,
	timeout_ms: u64,
}

fail :: proc(message: string) -> ! {
	fmt.eprintfln("consumer: %s", message)
	os.exit(2)
}

read :: proc(path: string) -> []u8 {
	data, err := os.read_entire_file_from_path(path, context.allocator)
	if err != nil {fail("unreadable file")}
	return data
}

cancelled :: proc(ctx: rawptr) -> bool {
	path := (^string)(ctx)^
	return path != "" && os.exists(path)
}

main :: proc() {
	if len(os.args) == 2 && os.args[1] == pr.GUARD_VERB {
		os.exit(pr.guard_main())
	}
	if len(os.args) != 3 || os.args[1] != "run" {fail("usage: run SPEC")}
	spec: Spec
	if json.unmarshal(read(os.args[2]), &spec) != nil {fail("bad spec")}
	digest, decoded := hex.decode(transmute([]u8)spec.digest)
	if decoded != nil || len(digest) != 32 {fail("bad digest")}
	env := make([]pr.Env_Entry, len(spec.env))
	for pair, i in spec.env {env[i] = {pair[0], pair[1]}}
	request := pr.Request {
		home = spec.home, program = spec.program, args = spec.args, working_dir = spec.working_dir,
		writes = spec.writes, env = env, input = read(spec.stdin_file), timeout_ms = spec.timeout_ms,
	}
	copy(request.digest[:], digest)
	self: [1100]u8
	guard := pr.self_path(&self)
	if guard == "" {fail("no own path")}
	output, end, status := pr.run(guard, request, cancelled, &spec.cancel_file, context.allocator)
	if os.write_entire_file(spec.out_file, output) != nil {fail("unwritable output")}
	fmt.printf(`{{"status":"%v","kind":"%v","code":%d}}`, status, end.kind, end.code)
}
