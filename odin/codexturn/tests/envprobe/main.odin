package main

// Native envp/argv/cwd probe for codexturn check.py. Records the exact
// process environment it was exec'd with (os.environ reflects raw envp for a
// native binary, unlike a python3 shim) under $CODEX_HOME/envprobe.log, then
// exits without speaking the app-server protocol. check.py asserts the
// record; the noko exit code for this probe is not asserted.

import "core:os"
import "core:strings"

main :: proc() {
	chome := os.get_env_alloc("CODEX_HOME", context.temp_allocator)
	if chome == "" {
		return
	}
	cwd, _ := os.get_working_directory(context.temp_allocator)
	envs, _ := os.environ(context.temp_allocator)
	b := strings.builder_make(context.temp_allocator)
	for a in os.args {
		strings.write_string(&b, "ARGV ")
		strings.write_string(&b, a)
		strings.write_byte(&b, '\n')
	}
	strings.write_string(&b, "CWD ")
	strings.write_string(&b, cwd)
	strings.write_byte(&b, '\n')
	for v in envs {
		strings.write_string(&b, "ENV ")
		strings.write_string(&b, v)
		strings.write_byte(&b, '\n')
	}
	path := strings.concatenate({chome, "/envprobe.log"}, context.temp_allocator)
	_ = os.write_entire_file(path, transmute([]u8)strings.to_string(b))
}
