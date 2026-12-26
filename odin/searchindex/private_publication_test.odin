#+test
#+build darwin
package searchindex

// A publication that cannot observe or release what it depends on publishes
// nothing. The fixtures are those of private_mode_test.odin.

import "core:fmt"
import "core:strings"
import "core:testing"
import hako "../../vendor/hako/search"
import engine "engine"

// A failed close of the manifest, of either copied file, of the published base
// or of either sealed file stops the publication.
@(private)
failed_closes_stop_the_publication :: proc(t: ^testing.T) {
	x: Published
	defer published_close(&x)
	if !published_open(t, &x) {return}
	head := fmt.tprintf("%s/%s", x.root, engine.HEAD_NAME)
	before := strings.clone(content(head), context.temp_allocator)
	old, of := engine.open_reader(x.dir)
	if !testing.expect_value(t, of, engine.Failure.None) {return}
	defer engine.reader_close(old)

	manifest := Op_Fault{site = .Manifest_Close, name = engine.MANIFEST_NAME}
	// lifetime: the hooks and `manifest` are used only during the call below.
	hooks := engine.Hooks{data = &manifest, faults = fail_operation}
	_, f := engine.rebuild(x.dir, &x.target, &hooks)
	testing.expect_value(t, manifest.hits, 1)
	testing.expect_value(t, f, engine.Failure.Engine)
	testing.expect_value(t, content(head), before)

	x.docs[0].body = "changed"
	x.target.vector.version[0] += 1
	// The base a sync validates, then the files a rebuild seals.
	for name in ([]string{engine.MANIFEST_NAME, "literal.db", "word.db"}) {
		checked := Op_Fault{site = .Validation_Close, name = name}
		// lifetime: the hooks and `checked` are used only during the call below.
		hooks = engine.Hooks{data = &checked, faults = fail_operation}
		_, sf := engine.sync(x.dir, &x.target, &hooks)
		testing.expectf(t, checked.hits == 1 && sf == .Engine, "base %s: %d hits, %v", name, checked.hits, sf)
		testing.expect_value(t, content(head), before)
		testing.expect_value(t, engine.reader_verify(old), engine.Failure.None)
	}
	// A rebuild validates the same base and must not replace one it could not
	// release.
	head_file := identity(head)
	for name in ([]string{engine.MANIFEST_NAME, "literal.db", "word.db"}) {
		checked := Op_Fault{site = .Validation_Close, name = name}
		// lifetime: the hooks and `checked` are used only during the call below.
		hooks = engine.Hooks{data = &checked, faults = fail_operation}
		_, rf := engine.rebuild(x.dir, &x.target, &hooks)
		testing.expectf(t, checked.hits == 1 && rf == .Engine, "rebuild base %s: %d hits, %v", name, checked.hits, rf)
		testing.expectf(t, identity(head) == head_file && content(head) == before, "rebuild base %s: the head changed", name)
		testing.expectf(t, !exists(x.root, engine.HEAD_TMP) && !exists(x.root, "gen-2"), "rebuild base %s: an attempt was left", name)
		testing.expect_value(t, engine.reader_verify(old), engine.Failure.None)
		expect_complete(t, x.dir, 1)
	}
	for name in ([]string{"literal.db", "word.db"}) {
		sealed := Op_Fault{site = .Seal_Close, name = name}
		// lifetime: the hooks and `sealed` are used only during the call below.
		hooks = engine.Hooks{data = &sealed, faults = fail_operation}
		_, rf := engine.rebuild(x.dir, &x.target, &hooks)
		testing.expectf(t, sealed.hits == 1 && rf == .Engine, "sealed %s: %d hits, %v", name, sealed.hits, rf)
		testing.expect_value(t, content(head), before)
		testing.expect_value(t, engine.reader_verify(old), engine.Failure.None)
	}
	for site in ([]engine.Fault_Site{.Copy_Source_Close, .Copy_Target_Close}) {
		for name in ([]string{"literal.db", "word.db"}) {
			copied := Op_Fault{site = site, name = name}
			// lifetime: the hooks and `copied` are used only during the call below.
			hooks = engine.Hooks{data = &copied, faults = fail_operation}
			_, sf := engine.sync(x.dir, &x.target, &hooks)
			testing.expectf(t, copied.hits == 1 && sf == .Engine, "%v %s: %d hits, %v", site, name, copied.hits, sf)
			testing.expect_value(t, content(head), before)
			testing.expect_value(t, engine.reader_verify(old), engine.Failure.None)
		}
	}
	built, sf := engine.sync(x.dir, &x.target)
	testing.expect_value(t, sf, engine.Failure.None)
	testing.expect_value(t, built.generation, u64(2))
	expect_complete(t, x.dir, 2)
	testing.expect_value(t, engine.reader_verify(old), engine.Failure.None)
	rebuild_recovers_from_a_failed_base_close(t)
	final_flush_failure_keeps_verified_install(t)
	deletion_removes_records_and_postings(t)
}

