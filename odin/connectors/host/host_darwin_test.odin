#+build darwin
#+test
package connector_host

// Real store, real confined input, real handlers. Fixtures are synthetic and live in
// private mkdtemp children of .raven. Time and cancellation are injected. Memory is
// tracked and failing allocators are swept.

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import catalog "../catalog"

BASE_TIME :: u64(1_800_000_000)

Fake :: struct {
	now:       u64,
	clock_ok:  bool,
	cancelled: bool,
	ticks:     u64, // added to now after every read of the clock
	script:    []u64, // borrowed; when set, the answers in order, the last repeating
	read:      int,
}

fake_env :: proc(f: ^Fake, a: runtime.Allocator) -> Env {
	return Env {
		ctx = f,
		now = proc(ctx: rawptr) -> (u64, bool) {
			x := (^Fake)(ctx)
			if len(x.script) > 0 {
				v := x.script[min(x.read, len(x.script) - 1)]
				x.read += 1
				return v, x.clock_ok
			}
			v := x.now
			x.now += x.ticks
			return v, x.clock_ok
		},
		cancelled = proc(ctx: rawptr) -> bool {return (^Fake)(ctx).cancelled},
		allocator = a,
	}
}

new_fake :: proc() -> Fake {
	return Fake{now = BASE_TIME, clock_ok = true}
}

fixture :: proc(t: ^testing.T, buf: ^[posix.PATH_MAX + 1]u8, suffix: string) -> string {
	parent := posix.realpath(".raven", raw_data(buf[:]))
	if parent == nil {testing.fail_now(t, "cannot resolve .raven")}
	n := len(string(parent))
	copy(buf[n:], suffix)
	buf[n + len(suffix)] = 0
	if posix.mkdtemp(raw_data(buf[:])) == nil {testing.fail_now(t, "cannot create fixture")}
	return string(buf[:n + len(suffix)])
}

write_file :: proc(dir, name: string, data: []u8, mode: u16) -> bool {
	path := fmt.ctprintf("%s/%s", dir, name)
	fd := posix.open(path, {.CREAT, .EXCL, .WRONLY}, transmute(posix.mode_t)mode)
	if fd < 0 {return false}
	defer posix.close(fd)
	_ = posix.fchmod(fd, transmute(posix.mode_t)mode)
	return int(posix.write(fd, raw_data(data), uint(len(data)))) == len(data)
}

@(private = "file")
overwrite_file :: proc(dir, name: string, data: []u8) -> bool {
	path := fmt.ctprintf("%s/%s", dir, name)
	fd := posix.open(path, {.WRONLY, .TRUNC})
	if fd < 0 {return false}
	defer posix.close(fd)
	return int(posix.write(fd, raw_data(data), uint(len(data)))) == len(data)
}

two_page_pdf :: proc(a: runtime.Allocator) -> []u8 {
	objects := [5]string {
		"<< /Type /Catalog /Pages 2 0 R >>",
		"<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 >>",
		"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 100] >>",
		"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 100] >>",
		"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
	}
	b := strings.builder_make(a)
	defer strings.builder_destroy(&b)
	offsets: [6]int
	strings.write_string(&b, "%PDF-1.4\n")
	for k in 0 ..< 5 {
		offsets[k + 1] = strings.builder_len(b)
		fmt.sbprintf(&b, "%d 0 obj\n%s\nendobj\n", k + 1, objects[k])
	}
	xref := strings.builder_len(b)
	fmt.sbprintf(&b, "xref\n0 6\n0000000000 65535 f \n")
	for k in 1 ..= 5 {fmt.sbprintf(&b, "%010d 00000 n \n", offsets[k])}
	fmt.sbprintf(&b, "trailer\n<< /Size 6 /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF\n", xref)
	out := make([]u8, strings.builder_len(b), a)
	copy(out, strings.to_string(b))
	return out
}

Pin_Lock_Setup :: enum {Row, Memory, Damage, None}

// The other host test files retain these strings through their temporary arena.
// A failed allocation produces an empty digest, which cannot match a pin.
hex_of :: proc(d: Digest) -> string {
	buf, failed := make([]u8, 2 * DIGEST_BYTES, context.temp_allocator)
	if failed != nil || len(buf) != 2 * DIGEST_BYTES {return ""}
	return hex_encode(d, buf)
}

// Returns an exact owned copy on success. The caller deletes it with allocator.
damaged_lock :: proc(r: catalog.Registration, allocator: mem.Allocator) -> ([]u8, Pin_Lock_Setup) {
	original := PINS_LOCK
	expected, found := locked_pin(r.id, r.release)
	if !found {return nil, .Row}
	hex: [2 * DIGEST_BYTES]u8
	right := hex_encode(expected, hex[:])
	at := strings.index(original, right)
	if at < 0 || strings.last_index(original, right) != at {return nil, .Row}
	row: [512]u8
	prefix := fmt.bprintf(row[:], "pin %s %d ", r.id, r.release)
	start := strings.last_index_byte(original[:at], '\n') + 1
	if original[start:at] != prefix {return nil, .Row}

	bytes, failed := make([]u8, len(original), allocator)
	if failed != nil || len(bytes) != len(original) {
		if bytes != nil {delete(bytes, allocator)}
		return nil, .Memory
	}
	copy(bytes, original)
	bytes[at] = '1' if bytes[at] == '0' else '0'
	changed, decoded := hex_decode(string(bytes[at:at + len(right)]))
	if !decoded || changed == expected || bytes[at] == original[at] ||
	   string(bytes[:at]) != original[:at] || string(bytes[at + 1:]) != original[at + 1:] {
		delete(bytes, allocator)
		return nil, .Damage
	}
	return bytes, .None
}

// Installs p as this thread's handler observation and returns the one it replaces.
observe :: proc(p: ^Handler_Probe) -> ^Handler_Probe {
	previous := handler_probe
	handler_probe = p
	return previous
}

