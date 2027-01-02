#+test
#+build darwin
package runhost

// The existing CLI entry points on a version 5 run. The typed operations are
// covered by the external consumer in tests/prompt_receipt.

import fr "../flowrun"
import rs "../runstate"
import st "../runstore"
import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(private = "file")
PE_PLAN :: `{"format":"noko-local-v1","id":"repair","entryStepId":"start",
"nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"ag","kind":"agent"}],
"steps":[{"id":"start","nodeId":"seed"},{"id":"work","nodeId":"ag"}],
"transitions":[{"fromStepId":"start","target":{"kind":"local","toStepId":"work"}}]}`

@(private = "file")
pe_grant :: proc() -> fr.Grant {
	return {executable = "/synthetic/agent", working_dir = "/synthetic/work", home = "/synthetic/work/home", model = "m"}
}

// A run with its seed ticket reserved. root borrows path.
@(private = "file")
pe_create :: proc(t: ^testing.T, path: []u8) -> (h: ^Prompt_Host, root: string, now: u64, ok: bool) {
	return pe_create_with(t, path, pe_grant(), PE_PLAN)
}

@(private = "file")
pe_create_with :: proc(t: ^testing.T, path: []u8, grant: fr.Grant, plan: string) -> (h: ^Prompt_Host, root: string, now: u64, ok: bool) {
	tmpl := [18]u8{'.', 'r', 'a', 'v', 'e', 'n', '/', 'p', 'h', 't', '-', 'X', 'X', 'X', 'X', 'X', 'X', 0}
	testing.expect(t, posix.mkdtemp(&tmpl[0]) != nil) or_return
	cwd: [1024]u8
	testing.expect(t, posix.getcwd(&cwd[0], len(cwd)) != nil) or_return
	n := copy(path, string(cstring(&cwd[0])))
	path[n] = '/'
	n += 1
	n += copy(path[n:], string(cstring(&tmpl[0])))
	root = string(path[:n])
	clock, clocked := now_of({})
	boot, booted := boot_of({})
	testing.expect(t, clocked && booted) or_return
	cfg := Prompt_Config{
		stall_s = 5, max_replacements = 1, max_steps = 4, step_ceiling = 4,
		deadline_ms = 600000, prompt_limit = 200,
	}
	source := plan
	host, reason := prompt_host_create(root, transmute([]u8)source, 7, boot, clock, grant, cfg, context.allocator)
	testing.expect_value(t, reason, st.Reason.None) or_return
	out := prompt_host_step(host, {event = {op = .Reserve}}, clock, false, {})
	if !testing.expect(t, out.reason == .None && out.status == .Prepared && out.deny == .None) {
		prompt_host_close(host)
		return
	}
	return host, root, clock, true
}

@(private = "file")
pe_run :: proc(t: ^testing.T, op: Operation, verb, root: string) -> (out: ^Report) {
	out = new(Report)
	execute({op = op, verb = verb, root = root, run_id = 7}, {}, context.allocator, out)
	return
}

@(test)
prompt_cli_paths_read_cancel_and_never_resume :: proc(t: ^testing.T) {
	path: [1100]u8
	h, root, _, ok := pe_create(t, path[:])
	if !ok {return}
	prompt_host_close(h)

	status := pe_run(t, .Status, "status", root)
	defer free(status)
	testing.expect_value(t, status.kind, Report_Kind.View_Report)

	resume := pe_run(t, .Resume, "resume", root)
	defer free(resume)
	testing.expect_value(t, report_code(resume), "unsupported")

	cancel := pe_run(t, .Cancel, "cancel", root)
	defer free(cancel)
	testing.expect_value(t, cancel.kind, Report_Kind.View_Report)
	testing.expect_value(t, cancel.view.terminal.cause, rs.Cause.Cancelled)
}

