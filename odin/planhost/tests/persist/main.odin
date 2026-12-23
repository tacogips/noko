#+build darwin
package main

// Private process harness for `review-run --store`. It is the production CLI
// route with synthetic local evidence hooks, built only by the acceptance
// check. It reads no provider, account or user file. The tree is one flat
// private directory, the verifier is one private file and findings are plain
// lines. Every hook call may be traced and the Nth tree call may kill the
// process, which gives deterministic crash cut points at clean boundaries.
//
//   NOKO_TEST_TREE      scoped tree directory, flat regular files only
//   NOKO_TEST_VERIFIER  file whose content must start with "pass"
//   NOKO_TEST_TRACE     optional file that receives one line per hook call
//   NOKO_TEST_KILL_TREE optional N, SIGKILL on the Nth tree call

import "core:crypto/sha2"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import cli "../../cli"
import rp "../../../reviewpersist"
import rhost "../../../runhost"

MAX_NAMES :: 64
MAX_FILE_BYTES :: 1 << 20

@(private = "file")
trees: int

@(private = "file")
env :: proc(key: cstring) -> (value: string, ok: bool) {
	found := posix.getenv(key)
	if found == nil {return}
	return string(found), true
}

@(private = "file")
trace :: proc(event: string) {
	path, ok := env("NOKO_TEST_TRACE")
	if !ok {return}
	fd := posix.open(strings.clone_to_cstring(path, context.temp_allocator), {.WRONLY, .CREAT, .APPEND, .CLOEXEC}, {.IRUSR, .IWUSR})
	if fd < 0 {return}
	defer posix.close(fd)
	line := strings.concatenate({event, "\n"}, context.temp_allocator)
	_ = posix.write(fd, raw_data(line), uint(len(line)))
}

// Read one regular file without following a final link.
@(private = "file")
read_file :: proc(path: string) -> (data: []u8, ok: bool) {
	fd := posix.open(strings.clone_to_cstring(path, context.temp_allocator), {.CLOEXEC, .NOFOLLOW})
	if fd < 0 {return}
	defer posix.close(fd)
	info: posix.stat_t
	if posix.fstat(fd, &info) != .OK || !posix.S_ISREG(info.st_mode) || info.st_size < 0 || info.st_size > MAX_FILE_BYTES {return}
	size := int(info.st_size)
	buf := make([]u8, size + 1, context.temp_allocator)
	got := 0
	for got < len(buf) {
		remaining: int = len(buf)
		remaining -= got
		want := uint(remaining)
		n := int(posix.read(fd, raw_data(buf[got:]), want))
		if n < 0 {return}
		if n == 0 {break}
		got += n
	}
	if got != size {return}
	return buf[:size], true
}

@(private = "file")
put_len :: proc(c: ^sha2.Context_256, n: int) {
	b := [4]u8{u8(n), u8(n >> 8), u8(n >> 16), u8(n >> 24)}
	sha2.update(c, b[:])
}

@(private = "file")
tree_hook :: proc(ctx: rawptr) -> (digest: [32]u8, ok: bool) {
	trees += 1
	trace("tree")
	if text, has := env("NOKO_TEST_KILL_TREE"); has {
		if n, parsed := strconv.parse_int(text); parsed && n == trees {
			trace("kill")
			posix.kill(posix.getpid(), .SIGKILL)
		}
	}
	dir, has_dir := env("NOKO_TEST_TREE")
	if !has_dir {return}
	handle := posix.opendir(strings.clone_to_cstring(dir, context.temp_allocator))
	if handle == nil {return}
	names: [MAX_NAMES]string
	count := 0
	for {
		entry := posix.readdir(handle)
		if entry == nil {break}
		name := string(cstring(rawptr(&entry.d_name[0])))
		if name == "." || name == ".." {continue}
		if count == MAX_NAMES {
			posix.closedir(handle)
			return
		}
		names[count] = strings.clone(name, context.temp_allocator)
		count += 1
	}
	posix.closedir(handle)
	slice.sort(names[:count])
	sum: sha2.Context_256
	sha2.init_256(&sum)
	tag := "noko-test-tree-1"
	sha2.update(&sum, transmute([]u8)tag)
	for name in names[:count] {
		data, read := read_file(strings.concatenate({dir, "/", name}, context.temp_allocator))
		if !read {return}
		put_len(&sum, len(name))
		sha2.update(&sum, transmute([]u8)name)
		put_len(&sum, len(data))
		sha2.update(&sum, data)
	}
	sha2.final(&sum, digest[:])
	return digest, true
}

// The synthetic verifier passes only while its private file says so. The proof
// binds the tree and the verifier bytes.
@(private = "file")
proof_hook :: proc(ctx: rawptr, tree: [32]u8) -> (digest: [32]u8, ok: bool) {
	trace("proof")
	path, has := env("NOKO_TEST_VERIFIER")
	if !has {return}
	data, read := read_file(path)
	if !read || !strings.has_prefix(string(data), "pass") {return}
	sum: sha2.Context_256
	sha2.init_256(&sum)
	tag := "noko-test-proof-1"
	sha2.update(&sum, transmute([]u8)tag)
	t := tree
	sha2.update(&sum, t[:])
	sha2.update(&sum, data)
	sha2.final(&sum, digest[:])
	return digest, true
}

// One finding per line as rule|location|severity|defect. Severity is 1 to 4.
@(private = "file")
findings_hook :: proc(ctx: rawptr, reply: []u8, dst: []rp.Finding) -> (n: int, ok: bool) {
	trace("findings")
	rest := string(reply)
	for line in strings.split_iterator(&rest, "\n") {
		if len(line) == 0 {continue}
		fields := strings.split_n(line, "|", 4, context.temp_allocator)
		if len(fields) != 4 || len(fields[2]) != 1 || n == len(dst) {return 0, false}
		severity := int(fields[2][0]) - '0'
		if severity < 1 || severity > 4 {return 0, false}
		dst[n] = rp.Finding{rule = fields[0], location = fields[1], severity = rp.Severity(severity), defect = fields[3]}
		n += 1
	}
	return n, n > 0
}

// Typed replies use the production framing parser.
@(private = "file")
targeted_hook :: proc(ctx: rawptr, reply: []u8, gate: rp.Target, rejected: bool, dst: []rp.Finding) -> (n: int, destination: rp.Target, ok: bool) {
	if rejected {trace("findings")}
	return cli.review_target_reply(reply, gate, rejected, dst)
}

main :: proc() {
	hooks := rhost.Review_Hooks{tree = tree_hook, proof = proof_hook, findings = findings_hook, targeted = targeted_hook}
	// The harness takes the same argv as the production binary.
	args := os.args[1:]
	if len(args) < 2 || args[0] != "workflow" || args[1] != "review-run" {os.exit(2)}
	os.exit(cli.review_persist_native(args[2:], hooks))
}