@(test)
pins_match_the_immutable_table :: proc(t: ^testing.T) {
	seen: [catalog.REG_COUNT]Digest
	hex: [2 * DIGEST_BYTES]u8
	for i in 0 ..< catalog.REG_COUNT {
		r, _ := catalog.registration_at(i)
		c, ok := computed_pin(r.id, r.release)
		testing.expectf(t, ok, "no pin for %s %d", r.id, r.release)
		for o in seen[:i] {testing.expectf(t, o != c, "pin collision at %s %d", r.id, r.release)}
		seen[i] = c
		l, lok := locked_pin(r.id, r.release)
		testing.expectf(t, lok && l == c, "pins.lock line must read: pin %s %d %s", r.id, r.release, hex_encode(c, hex[:]))
	}
	testing.expect_value(t, len(locked_vendor()), 40)
}

@(test)
one_listing_hashes_each_shared_source_once :: proc(t: ^testing.T) {
	// The first route's first release gets an expected digest with one changed hex digit.
	victim, _ := catalog.registration_at(0)
	allocator := context.allocator
	bytes, setup := damaged_lock(victim, allocator)
	if !testing.expect_value(t, setup, Pin_Lock_Setup.None) {return}
	defer delete(bytes, allocator)
	lock := string(bytes)
	testing.expect(t, lock != PINS_LOCK)

	cache: Pin_Cache
	bad: Pin_Cache
	for i in 0 ..< catalog.REG_COUNT {
		r, _ := catalog.registration_at(i)
		// The uncached public path is the oracle.
		computed, ok := computed_pin(r.id, r.release)
		testing.expect(t, ok)
		_, why := verified_pin(r.id, r.release)
		pin, verified := listed_pin(r, PINS_LOCK, &cache)
		testing.expectf(t, pin == computed && verified == (why == .None), "row %d differs", i)
		pin, verified = listed_pin(r, lock, &bad)
		testing.expectf(t, pin == computed, "row %d: the expected digest changed the computed pin", i)
		testing.expectf(t, verified == (why == .None && i != 0), "row %d: verified %v", i, verified)
	}
	testing.expect_value(t, cache.adapter_hashes, 2)
	testing.expect_value(t, cache.impl_hashes, 2)
	testing.expect_value(t, bad.adapter_hashes, cache.adapter_hashes)
	testing.expect_value(t, bad.impl_hashes, cache.impl_hashes)
}

// Each row of the lock in turn, so the document and the PDF rows are both covered:
// one changed hex digit refuses that registration and no other.
@(test)
a_damaged_row_refuses_its_registration_only :: proc(t: ^testing.T) {
	for victim in 0 ..< catalog.REG_COUNT {
		v, _ := catalog.registration_at(victim)
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		track.bad_free_callback = mem.tracking_allocator_bad_free_callback_add_to_array
		defer mem.tracking_allocator_destroy(&track)
		expected, found := locked_pin(v.id, v.release)
		if !testing.expect(t, found) {continue}
		for limit in 0 ..= 1 {
			fail := Failing{inner = mem.tracking_allocator(&track), limit = limit}
			allocator := mem.Allocator{procedure = failing_proc, data = &fail}
			bytes, setup := damaged_lock(v, allocator)
			if bytes != nil {delete(bytes, allocator)}
			testing.expect_value(t, fail.seen, 1)
			testing.expect_value(t, setup, .Memory if limit == 0 else Pin_Lock_Setup.None)
			testing.expect_value(t, len(bytes), 0 if limit == 0 else len(PINS_LOCK))
			testing.expect_value(t, len(track.allocation_map), 0)
			testing.expect_value(t, len(track.bad_free_array), 0)
			unchanged, present := locked_pin(v.id, v.release)
			testing.expect(t, present && unchanged == expected)
		}
		allocator := mem.tracking_allocator(&track)
		bytes, setup := damaged_lock(v, allocator)
		if !testing.expect_value(t, setup, Pin_Lock_Setup.None) {continue}
		lock := string(bytes)
		testing.expectf(t, lock != PINS_LOCK, "row %d was not damaged", victim)
		cache: Pin_Cache
		for i in 0 ..< catalog.REG_COUNT {
			r, _ := catalog.registration_at(i)
			_, why := verified_pin(r.id, r.release)
			_, verified := listed_pin(r, lock, &cache)
			testing.expectf(t, verified == (why == .None && i != victim), "row %d damaged: row %d verified %v", victim, i, verified)
		}
		delete(bytes, allocator)
		testing.expect_value(t, len(track.allocation_map), 0)
		testing.expect_value(t, len(track.bad_free_array), 0)
	}
}

@(test)
registrations_are_closed :: proc(t: ^testing.T) {
	testing.expect_value(t, catalog.REG_COUNT, 6)
	for id in ([]string{catalog.ID_DETECT, catalog.ID_CONVERT, catalog.ID_PDF_INFO}) {
		_, ok := route_of_id(id)
		testing.expect(t, ok)
	}
	_, ok := route_of_id("noko.document.Detect")
	testing.expect(t, !ok)
	_, ok = route_of_id("noko.gmail.send")
	testing.expect(t, !ok)
	// The two releases pin differently for every route.
	for id in ([]string{catalog.ID_DETECT, catalog.ID_CONVERT, catalog.ID_PDF_INFO}) {
		a, _ := computed_pin(id, 1)
		b, _ := computed_pin(id, 2)
		testing.expect(t, a != b)
		_, c2 := computed_pin(id, 3)
		testing.expect(t, !c2)
	}
}

@(private = "file")
PUBLICATIONS :: 16

// One worker's store and counter. The test owns everything pointed to and joins
// every worker before it returns.
@(private = "file")
Publisher :: struct {
	store:        ^Store,
	ready, start: ^sync.Sema,
	published:    ^int, // written by one worker, read after its join
}

@(private = "file")
publisher :: proc(job: Publisher) {
	sync.sema_post(job.ready)
	sync.sema_wait(job.start)
	for _ in 0 ..< PUBLICATIONS {
		if p, why := publish(job.store, job.store.img, false); p == .Done && why == .None {
			job.published^ += 1
		}
	}
}