// Flip one byte of the first selected frame.
@(private = "file")
pe_damage :: proc(t: ^testing.T, root: string) {
	journal: [1200]u8
	n := copy(journal[:], root)
	n += copy(journal[n:], "/0000000000000007/journal")
	fd := posix.open(cstring(&journal[0]), {.RDWR})
	if !testing.expect(t, fd >= 0) {return}
	defer posix.close(fd)
	// Invert the stored byte so the image always changes.
	flip: [1]u8
	testing.expect(t, posix.pread(fd, &flip[0], 1, 144 + 40) == 1)
	flip[0] ~= 0xff
	testing.expect(t, posix.pwrite(fd, &flip[0], 1, 144 + 40) == 1)
}

// The owner of a busy run. On the first wait of the canceller it commits one
// more transition from a sample taken before the marker, then releases the run.
@(private = "file")
PE_Change :: struct {
	t: ^testing.T,
	h: ^Prompt_Host,
	root: string,
	damage, fired: bool,
	damaged_tree: string, // every file as the owner left it, owned by the test
	snapped: bool, // damaged_tree is complete
	a: mem.Allocator, // of damaged_tree
}

@(private = "file")
pe_change :: proc(ctx: rawptr, ms: u64) {
	c := cast(^PE_Change)ctx
	if c.fired {return}
	c.fired = true
	testing.expect(c.t, pe_lookup(posix.FD(c.h.host_fd), "cancel") == .Present, "waiting without a marker")
	testing.expect(c.t, posix.unlinkat(posix.FD(c.h.host_fd), "cancel", {}) == .OK)
	now, _ := now_of({})
	key := c.h.head.active[0].key
	out := prompt_host_step(c.h, {event = {op = .Dispatch, key = key}}, now, false, {})
	testing.expect(c.t, out.reason == .None && out.status == .Prepared && out.deny == .None)
	prompt_host_close(c.h)
	c.h = nil
	if c.damage {
		pe_damage(c.t, c.root)
		c.damaged_tree, c.snapped = pe_tree(c.root, c.a)
	}
}

@(private = "file")
pe_busy_change :: proc(t: ^testing.T, damage: bool) {
	path: [1100]u8
	h, root, _, ok := pe_create(t, path[:])
	if !ok {return}
	change := PE_Change{t = t, h = h, root = root, damage = damage, a = context.allocator}
	defer if change.h != nil {prompt_host_close(change.h)}
	defer delete(change.damaged_tree, change.a)

	out := new(Report)
	defer free(out)
	execute({op = .Cancel, verb = "cancel", root = root, run_id = 7}, {ctx = &change, wait_ms = pe_change}, context.allocator, out)
	if !testing.expect(t, change.fired, "the owner never changed the history") {return}
	if damage {
		testing.expect_value(t, out.kind, Report_Kind.Error)
		// The refusing canceller wrote nothing.
		if testing.expect(t, change.snapped, "no snapshot of the damaged tree") {pe_expect_tree(t, change.damaged_tree, root)}
		return
	}
	testing.expect_value(t, out.kind, Report_Kind.View_Report)
	testing.expect_value(t, out.view.terminal.cause, rs.Cause.Cancelled)
	// Creation, reservation, the owner dispatch and one closing record.
	grant := pe_grant()
	again, reason := prompt_host_open(root, 7, context.allocator, &grant)
	if !testing.expect_value(t, reason, st.Reason.None) {return}
	defer prompt_host_close(again)
	testing.expect_value(t, prompt_host_view(again).revision, u64(4))
}

// The history grows between the busy verification and the acquisition. The
// canceller verifies again and closes the newest history.
@(test)
prompt_busy_cancel_follows_a_changing_owner :: proc(t: ^testing.T) {
	pe_busy_change(t, false)
}

// The same window leaves an invalid history. The second verification refuses.
@(test)
prompt_busy_cancel_refuses_a_history_damaged_while_waiting :: proc(t: ^testing.T) {
	pe_busy_change(t, true)
}

@(private = "file")
PE_Walk :: struct {
	t: ^testing.T,
	loader, owner: ^Prompt_Host,
	fired: bool,
}

