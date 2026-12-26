#+test
#+build darwin
package runhost

// The durable record, its adoption history, the lineage line and the HEAD
// layout, without a Git process.

import "core:fmt"
import "core:sys/posix"
import "core:testing"
import gf "../gitfinalize"

@(private = "file")
P_HEX :: "1111111111111111111111111111111111111111"
@(private = "file")
C_HEX :: "2222222222222222222222222222222222222222"
@(private = "file")
REF :: "refs/heads/noko-finalize/job"

@(private = "file")
oid :: proc(text: string) -> (o: gf.Oid) {
	copy(o[:], text)
	return
}

@(test)
only_the_requested_child_and_one_parent_admit_lineage :: proc(t: ^testing.T) {
	p, c := oid(P_HEX), oid(C_HEX)
	parent, ok := gf_single_parent(C_HEX + " " + P_HEX + "\n", c)
	testing.expect(t, ok && parent == p)
	bad := []string{
		"3333333333333333333333333333333333333333 " + P_HEX + "\n", // another child
		"zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz " + P_HEX + "\n", // not an id
		C_HEX + "\n", // a root
		C_HEX + " " + P_HEX + " " + P_HEX + "\n", // a merge
		C_HEX + " " + P_HEX + "\n" + C_HEX + " " + P_HEX + "\n", // an extra line
		C_HEX + " " + P_HEX, // no line end
		C_HEX + "  " + P_HEX,
		"",
	}
	for out in bad {
		_, admitted := gf_single_parent(out, c)
		testing.expectf(t, !admitted, "%q", out)
	}
	// A wrong parent is one parent that the pure rule refuses.
	other, single := gf_single_parent(C_HEX + " 3333333333333333333333333333333333333333\n", c)
	testing.expect(t, single)
	testing.expect_value(t, gf.lineage(true, true, 1, other, p), gf.Reason.Lineage)
}

@(private = "file")
record :: proc(phase: gf.Phase) -> (r: gf.Record) {
	r.phase = phase
	cl := &r.claim
	cl.generation = {run_id = 7, revision = 3, ticket = {1, 2, 3, 4}, attempt = 2}
	for &b in cl.workspace {b = 'a'}
	cl.ref_len = len(REF)
	copy(cl.ref[:], REF)
	cl.p, cl.c = oid(P_HEX), oid(C_HEX)
	cl.epoch = 1
	return
}

// Recomputes the checksum, so only the changed field can refuse.
@(private = "file")
reseal :: proc(bytes: ^[GF_RECORD_BYTES]u8) {
	sum := sha256(bytes[:392])
	copy(bytes[392:], sum[:])
}

@(test)
a_git_record_decodes_only_canonical_bytes :: proc(t: ^testing.T) {
	phases := [3]gf.Phase{.Pending, .Conflict, .Done}
	for phase in phases {
		good := gf_encode(record(phase))
		back, ok := gf_decode(good[:])
		testing.expect(t, ok && back == record(phase))
		damaged := good
		damaged[GF_RECORD_BYTES - 1] ~= 1
		_, ok = gf_decode(damaged[:])
		testing.expect(t, !ok, "a damaged checksum was accepted")
	}
	// Offsets of the fixed form: workspace 152, ref 216..312, p 312, c 352.
	Row :: struct {
		name: string,
		at:   int,
		byte: u8,
	}
	rows := [?]Row{
		{"ref pad, first", 216 + len(REF), 'x'},
		{"ref pad, last", 311, 1},
		{"workspace not hex", 152, 'g'},
		{"workspace upper case", 215, 'A'},
		{"workspace NUL", 180, 0},
	}
	for row in rows {
		bytes := gf_encode(record(.Pending))
		bytes[row.at] = row.byte
		reseal(&bytes)
		_, ok := gf_decode(bytes[:])
		testing.expectf(t, !ok, "%s", row.name)
	}
	bytes := gf_encode(record(.Pending))
	copy(bytes[352:392], bytes[312:352])
	reseal(&bytes)
	_, ok := gf_decode(bytes[:])
	testing.expect(t, !ok, "equal predecessor and commit")
}

// A private 0700 directory below .raven with its descriptor and device.
@(private = "file")
Dir :: struct {
	tmpl:   [posix.PATH_MAX + 1]u8,
	root:   string, // borrows tmpl
	fd:     i32,
	device: u64,
}

@(private = "file")
dir_open :: proc(t: ^testing.T, d: ^Dir, suffix: string) -> bool {
	d.root = fixture_store(t, &d.tmpl, suffix)
	fd, device, _, reason := walk_root(d.root)
	d.fd, d.device = fd, device
	return testing.expect_value(t, reason, st_none())
}