// Two stores have their own locks and share only the stage numbering. Run it
// under the thread sanitizer to see an unsynchronised counter.
@(private = "file")
stores_publish_side_by_side :: proc(t: ^testing.T) {
	stores: [2]Store
	defer for &s in stores {store_close(&s)}
	for &s in stores {
		buf: [posix.PATH_MAX + 1]u8
		dir := fixture(t, &buf, "/connector-pair.XXXXXXXX")
		_, why := op_create(dir)
		testing.expect_value(t, why, Reason.None)
		if !testing.expect_value(t, store_open(&s, dir, false), Reason.None) {return}
	}
	ready, start: sync.Sema
	published: [2]int
	workers: [2]^thread.Thread
	before := sync.atomic_load(&staging_seq)
	started := 0
	for i in 0 ..< len(workers) {
		// lifetime: the stores, semaphores and counters are this frame's; both
		// workers are joined below.
		worker := thread.create_and_start_with_poly_data(Publisher{&stores[i], &ready, &start, &published[i]}, publisher)
		if !testing.expect(t, worker != nil, "no thread") {break}
		workers[i] = worker
		started += 1
	}
	for _ in 0 ..< started {sync.sema_wait(&ready)}
	sync.sema_post(&start, started)
	for worker in workers[:started] {thread.destroy(worker)}
	testing.expect_value(t, published, [2]int{PUBLICATIONS, PUBLICATIONS})
	testing.expect(t, sync.atomic_load(&staging_seq) - before >= 2 * PUBLICATIONS, "a stage number was taken twice")
	for &s in stores {
		path_buf: [MAX_PATH_BYTES + 1]u8
		path := string(path_buf[:copy(path_buf[:], store_path(&s))])
		store_close(&s)
		testing.expect_value(t, store_open(&s, path, false), Reason.None)
	}
}

@(test)
store_create_reopen_contention_and_unsafe_heads :: proc(t: ^testing.T) {
	stores_publish_side_by_side(t)
	buf: [posix.PATH_MAX + 1]u8
	dir := fixture(t, &buf, "/connector-store.XXXXXXXX")
	s: Store
	testing.expect_value(t, store_open(&s, dir, false), Reason.Missing) // never bootstraps
	id, why := op_create(dir)
	testing.expect_value(t, why, Reason.None)
	_, why = op_create(dir)
	testing.expect_value(t, why, Reason.Exists)
	testing.expect_value(t, store_open(&s, dir, false), Reason.None)
	testing.expect_value(t, s.id, id)
	testing.expect_value(t, s.mode, Mode.Ready)
	// A contender gets busy while the lock is held.
	s2: Store
	testing.expect_value(t, store_open(&s2, dir, false), Reason.Busy)
	store_close(&s)
	testing.expect_value(t, store_open(&s2, dir, false), Reason.None)
	store_close(&s2)
	// Corrupt, truncated and unsafe heads are never repaired.
	head := fmt.ctprintf("%s/%s", dir, STORE_FILE)
	raw: [IMAGE_BYTES]u8
	fd := posix.open(head, {.RDWR})
	testing.expect(t, fd >= 0)
	testing.expect_value(t, int(posix.read(fd, raw_data(raw[:]), uint(len(raw)))), IMAGE_BYTES)
	posix.close(fd)
	for variant in 0 ..< 4 {
		_ = posix.unlink(head)
		bad := raw
		n := IMAGE_BYTES
		mode := u16(0o600)
		switch variant {
		case 0: bad[100] ~= 1
		case 1: n = IMAGE_BYTES - 1
		case 2: mode = 0o644
		case 3: n = 0
		}
		testing.expect(t, write_file(dir, STORE_FILE, bad[:n], mode))
		_ = posix.chmod(head, transmute(posix.mode_t)mode)
		want := Reason.Corrupt if variant != 2 else Reason.Unsafe
		testing.expect_value(t, store_open(&s, dir, false), want)
	}
	_ = posix.unlink(head)
	testing.expect_value(t, store_open(&s, dir, false), Reason.Missing)
	// A copy of a valid head in another directory is a different store incarnation.
	other := fixture(t, &buf, "/connector-copy.XXXXXXXX")
	testing.expect(t, write_file(other, STORE_FILE, raw[:], 0o600))
	testing.expect_value(t, store_open(&s, other, false), Reason.Wrong_Store)
	// Relative, linked and dotted spellings are refused before any open.
	for bad in ([]string{"relative", "/a/../b", "/a//b", "/a/", ""}) {
		testing.expectf(t, store_open(&s, bad, false) == .Invalid_Request, "%q", bad)
	}
}

// lifetime: store and input point into the buffers of this value. Never copy or return it.
Lab :: struct {
	store, input: string,
	store_buf, input_buf: [posix.PATH_MAX + 1]u8,
	id:   Digest,
}

lab_make :: proc(t: ^testing.T, l: ^Lab) {
	l.store = fixture(t, &l.store_buf, "/connector-store.XXXXXXXX")
	l.input = fixture(t, &l.input_buf, "/connector-input.XXXXXXXX")
	id, why := op_create(l.store)
	testing.expect_value(t, why, Reason.None)
	l.id = id
}

change :: proc(t: ^testing.T, l: ^Lab, kind: Change, route: int, args: Args, env: Env) -> (Slot, Reason) {
	s: Store
	if why := store_open(&s, l.store, false); why != .None {return {}, why}
	defer store_close(&s)
	a := args
	a.store_id = l.id
	return op_change(&s, kind, route, a, env)
}

inspect :: proc(t: ^testing.T, l: ^Lab, route: int, env: Env) -> Inspection {
	s: Store
	testing.expect_value(t, store_open(&s, l.store, false), Reason.None)
	defer store_close(&s)
	ins, why := op_inspect(&s, route, l.id, env)
	testing.expect_value(t, why, Reason.None)
	return ins
}