@(private = "file")
final_flush_failure_keeps_verified_install :: proc(t: ^testing.T) {
	x: Published
	defer published_close(&x)
	if !published_open(t, &x) {return}
	x.docs[0].body = "changed content"
	x.target.vector.version[0] += 1
	x.target.vector.image[0][31] = 42
	fault := Op_Fault{site = .Parent_Flush, name = engine.HEAD_NAME}
	// lifetime: sync calls the hook synchronously while fault and x are live.
	hooks := engine.Hooks{data = &fault, faults = fail_operation}
	report, err := engine.sync(x.dir, &x.target, &hooks)
	testing.expect_value(t, fault.hits, 1)
	testing.expectf(t, err == .Uncertain, "final parent flush acknowledgement: %v", err)
	testing.expect_value(t, report, engine.Report{})
	testing.expect(t, exists(x.root, "gen-1"))
	reopened, read_err := engine.open_reader(x.dir)
	if !testing.expect_value(t, read_err, engine.Failure.None) {return}
	defer engine.reader_close(reopened)
	info := engine.reader_info(reopened)
	testing.expect_value(t, info.generation, u64(2))
	testing.expect_value(t, info.vector, x.target.vector)
	testing.expect_value(t, engine.reader_verify(reopened), engine.Failure.None)
}

@(private = "file")
Deletion_Probe :: struct {
	root: string,
	count: int,
	ok: [engine.Mode]bool,
	record, posting: [engine.Mode]bool,
}

@(private = "file")
deletion_state :: proc(ix: ^hako.Index, mode: engine.Mode) -> (record, posting, ok: bool) {
	deleted := hako.Key{scope = engine.SCOPE, kind = .Document, id = "note:002"}
	rec, found, read_err := hako.get(ix, deleted)
	defer hako.free_record(&rec)
	if read_err != .None {return false, false, false}
	needle := "sentineldeleted"
	if mode == .Literal {
		encoded, good := engine.encode_literal_limit(needle, 64, context.temp_allocator)
		if !good {return false, false, false}
		needle = encoded
	}
	hits, query_err := hako.query(ix, hako.Query{scope = engine.SCOPE, kind = .Document, text = needle, limit = 5})
	defer hako.free_hits(hits)
	return found, len(hits) == 1 && hits[0].record.key.id == deleted.id,
		query_err == .None && (len(hits) == 0 || (len(hits) == 1 && hits[0].record.key.id == deleted.id))
}

@(private = "file")
inspect_deletion_shadow :: proc(data: rawptr, phase: engine.Phase) -> bool {
	if phase != .After_Word {return false}
	probe := (^Deletion_Probe)(data)
	probe.count += 1
	for mode in engine.Mode {
		name := "gen-2/literal.db" if mode == .Literal else "gen-2/word.db"
		if !exists(probe.root, name) {continue}
		ix, err := hako.open_file(fmt.tprintf("%s/%s", probe.root, name))
		if err != .None {continue}
		probe.record[mode], probe.posting[mode], probe.ok[mode] = deletion_state(ix, mode)
		closed := hako.close(ix)
		probe.ok[mode] = probe.ok[mode] && closed == .None
	}
	return false
}