@(private = "file")
put_file :: proc(dir: i32, name: string, data: []u8) -> bool {
	nbuf, ok := name_buffer(name)
	if !ok {return false}
	fd := i32(sys_openat(posix.FD(dir), cname_of(&nbuf), {.CREAT, .TRUNC, .WRONLY, .NOFOLLOW}, transmute(posix.mode_t)u16(0o600)))
	if fd < 0 {return false}
	defer close_fd(fd)
	return write_all_fd(fd, data)
}

@(private = "file")
drop_file :: proc(dir: i32, name: string) {
	nbuf, ok := name_buffer(name)
	if ok {_ = posix.unlinkat(posix.FD(dir), cname_of(&nbuf), {})}
}

// One marker as gf_write_adopt leaves it, without its barriers.
@(private = "file")
marker :: proc(dir: i32, epoch, content: u64) -> bool {
	name := gf_adopt_name(epoch)
	data: [8]u8
	gf_put64(data[:], content)
	return put_file(dir, string(name[:]), data[:])
}

@(private = "file")
drop_marker :: proc(dir: i32, epoch: u64) {
	name := gf_adopt_name(epoch)
	drop_file(dir, string(name[:]))
}

@(private = "file")
expect_epoch :: proc(t: ^testing.T, d: ^Dir, want: u64, what: string) {
	epoch, ok := gf_epoch(d.fd, d.device)
	testing.expectf(t, ok == (want != 0) && epoch == want, "%s: %d %v", what, epoch, ok)
}

@(test)
a_git_adoption_history_is_checked_record_by_record :: proc(t: ^testing.T) {
	d: Dir
	if !dir_open(t, &d, "/rh-gf-epoch-XXXXXX") {return}
	defer {
		for epoch in u64(2) ..= 5 {drop_marker(d.fd, epoch)}
		drop_file(d.fd, "gf-a-xyz")
		close_fd(d.fd)
		posix.rmdir(cstring(&d.tmpl[0]))
	}
	expect_epoch(t, &d, 1, "no marker")
	if !testing.expect(t, marker(d.fd, 2, 2) && marker(d.fd, 3, 3)) {return}
	expect_epoch(t, &d, 3, "two markers")

	name := gf_adopt_name(4)
	testing.expect(t, put_file(d.fd, string(name[:]), nil))
	expect_epoch(t, &d, 0, "empty marker")
	testing.expect(t, marker(d.fd, 4, 5))
	expect_epoch(t, &d, 0, "another epoch's content")
	drop_marker(d.fd, 4)
	testing.expect(t, marker(d.fd, 5, 5))
	expect_epoch(t, &d, 0, "gap before a later marker")
	drop_marker(d.fd, 5)
	testing.expect(t, put_file(d.fd, "gf-a-xyz", nil))
	expect_epoch(t, &d, 0, "a name that spells no epoch")
	drop_file(d.fd, "gf-a-xyz")
	testing.expect(t, marker(d.fd, 3, 2))
	expect_epoch(t, &d, 0, "a replaced marker")
	testing.expect(t, marker(d.fd, 3, 3))
	expect_epoch(t, &d, 3, "restored")
}

// The last two slots. Every accepted marker reads back at once, and the first
// refused one writes nothing.
@(test)
a_full_git_adoption_history_stays_readable :: proc(t: ^testing.T) {
	d: Dir
	if !dir_open(t, &d, "/rh-gf-cap-XXXXXX") {return}
	host := [?]string{"binding", "source", "receipt", "gf-intent", "r-00", "e-00", "i-00"}
	defer {
		for epoch in u64(2) ..= GF_EPOCH_CAP + 1 {drop_marker(d.fd, epoch)}
		for name in host {drop_file(d.fd, name)}
		close_fd(d.fd)
		posix.rmdir(cstring(&d.tmpl[0]))
	}
	for name in host {
		if !testing.expect(t, put_file(d.fd, name, nil)) {return}
	}
	for epoch in u64(2) ..= GF_EPOCH_CAP - 2 {
		if !testing.expect(t, marker(d.fd, epoch, epoch)) {return}
	}
	for epoch in ([2]u64{GF_EPOCH_CAP - 1, GF_EPOCH_CAP}) {
		testing.expect_value(t, gf_write_adopt(d.fd, d.device, epoch), st_none())
		expect_epoch(t, &d, epoch, "accepted")
	}
	testing.expect(t, gf_write_adopt(d.fd, d.device, GF_EPOCH_CAP + 1) != st_none())
	over := gf_adopt_name(GF_EPOCH_CAP + 1)
	exists, uncertain := entry_exists(d.fd, string(over[:]))
	testing.expect(t, !exists && !uncertain, "a marker past the cap was written")
	expect_epoch(t, &d, GF_EPOCH_CAP, "the final claim")
	testing.expect(t, marker(d.fd, GF_EPOCH_CAP + 1, GF_EPOCH_CAP + 1))
	expect_epoch(t, &d, 0, "a marker past the cap on disk")
}

