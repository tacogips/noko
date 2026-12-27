// An independent API consumer of odin/knowledgecli, as a future UI host would
// be: it imports only the public package surface and drives real private
// directories under the scratch directory given as the first argument. It
// never reaches the store or the domain directly, and a tracking allocator
// proves that run releases everything it owns.
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import knowledgecli "../../../odin/knowledgecli"

failed := false
checks := 0

check :: proc(ok: bool, what: string, args: ..any) {
	checks += 1
	if !ok {
		failed = true
		fmt.eprintf("knowledgecli consumer: ")
		fmt.eprintfln(what, ..args)
	}
}

Out :: struct {
	code:   int,
	stdout: string,
	stderr: string,
	read:   int, // stdin bytes consumed
}

counter := 0
root: string

new_file :: proc(data: string) -> i32 {
	counter += 1
	path := fmt.ctprintf("%s/io.%d", root, counter)
	fd := i32(posix.open(path, {.CREAT, .EXCL, .RDWR, .CLOEXEC}, transmute(posix.mode_t)u16(0o600)))
	if fd >= 0 && len(data) > 0 {
		knowledgecli.write_all(fd, transmute([]u8)data)
	}
	if fd >= 0 {posix.lseek(posix.FD(fd), 0, .SET)}
	return fd
}

slurp :: proc(fd: i32) -> string {
	posix.lseek(posix.FD(fd), 0, .SET)
	buf: [dynamic]u8
	chunk: [4096]u8
	for {
		n := posix.read(posix.FD(fd), raw_data(chunk[:]), len(chunk))
		if n <= 0 {break}
		append(&buf, ..chunk[:n])
	}
	return string(buf[:])
}

exec :: proc(argv: []string, stdin := "") -> Out {
	in_fd, out_fd, err_fd := new_file(stdin), new_file(""), new_file("")
	check(in_fd >= 0 && out_fd >= 0 && err_fd >= 0, "stream files")
	o: Out
	o.code = knowledgecli.run(argv, knowledgecli.Streams{in_fd, out_fd, err_fd}, context.allocator)
	o.read = int(posix.lseek(posix.FD(in_fd), 0, .CUR))
	o.stdout, o.stderr = slurp(out_fd), slurp(err_fd)
	posix.close(posix.FD(in_fd))
	posix.close(posix.FD(out_fd))
	posix.close(posix.FD(err_fd))
	return o
}

release :: proc(o: ^Out) {
	delete(o.stdout)
	delete(o.stderr)
}

store_dir :: proc(name: string) -> string {
	path := fmt.aprintf("%s/%s", root, name)
	check(posix.mkdir(strings.clone_to_cstring(path, context.temp_allocator), transmute(posix.mode_t)u16(0o700)) == .OK, "mkdir")
	return path
}

image :: proc(dir: string) -> string {
	fd := i32(posix.open(fmt.ctprintf("%s/knowledge.img", dir), {.CLOEXEC}))
	if fd < 0 {return ""}
	defer posix.close(posix.FD(fd))
	return slurp(fd)
}

args :: proc(parts: ..[]string) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	for p in parts {append(&out, ..p)}
	return out[:]
}

// Slice literals live on the stack, so every list is copied to temporary
// storage before it is returned.
consent :: proc(verb, id: string, version, revision: int, peer := "") -> []string {
	v, r := fmt.tprintf("%d", version), fmt.tprintf("%d", revision)
	base := args([]string{"--actor", "user", "--version", v, "--revision", r, "--confirm", verb, "user", id, "lib", "book", "topicless", v, r})
	if len(peer) == 0 {return base}
	return args(base, []string{"PEER", peer})
}

source_expect :: proc(argv: []string, status: int, output: string, reason := "") {
	result := exec(argv)
	defer release(&result)
	check(result.code == status, "named source status %v: %s", argv, result.stderr)
	if status == 0 {
		check(result.stderr == "" && strings.contains(result.stdout, output), "named source output: %s", result.stdout)
	} else {
		check(result.stdout == "" && strings.contains(result.stderr, reason), "named source refusal: %s", result.stderr)
	}
}

