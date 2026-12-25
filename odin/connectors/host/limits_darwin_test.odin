#+build darwin
#+test
package connector_host

// Bounds of what one call holds, reads and returns: allocation sizes, the narrowed
// caps and the store lock during output. The process sink is in output_darwin_test.odin.

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "core:sys/posix"
import "core:testing"
import catalog "../catalog"

// Records every allocation, so a release with another size or of an unknown pointer
// is counted. Refuses every request after the first `limit`.
Sized :: struct {
	inner: runtime.Allocator,
	ptrs:  [64]rawptr,
	sizes: [64]int,
	live:  int,
	wrong: int,
	seen:  int,
	limit: int,
}

@(private = "file")
sized_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	s := (^Sized)(data) // lifetime: the test's, which outlives every use of the allocator
	at := -1
	for i in 0 ..< s.live {
		if old_memory != nil && s.ptrs[i] == old_memory {at = i}
	}
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		s.seen += 1
		if s.seen > s.limit {return nil, .Out_Of_Memory}
	}
	got, err := s.inner.procedure(s.inner.data, mode, size, alignment, old_memory, old_size, loc)
	if err != nil {return got, err}
	#partial switch mode {
	case .Free:
		if old_memory == nil {break}
		if at < 0 {
			s.wrong += 1
			break
		}
		if s.sizes[at] != old_size {s.wrong += 1}
		s.live -= 1
		s.ptrs[at], s.sizes[at] = s.ptrs[s.live], s.sizes[s.live]
	case .Alloc, .Alloc_Non_Zeroed:
		if len(got) == 0 {break}
		if s.live == len(s.ptrs) {
			s.wrong += 1
			break
		}
		s.ptrs[s.live], s.sizes[s.live] = raw_data(got), size
		s.live += 1
	case .Resize, .Resize_Non_Zeroed:
		if at < 0 || s.sizes[at] != old_size {
			s.wrong += 1
			break
		}
		s.ptrs[at], s.sizes[at] = raw_data(got), size
	}
	return got, err
}

@(private = "file")
sized_allocator :: proc(s: ^Sized) -> runtime.Allocator {
	return {procedure = sized_proc, data = s}
}

@(test)
views_are_released_with_their_whole_allocation :: proc(t: ^testing.T) {
	csv := "name,value\nalpha,42\n"
	pdf := two_page_pdf(context.allocator)
	defer delete(pdf)
	sized := Sized{inner = context.allocator, limit = max(int)}
	f := new_fake()
	env := fake_env(&f, sized_allocator(&sized))
	for release in u32(1) ..= 2 {
		for route in 0 ..< ROUTES {
			lab: Lab
			lab_make(t, &lab)
			file := "doc.csv" if route != 2 else "doc.pdf"
			content := pdf
			if route != 2 {content = transmute([]u8)csv}
			testing.expect(t, write_file(lab.input, file, content, 0o600))
			a := bring_up(t, &lab, route, release, file, content, BASE_TIME + 3600, env)
			testing.expect_value(t, resolve_in(&lab, route, a, env), Reason.None)
			out, why := invoke_in(&lab, route, a, env)
			testing.expect_value(t, why, Reason.None)
			testing.expect(t, strings.has_suffix(out, "}}\n") && strings.index_byte(out, 0) < 0, "padding left the host")
			testing.expect(t, strings.contains(out, fmt.tprintf(`"inputDigest":"%s"`, hex_of(sha256(content)))))
			testing.expectf(t, sized.live == 0 && sized.wrong == 0, "route %d: %d live, %d wrong", route, sized.live, sized.wrong)
		}
	}
	// An empty input still owns its probe byte, through activation and resolve, and
	// whatever its conversion answers.
	{
		lab: Lab
		lab_make(t, &lab)
		testing.expect(t, write_file(lab.input, "empty.txt", nil, 0o600))
		a := bring_up(t, &lab, 1, 2, "empty.txt", nil, BASE_TIME + 3600, env)
		testing.expect_value(t, resolve_in(&lab, 1, a, env), Reason.None)
		_, _ = invoke_in(&lab, 1, a, env)
		testing.expectf(t, sized.live == 0 && sized.wrong == 0, "empty: %d live, %d wrong", sized.live, sized.wrong)
	}
	// Every refused allocation releases what came before it, once and whole.
	lab: Lab
	lab_make(t, &lab)
	testing.expect(t, write_file(lab.input, "doc.csv", transmute([]u8)csv, 0o600))
	a := bring_up(t, &lab, 1, 2, "doc.csv", transmute([]u8)csv, BASE_TIME + 3600, env)
	for limit in 0 ..< 8 {
		refusing := Sized{inner = context.allocator, limit = limit}
		_, _ = invoke_in(&lab, 1, a, fake_env(&f, sized_allocator(&refusing)))
		testing.expectf(t, refusing.live == 0 && refusing.wrong == 0, "limit %d: %d live, %d wrong", limit, refusing.live, refusing.wrong)
	}
}