@(private = "file")
pe_walk_observe :: proc(ctx: rawptr, prior, next: ^rs.Workspace, record: ^rs.Record, receipt: ^st.Prompt_Receipt, chain: ^st.Prompt_Chain) -> st.Reason {
	w := cast(^PE_Walk)ctx
	r := prompt_observe(w.loader, prior, next, record, receipt, chain)
	if !w.fired {
		w.fired = true
		now, _ := now_of({})
		key := w.owner.head.active[0].key
		out := prompt_host_step(w.owner, {event = {op = .Dispatch, key = key}}, now, false, {})
		testing.expect(w.t, out.reason == .None && out.status == .Prepared && out.deny == .None)
	}
	return r
}

// The owner selects a new image in the middle of the lock-free verification
// that busy cancel runs. The stale snapshot is refused.
@(test)
prompt_snapshot_refuses_a_history_that_moves_during_the_walk :: proc(t: ^testing.T) {
	path: [1100]u8
	h, _, _, ok := pe_create(t, path[:])
	if !ok {return}
	defer prompt_host_close(h)
	loader, made := prompt_host_new(context.allocator)
	if !testing.expect(t, made) {return}
	defer prompt_host_close(loader)
	loader.owns_fds = false
	loader.root_fd, loader.host_fd, loader.device = h.root_fd, h.host_fd, h.device
	if !testing.expect_value(t, prompt_load(loader, 7), st.Reason.None) {return}

	walk := PE_Walk{t = t, loader = loader, owner = h}
	head, _, _, status := st.committed_prompt(h.root_fd, loader.policy.header, loader.plan, loader.policy.anchor, result_reader, &loader.result_ctx, pe_walk_observe, &walk, loader.ws_a, loader.ws_b)
	testing.expect(t, walk.fired)
	testing.expect_value(t, status.reason, st.Reason.Ownership_Lost)
	testing.expect(t, head == nil)
	// A stable history verifies.
	testing.expect_value(t, prompt_snapshot_verify(h.root_fd, h.host_fd, h.device, 7, context.allocator), st.Reason.None)
}

// The names a fixture hands to system calls and callbacks. Every step is
// checked: after one refusal no name is usable and nothing more is allocated.
@(private)
Pe_Names :: struct {
	a:     mem.Allocator,
	held:  [32]rawptr, // every name, released once by pe_names_release
	count: int,
	ok:    bool,
}

@(private)
pe_names :: proc(a := context.allocator) -> Pe_Names {return {a = a, ok = true}}

// The joined parts, "" after a refusal. Borrowed until pe_names_release.
@(private)
pe_name :: proc(n: ^Pe_Names, parts: ..string) -> string {
	n.ok = n.ok && n.count < len(n.held)
	if !n.ok {return ""}
	out, err := strings.concatenate(parts, n.a)
	if err != nil {
		n.ok = false
		return ""
	}
	n.held[n.count] = raw_data(out)
	n.count += 1
	return out
}

// A NUL-terminated copy, nil after a refusal. Borrowed until pe_names_release.
@(private)
pe_cname :: proc(n: ^Pe_Names, path: string) -> cstring {
	n.ok = n.ok && n.count < len(n.held)
	if !n.ok {return nil}
	out, err := strings.clone_to_cstring(path, n.a)
	if err != nil {
		n.ok = false
		return nil
	}
	n.held[n.count] = rawptr(out)
	n.count += 1
	return out
}

@(private)
pe_names_release :: proc(n: ^Pe_Names) {
	for held in n.held[:n.count] {mem.free(held, n.a)}
	n.count = 0
}

@(private)
Pe_Lookup :: enum u8 {Unknown, Absent, Present}

// A lookup that follows no link. Only ENOENT proves absence; another error
// proves neither.
@(private)
pe_lookup :: proc(dir: posix.FD, path: cstring) -> Pe_Lookup {
	info: posix.stat_t
	if posix.fstatat(dir, path, &info, {.SYMLINK_NOFOLLOW}) == .OK {return .Present}
	return .Absent if posix.errno() == .ENOENT else .Unknown
}