named_source_rotation :: proc() {
	dir := store_dir("named")
	defer delete(dir)
	root_args := []string{"--store", dir}
	base := args(root_args, []string{"--library", "lib", "--notebook", "book"})
	topicless := args(base, []string{"--topicless"})
	east := args(base, []string{"--topic", "east"})
	json := []string{"--output", "json"}
	title := []string{"--title", "東京検索"}
	for literal, i in ([][]string{topicless, east}) {
		id := fmt.tprintf("%d", 7 + i)
		v := fmt.tprintf("%d", i)
		token := []string{"topicless"}
		if i == 1 {token = []string{"topic", "east"}}
		setup := exec(args([]string{"create", id}, literal, []string{"--stdin", "--actor", "user", "--version", v,
			"--revision", "0", "--confirm", "create", "user", id, "lib", "book"}, token, []string{v, "0"}),
			"# 東京検索\nprivate note body\n")
		check(setup.code == 0, "named source fixture: %s", setup.stderr)
		release(&setup)
		source_expect(args([]string{"find"}, literal, title, json), 0, fmt.tprintf(`"id":"%s"`, id))
	}
	frozen := image(dir)
	defer delete(frozen)
	for name, i in ([]string{"alpha", "beta"}) {
		token := []string{"topicless"}
		literal := topicless
		if i == 1 {token = []string{"topic", "east"}; literal = east}
		source_expect(args([]string{"source", "create", name}, literal, json,
			[]string{"--generation", "0", "--actor", "user", "--confirm", "create", "user", name, "0", "lib", "book"}, token),
			0, `"generation":"1"`)
		source_expect(args([]string{"source", "list"}, root_args, json), 0, fmt.tprintf(`"name":"%s"`, name))
		source_expect(args([]string{"source", "inspect", name}, root_args, json), 0, `"library":"lib","notebook":"book"`)
		source_expect(args([]string{"source", "test", name}, root_args, json, []string{"--generation", "1"}), 0, `"generation":"1"`)
		for verb in ([]string{"list", "find"}) {
			extra: []string
			if verb == "find" {extra = title}
			left := exec(args([]string{verb}, literal, extra, json))
			right := exec(args([]string{verb}, root_args, []string{"--source", name, "--generation", "1"}, extra, json))
			expected := fmt.tprintf(`"id":"%d"`, 7 + i)
			check(left.code == 0 && right.code == 0 && left.stdout == right.stdout &&
				strings.contains(right.stdout, expected), "named %s %s must equal literal: %s", verb, name, right.stderr)
			release(&left)
			release(&right)
		}
	}
	source_expect(args([]string{"source", "rotate", "alpha"}, east, json,
		[]string{"--generation", "1", "--actor", "user", "--confirm", "rotate", "user", "alpha", "1", "lib", "book", "topic", "east"}),
		0, `"generation":"2"`)
	source_expect(args([]string{"list"}, root_args, []string{"--source", "alpha", "--generation", "1"}), 1, "", "source-stale")
	source_expect(args([]string{"find"}, root_args, []string{"--source", "alpha", "--generation", "2"}, title, json), 0, `"id":"8"`)
	source_expect(args([]string{"source", "revoke", "alpha"}, root_args, json,
		[]string{"--generation", "2", "--actor", "user", "--confirm", "revoke", "user", "alpha", "2"}), 0, `"generation":"3"`)
	source_expect(args([]string{"source", "inspect", "alpha"}, root_args, json), 0, `"generation":"3","state":"revoked"`)
	for gen in ([]string{"1", "2"}) {
		source_expect(args([]string{"list"}, root_args, []string{"--source", "alpha", "--generation", gen}), 1, "", "source-revoked")
	}
	source_expect(args([]string{"list"}, root_args, []string{"--source", "beta", "--generation", "1"}, json), 0, `"id":"8"`)
	source_expect(args([]string{"list", "--source", "beta", "--generation", "1"}), 2, "", "usage-missing-option")
	source_expect(args([]string{"list", "--source", "beta", "--generation", "1"}, east), 2, "", "usage-conflicting-option")
	after := image(dir)
	check(frozen == after, "named operations changed the note image")
	delete(after)
}

