#+test
#+build darwin
package searchindex

// A publication that cannot observe or release what it depends on publishes
// nothing. The fixtures are those of private_mode_test.odin.

import "core:fmt"
import "core:strings"
import "core:testing"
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