@(private = "file")
deletion_removes_records_and_postings :: proc(t: ^testing.T) {
	x: Published
	defer published_close(&x)
	if !published_open(t, &x, false) {return}
	docs := [?]engine.Doc{x.docs[0], {key = "note:002", title = "sentineldeleted"}}
	x.target.docs = docs[:]
	_, bf := engine.rebuild(x.dir, &x.target)
	if !testing.expect_value(t, bf, engine.Failure.None) {return}
	head := fmt.tprintf("%s/%s", x.root, engine.HEAD_NAME)
	before := strings.clone(content(head), context.temp_allocator)
	old, of := engine.open_reader(x.dir)
	if !testing.expect_value(t, of, engine.Failure.None) {return}
	defer engine.reader_close(old)
	x.target.docs = docs[:1]
	x.target.vector.version[0] += 1
	probe := Deletion_Probe{root = x.root}
	// lifetime: sync calls the shadow probe before returning and before verification.
	hooks := engine.Hooks{data = &probe, fail = inspect_deletion_shadow}
	report, sf := engine.sync(x.dir, &x.target, &hooks)
	testing.expect_value(t, probe.count, 1)
	for mode in engine.Mode {
		testing.expectf(t, probe.ok[mode], "%v shadow record and posting inspection", mode)
		testing.expectf(t, !probe.record[mode] && !probe.posting[mode],
			"%v shadow tombstone retained record=%v posting=%v", mode, probe.record[mode], probe.posting[mode])
	}
	testing.expect_value(t, engine.reader_verify(old), engine.Failure.None)
	if probe.record[.Literal] || probe.record[.Word] || probe.posting[.Literal] || probe.posting[.Word] {
		for mode in engine.Mode {
			testing.expectf(t, probe.record[mode] && probe.posting[mode], "%v retained record and posting disagree", mode)
		}
		testing.expect_value(t, sf, engine.Failure.Corrupt)
		testing.expect_value(t, report, engine.Report{})
		testing.expect_value(t, content(head), before)
		return
	}
	if !testing.expect_value(t, sf, engine.Failure.None) {return}
	testing.expect(t, content(head) != before)
	testing.expect_value(t, report.removed, 1)
	reader, rf := engine.open_reader(x.dir)
	if !testing.expect_value(t, rf, engine.Failure.None) {return}
	defer engine.reader_close(reader)
	testing.expect_value(t, engine.reader_info(reader).generation, u64(2))
	for mode in engine.Mode {
		ix, xf := engine.reader_index(reader, mode)
		if !testing.expect_value(t, xf, engine.Failure.None) {continue}
		record, posting, ok := deletion_state(ix, mode)
		testing.expectf(t, ok && !record && !posting, "%v published deletion", mode)
	}
	_, survivor := engine.reader_lookup(reader, docs[0].key)
	testing.expect(t, survivor)
	x.target.docs = docs[:]
	x.target.vector.version[0] += 1
	readded, readd_failure := engine.sync(x.dir, &x.target)
	if !testing.expect_value(t, readd_failure, engine.Failure.None) {return}
	testing.expect_value(t, readded.upserted, 1)
	new_reader, reopen_failure := engine.open_reader(x.dir)
	if !testing.expect_value(t, reopen_failure, engine.Failure.None) {return}
	defer engine.reader_close(new_reader)
	for mode in engine.Mode {
		ix, f := engine.reader_index(new_reader, mode)
		if !testing.expect_value(t, f, engine.Failure.None) {continue}
		record, posting, ok := deletion_state(ix, mode)
		testing.expect(t, ok && record && posting)
	}
}

