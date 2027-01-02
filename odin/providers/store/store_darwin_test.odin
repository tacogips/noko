#+test
#+build darwin
package providerstore

// Real private files under .raven of the current directory. Run this suite
// from a fresh fixture directory with -define:PROVIDERS_FAULTS=true.

import "core:mem"
import "core:sys/posix"
import "core:testing"
import pv ".."
import lc "../../localconfig"

@(private = "file")
Fixture :: struct {
	root: [posix.PATH_MAX + 1]u8,
	n:    int,
	loc:  lc.Locator,
}

@(private = "file")
fixture_open :: proc(t: ^testing.T, f: ^Fixture) -> bool {
	base: [posix.PATH_MAX + 1]u8
	_ = posix.mkdir(".raven", transmute(posix.mode_t)u16(0o700))
	if posix.realpath(".raven", raw_data(base[:])) == nil {return testing.expect(t, false, "realpath")}
	f.n = copy(f.root[:], string(cstring(&base[0])))
	f.n += copy(f.root[f.n:], "/providers-XXXXXX")
	if posix.mkdtemp(raw_data(f.root[:])) == nil {return testing.expect(t, false, "mkdtemp")}
	loc, r := lc.resolve(string(f.root[:f.n]), "p")
	testing.expect_value(t, r, lc.Reason.None)
	f.loc = loc
	_, ir := lc.init(&f.loc)
	return testing.expect_value(t, ir, lc.Reason.None)
}

@(private = "file")
leaf :: proc(f: ^Fixture, buf: []u8, name: string) -> cstring {
	n := copy(buf, string(f.root[:f.n]))
	n += copy(buf[n:], "/p/")
	n += copy(buf[n:], name)
	buf[n] = 0
	return cstring(raw_data(buf))
}

@(private = "file")
exists :: proc(f: ^Fixture, name: string) -> bool {
	buf: [posix.PATH_MAX + 64]u8
	s: posix.stat_t
	return posix.lstat(leaf(f, buf[:], name), &s) == .OK
}

@(private = "file")
add :: proc(expected: u64, id: string) -> (c: pv.Command) {
	c = pv.Command{op = .Add, grant = {.Add}, expected = expected, driver = .Codex, has_custom = true}
	c.id, _ = pv.text_make(id)
	_ = pv.models_add(&c.custom, "model-one")
	return
}

@(private = "file")
refresh :: proc(expected: u64) -> pv.Command {
	return pv.Command{op = .Refresh, grant = {.Refresh}, expected = expected}
}

@(private = "file")
Counter :: struct {
	calls: int,
	fail:  bool,
}

@(private = "file")
counted :: proc(ctx: rawptr, namespace, id: string, driver: pv.Driver) -> (pv.Availability, bool) {
	c := cast(^Counter)ctx
	c.calls += 1
	if c.fail && c.calls > 2 {return .None, false}
	return .Unknown, true
}

@(test)
rejected_writes_leave_no_database :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_open(t, &f) {return}
	s := new(pv.Snapshot)
	defer free(s)
	testing.expect_value(t, load(&f.loc, "local", s), pv.Reason.None)
	testing.expect_value(t, s.revision, 0)
	stale := add(3, "one")
	testing.expect_value(t, mutate(&f.loc, "local", &stale, {}, s), pv.Reason.Stale)
	denied := add(0, "one")
	denied.grant = {}
	testing.expect_value(t, mutate(&f.loc, "local", &denied, {}, s), pv.Reason.Forbidden)
	testing.expect(t, !exists(&f, DB_NAME))
	testing.expect(t, !exists(&f, STAGE_NAME))
}

// Run fixed statements against the fixture database.
@(private = "file")
rewrite :: proc(t: ^testing.T, f: ^Fixture, statements: []cstring) {
	d: Dir
	if !testing.expect_value(t, dir_open(&f.loc, &d), pv.Reason.None) {return}
	defer dir_close(&d)
	db, r := db_open(&d, DB_NAME)
	if !testing.expect_value(t, r, pv.Reason.None) {return}
	defer _ = sqlite3_close(db)
	for sql in statements {testing.expect_value(t, exec(db, sql), pv.Reason.None)}
}