@(private = "file")
Pe_Tree_Names :: struct {sub, outer, inner: cstring}

@(private = "file")
pe_tree_names :: proc(n: ^Pe_Names, root: string) -> (Pe_Tree_Names, bool) {
	out := Pe_Tree_Names{
		sub = pe_cname(n, pe_name(n, root, "/sub")),
		outer = pe_cname(n, pe_name(n, root, "/outer")),
		inner = pe_cname(n, pe_name(n, root, "/sub/inner")),
	}
	return out if n.ok else Pe_Tree_Names{}, n.ok
}

@(private = "file")
Pe_Bound_Names :: struct {binding, receipt: cstring}

@(private = "file")
pe_bound_names :: proc(n: ^Pe_Names, root: string) -> (Pe_Bound_Names, bool) {
	out := Pe_Bound_Names{
		binding = pe_cname(n, pe_name(n, root, "/h-0000000000000007/binding")),
		receipt = pe_cname(n, pe_name(n, root, "/h-0000000000000007/receipt")),
	}
	return out if n.ok else Pe_Bound_Names{}, n.ok
}

// A setup refused at each of its allocations in turn gives nothing and keeps
// nothing; unrefused it gives every name.
@(private)
pe_expect_all_or_nothing :: proc(t: ^testing.T, setup: proc(n: ^Pe_Names) -> ($T, bool), loc := #caller_location) {
	for at in 1 ..= 64 {
		fa := Fail_Alloc_RH{fail_at = at}
		n := pe_names(mem.Allocator{procedure = fail_alloc_rh, data = &fa})
		got, ok := setup(&n)
		reached := fa.count >= at
		// Compared before the release: the names are borrowed from n.
		zero: T
		empty := got == zero
		pe_names_release(&n)
		testing.expectf(t, fa.live == 0, "allocation %d: %d live", at, fa.live, loc = loc)
		if !reached {
			testing.expect(t, at > 1 && ok && !empty, "the unrefused setup failed", loc = loc)
			return
		}
		testing.expectf(t, !ok && empty, "allocation %d: a partial setup", at, loc = loc)
	}
	testing.expect(t, false, "the setup never completed", loc = loc)
}

// The tree read below from, as it would read below to, against want.
@(private)
pe_compare_rebased :: proc(want, now, from, to: string, a: mem.Allocator) -> Pe_Compare {
	moved, ok := pe_rebased(now, from, to, a)
	if !ok {return .Failed}
	defer delete(moved, a)
	return .Same if moved == want else .Differs
}

// One sorted line per entry below a root: a directory by name, a file with its
// size and content digest. Every step is checked, so a tree that could not be
// read completely has no snapshot and is never compared.
@(private = "file")
Pe_Scan :: struct {
	a:                mem.Allocator,
	lines:            [dynamic]string, // owned, each line too
	reads, fail_read: int, // the file read to refuse, counted from one
}

@(private = "file")
pe_line :: proc(s: ^Pe_Scan, parts: []string) -> bool {
	line, err := strings.concatenate(parts, s.a)
	if err != nil {return false}
	if _, grown := append(&s.lines, line); grown != nil {
		delete(line, s.a)
		return false
	}
	return true
}

@(private = "file")
pe_file :: proc(s: ^Pe_Scan, path: string, cpath: cstring) -> bool {
	fd := posix.open(cpath, {})
	if fd < 0 {return false}
	defer posix.close(fd)
	end := int(posix.lseek(fd, 0, .END))
	if end < 0 {return false}
	data, err := make([]u8, end, s.a)
	if err != nil {return false}
	defer delete(data, s.a)
	s.reads += 1
	if s.reads == s.fail_read {return false}
	if end > 0 && posix.pread(fd, raw_data(data), uint(end), 0) != end {return false}
	digest := sha256(data)
	hex: [64]u8
	_ = hex_lower(hex[:], digest[:])
	size: [32]u8
	return pe_line(s, {path, fmt.bprintf(size[:], " %d ", end), string(hex[:])})
}