@(test)
activation_reads_only_what_it_grants :: proc(t: ^testing.T) {
	lab: Lab
	lab_make(t, &lab)
	f := new_fake()
	env := fake_env(&f, context.allocator)
	CAP :: 100
	data: [CAP + 1]u8
	for &b in data {b = 'a'}
	testing.expect(t, write_file(lab.input, "less.txt", data[:CAP - 1], 0o600))
	testing.expect(t, write_file(lab.input, "exact.txt", data[:CAP], 0o600))
	testing.expect(t, write_file(lab.input, "more.txt", data[:CAP + 1], 0o600))
	pin, _ := verified_pin(route_id(1), 2)
	slot, why := change(t, &lab, .Install, 1, Args{pin = pin, release = 2}, env)
	testing.expect_value(t, why, Reason.None)
	grant :: proc(l: ^Lab, gen: u64, pin: Digest, leaf: string, content: []u8) -> Args {
		return Args{generation = gen, pin = pin, dir = l.input, leaf = leaf, content = sha256(content), expires = BASE_TIME + 60, max_input = CAP}
	}
	// The release admits a million bytes. The narrower grant refuses the extra byte
	// before anything is allocated for it.
	probe: Handler_Probe
	outer := observe(&probe)
	defer observe(outer)
	refusing := Failing{inner = context.allocator, limit = 0}
	narrow := fake_env(&f, runtime.Allocator{procedure = failing_proc, data = &refusing})
	_, why = change(t, &lab, .Activate, 1, grant(&lab, slot.generation, pin, "more.txt", data[:CAP + 1]), narrow)
	testing.expect_value(t, why, Reason.Limit)
	testing.expect_value(t, refusing.seen, 0)
	testing.expect_value(t, probe.calls[.Anydoc_Convert], u32(0))
	testing.expect_value(t, inspect(t, &lab, 1, env).slot.generation, slot.generation)
	for n in ([]int{CAP - 1, CAP}) {
		leaf := "less.txt" if n < CAP else "exact.txt"
		slot, why = change(t, &lab, .Activate, 1, grant(&lab, slot.generation, pin, leaf, data[:n]), env)
		testing.expectf(t, why == .None, "%s: %v", leaf, why)
		testing.expect_value(t, slot.grant.input_cap, u64(CAP))
		slot, why = change(t, &lab, .Revoke, 1, Args{generation = slot.generation, pin = pin}, env)
		testing.expect_value(t, why, Reason.None)
	}
}

@(test)
metadata_results_obey_the_narrowed_output_cap :: proc(t: ^testing.T) {
	csv := "name,value\nalpha,42\n"
	pdf := two_page_pdf(context.allocator)
	defer delete(pdf)
	f := new_fake()
	env := fake_env(&f, context.allocator)
	for release in u32(1) ..= 2 {
		for route in ([]int{0, 2}) {
			lab: Lab
			lab_make(t, &lab)
			file := "doc.csv" if route == 0 else "doc.pdf"
			content := pdf
			if route == 0 {content = transmute([]u8)csv}
			body := `{"format":"csv"}` if route == 0 else `{"pageCount":2,"version":"1.4"}`
			testing.expect(t, write_file(lab.input, file, content, 0o600))
			a := bring_up(t, &lab, route, release, file, content, BASE_TIME + 3600, env)
			tag := catalog.Handler(route + 1)
			for cap in ([]u64{1, u64(len(body)) - 1}) {
				probe: Handler_Probe
				outer := observe(&probe)
				narrow := a
				narrow.max_output = cap
				s: Store
				testing.expect_value(t, store_open(&s, lab.store, false), Reason.None)
				narrow.store_id = lab.id
				inv, why := op_invoke(&s, route, narrow, env)
				testing.expectf(t, why == .Limit, "cap %d: %v", cap, why)
				testing.expect(t, inv.envelope == nil && !inv.outcome.confirmed, "a receipt over the cap")
				testing.expect_value(t, probe.calls[tag], u32(1))
				invocation_release(&inv)
				store_close(&s)
				observe(outer)
			}
			exact := a
			exact.max_output = u64(len(body))
			out, why := invoke_in(&lab, route, exact, env)
			testing.expect_value(t, why, Reason.None)
			testing.expect(t, strings.contains(out, fmt.tprintf(`"resultBytes":%d}}`, len(body))))
			testing.expect(t, strings.contains(out, fmt.tprintf(`"resultDigest":"%s"`, hex_of(sha256(transmute([]u8)body)))))
		}
	}
}

// A sink that takes the store lock while it is being written to.
@(private = "file")
Reacquire :: struct {
	store:     string,
	out, errs: int,
	held:      int, // writes during which the lock could not be taken
}