@(private = "file")
relabel :: proc(expected: u64) -> (c: pv.Command) {
	c = pv.Command{op = .Update, grant = {.Update}, expected = expected, has_label = true}
	c.id, _ = pv.text_make("one")
	c.label, _ = pv.text_make("Label")
	return
}

@(test)
commits_survive_reopen_and_namespaces_stay_private :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_open(t, &f) {return}
	s := new(pv.Snapshot)
	defer free(s)
	first := add(0, "one")
	testing.expect_value(t, mutate(&f.loc, "local", &first, {}, s), pv.Reason.None)
	other := add(0, "one")
	testing.expect_value(t, mutate(&f.loc, "other", &other, {}, s), pv.Reason.None)
	second := add(1, "two")
	testing.expect_value(t, mutate(&f.loc, "local", &second, {}, s), pv.Reason.None)
	again := add(1, "three")
	testing.expect_value(t, mutate(&f.loc, "local", &again, {}, s), pv.Reason.Stale)
	testing.expect_value(t, s.revision, 0)
	testing.expect_value(t, load(&f.loc, "local", s), pv.Reason.None)
	testing.expect_value(t, s.revision, 2)
	testing.expect_value(t, s.reg_count, 2)
	testing.expect_value(t, s.regs[0].custom.count, 1)
	testing.expect_value(t, load(&f.loc, "other", s), pv.Reason.None)
	testing.expect_value(t, s.revision, 1)
	testing.expect_value(t, s.reg_count, 1)

	// A label survives reopen.
	named := relabel(2)
	testing.expect_value(t, mutate(&f.loc, "local", &named, {}, s), pv.Reason.None)
	testing.expect_value(t, load(&f.loc, "local", s), pv.Reason.None)
	testing.expect_value(t, pv.text_of(&s.regs[0].label), "Label")

	// The exact earlier schema stays readable and writable without labels.
	rewrite(t, &f, []cstring{
		"ALTER TABLE registrations RENAME TO previous",
		LEGACY_REGISTRATIONS,
		"INSERT INTO registrations SELECT namespace,id,driver,env FROM previous",
		"DROP TABLE previous",
		"PRAGMA user_version=1",
	})
	testing.expect_value(t, load(&f.loc, "local", s), pv.Reason.None)
	testing.expect_value(t, s.revision, 3)
	testing.expect_value(t, s.regs[0].label.n, 0)
	plain := relabel(3)
	plain.has_label = false
	testing.expect_value(t, mutate(&f.loc, "local", &plain, {}, s), pv.Reason.None)
	refused := relabel(4)
	testing.expect_value(t, mutate(&f.loc, "local", &refused, {}, s), pv.Reason.Unsupported)
	testing.expect_value(t, load(&f.loc, "local", s), pv.Reason.None)
	testing.expect_value(t, s.revision, 4)

	// A version that does not match its table is rejected.
	rewrite(t, &f, []cstring{"PRAGMA user_version=2"})
	testing.expect_value(t, load(&f.loc, "local", s), pv.Reason.Invalid)
}

@(test)
refresh_samples_only_admitted_requests_and_fails_atomically :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_open(t, &f) {return}
	s := new(pv.Snapshot)
	defer free(s)
	counter: Counter
	source := Source{ctx = &counter, lookup = counted, now = 9}
	stale := refresh(1)
	testing.expect_value(t, mutate(&f.loc, "local", &stale, source, s), pv.Reason.Stale)
	testing.expect_value(t, counter.calls, 0)
	counter.fail = true
	broken := refresh(0)
	testing.expect_value(t, mutate(&f.loc, "local", &broken, source, s), pv.Reason.Source)
	testing.expect(t, !exists(&f, DB_NAME))
	counter = {}
	good := refresh(0)
	testing.expect_value(t, mutate(&f.loc, "local", &good, source, s), pv.Reason.None)
	testing.expect_value(t, counter.calls, pv.BUILTIN_COUNT)
	testing.expect_value(t, s.obs_count, pv.BUILTIN_COUNT)
	testing.expect_value(t, s.revision, 1)
}