@(private = "file")
pe_scan :: proc(s: ^Pe_Scan, path: string) -> bool {
	cpath, err := strings.clone_to_cstring(path, s.a)
	if err != nil {return false}
	defer delete(cpath, s.a)
	dir := posix.opendir(cpath)
	if dir == nil {return pe_file(s, path, cpath)}
	defer posix.closedir(dir)
	if !pe_line(s, {path, " directory"}) {return false}
	for {
		posix.set_errno(.NONE)
		entry := posix.readdir(dir)
		if entry == nil {return posix.errno() == .NONE}
		name := string(cstring(raw_data(entry.d_name[:])))
		if name == "." || name == ".." {continue}
		child, joined := strings.concatenate({path, "/", name}, s.a)
		if joined != nil {return false}
		scanned := pe_scan(s, child)
		delete(child, s.a)
		if !scanned {return false}
	}
}

// The snapshot is allocated by a, which also holds the walk's own storage.
@(private)
pe_tree :: proc(root: string, a := context.temp_allocator, fail_read := 0) -> (tree: string, ok: bool) {
	s := Pe_Scan{a = a, lines = make([dynamic]string, a), fail_read = fail_read}
	defer {
		for line in s.lines {delete(line, a)}
		delete(s.lines)
	}
	if !pe_scan(&s, root) {return "", false}
	slice.sort(s.lines[:])
	joined, err := strings.join(s.lines[:], "\n", a)
	if err != nil {return "", false}
	return joined, true
}

// Failed means there was nothing to compare.
@(private)
Pe_Compare :: enum u8 {Failed, Same, Differs}

@(private = "file")
pe_compare :: proc(want, root: string, a: mem.Allocator, fail_read := 0) -> Pe_Compare {
	now, ok := pe_tree(root, a, fail_read)
	if !ok {return .Failed}
	defer delete(now, a)
	return .Same if now == want else .Differs
}

@(private)
pe_expect_tree :: proc(t: ^testing.T, want, root: string, loc := #caller_location) {
	testing.expect_value(t, pe_compare(want, root, context.temp_allocator), Pe_Compare.Same, loc = loc)
}

// The tree with one path prefix replaced by another.
@(private)
pe_rebased :: proc(tree, from, to: string, a := context.temp_allocator) -> (out: string, ok: bool) {
	if len(from) == 0 || len(to) == 0 {return "", false}
	size := len(tree) + strings.count(tree, from) * (len(to) - len(from))
	bytes, err := make([]u8, size, a)
	if err != nil {return "", false}
	at, rest := 0, tree
	for {
		found := strings.index(rest, from)
		if found < 0 {break}
		at += copy(bytes[at:], rest[:found])
		at += copy(bytes[at:], to)
		rest = rest[found + len(from):]
	}
	copy(bytes[at:], rest)
	return string(bytes), true
}