invoke_in :: proc(l: ^Lab, route: int, args: Args, env: Env) -> (string, Reason) {
	s: Store
	if why := store_open(&s, l.store, false); why != .None {return "", why}
	defer store_close(&s)
	a := args
	a.store_id = l.id
	inv, why := op_invoke(&s, route, a, env)
	defer invocation_release(&inv)
	if why != .None {return "", why}
	return strings.clone(string(inv.envelope), context.temp_allocator), .None
}

resolve_in :: proc(l: ^Lab, route: int, args: Args, env: Env) -> Reason {
	s: Store
	if why := store_open(&s, l.store, false); why != .None {return why}
	defer store_close(&s)
	a := args
	a.store_id = l.id
	_, why := op_resolve(&s, route, a, env)
	return why
}

// Install, activate and return the generation and pin after activation.
bring_up :: proc(t: ^testing.T, l: ^Lab, route: int, release: u32, file: string, content: []u8, expires: u64, env: Env) -> Args {
	pin, pw := verified_pin(route_id(route), release)
	testing.expect_value(t, pw, Reason.None)
	slot, why := change(t, l, .Install, route, Args{pin = pin, release = release, generation = 0}, env)
	testing.expect_value(t, why, Reason.None)
	testing.expect_value(t, slot.state, Slot_State.Inactive)
	slot, why = change(t, l, .Activate, route, Args{generation = slot.generation, pin = pin, dir = l.input, leaf = file, content = sha256(content), expires = expires}, env)
	testing.expect_value(t, why, Reason.None)
	testing.expect_value(t, slot.state, Slot_State.Active)
	return Args{generation = slot.generation, pin = pin, dir = l.input, leaf = file}
}

@(test)
every_route_and_release_end_to_end :: proc(t: ^testing.T) {
	csv := "name,value\nalpha,42\n"
	pdf := two_page_pdf(context.allocator)
	defer delete(pdf)
	for release in u32(1) ..= 2 {
		for route in 0 ..< ROUTES {
			lab: Lab
			lab_make(t, &lab)
			f := new_fake()
			env := fake_env(&f, context.allocator)
			file := "doc.csv" if route != 2 else "doc.pdf"
			content := pdf
			if route != 2 {content = transmute([]u8)csv}
			testing.expect(t, write_file(lab.input, file, content, 0o600))
			a := bring_up(t, &lab, route, release, file, content, BASE_TIME + 3600, env)
			ins := inspect(t, &lab, route, env)
			testing.expect(t, ins.live && ins.verified)
			testing.expect_value(t, ins.slot.release, release)
			testing.expect_value(t, resolve_in(&lab, route, a, env), Reason.None)
			// Two observations, interleaved: each counts only the dispatches made while
			// it is installed, one per invocation.
			tag := catalog.Handler(route + 1)
			first, second: Handler_Probe
			outer := observe(&first)
			defer observe(outer)
			out, why := invoke_in(&lab, route, a, env)
			testing.expect_value(t, why, Reason.None)
			testing.expect_value(t, first.calls[tag], u32(1))
			observe(&second)
			_, why = invoke_in(&lab, route, a, env)
			testing.expect_value(t, why, Reason.None)
			testing.expect_value(t, second.calls[tag], u32(1))
			testing.expect_value(t, first.calls[tag], u32(1))
			second = {}
			testing.expect_value(t, first.calls[tag], u32(1))
			observe(&first)
			_, why = invoke_in(&lab, route, a, env)
			testing.expect_value(t, why, Reason.None)
			testing.expect_value(t, first.calls[tag], u32(2))
			testing.expect_value(t, second.calls[tag], u32(0))
			start := strings.index(out, `"result":`) + len(`"result":`)
			end := strings.index(out, `,"receipt":`)
			testing.expect(t, start > 0 && end > start)
			body := out[start:end]
			switch route {
			case 0: testing.expect_value(t, body, `{"format":"csv"}`)
			case 1: testing.expect_value(t, body, `{"format":"csv","markdown":"| name | value |\n| --- | --- |\n| alpha | 42 |"}`)
			case 2: testing.expect_value(t, body, `{"pageCount":2,"version":"1.4"}`)
			}
			// The receipt binds the independently recomputable digests.
			input_hex, result_hex, pin_hex: [2 * DIGEST_BYTES]u8
			testing.expect(t, strings.contains(out, fmt.tprintf(`"inputDigest":"%s"`, hex_encode(sha256(content), input_hex[:]))))
			testing.expect(t, strings.contains(out, fmt.tprintf(`"resultDigest":"%s"`, hex_encode(sha256(transmute([]u8)body), result_hex[:]))))
			testing.expect(t, strings.contains(out, fmt.tprintf(`"pin":"%s"`, hex_encode(a.pin, pin_hex[:]))))
			testing.expect(t, strings.contains(out, `"status":"confirmed"`))
			testing.expect(t, strings.contains(out, fmt.tprintf(`"generation":%d`, a.generation)))
			// Changed bytes are a different target until reapproved.
			changed := "name,value\nalpha,43\n"
			if route != 2 {
				testing.expect(t, overwrite_file(lab.input, file, transmute([]u8)changed))
				first = {}
				_, why = invoke_in(&lab, route, a, env)
				testing.expect_value(t, why, Reason.Target_Changed)
				testing.expect_value(t, first.calls[tag], u32(0))
			}
		}
	}
}