@(test)
injected_commit_faults_are_distinct :: proc(t: ^testing.T) {
	when FAULTS {
		f: Fixture
		if !fixture_open(t, &f) {return}
		s, err := new(pv.Snapshot)
		if !testing.expect_value(t, err, mem.Allocator_Error.None) {return}
		defer free(s)
		inject_fault(.Before_Commit)
		first := add(0, "one")
		testing.expect_value(t, mutate(&f.loc, "local", &first, {}, s), pv.Reason.IO)
		testing.expect(t, !exists(&f, DB_NAME) && !exists(&f, STAGE_NAME))
		testing.expect_value(t, mutate(&f.loc, "local", &first, {}, s), pv.Reason.None)
		inject_fault(.Before_Commit)
		second := add(1, "two")
		testing.expect_value(t, mutate(&f.loc, "local", &second, {}, s), pv.Reason.IO)
		testing.expect_value(t, load(&f.loc, "local", s), pv.Reason.None)
		testing.expect_value(t, s.revision, 1)
		inject_fault(.After_Commit)
		testing.expect_value(t, mutate(&f.loc, "local", &second, {}, s), pv.Reason.Uncertain)
		testing.expect_value(t, s.revision, 0)
		testing.expect_value(t, load(&f.loc, "local", s), pv.Reason.None)
		testing.expect_value(t, s.revision, 2)

		counter: Counter
		source := Source{ctx = &counter, lookup = counted, now = 9}
		observe := refresh(2)
		testing.expect_value(t, mutate(&f.loc, "local", &observe, source, s), pv.Reason.None)
		if !testing.expect_value(t, load(&f.loc, "local", s), pv.Reason.None) {return}
		testing.expect_value(t, s.revision, 3)
		testing.expect_value(t, s.reg_count, 2)
		testing.expect_value(t, counter.calls, pv.BUILTIN_COUNT + 2)
		expected_reports: [pv.BUILTIN_COUNT + 2]pv.Observation
		testing.expect_value(t, s.obs_count, len(expected_reports))
		expected_regs := [2]pv.Registration{s.regs[0], s.regs[1]}
		for reg, i in expected_regs {
			testing.expect_value(t, reg.id, i == 0 ? first.id : second.id)
			testing.expect_value(t, reg.custom, i == 0 ? first.custom : second.custom)
			report := pv.find_observation(s, pv.text_of(&expected_regs[i].id), reg.driver)
			if !testing.expect(t, report != nil, "registration has a stored report") {return}
			testing.expect_value(t, report.state, pv.Availability.Unknown)
			testing.expect_value(t, report.at, 9)
		}
		copy(expected_reports[:], s.obs[:len(expected_reports)])

		update := relabel(3)
		cases := [?]struct {fault: Fault, reason: pv.Reason, revision: u64}{
			{.Before_Commit, .IO, 3},
			{.After_Commit, .Uncertain, 4},
			{.None, .Stale, 4},
		}
		for test in cases {
			if test.fault != .None {inject_fault(test.fault)}
			testing.expect_value(t, mutate(&f.loc, "local", &update, {}, s), test.reason)
			testing.expect_value(t, s.revision, 0)
			testing.expect_value(t, s.reg_count, 0)
			testing.expect_value(t, s.obs_count, 0)
			committed := test.revision == 4
			report_count := len(expected_reports)
			if committed {report_count -= 1}
			if !testing.expect_value(t, load(&f.loc, "local", s), pv.Reason.None) {return}
			testing.expect_value(t, s.revision, test.revision)
			testing.expect_value(t, s.reg_count, len(expected_regs))
			testing.expect_value(t, s.obs_count, report_count)
			for reg, i in expected_regs {
				expected := reg
				if committed && reg.id == update.id {expected.label = update.label}
				testing.expect_value(t, s.regs[i], expected)
			}
			for &expected in expected_reports {
				report := pv.find_observation(s, pv.text_of(&expected.id), expected.driver)
				if committed && expected.id == update.id {
					testing.expect(t, report == nil, "the committed label evicts only its report")
				} else if testing.expect(t, report != nil, "unaffected report survives") {
					testing.expect_value(t, report^, expected)
				}
			}
		}
	} else {
		testing.expect(t, false, "build this suite with -define:PROVIDERS_FAULTS=true")
	}
}