@(test)
a_tree_snapshot_is_complete_or_absent :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &tmpl, "/rh-tree-XXXXXX")
	defer posix.rmdir(cstring(&tmpl[0]))
	held := pe_names()
	defer pe_names_release(&held)
	names, named := pe_tree_names(&held, root)
	if !testing.expect(t, named) {return}
	sub_path, outer, inner := names.sub, names.outer, names.inner
	defer {
		posix.unlink(inner)
		posix.unlink(outer)
		posix.rmdir(sub_path)
	}
	pe_expect_all_or_nothing(t, proc(n: ^Pe_Names) -> (Pe_Tree_Names, bool) {return pe_tree_names(n, "/r")})
	pe_expect_all_or_nothing(t, proc(n: ^Pe_Names) -> (Pe_Bound_Names, bool) {return pe_bound_names(n, "/r")})
	// An empty tree is a valid one.
	empty, bare := pe_tree(root)
	if !testing.expect(t, bare) {return}
	pe_expect_tree(t, empty, root)

	if !testing.expect(t, posix.mkdir(sub_path, transmute(posix.mode_t)u16(0o700)) == .OK) {return}
	for name in ([2]cstring{outer, inner}) {
		fd := posix.open(name, {.WRONLY, .CREAT, .EXCL}, transmute(posix.mode_t)u16(0o600))
		if !testing.expect(t, fd >= 0) {return}
		word := "bytes"
		testing.expect(t, posix.write(fd, raw_data(word), len(word)) == len(word))
		posix.close(fd)
	}
	want, whole := pe_tree(root)
	if !testing.expect(t, whole) {return}
	pe_expect_tree(t, want, root)

	// Each allocation of the walk refused in turn: no comparison and no leak.
	for at in 1 ..= 1000 {
		fa := Fail_Alloc_RH{fail_at = at}
		got := pe_compare(want, root, mem.Allocator{procedure = fail_alloc_rh, data = &fa})
		testing.expectf(t, fa.live == 0, "allocation %d: %d live", at, fa.live)
		if fa.count < at {
			testing.expect_value(t, got, Pe_Compare.Same)
			break
		}
		testing.expectf(t, got == .Failed, "allocation %d: %v", at, got)
		testing.expectf(t, at < 1000, "the walk never completed")
	}
	// The second file read fails in the middle of the walk.
	testing.expect_value(t, pe_compare(want, root, context.temp_allocator, 2), Pe_Compare.Failed)
	testing.expect_value(t, pe_compare(want, "/nonexistent-noko-tree", context.temp_allocator), Pe_Compare.Failed)

	fd := posix.open(inner, {.WRONLY})
	if !testing.expect(t, fd >= 0) {return}
	changed := "B"
	testing.expect(t, posix.write(fd, raw_data(changed), 1) == 1)
	posix.close(fd)
	testing.expect_value(t, pe_compare(want, root, context.temp_allocator), Pe_Compare.Differs)

	moved, rebased := pe_rebased("/a/x 1\n/a/y 2", "/a", "/bb")
	testing.expect(t, rebased && moved == "/bb/x 1\n/bb/y 2")
	// A refused rebase compares nothing.
	for at in 1 ..= 2 {
		fa := Fail_Alloc_RH{fail_at = at}
		got := pe_compare_rebased("/bb/x 1", "/a/x 1", "/a", "/bb", mem.Allocator{procedure = fail_alloc_rh, data = &fa})
		testing.expectf(t, fa.live == 0, "allocation %d: %d live", at, fa.live)
		testing.expect_value(t, got, Pe_Compare.Failed if fa.count >= at else Pe_Compare.Same)
		testing.expect(t, fa.count == 1, "the rebase allocation was not reached")
	}
}

// A nonterminal receipt in the shared layout around binding. It is written by
// hand because encode_receipt refuses a binding the shared reader does not know.
@(private = "file")
pe_receipt :: proc(binding: [BINDING_BYTES]u8, revision: u64) -> (out: [RECEIPT_BYTES]u8) {
	bytes := binding
	copy(out[:8], "NKORCP01")
	copy(out[8:240], bytes[:])
	put_le(out[240:248], revision)
	put_le(out[280:288], 7)
	digest := sha256(out[:733])
	copy(out[733:], digest[:])
	return
}