@(private = "file")
reacquire :: proc(ctx: rawptr) {
	x := (^Reacquire)(ctx) // lifetime: the test's, for one execute call
	s: Store
	if store_open(&s, x.store, false) != .None {x.held += 1}
	store_close(&s)
}

@(private = "file")
reacquiring_sink :: proc(x: ^Reacquire) -> Sink {
	return Sink {
		ctx = x,
		write_out = proc(ctx: rawptr, _: []u8) -> bool {
			(^Reacquire)(ctx).out += 1
			reacquire(ctx)
			return true
		},
		write_err = proc(ctx: rawptr, _: []u8) -> bool {
			(^Reacquire)(ctx).errs += 1
			reacquire(ctx)
			return true
		},
	}
}

@(test)
the_lock_is_free_before_anything_is_said :: proc(t: ^testing.T) {
	buf: [posix.PATH_MAX + 1]u8
	fresh := fixture(t, &buf, "/connector-said.XXXXXXXX")
	f := new_fake()
	env := fake_env(&f, context.allocator)
	created := Reacquire{store = fresh}
	testing.expect_value(t, execute_guarded([]string{"create", "--store", fresh}, reacquiring_sink(&created), env), 0)
	testing.expect(t, created.out == 1 && created.held == 0, "create held the lock")

	lab: Lab
	lab_make(t, &lab)
	csv := "name,value\nalpha,42\n"
	testing.expect(t, write_file(lab.input, "a.csv", transmute([]u8)csv, 0o600))
	pin_digest, _ := verified_pin(route_id(1), 2)
	pin := hex_of(pin_digest)
	id := hex_of(lab.id)
	other := hex_of(Digest{})
	content := hex_of(sha256(transmute([]u8)csv))
	until_buf: [20]u8
	until := format_utc(BASE_TIME + 3600, until_buf[:])
	op := route_id(1)
	Row :: struct {
		argv:   []string,
		code:   int,
		refused: bool,
	}
	rows := []Row {
		{{"inspect", "--store", lab.store, "--store-id", id, "--operation", op}, 0, false},
		{{"inspect", "--store", lab.store, "--store-id", other, "--operation", op}, 1, true},
		{{"install", "--store", lab.store, "--store-id", id, "--operation", op, "--generation", "0", "--pin", pin, "--release", "2"}, 0, false},
		{{"install", "--store", lab.store, "--store-id", id, "--operation", op, "--generation", "0", "--pin", pin, "--release", "2"}, 3, true},
		{{"activate", "--store", lab.store, "--store-id", id, "--operation", op, "--generation", "1", "--pin", pin, "--authorize-read", "--directory", lab.input, "--file", "a.csv", "--content-digest", content, "--expires", until}, 0, false},
		{{"resolve", "--store", lab.store, "--store-id", id, "--operation", op, "--generation", "2", "--pin", pin, "--directory", lab.input, "--file", "a.csv"}, 0, false},
		{{"invoke", "--store", lab.store, "--store-id", id, "--operation", op, "--generation", "2", "--pin", pin, "--directory", lab.input, "--file", "a.csv"}, 0, false},
		{{"invoke", "--store", lab.store, "--store-id", id, "--operation", op, "--generation", "1", "--pin", pin, "--directory", lab.input, "--file", "a.csv"}, 3, true},
	}
	for row in rows {
		x := Reacquire{store = lab.store}
		code := execute_guarded(row.argv, reacquiring_sink(&x), env)
		testing.expectf(t, code == row.code, "%s: exit %d", row.argv[0], code)
		testing.expectf(t, x.out == (row.refused ? 0 : 1) && x.errs == (row.refused ? 1 : 0), "%s: %d out, %d err", row.argv[0], x.out, x.errs)
		testing.expectf(t, x.held == 0, "%s wrote while it held the lock", row.argv[0])
	}
}

// A second entrant of execute, run on its own thread. Its sink holds it inside the call,
// with SIGINT installed, until the test lets it go.
@(private = "file")
Entrant :: struct {
	argv:                  []string, // lifetime: the test's, which joins the thread
	env:                   Env,
	started, inside, go:   sync.Sema,
	code:                  int, // read after the join
}

@(private = "file")
ENTRANT_WAIT :: 30 * time.Second
@(private = "file")
ENTRANT_EXCLUDED :: 500 * time.Millisecond

@(private = "file")
entrant_run :: proc(e: ^Entrant) {
	sink := Sink {
		ctx = e, // lifetime: the test's, joined before it ends
		write_out = proc(ctx: rawptr, _: []u8) -> bool {
			e := (^Entrant)(ctx) // lifetime: the test's, joined before it ends
			sync.sema_post(&e.inside)
			return sync.sema_wait_with_timeout(&e.go, ENTRANT_WAIT)
		},
		write_err = proc(_: rawptr, _: []u8) -> bool {return true},
	}
	// Posted right before the guarded entry, so a test that waits for it knows the
	// thread runs and is about to contend.
	sync.sema_post(&e.started)
	e.code = execute_guarded(e.argv, sink, e.env)
}