@(test)
unsafe_and_foreign_files_fail_closed :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_open(t, &f) {return}
	s := new(pv.Snapshot)
	defer free(s)
	first := add(0, "one")
	testing.expect_value(t, mutate(&f.loc, "local", &first, {}, s), pv.Reason.None)
	buf, moved: [posix.PATH_MAX + 64]u8
	db := leaf(&f, buf[:], DB_NAME)
	testing.expect(t, posix.chmod(db, transmute(posix.mode_t)u16(0o644)) == .OK)
	testing.expect_value(t, load(&f.loc, "local", s), pv.Reason.Unsafe)
	testing.expect(t, posix.chmod(db, transmute(posix.mode_t)u16(0o600)) == .OK)
	saved := leaf(&f, moved[:], "saved")
	testing.expect(t, posix.link(db, saved) == .OK)
	testing.expect(t, posix.unlink(db) == .OK)
	testing.expect(t, posix.symlink(saved, db) == .OK)
	testing.expect_value(t, load(&f.loc, "local", s), pv.Reason.Unsafe)
	testing.expect(t, posix.unlink(db) == .OK)
	fd := posix.open(db, {.CREAT, .EXCL, .WRONLY}, transmute(posix.mode_t)u16(0o600))
	testing.expect(t, fd >= 0)
	testing.expect(t, posix.fchmod(fd, transmute(posix.mode_t)u16(0o600)) == .OK)
	testing.expect_value(t, load(&f.loc, "local", s), pv.Reason.Invalid)
	junk := "not a database, padded to look like a page of something else.\n"
	testing.expect(t, int(posix.write(fd, raw_data(junk), uint(len(junk)))) == len(junk))
	posix.close(fd)
	testing.expect_value(t, load(&f.loc, "local", s), pv.Reason.Invalid)
	testing.expect_value(t, s.reg_count, 0)
}

@(private = "file")
refuse_alloc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	return nil, .Out_Of_Memory
}

// The lowest free descriptor. A leaked descriptor raises it.
@(private = "file")
next_descriptor :: proc() -> posix.FD {
	fd := posix.open("/dev/null", {})
	if fd >= 0 {posix.close(fd)}
	return fd
}

@(test)
allocation_failure_and_every_exit_release_descriptors :: proc(t: ^testing.T) {
	f: Fixture
	if !fixture_open(t, &f) {return}
	s := new(pv.Snapshot)
	defer free(s)
	before := next_descriptor()
	testing.expect(t, before >= 0)
	first := add(0, "one")
	testing.expect_value(t, mutate(&f.loc, "local", &first, {}, s, mem.Allocator{procedure = refuse_alloc}), pv.Reason.IO)
	testing.expect(t, !exists(&f, DB_NAME) && !exists(&f, STAGE_NAME))
	testing.expect_value(t, next_descriptor(), before)
	testing.expect_value(t, mutate(&f.loc, "local", &first, {}, s), pv.Reason.None)
	testing.expect_value(t, mutate(&f.loc, "local", &first, {}, s), pv.Reason.Stale)
	second := add(1, "two")
	testing.expect_value(t, mutate(&f.loc, "local", &second, {}, s, mem.Allocator{procedure = refuse_alloc}), pv.Reason.IO)
	testing.expect_value(t, mutate(&f.loc, "local", &second, {}, s), pv.Reason.None)
	duplicate := add(2, "two")
	testing.expect_value(t, mutate(&f.loc, "local", &duplicate, {}, s), pv.Reason.Exists)
	testing.expect_value(t, load(&f.loc, "local", s), pv.Reason.None)
	testing.expect_value(t, s.revision, 2)
	testing.expect_value(t, next_descriptor(), before)
}

@(test)
source_grammar_is_strict :: proc(t: ^testing.T) {
	text := "local codex codex configured\nother codex codex failed\n"
	state, ok := parse_source(text, "local", "codex", .Codex)
	testing.expect(t, ok)
	testing.expect_value(t, state, pv.Availability.Configured)
	state, ok = parse_source(text, "local", "openai", .OpenAI)
	testing.expect(t, ok)
	testing.expect_value(t, state, pv.Availability.Unknown)
	for bad in ([]string{"local codex codex configured", "local codex codex yes\n", "local  codex codex failed\n", "local codex cursor failed\n", "local codex codex failed extra\n", "local codex codex failed\nlocal codex codex failed\n"}) {
		_, ok = parse_source(bad, "local", "codex", .Codex)
		testing.expect(t, !ok, bad)
	}
}