// Session read, events, diff, rerun, the model reader and the derived hook
// refuse the new version and change no file. The planted receipt is well formed
// around the real binding, so only the unknown binding version can reject it.
@(test)
prompt_other_readers_refuse_without_effects :: proc(t: ^testing.T) {
	path: [1100]u8
	h, root, _, ok := pe_create(t, path[:])
	if !ok {return}
	prompt_host_close(h)

	held := pe_names()
	defer pe_names_release(&held)
	names, named := pe_bound_names(&held, root)
	if !testing.expect(t, named) {return}
	binding: [BINDING_BYTES]u8
	bfd := posix.open(names.binding, {})
	if !testing.expect(t, bfd >= 0) {return}
	testing.expect(t, posix.pread(bfd, &binding[0], BINDING_BYTES, 0) == BINDING_BYTES)
	posix.close(bfd)
	testing.expect(t, binding_is_v5(binding[:]))

	// The same hand layout around an older binding is exactly the shared one.
	older := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 4, deadline_ms = 600000}
	old, built := build_binding(older, {}, {})
	want, encoded := encode_receipt({binding = old, run_id = 7, revision = 1})
	testing.expect(t, built && encoded && pe_receipt(old, 1) == want, "hand receipt layout")

	planted := pe_receipt(binding, 1)
	_, loose := decode_receipt(planted[:])
	testing.expect(t, !loose, "the shared receipt reader accepted version 5")
	fd := posix.open(names.receipt, {.WRONLY, .CREAT, .EXCL}, transmute(posix.mode_t)u16(0o600))
	if !testing.expect(t, fd >= 0) {return}
	testing.expect(t, posix.pwrite(fd, &planted[0], len(planted), 0) == len(planted))
	posix.close(fd)

	_, _, _, decoded := decode_binding(binding[:])
	testing.expect(t, !decoded, "the shared binding reader accepted version 5")
	_, _, verified := verify_binding_any(-1, 0, &binding)
	testing.expect_value(t, verified, st.Reason.Corrupt)
	_, hooked := derived_binding_check(binding[:], nil, {}, {})
	testing.expect(t, !hooked, "the derived hook accepted version 5")

	before, snapped := pe_tree(root)
	if !testing.expect(t, snapped) {return}
	_, read := session_read(root, 7)
	testing.expect_value(t, read, st.Reason.Bad_Result)
	_, events := session_events(root, 7, 0, 10)
	testing.expect_value(t, events, st.Reason.Bad_Result)
	diff, compared := session_diff(root, 7, 7, context.allocator)
	testing.expect_value(t, compared, st.Reason.Bad_Result)
	session_diff_release(&diff)

	model := new(Report)
	defer free(model)
	_ = execute_model({op = .Model_Inspect, verb = "model", root = root, run_id = 7}, context.allocator, model)
	testing.expect_value(t, model.kind, Report_Kind.Error)
	testing.expectf(t, strings.has_prefix(report_code(model), "corrupt"), "model reader code %s", report_code(model))

	ctx: Derive_Ctx
	out := new(Report)
	defer free(out)
	result: Derive_Outcome
	code := rerun_derive({root = root, parent = 7, child = 8, step_id = "work", has_grant = true, grant = pe_grant()}, derive_platform(&ctx), context.allocator, out, &result)
	testing.expect(t, code != 0 && !result.published, "rerun")
	testing.expect_value(t, result.select.reason, Select_Reason.Store)
	testing.expect_value(t, result.select.store, st.Reason.Bad_Result)
	pe_expect_tree(t, before, root)
}

@(private = "file")
PE_CANARY :: "canary-2b9d40"

@(private = "file")
pe_capture :: proc(ctx: rawptr, stream: fr.Stream, data: string) -> bool {
	strings.write_string(cast(^strings.Builder)ctx, data)
	return true
}