@(test)
revoke_upgrade_remove_and_reinstall :: proc(t: ^testing.T) {
	lab: Lab
	lab_make(t, &lab)
	f := new_fake()
	env := fake_env(&f, context.allocator)
	csv := "name,value\nalpha,42\n"
	content := transmute([]u8)csv
	testing.expect(t, write_file(lab.input, "a.csv", content, 0o600))
	route := 0
	a := bring_up(t, &lab, route, 1, "a.csv", content, BASE_TIME + 3600, env)
	_, why := invoke_in(&lab, route, a, env)
	testing.expect_value(t, why, Reason.None)
	// Revoke clears authority at once. The old approval cannot be replayed.
	slot, rw := change(t, &lab, .Revoke, route, Args{generation = a.generation, pin = a.pin}, env)
	testing.expect_value(t, rw, Reason.None)
	testing.expect_value(t, slot.state, Slot_State.Revoked)
	_, why = invoke_in(&lab, route, a, env)
	testing.expect_value(t, why, Reason.Not_Active)
	// A second revoke at the old generation is stale and nothing changes.
	_, rw = change(t, &lab, .Revoke, route, Args{generation = a.generation, pin = a.pin}, env)
	testing.expect_value(t, rw, Reason.Stale)
	// Upgrade to release 2, inactive and without a grant.
	pin2, _ := verified_pin(route_id(route), 2)
	slot, rw = change(t, &lab, .Upgrade, route, Args{generation = slot.generation, pin = a.pin, release = 2, new_pin = pin2}, env)
	testing.expect_value(t, rw, Reason.None)
	testing.expect_value(t, slot.release, u32(2))
	testing.expect_value(t, slot.state, Slot_State.Inactive)
	testing.expect_value(t, slot.grant, Grant{})
	// Downgrade and a wrong pin fail.
	_, rw = change(t, &lab, .Upgrade, route, Args{generation = slot.generation, pin = pin2, release = 1, new_pin = a.pin}, env)
	testing.expect_value(t, rw, Reason.Downgrade)
	_, rw = change(t, &lab, .Upgrade, route, Args{generation = slot.generation, pin = a.pin, release = 2, new_pin = pin2}, env)
	testing.expect_value(t, rw, Reason.Substituted)
	// Fresh activation at the new generation works, the pre-upgrade approval still does not.
	slot, rw = change(t, &lab, .Activate, route, Args{generation = slot.generation, pin = pin2, dir = lab.input, leaf = "a.csv", content = sha256(content), expires = BASE_TIME + 60}, env)
	testing.expect_value(t, rw, Reason.None)
	_, why = invoke_in(&lab, route, a, env)
	testing.expect_value(t, why, Reason.Stale)
	fresh := Args{generation = slot.generation, pin = pin2, dir = lab.input, leaf = "a.csv"}
	_, why = invoke_in(&lab, route, fresh, env)
	testing.expect_value(t, why, Reason.None)
	// Equal expiry is expired, one second earlier is not.
	f.now = BASE_TIME + 59
	_, why = invoke_in(&lab, route, fresh, env)
	testing.expect_value(t, why, Reason.None)
	f.now = BASE_TIME + 60
	_, why = invoke_in(&lab, route, fresh, env)
	testing.expect_value(t, why, Reason.Expired)
	ins := inspect(t, &lab, route, env)
	testing.expect(t, !ins.live)
	// Observed clock rollback is refused.
	f.now = BASE_TIME - 1
	_, rw = change(t, &lab, .Revoke, route, Args{generation = slot.generation, pin = pin2}, env)
	testing.expect_value(t, rw, Reason.Clock)
	f.now = BASE_TIME + 61
	// Remove keeps a tombstone. Reinstall of release 1 is below the floor.
	slot, rw = change(t, &lab, .Revoke, route, Args{generation = slot.generation, pin = pin2}, env)
	testing.expect_value(t, rw, Reason.None)
	slot, rw = change(t, &lab, .Remove, route, Args{generation = slot.generation, pin = pin2}, env)
	testing.expect_value(t, rw, Reason.None)
	testing.expect_value(t, slot.state, Slot_State.Absent)
	_, rw = change(t, &lab, .Install, route, Args{pin = a.pin, release = 1, generation = slot.generation}, env)
	testing.expect_value(t, rw, Reason.Downgrade)
	slot, rw = change(t, &lab, .Install, route, Args{pin = pin2, release = 2, generation = slot.generation}, env)
	testing.expect_value(t, rw, Reason.None)
	testing.expect(t, slot.generation > fresh.generation)
	_, why = invoke_in(&lab, route, fresh, env)
	testing.expect_value(t, why, Reason.Not_Active)
}

