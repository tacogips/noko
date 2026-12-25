// Test program of the container step checks
// (docs/migration/noko-container-steps.md section 14.2):
//
//   consumer grammar   the plan's profile and image rules against the registry's
//   consumer client    the arguments of one launch, one per line
//   consumer settle    every answer of the runner and what it comes to
package main

import "core:fmt"
import "core:os"
import "core:strings"
import cr "../../../odin/commandrun"
import crun "../../../odin/containerrun"
import reg "../../../odin/containerregistry"
import fpl "../../../odin/flowplan"

// A JSON string body for one candidate name or image.
quoted :: proc(text: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	hex := "0123456789abcdef"
	for i in 0 ..< len(text) {
		c := text[i]
		switch {
		case c == '"' || c == '\\':
			strings.write_byte(&b, '\\')
			strings.write_byte(&b, c)
		case c < 0x20:
			strings.write_string(&b, `\u00`)
			strings.write_byte(&b, hex[c >> 4])
			strings.write_byte(&b, hex[c & 15])
		case:
			strings.write_byte(&b, c)
		}
	}
	return strings.to_string(b)
}

// Whether the plan grammar takes a container node with these members.
accepted :: proc(members: string) -> bool {
	source := strings.concatenate({
		`{"format":"noko-plan-2","id":"t","entryStepId":"s","nodes":[{"id":"s","kind":"literal","text":"a"},{"id":"c","kind":"container","container":{"command":["wc"],"output":"stdout",`,
		members,
		`}}],"steps":[{"id":"s","nodeId":"s"},{"id":"c","nodeId":"c"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"c"}}]}`,
	}, context.temp_allocator)
	plan, d := fpl.compile(transmute([]u8)source, nil, context.allocator)
	if d.code != .None {return false}
	defer fpl.release(&plan)
	return fpl.admit(&plan, {roles = {.Compute}, kinds = {.Container}}).code == .None
}

candidates :: proc(longest: int) -> [dynamic]string {
	out := make([dynamic]string)
	append(&out, "", "a", "default", "auto", "docker", "podman", "apple-container", "Default", "é", "aé")
	for c in 1 ..< 128 {
		one := [1]u8{u8(c)}
		append(&out, strings.clone(string(one[:])), strings.concatenate({"a", string(one[:])}))
	}
	for n in ([?]int{longest - 1, longest, longest + 1}) {
		append(&out, strings.repeat("a", n))
	}
	return out
}

grammar :: proc() {
	checked, failed := 0, 0
	for name in candidates(reg.MAX_STORED_NAME_BYTES) {
		got := accepted(strings.concatenate({`"profile":"`, quoted(name), `"`}))
		want := reg.valid_stored_name(name)
		checked += 1
		if got != want {
			failed += 1
			fmt.printfln("profile %q: plan %v registry %v", name, got, want)
		}
	}
	for image in candidates(reg.MAX_NEW_IMAGE_BYTES) {
		got := accepted(strings.concatenate({`"runtime":"docker","image":"`, quoted(image), `"`}))
		want := reg.valid_image(image, reg.MAX_NEW_IMAGE_BYTES)
		checked += 1
		if got != want {
			failed += 1
			fmt.printfln("image %q: plan %v registry %v", image, got, want)
		}
	}
	fmt.printfln("%d %d", checked, failed)
	if failed != 0 {os.exit(1)}
}

client :: proc() {
	args := [?]string{"sh", "-c", "x"}
	names := [?]string{"A", "B"}
	launch := crun.Launch{
		name = "noko-00000000000000000000000000000000", label = "0000000000000007",
		image_id = "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
		cwd = "/w", workspace = "/tmp", args = args[:], env_names = names[:], cpus = 4, memory_mib = 4096, pids = 512,
	}
	c := new(crun.Client)
	defer free(c)
	if !crun.build_run(c, "/self", {runner = "/r/docker", endpoint = "unix:///s", config_dir = "/c"}, launch) {os.exit(1)}
	for arg in c.argv[:c.argc] {
		fmt.println(arg)
	}
}

settle :: proc() {
	for status in cr.Run_Status {
		for kind in cr.End_Kind {
			for code in ([?]i32{0, 1, 125}) {
				for removed in ([?]bool{false, true}) {
					end := cr.End{kind = kind, code = code}
					fmt.println(status, kind, code, removed, crun.needs_removal(status, end), crun.settle(status, end, removed))
				}
			}
		}
	}
}

main :: proc() {
	mode := os.args[1] if len(os.args) == 2 else ""
	switch mode {
	case "grammar": grammar()
	case "client": client()
	case "settle": settle()
	case:
		fmt.eprintln("usage: consumer grammar|client|settle")
		os.exit(2)
	}
}