// Status, the resume refusal and cancel print no grant, plan or prompt text.
@(test)
prompt_cli_output_holds_no_grant_or_prompt_text :: proc(t: ^testing.T) {
	CANARY_PLAN :: `{"format":"noko-local-v1","id":"` + PE_CANARY + `","entryStepId":"start",
"nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"ag","kind":"agent"}],
"steps":[{"id":"start","nodeId":"seed"},{"id":"work","nodeId":"ag"}],
"transitions":[{"fromStepId":"start","target":{"kind":"local","toStepId":"work"}}]}`
	grant := pe_grant()
	grant.executable = "/" + PE_CANARY + "/agent"
	grant.working_dir = "/" + PE_CANARY + "/work"
	grant.home = "/" + PE_CANARY + "/work/home"
	grant.model = PE_CANARY
	path: [1100]u8
	h, root, now, ok := pe_create_with(t, path[:], grant, CANARY_PLAN)
	if !ok {return}
	key := h.head.active[0].key
	for command in ([3]rs.Command{{event = {op = .Dispatch, key = key}}, {event = {op = .Complete, key = key, outcome = .Success}}, {event = {op = .Reserve}}}) {
		out := prompt_host_step(h, command, now, false, {})
		testing.expect(t, out.reason == .None && out.status == .Prepared && out.deny == .None)
		if command.event.op == .Reserve {key = out.record.issued[0]}
	}
	buffer: [1024]u8
	facts, _, measured := prompt_measure(.None, PE_CANARY, buffer[:])
	testing.expect(t, measured)
	dispatched := prompt_host_step(h, {event = {op = .Dispatch, key = key}}, now, false, facts)
	testing.expect(t, dispatched.reason == .None && dispatched.status == .Prepared && dispatched.deny == .None)
	prompt_host_close(h)

	printed := strings.builder_make()
	defer strings.builder_destroy(&printed)
	platform := Platform{ctx = &printed, write = pe_capture}
	// The scanner control goes through the same sink.
	_ = platform.write(platform.ctx, .Out, PE_CANARY)
	testing.expect(t, strings.contains(strings.to_string(printed), PE_CANARY), "scanner control")
	strings.builder_reset(&printed)
	Verb :: struct {op: Operation, verb: string}
	for v in ([3]Verb{{.Status, "status"}, {.Resume, "resume"}, {.Cancel, "cancel"}}) {
		report := pe_run(t, v.op, v.verb, root)
		defer free(report)
		before := strings.builder_len(printed)
		_ = render_report(report, platform, context.allocator)
		testing.expectf(t, strings.builder_len(printed) > before, "%s printed nothing", v.verb)
	}
	testing.expect(t, !strings.contains(strings.to_string(printed), PE_CANARY), "canary in CLI output")
}

// A live owner holds the run and the selected image is damaged. The busy cancel
// must refuse before the marker.
@(test)
prompt_busy_cancel_marks_nothing_on_invalid_history :: proc(t: ^testing.T) {
	path: [1100]u8
	h, root, _, ok := pe_create(t, path[:])
	if !ok {return}
	defer prompt_host_close(h)

	journal: [1200]u8
	n := copy(journal[:], root)
	n += copy(journal[n:], "/0000000000000007/journal")
	fd := posix.open(cstring(&journal[0]), {.RDWR})
	if !testing.expect(t, fd >= 0) {return}
	// Invert the stored byte so the image always changes.
	flip: [1]u8
	testing.expect(t, posix.pread(fd, &flip[0], 1, 144 + 40) == 1)
	flip[0] ~= 0xff
	testing.expect(t, posix.pwrite(fd, &flip[0], 1, 144 + 40) == 1)
	posix.close(fd)

	before, snapped := pe_tree(root)
	if !testing.expect(t, snapped) {return}
	cancel := pe_run(t, .Cancel, "cancel", root)
	defer free(cancel)
	testing.expect_value(t, cancel.kind, Report_Kind.Error)
	testing.expect(t, pe_lookup(posix.FD(h.host_fd), "cancel") == .Absent, "marker placed on invalid history")
	pe_expect_tree(t, before, root)
}

// The positive control of the test above. A live owner keeps the lock, so a
// verified busy cancel leaves the marker pending. The next cancel closes the run.
@(test)
prompt_busy_cancel_marks_a_verified_history :: proc(t: ^testing.T) {
	path: [1100]u8
	h, root, _, ok := pe_create(t, path[:])
	if !ok {return}

	busy := pe_run(t, .Cancel, "cancel", root)
	defer free(busy)
	testing.expect_value(t, busy.kind, Report_Kind.Pending_Cancel)
	testing.expect(t, pe_lookup(posix.FD(h.host_fd), "cancel") == .Present, "no marker on a valid history")
	prompt_host_close(h)

	cancel := pe_run(t, .Cancel, "cancel", root)
	defer free(cancel)
	testing.expect_value(t, cancel.kind, Report_Kind.View_Report)
	testing.expect_value(t, cancel.view.terminal.cause, rs.Cause.Cancelled)
}