// The limit counts every returned entry, whatever its name, and the scan ends at
// the first one past it.
@(test)
a_git_marker_scan_is_bounded_by_every_entry :: proc(t: ^testing.T) {
	d: Dir
	if !dir_open(t, &d, "/rh-gf-visit-XXXXXX") {return}
	UNRELATED :: 20
	name_buf: [8]u8
	defer {
		for i in 0 ..< UNRELATED {drop_file(d.fd, fmt.bprintf(name_buf[:], "x-%02d", i))}
		drop_marker(d.fd, 2)
		close_fd(d.fd)
		posix.rmdir(cstring(&d.tmpl[0]))
	}
	for i in 0 ..< UNRELATED {
		if !testing.expect(t, put_file(d.fd, fmt.bprintf(name_buf[:], "x-%02d", i), nil)) {return}
	}
	// The files and the two dot entries.
	ALL :: UNRELATED + 2
	Row :: struct {
		limit, visits: int,
		epoch:         u64, // 0 is a refusal
	}
	bare := [?]Row{{ALL, ALL, 1}, {ALL - 1, ALL, 0}, {5, 6, 0}, {0, 1, 0}}
	for row in bare {
		visits := 0
		epoch, ok := gf_epoch(d.fd, d.device, row.limit, &visits)
		testing.expectf(t, epoch == row.epoch && ok == (row.epoch != 0) && visits == row.visits, "limit %d: %d %v after %d", row.limit, epoch, ok, visits)
	}
	// A marker met before the excess entry is not trusted either.
	if !testing.expect(t, marker(d.fd, 2, 2)) {return}
	marked := [?]Row{{ALL + 1, ALL + 1, 2}, {ALL, ALL + 1, 0}}
	for row in marked {
		visits := 0
		epoch, ok := gf_epoch(d.fd, d.device, row.limit, &visits)
		testing.expectf(t, epoch == row.epoch && ok == (row.epoch != 0) && visits == row.visits, "marked, limit %d: %d %v after %d", row.limit, epoch, ok, visits)
	}
}