@(private = "file")
rebuild_recovers_from_a_failed_base_close :: proc(t: ^testing.T) {
	x: Published
	defer published_close(&x)
	if !published_open(t, &x) {return}
	old, of := engine.open_reader(x.dir)
	if !testing.expect_value(t, of, engine.Failure.None) {return}
	defer engine.reader_close(old)

	checked := Op_Fault{site = .Validation_Close, name = engine.MANIFEST_NAME}
	// lifetime: the hooks and `checked` are used only during the call below.
	hooks := engine.Hooks{data = &checked, faults = fail_operation}
	_, f := engine.rebuild(x.dir, &x.target, &hooks)
	testing.expectf(t, checked.hits == 1 && f == .Engine, "base close: %d hits, %v", checked.hits, f)
	built, rf := engine.rebuild(x.dir, &x.target)
	testing.expect_value(t, rf, engine.Failure.None)
	testing.expect_value(t, built.generation, u64(2))
	expect_complete(t, x.dir, 2)
	testing.expect_value(t, engine.reader_verify(old), engine.Failure.None)
}

// A rebuild observes the head three times: the base, the check under the
// publication lock and the last look before the rename. A read or a close that
// fails at any of them publishes nothing. A head that was read completely and
// is malformed can still be replaced.
@(private)
incomplete_head_observations_stop_the_publication :: proc(t: ^testing.T) {
	x: Published
	defer published_close(&x)
	if !published_open(t, &x) {return}
	head := fmt.tprintf("%s/%s", x.root, engine.HEAD_NAME)
	before := strings.clone(content(head), context.temp_allocator)
	original := identity(head)
	old, of := engine.open_reader(x.dir)
	if !testing.expect_value(t, of, engine.Failure.None) {return}
	defer engine.reader_close(old)

	for site in ([]engine.Fault_Site{.Head_Read, .Head_Close}) {
		for observation in 1 ..= 3 {
			// Every call from this one on fails.
			fault := Op_Fault{site = site, name = engine.HEAD_NAME, from = observation}
			// lifetime: the hooks and `fault` are used only during the call below.
			hooks := engine.Hooks{data = &fault, faults = fail_operation}
			_, f := engine.rebuild(x.dir, &x.target, &hooks)
			testing.expectf(t, fault.seen == observation && fault.hits == 1 && f == .Engine, "%v %d: %d seen, %d hits, %v", site, observation, fault.seen, fault.hits, f)
			testing.expectf(t, identity(head) == original && content(head) == before, "%v %d: the head changed", site, observation)
			testing.expectf(t, !exists(x.root, engine.HEAD_TMP) && !exists(x.root, "gen-2"), "%v %d: an attempt was left", site, observation)
			expect_complete(t, x.dir, 1)
		}
	}
	built, rf := engine.rebuild(x.dir, &x.target)
	testing.expect_value(t, rf, engine.Failure.None)
	testing.expect_value(t, built.generation, u64(2))
	expect_complete(t, x.dir, 2)

	if !testing.expect(t, write_owned(head, "not a head")) {return}
	// Counts the observations without failing one.
	counted := Op_Fault{site = .Head_Read, name = engine.HEAD_NAME, from = max(int)}
	// lifetime: the hooks and `counted` are used only during the call below.
	hooks := engine.Hooks{data = &counted, faults = fail_operation}
	replaced, cf := engine.rebuild(x.dir, &x.target, &hooks)
	testing.expect_value(t, cf, engine.Failure.None)
	testing.expect_value(t, counted.seen, 3)
	testing.expect_value(t, counted.hits, 0)
	// The reader still pins 1 and 2 was the last head, so the rebuild takes 3.
	testing.expect_value(t, replaced.generation, u64(3))
	expect_complete(t, x.dir, 3)
	testing.expect_value(t, engine.reader_verify(old), engine.Failure.None)
}