main :: proc() {
	if len(os.args) != 2 {
		fmt.eprintln("usage: consumer SCRATCH")
		os.exit(2)
	}
	root = os.args[1]
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	context.allocator = mem.tracking_allocator(&track)

	// Typed API: parse and admit are pure.
	req, why := knowledgecli.parse([]string{"list", "--store", "/s", "--library", "l", "--notebook", "b", "--topicless"})
	check(why == .None && req.verb == .List && req.limit == knowledgecli.DEFAULT_LIMIT, "parse list")
	_, why = knowledgecli.parse([]string{"list", "--store", "/s", "--library", "l"})
	check(why == .Missing_Option, "missing scope option")
	d := knowledgecli.admit(req, knowledgecli.Facts{})
	check(d.ok && !d.read_input && d.ops == {.List}, "list admits with the List operation only")
	for v in knowledgecli.Verb {
		ops := knowledgecli.required_ops(v)
		check(ops != {} && .Read_Content not_in ops || v == .Export || v == .Read_Attachment, "operations for %v", v)
	}

	named_source_rotation()
	dir := store_dir("a")
	scope := []string{"--store", dir, "--library", "lib", "--notebook", "book", "--topicless"}

	o := exec(args([]string{"--help"}))
	check(o.code == 0 && strings.has_prefix(o.stdout, "noko knowledge:") && o.stderr == "", "help")
	release(&o)
	o = exec(args([]string{"list"}, scope))
	check(o.code == 0 && strings.contains(o.stdout, "version: 0"), "empty list reports version 0: %s", o.stderr)
	release(&o)
	text := "# 日本語 title\nmultiline\n\nbody\tstays\n"
	o = exec(args([]string{"create", "7"}, scope, consent("create", "7", 0, 0), []string{"--stdin"}), text)
	check(o.code == 0 && o.read == len(text), "create: %d %s", o.code, o.stderr)
	release(&o)
	before := image(dir)
	// Refusals: stale version, consent mismatch and hidden target read nothing.
	for tail, i in ([][]string{consent("edit", "7", 0, 1), {"--actor", "user", "--version", "1", "--revision", "1", "--confirm", "edit", "user", "7", "lib", "book", "topicless", "1", "2"}, consent("edit", "8", 1, 1)}) {
		id := "8" if i == 2 else "7"
		o = exec(args([]string{"edit", id}, scope, tail, []string{"--stdin"}), "# nope\n")
		check(o.code != 0 && o.read == 0, "refusal %d read stdin or succeeded: %d", i, o.code)
		now := image(dir)
		check(now == before, "refusal %d changed the store", i)
		delete(now)
		release(&o)
	}
	o = exec(args([]string{"export", "7"}, scope, []string{"--revision", "1", "--raw-stdout"}))
	check(o.code == 0 && o.stdout == text && o.stderr == "", "raw export round trip")
	release(&o)
	o = exec(args([]string{"show", "7"}, scope, []string{"--output", "json"}))
	check(o.code == 0 && strings.has_prefix(o.stdout, `{"ok":true,"verb":"show"`) && strings.contains(o.stdout, `"version":"1"`), "json show: %s", o.stdout)
	release(&o)

	delete(before)
	delete(dir)

	// No leaks from any of the above.
	for _, leak in track.allocation_map {
		check(false, "leaked %d bytes at %v", leak.size, leak.location)
	}
	check(len(track.bad_free_array) == 0, "bad frees")
	mem.tracking_allocator_destroy(&track)
	if failed {
		os.exit(1)
	}
	fmt.println("knowledgecli consumer ok", checks)
}