@(test)
refusals_run_zero_handlers :: proc(t: ^testing.T) {
	lab: Lab
	lab_make(t, &lab)
	f := new_fake()
	env := fake_env(&f, context.allocator)
	csv := "name,value\nalpha,42\n"
	content := transmute([]u8)csv
	testing.expect(t, write_file(lab.input, "a.csv", content, 0o600))
	route := 1
	a := bring_up(t, &lab, route, 2, "a.csv", content, BASE_TIME + 3600, env)
	zero :: proc(t: ^testing.T, what: string, why, want: Reason) {
		testing.expectf(t, why == want, "%s: %v want %v", what, why, want)
		testing.expectf(t, handler_probe != nil && handler_probe.calls[.Anydoc_Convert] == 0, "%s dispatched", what)
	}
	probe, control: Handler_Probe
	outer := observe(&probe)
	defer observe(outer)
	// The route does dispatch, so a zero below is a refusal and not a lost count.
	observe(&control)
	_, admitted := invoke_in(&lab, route, a, env)
	testing.expect_value(t, admitted, Reason.None)
	testing.expect_value(t, control.calls[.Anydoc_Convert], u32(1))
	testing.expect_value(t, probe.calls[.Anydoc_Convert], u32(0))
	control = {}
	observe(&probe)
	bad := a
	bad.pin[0] ~= 1
	_, why := invoke_in(&lab, route, bad, env)
	zero(t, "pin", why, .Substituted)
	bad = a
	bad.generation += 1
	_, why = invoke_in(&lab, route, bad, env)
	zero(t, "generation", why, .Stale)
	// Swapped operation: the other slots are not active.
	_, why = invoke_in(&lab, 0, a, env)
	zero(t, "swapped operation", why, .Not_Active)
	// Wrong store identity with the identical target.
	other: Lab
	lab_make(t, &other)
	s: Store
	testing.expect_value(t, store_open(&s, lab.store, false), Reason.None)
	wrong := a
	wrong.store_id = other.id
	_, why = op_invoke(&s, route, wrong, env)
	zero(t, "wrong store", why, .Wrong_Store)
	store_close(&s)
	// Widened limits.
	wide := a
	wide.max_input = catalog.RELEASE_2_INPUT_BYTES + 1
	_, why = invoke_in(&lab, route, wide, env)
	zero(t, "widened input cap", why, .Limit)
	wide = a
	wide.max_output = catalog.MARKDOWN_OUTPUT_BYTES + 1
	_, why = invoke_in(&lab, route, wide, env)
	zero(t, "widened output cap", why, .Limit)
	// Cancellation before entry.
	f.cancelled = true
	_, why = invoke_in(&lab, route, a, env)
	zero(t, "cancel", why, .Cancelled)
	f.cancelled = false
	// Unavailable clock.
	f.clock_ok = false
	_, why = invoke_in(&lab, route, a, env)
	zero(t, "clock", why, .Clock)
	f.clock_ok = true
	// A leaf swapped for a link, a hard link and a loose mode.
	_ = posix.rename(fmt.ctprintf("%s/a.csv", lab.input), fmt.ctprintf("%s/moved.csv", lab.input))
	testing.expect_value(t, int(posix.symlink("moved.csv", fmt.ctprintf("%s/a.csv", lab.input))), 0)
	_, why = invoke_in(&lab, route, a, env)
	zero(t, "link", why, .Unsafe)
	_ = posix.unlink(fmt.ctprintf("%s/a.csv", lab.input))
	_ = posix.rename(fmt.ctprintf("%s/moved.csv", lab.input), fmt.ctprintf("%s/a.csv", lab.input))
	// The renames moved the change time, so the old grant names another target.
	probe = {}
	_, why = invoke_in(&lab, route, a, env)
	zero(t, "renamed", why, .Target_Changed)
	// Grant the restored file again and show that it is admitted.
	rebind :: proc(t: ^testing.T, l: ^Lab, route: int, old: Args, content: []u8, env: Env) -> Args {
		slot, why := change(t, l, .Revoke, route, Args{generation = old.generation, pin = old.pin}, env)
		testing.expect_value(t, why, Reason.None)
		slot, why = change(t, l, .Activate, route, Args{generation = slot.generation, pin = old.pin, dir = old.dir, leaf = old.leaf, content = sha256(content), expires = BASE_TIME + 3600}, env)
		testing.expect_value(t, why, Reason.None)
		next := Args{generation = slot.generation, pin = old.pin, dir = old.dir, leaf = old.leaf}
		handler_probe^ = {}
		_, why = invoke_in(l, route, next, env)
		testing.expect_value(t, why, Reason.None)
		testing.expect_value(t, handler_probe.calls[.Anydoc_Convert], u32(1))
		handler_probe^ = {}
		return next
	}
	a = rebind(t, &lab, route, a, content, env)
	testing.expect_value(t, int(posix.link(fmt.ctprintf("%s/a.csv", lab.input), fmt.ctprintf("%s/hard.csv", lab.input))), 0)
	_, why = invoke_in(&lab, route, a, env)
	zero(t, "hard link", why, .Unsafe)
	_ = posix.unlink(fmt.ctprintf("%s/hard.csv", lab.input))
	_ = posix.chmod(fmt.ctprintf("%s/a.csv", lab.input), transmute(posix.mode_t)u16(0o644))
	_, why = invoke_in(&lab, route, a, env)
	zero(t, "loose mode", why, .Unsafe)
	_ = posix.chmod(fmt.ctprintf("%s/a.csv", lab.input), transmute(posix.mode_t)u16(0o600))
	// A replaced file with the same bytes is a different target. Bind the current
	// file first, so only the replacement can explain the refusal.
	a = rebind(t, &lab, route, a, content, env)
	testing.expect(t, write_file(lab.input, "copy.csv", content, 0o600))
	_ = posix.rename(fmt.ctprintf("%s/copy.csv", lab.input), fmt.ctprintf("%s/a.csv", lab.input))
	_, why = invoke_in(&lab, route, a, env)
	zero(t, "replacement", why, .Target_Changed)
}

@(test)
activation_refuses_digest_expiry_and_state :: proc(t: ^testing.T) {
	lab: Lab
	lab_make(t, &lab)
	f := new_fake()
	env := fake_env(&f, context.allocator)
	csv := "name,value\nalpha,42\n"
	content := transmute([]u8)csv
	testing.expect(t, write_file(lab.input, "a.csv", content, 0o600))
	pin, _ := verified_pin(route_id(0), 1)
	slot, why := change(t, &lab, .Activate, 0, Args{generation = 0, pin = {}, dir = lab.input, leaf = "a.csv", content = sha256(content), expires = BASE_TIME + 60}, env)
	testing.expect_value(t, why, Reason.Bad_State)
	slot, why = change(t, &lab, .Install, 0, Args{pin = pin, release = 1}, env)
	testing.expect_value(t, why, Reason.None)
	gen := slot.generation
	wrong := sha256(content)
	wrong[5] ~= 1
	_, why = change(t, &lab, .Activate, 0, Args{generation = gen, pin = pin, dir = lab.input, leaf = "a.csv", content = wrong, expires = BASE_TIME + 60}, env)
	testing.expect_value(t, why, Reason.Target_Changed)
	_, why = change(t, &lab, .Activate, 0, Args{generation = gen, pin = pin, dir = lab.input, leaf = "a.csv", content = sha256(content), expires = BASE_TIME}, env)
	testing.expect_value(t, why, Reason.Expired)
	_, why = change(t, &lab, .Activate, 0, Args{generation = gen + 1, pin = pin, dir = lab.input, leaf = "a.csv", content = sha256(content), expires = BASE_TIME + 60}, env)
	testing.expect_value(t, why, Reason.Stale)
	_, why = change(t, &lab, .Activate, 0, Args{generation = gen, pin = pin, dir = lab.input, leaf = "missing.csv", content = sha256(content), expires = BASE_TIME + 60}, env)
	testing.expect_value(t, why, Reason.Missing)
	// Nothing above altered the head.
	ins := inspect(t, &lab, 0, env)
	testing.expect_value(t, ins.slot.generation, gen)
	testing.expect_value(t, ins.slot.state, Slot_State.Inactive)
	// A wrong store identity cannot change anything.
	s: Store
	testing.expect_value(t, store_open(&s, lab.store, false), Reason.None)
	_, why = op_change(&s, .Revoke, 0, Args{store_id = {}, generation = gen, pin = pin}, env)
	testing.expect_value(t, why, Reason.Wrong_Store)
	store_close(&s)
}