// While one test holds the real dispositions, no execute of another can install SIGINT
// between its two snapshots. This test makes its own second thread, so it holds with one
// test runner thread too.
@(test)
a_real_disposition_snapshot_excludes_every_execute :: proc(t: ^testing.T) {
	lab: Lab
	lab_make(t, &lab)
	// lab.input is an empty private directory, which create takes as a new store.
	argv := []string{"create", "--store", lab.input}
	clock := new_fake()
	e := Entrant{argv = argv, env = fake_env(&clock, context.allocator), code = -1}

	sync.mutex_lock(&real_dispositions)
	before: [3]Sigaction
	asked := true
	for sig, i in ([3]c.int{SIGPIPE, SIGINT, SIGTERM}) {
		if cli_sigaction(sig, nil, &before[i]) != 0 {asked = false}
	}
	// lifetime: e, argv, clock and lab (which argv borrows) are this frame's; the thread
	// is joined below.
	worker := thread.create_and_start_with_poly_data(&e, entrant_run)
	if worker == nil {
		sync.mutex_unlock(&real_dispositions)
		testing.expect(t, false, "no thread")
		return
	}
	// Exclusion means nothing unless the entrant is running while the mutex is held.
	started := sync.sema_wait_with_timeout(&e.started, ENTRANT_WAIT)
	early := started && sync.sema_wait_with_timeout(&e.inside, ENTRANT_EXCLUDED)
	after: [3]Sigaction
	asked_again := true
	for sig, i in ([3]c.int{SIGPIPE, SIGINT, SIGTERM}) {
		if cli_sigaction(sig, nil, &after[i]) != 0 {asked_again = false}
	}
	sync.mutex_unlock(&real_dispositions)
	// Progress after release. An early entrant has consumed its event already.
	reached := early || sync.sema_wait_with_timeout(&e.inside, ENTRANT_WAIT)
	sync.sema_post(&e.go)
	thread.destroy(worker)

	testing.expect(t, started, "the entrant never started")
	testing.expect(t, asked && asked_again && !early && after == before, "an execute entered between the snapshots")
	testing.expect(t, reached, "no progress after release")
	testing.expect_value(t, e.code, 0)
}

@(test)
both_release_call_forms_free_through_the_owning_allocator :: proc(t: ^testing.T) {
	// `owning` made every buffer. `given` is what an earlier caller passes and must
	// never be asked to free anything: a free there is counted as wrong.
	owning := Sized{inner = context.allocator, limit = max(int)}
	given := Sized{inner = context.allocator, limit = max(int)}
	a := sized_allocator(&owning)
	other := sized_allocator(&given)
	owned :: proc(a: runtime.Allocator) -> []u8 {
		buf, err := make([]u8, 32, a)
		return buf if err == nil else nil
	}
	for form in 0 ..< 3 {
		buf := owned(a)
		if !testing.expect(t, buf != nil) {return}
		s := Snapshot{owner = buf, bytes = buf[:8], alloc = a}
		switch form {
		case 0:
			snapshot_release(&s)
			snapshot_release(&s)
		case 1:
			snapshot_release(&s, other)
			snapshot_release(&s, other)
		case 2:
			snapshot_release(&s, a = other)
			snapshot_release(&s, a = other)
		}
		testing.expect(t, s.owner == nil && s.bytes == nil)

		buf = owned(a)
		if !testing.expect(t, buf != nil) {return}
		p := Prepared{snap = Snapshot{owner = buf, bytes = buf[:8], alloc = a}}
		switch form {
		case 0:
			prepared_release(&p)
			prepared_release(&p)
		case 1:
			prepared_release(&p, other)
			prepared_release(&p, other)
		case 2:
			prepared_release(&p, a = other)
			prepared_release(&p, a = other)
		}
		testing.expect(t, p.snap.owner == nil)

		buf = owned(a)
		if !testing.expect(t, buf != nil) {return}
		i := Invocation{owner = buf, envelope = buf[:4], alloc = a}
		switch form {
		case 0:
			invocation_release(&i)
			invocation_release(&i)
		case 1:
			invocation_release(&i, other)
			invocation_release(&i, other)
		case 2:
			invocation_release(&i, a = other)
			invocation_release(&i, a = other)
		}
		testing.expect(t, i.owner == nil && i.envelope == nil)
		testing.expectf(t, owning.live == 0 && owning.wrong == 0, "form %d: %d live, %d wrong", form, owning.live, owning.wrong)
		testing.expect(t, given.seen == 0 && given.wrong == 0, "the passed allocator was used")
	}
}
