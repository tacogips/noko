// Test consumer of odin/commandrun for tests/command_steps/check.py. It owns no
// rule: it renders, masks and runs exactly what the spec file says.
package main

import "core:encoding/json"
import "core:fmt"
import "core:os"

import cr "../../../odin/commandrun"

Render_Spec :: struct {
	form, kind, stage, data_file: string,
	accept_any: bool,
	code: i32,
	timeout_ms: u64,
	chunk: int,
	secrets: []string,
}

Run_Spec :: struct {
	argv: []string,
	cwd, stdin_file, out_file, cancel_file: string,
	env: [][2]string,
	timeout_ms, grace_ms: u64,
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

render :: proc(path: string) {
	spec: Render_Spec
	if json.unmarshal(read(path), &spec) != nil {fail("bad spec")}
	form: cr.Form
	switch spec.form {
	case "stdout": form = .Stdout
	case "status": form = .Status
	case "report": form = .Report
	case: fail("bad form")
	}
	end := cr.End{code = spec.code, timeout_ms = spec.timeout_ms}
	switch spec.kind {
	case "exited": end.kind = .Exited
	case "signalled": end.kind = .Signalled
	case "spawn_failed": end.kind = .Spawn_Failed
	case "timed_out": end.kind = .Timed_Out
	case: fail("bad kind")
	}
	switch spec.stage {
	case "", "none":
	case "pipe": end.stage = .Pipe
	case "fork": end.stage = .Fork
	case "chdir": end.stage = .Chdir
	case "exec": end.stage = .Exec
	case: fail("bad stage")
	}
	data := read(spec.data_file)
	capture := new(cr.Capture)
	chunk := spec.chunk if spec.chunk > 0 else 4096
	for at := 0; at < len(data); at += chunk {
		cr.capture_add(capture, data[at:min(at + chunk, len(data))])
	}
	cr.mask_secrets(capture, spec.secrets)
	result: [cr.RESULT_BYTES]u8
	n, failed, ok := cr.render_result(result[:], form, spec.accept_any, end, capture)
	if !ok {fail("no result")}
	_, _ = os.write(os.stdout, result[:n])
	os.exit(10 if failed else 0)
}

Flag :: struct {path: string}

cancelled :: proc(ctx: rawptr) -> bool {
	f := (^Flag)(ctx)
	return f.path != "" && os.exists(f.path)
}

run :: proc(path: string) {
	spec: Run_Spec
	if json.unmarshal(read(path), &spec) != nil {fail("bad spec")}
	env := make([]cr.Env_Entry, len(spec.env))
	for pair, i in spec.env {env[i] = {pair[0], pair[1]}}
	input: []u8
	if spec.stdin_file != "" {input = read(spec.stdin_file)}
	exe: [1100]u8
	flag := Flag{spec.cancel_file}
	capture := new(cr.Capture)
	end, status := cr.run(cr.self_path(&exe), {argv = spec.argv, cwd = spec.cwd, env = env, stdin = input},
		{timeout_ms = spec.timeout_ms, grace_ms = spec.grace_ms, hello_ms = cr.DEFAULT_HELLO_MS},
		cancelled, &flag, capture, context.allocator)
	if spec.out_file != "" {
		if os.write_entire_file(spec.out_file, capture.data[:capture.n]) != nil {fail("unwritable output")}
	}
	fmt.printfln(`{{"status":"%v","kind":"%v","stage":"%v","code":%d,"total":%d}}`,
		status, end.kind, end.stage, end.code, capture.total)
}

main :: proc() {
	args := os.args
	if len(args) == 2 && args[1] == cr.GUARD_VERB {os.exit(cr.guard_main())}
	if len(args) != 3 {fail("usage: render|run SPEC")}
	switch args[1] {
	case "render": render(args[2])
	case "run": run(args[2])
	case: fail("unknown verb")
	}
}