@(test)
store_and_input_must_be_disjoint :: proc(t: ^testing.T) {
	lab: Lab
	lab_make(t, &lab)
	f := new_fake()
	env := fake_env(&f, context.allocator)
	pin, _ := verified_pin(route_id(1), 2)
	slot, why := change(t, &lab, .Install, 1, Args{pin = pin, release = 2}, env)
	testing.expect_value(t, why, Reason.None)
	_, why = change(t, &lab, .Activate, 1, Args{generation = slot.generation, pin = pin, dir = lab.store, leaf = STORE_FILE, content = {}, expires = BASE_TIME + 60}, env)
	testing.expect_value(t, why, Reason.Unsafe)
}

@(test)
limits_have_exact_boundaries_per_release :: proc(t: ^testing.T) {
	lab: Lab
	lab_make(t, &lab)
	f := new_fake()
	env := fake_env(&f, context.allocator)
	// A text file just beyond release 1.
	size := int(catalog.RELEASE_1_INPUT_BYTES) + 1
	data := make([]u8, size)
	defer delete(data)
	for i in 0 ..< size {data[i] = 'a'}
	testing.expect(t, write_file(lab.input, "big.txt", data, 0o600))
	route := 1
	pin1, _ := verified_pin(route_id(route), 1)
	slot, why := change(t, &lab, .Install, route, Args{pin = pin1, release = 1}, env)
	testing.expect_value(t, why, Reason.None)
	// Release 1 refuses to approve it, before any handler.
	probe: Handler_Probe
	outer := observe(&probe)
	defer observe(outer)
	_, why = change(t, &lab, .Activate, route, Args{generation = slot.generation, pin = pin1, dir = lab.input, leaf = "big.txt", content = sha256(data), expires = BASE_TIME + 60}, env)
	testing.expect_value(t, why, Reason.Limit)
	testing.expect_value(t, probe.calls[.Anydoc_Convert], u32(0))
	// Cap and cap minus one are accepted, cap plus one is not.
	exact := make([]u8, int(catalog.RELEASE_1_INPUT_BYTES))
	defer delete(exact)
	for i in 0 ..< len(exact) {exact[i] = 'b'}
	testing.expect(t, write_file(lab.input, "exact.txt", exact, 0o600))
	slot, why = change(t, &lab, .Activate, route, Args{generation = slot.generation, pin = pin1, dir = lab.input, leaf = "exact.txt", content = sha256(exact), expires = BASE_TIME + 60}, env)
	testing.expect_value(t, why, Reason.None)
	a := Args{generation = slot.generation, pin = pin1, dir = lab.input, leaf = "exact.txt"}
	out, why2 := invoke_in(&lab, route, a, env)
	testing.expect_value(t, why2, Reason.None)
	testing.expect(t, strings.contains(out, `"status":"confirmed"`))
	narrow := a
	narrow.max_input = catalog.RELEASE_1_INPUT_BYTES - 1
	_, why2 = invoke_in(&lab, route, narrow, env)
	testing.expect_value(t, why2, Reason.Limit)
	// Release 2 admits the same oversize file.
	pin2, _ := verified_pin(route_id(route), 2)
	slot, why = change(t, &lab, .Revoke, route, Args{generation = slot.generation, pin = pin1}, env)
	testing.expect_value(t, why, Reason.None)
	slot, why = change(t, &lab, .Upgrade, route, Args{generation = slot.generation, pin = pin1, release = 2, new_pin = pin2}, env)
	testing.expect_value(t, why, Reason.None)
	slot, why = change(t, &lab, .Activate, route, Args{generation = slot.generation, pin = pin2, dir = lab.input, leaf = "big.txt", content = sha256(data), expires = BASE_TIME + 60}, env)
	testing.expect_value(t, why, Reason.None)
	out, why2 = invoke_in(&lab, route, Args{generation = slot.generation, pin = pin2, dir = lab.input, leaf = "big.txt"}, env)
	testing.expect_value(t, why2, Reason.None)
	testing.expect(t, strings.contains(out, `"release":2`))
}

@(test)
malformed_inputs_fail_without_confirmation :: proc(t: ^testing.T) {
	lab: Lab
	lab_make(t, &lab)
	f := new_fake()
	env := fake_env(&f, context.allocator)
	bad_pdf := "%PDF-1.4\nnot a pdf\n"
	content := transmute([]u8)bad_pdf
	testing.expect(t, write_file(lab.input, "bad.pdf", content, 0o600))
	a := bring_up(t, &lab, 2, 2, "bad.pdf", content, BASE_TIME + 60, env)
	probe: Handler_Probe
	outer := observe(&probe)
	defer observe(outer)
	_, why := invoke_in(&lab, 2, a, env)
	testing.expect_value(t, why, Reason.Handler)
	testing.expect_value(t, probe.calls[.Pdf_Info], u32(1))
	// A file whose suffix is outside the host's textual formats is refused by the handler.
	lab2: Lab
	lab_make(t, &lab2)
	epub := "PK\x03\x04 pretend archive"
	econtent := transmute([]u8)epub
	testing.expect(t, write_file(lab2.input, "book.epub", econtent, 0o600))
	a2 := bring_up(t, &lab2, 0, 2, "book.epub", econtent, BASE_TIME + 60, env)
	_, why = invoke_in(&lab2, 0, a2, env)
	testing.expect_value(t, why, Reason.Handler)
	// PDF is detected but never converted by this host.
	lab3: Lab
	lab3_pdf := two_page_pdf(context.allocator)
	defer delete(lab3_pdf)
	lab_make(t, &lab3)
	testing.expect(t, write_file(lab3.input, "x.pdf", lab3_pdf, 0o600))
	a3 := bring_up(t, &lab3, 1, 2, "x.pdf", lab3_pdf, BASE_TIME + 60, env)
	_, why = invoke_in(&lab3, 1, a3, env)
	testing.expect_value(t, why, Reason.Handler)
}

