// The pure rules of package gitstep as a program, so that check.py can compare
// them with a second implementation: `config FILE` and `url URL`.
package main

import "core:fmt"
import "core:os"
import gs "../../../odin/gitstep"

config :: proc(path: string) -> int {
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil {return 2}
	defer delete(data)
	c: gs.Repo_Config
	if reason := gs.config_admit(data, false, &c, context.temp_allocator); reason != .None {
		fmt.println(gs.reason_name(reason))
		return 0
	}
	fmt.printfln("ok sha256=%v filemode=%v worktreeconfig=%v name=%s email=%s", c.sha256, c.filemode,
		c.worktree_config, c.name, c.email)
	return 0
}

url :: proc(text: string) -> int {
	transport, host, reason := gs.url_admit(text)
	if reason != .None {
		fmt.println(gs.reason_name(reason))
		return 0
	}
	fmt.printfln("ok %v %s", transport, host)
	return 0
}

main :: proc() {
	if len(os.args) != 3 {os.exit(2)}
	code := 2
	switch os.args[1] {
	case "config": code = config(os.args[2])
	case "url":    code = url(os.args[2])
	}
	free_all(context.temp_allocator)
	os.exit(code)
}