@(private = "file")
make_dir :: proc(dir: i32, name: string) -> (fd: i32) {
	nbuf, ok := name_buffer(name)
	if !ok || posix.mkdirat(posix.FD(dir), cname_of(&nbuf), transmute(posix.mode_t)u16(0o700)) != .OK {return -1}
	return i32(sys_openat(posix.FD(dir), cname_of(&nbuf), {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
}

@(test)
a_head_that_can_move_with_the_target_is_refused :: proc(t: ^testing.T) {
	d: Dir
	if !dir_open(t, &d, "/rh-gf-head-XXXXXX") {return}
	git := make_dir(d.fd, ".git")
	refs := make_dir(git, "refs")
	heads := make_dir(refs, "heads")
	space := make_dir(heads, "noko-finalize")
	defer {
		drop_file(space, "job")
		for name in ([]string{"main", "alias", "linked"}) {drop_file(heads, name)}
		for name in ([]string{"HEAD", "config"}) {drop_file(git, name)}
		_ = posix.unlinkat(posix.FD(heads), "noko-finalize", {.REMOVEDIR})
		_ = posix.unlinkat(posix.FD(refs), "heads", {.REMOVEDIR})
		_ = posix.unlinkat(posix.FD(git), "refs", {.REMOVEDIR})
		_ = posix.unlinkat(posix.FD(d.fd), ".git", {.REMOVEDIR})
		for fd in ([4]i32{space, heads, refs, git}) {close_fd(fd)}
		close_fd(d.fd)
		posix.rmdir(cstring(&d.tmpl[0]))
	}
	config := "[core]\n\trepositoryformatversion = 0\n"
	tip := P_HEX + "\n"
	alias := "ref: " + REF + "\n"
	ready := git >= 0 && refs >= 0 && heads >= 0 && space >= 0 &&
		put_file(git, "config", transmute([]u8)config) && put_file(space, "job", transmute([]u8)tip) &&
		put_file(heads, "main", transmute([]u8)tip) && put_file(heads, "alias", transmute([]u8)alias) &&
		posix.symlinkat("noko-finalize/job", posix.FD(heads), "linked") == .OK
	if !testing.expect(t, ready) {return}
	repo: Gf_Repo
	if !testing.expect(t, gf_pin_repo(d.root, &repo)) {return}
	defer gf_repo_close(&repo)

	// A spelling that differs only in case names the target's file when the
	// volume folds case, and an unborn branch otherwise.
	folded: posix.stat_t
	folds := sys_lstatat(posix.FD(heads), "NOKO-finalize/job", &folded) == .OK
	Row :: struct {
		head: string,
		ok:   bool,
	}
	rows := [?]Row{
		{"ref: refs/heads/main\n", true},
		{"ref: refs/heads/unborn\n", true},
		{"ref: refs/heads/topic/unborn\n", true},
		{"ref: " + REF + "\n", false},
		{"ref: refs/heads/alias\n", false},
		{"ref: refs/heads/linked\n", false},
		{"ref: refs/heads/noko-finalize\n", false},
		{"ref: refs/heads/../heads/main\n", false},
		{"ref: refs/heads//main\n", false},
		// Names git refuses, also where the leaf or a parent is missing.
		{"ref: refs/heads/a..b\n", false},
		{"ref: refs/heads/a.lock\n", false},
		{"ref: refs/heads/topic/.bad\n", false},
		{"ref: refs/heads/topic/a.lock\n", false},
		{"ref: refs/heads/NOKO-finalize/job\n", !folds},
		{P_HEX + "\n", false},
	}
	// With the target present, entry and live guard agree.
	for row in rows {
		text := row.head
		if !testing.expect(t, put_file(git, "HEAD", transmute([]u8)text)) {return}
		for live in ([2]bool{false, true}) {
			testing.expectf(t, gf_layout_ok(&repo, REF, true, live) == row.ok, "HEAD %q, live %v: want %v", row.head, live, row.ok)
		}
	}

	// Only the lookup of the target fails, after a good branch read. It is
	// forced here, so a case-sensitive host checks the same.
	DIRECT :: "ref: refs/heads/main\n"
	UNBORN :: "ref: refs/heads/unborn\n"
	Look_Row :: struct {
		name, head:  string,
		look:        Target_Look,
		entry, live: bool,
		calls:       int, // of one live check
	}
	looks := [?]Look_Row{
		{"EIO", DIRECT, {err = EIO}, false, false, 1},
		{"interrupted for good", DIRECT, {err = EINTR}, false, false, 17},
		{"interrupted, then read", DIRECT, {err = EINTR, then_real = 3}, true, true, 4},
		{"gone", DIRECT, {err = ENOENT}, true, false, 1},
		{"one file under two names", DIRECT, {alias = true}, false, false, 1},
		{"EIO, unborn", UNBORN, {err = EIO}, true, false, 1},
		{"gone, unborn", UNBORN, {err = ENOENT}, true, false, 1},
		{"equal ids, two files", DIRECT, {then_real = 0, err = 0}, true, true, 1},
	}
	for row in looks {
		text := row.head
		if !testing.expect(t, put_file(git, "HEAD", transmute([]u8)text)) {return}
		for live in ([2]bool{false, true}) {
			look := row.look
			look.branches = heads
			want := row.live if live else row.entry
			testing.expectf(t, gf_layout_ok(&repo, REF, true, live, target_look, &look) == want, "%s, live %v: want %v", row.name, live, want)
			if live {testing.expectf(t, look.calls == row.calls, "%s: %d lookups", row.name, look.calls)}
		}
	}

	// A truly missing leaf, then a missing directory: left to the tip at entry,
	// refused at a live guard.
	drop_file(space, "job")
	for gone in ([2]string{"leaf", "directory"}) {
		if gone == "directory" {
			testing.expect(t, posix.unlinkat(posix.FD(heads), "noko-finalize", {.REMOVEDIR}) == .OK)
		}
		testing.expect_value(t, gf_tip(&repo, REF, oid(P_HEX), oid(C_HEX)), gf.Tip.Missing)
		for head in ([2]string{DIRECT, UNBORN}) {
			text := head
			if !testing.expect(t, put_file(git, "HEAD", transmute([]u8)text)) {return}
			testing.expectf(t, gf_layout_ok(&repo, REF, true, false), "missing %s, entry, %q", gone, head)
			testing.expectf(t, !gf_layout_ok(&repo, REF, true, true), "missing %s, live, %q", gone, head)
		}
	}
}

@(private = "file")
EIO :: 5

// What the replaced lookup of the target answers.
@(private = "file")
Target_Look :: struct {
	err:       i32, // zero makes the real call
	then_real: int, // real calls after this many failures; zero keeps failing
	alias:     bool, // answer with the file of branch main
	branches:  i32, // refs/heads, borrowed for the call
	calls:     int,
}

@(private = "file")
target_look :: proc(ctx: rawptr, dir: i32, name: cstring, out: ^posix.stat_t) -> i32 {
	l := (^Target_Look)(ctx)
	l.calls += 1
	at, leaf := dir, name
	if l.alias {
		at, leaf = l.branches, "main"
	} else if l.err != 0 && (l.then_real == 0 || l.calls <= l.then_real) {
		return l.err
	}
	if sys_lstatat(posix.FD(at), leaf, out) == .OK {return 0}
	return i32(rh_errno()^)
}