// A grant issued at 100, a watermark of 150 and an expiry at 200, all after
// BASE_TIME. No read of one operation may go back, below the watermark or below
// the read before it.
@(test)
a_clock_that_goes_back_is_refused_at_every_read :: proc(t: ^testing.T) {
	lab: Lab
	lab_make(t, &lab)
	f := new_fake()
	env := fake_env(&f, context.allocator)
	csv := "name,value\nalpha,42\n"
	content := transmute([]u8)csv
	testing.expect(t, write_file(lab.input, "a.csv", content, 0o600))
	route := 1
	f.now = BASE_TIME + 100
	a := bring_up(t, &lab, route, 2, "a.csv", content, BASE_TIME + 200, env)
	f.now = BASE_TIME + 150
	pin0, _ := verified_pin(route_id(0), 1)
	_, installed := change(t, &lab, .Install, 0, Args{pin = pin0, release = 1}, env)
	testing.expect_value(t, installed, Reason.None)

	Row :: struct {
		name:  string,
		reads: []u64,
		want:  Reason,
		calls: u32,
	}
	observed: [3]Handler_Probe
	outer := observe(nil)
	defer observe(outer)
	rows := []Row {
		{"below the watermark after the first read", {BASE_TIME + 160, BASE_TIME + 140}, .Clock, 0},
		{"back but above the watermark", {BASE_TIME + 170, BASE_TIME + 160}, .Clock, 0},
		{"equal samples", {BASE_TIME + 160}, .None, 1},
	}
	for row, i in rows {
		f.script, f.read = row.reads, 0
		testing.expectf(t, resolve_in(&lab, route, a, env) == row.want, "resolve: %s", row.name)
		f.read = 0
		s: Store
		testing.expect_value(t, store_open(&s, lab.store, false), Reason.None)
		args := a
		args.store_id = lab.id
		observe(&observed[i])
		inv, why := op_invoke(&s, route, args, env)
		testing.expectf(t, why == row.want, "invoke: %s: %v", row.name, why)
		testing.expectf(t, inv.outcome.calls == row.calls && observed[i].calls[.Anydoc_Convert] == row.calls, "calls: %s", row.name)
		testing.expectf(t, (inv.envelope != nil) == (row.want == .None) && inv.outcome.confirmed == (row.want == .None), "envelope: %s", row.name)
		invocation_release(&inv)
		store_close(&s)
	}
	observe(nil)
	// Later observations changed none of the earlier ones.
	for row, i in rows {testing.expectf(t, observed[i].calls[.Anydoc_Convert] == row.calls, "kept: %s", row.name)}
	// The clock goes back only after the handler ran: nothing is confirmed.
	{
		f.script, f.read = {BASE_TIME + 160, BASE_TIME + 160, BASE_TIME + 160, BASE_TIME + 155}, 0
		s: Store
		testing.expect_value(t, store_open(&s, lab.store, false), Reason.None)
		args := a
		args.store_id = lab.id
		inv, why := op_invoke(&s, route, args, env)
		testing.expect_value(t, why, Reason.Clock)
		testing.expect(t, inv.outcome.calls == 1 && !inv.outcome.confirmed && inv.envelope == nil)
		invocation_release(&inv)
		store_close(&s)
	}
	for row in ([]struct {
		now:  u64,
		want: Reason,
	}{{BASE_TIME + 140, .Clock}, {BASE_TIME + 150, .None}}) {
		f.script, f.read, f.now = nil, 0, row.now
		s: Store
		testing.expect_value(t, store_open(&s, lab.store, false), Reason.None)
		ins, why := op_inspect(&s, route, lab.id, env)
		testing.expect_value(t, why, row.want)
		testing.expect_value(t, ins.live, row.want == .None)
		store_close(&s)
	}
}

// Fails the n-th allocation and everything after it.
Failing :: struct {
	inner: runtime.Allocator,
	seen:  int,
	limit: int,
}

failing_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	f := (^Failing)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		f.seen += 1
		if f.seen > f.limit {return nil, .Out_Of_Memory}
	}
	return f.inner.procedure(f.inner.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
allocation_failures_leak_nothing_and_never_confirm :: proc(t: ^testing.T) {
	lab: Lab
	lab_make(t, &lab)
	f := new_fake()
	setup := fake_env(&f, context.allocator)
	csv := "name,value\nalpha,42\n"
	content := transmute([]u8)csv
	testing.expect(t, write_file(lab.input, "a.csv", content, 0o600))
	a := bring_up(t, &lab, 1, 2, "a.csv", content, BASE_TIME + 3600, setup)
	for limit in 0 ..< 12 {
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		fail := Failing{inner = mem.tracking_allocator(&track), limit = limit}
		env := fake_env(&f, runtime.Allocator{procedure = failing_proc, data = &fail})
		s: Store
		testing.expect_value(t, store_open(&s, lab.store, false), Reason.None)
		args := a
		args.store_id = lab.id
		inv, why := op_invoke(&s, 1, args, env)
		if why != .None {
			testing.expectf(t, inv.envelope == nil && !inv.outcome.confirmed, "limit %d: failure carried an envelope", limit)
		} else {
			testing.expectf(t, inv.outcome.confirmed && inv.envelope != nil, "limit %d", limit)
		}
		invocation_release(&inv)
		store_close(&s)
		testing.expectf(t, len(track.allocation_map) == 0, "limit %d leaked %d", limit, len(track.allocation_map))
		mem.tracking_allocator_destroy(&track)
	}
}
