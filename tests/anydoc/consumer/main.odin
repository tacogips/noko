// Clean consumer and offline fixture driver for the local Anydoc connector. It imports
// only the public API of odin/anydoc and odin/anydoc/local, reads synthetic files from a
// private directory prepared by tests/anydoc/check.py, and compares exact bytes against
// hand-written goldens. Usage: consumer <private dir> <public-mode dir> <tests/anydoc>.
// Built with -define:ANYDOC_HOOKS=true it also injects filesystem races.
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import anydoc "../../../odin/anydoc"
import local "../../../odin/anydoc/local"

failures: int

check :: proc(ok: bool, format: string, args: ..any) {
	if ok {return}
	failures += 1
	fmt.eprintf("FAIL: ")
	fmt.eprintf(format, ..args)
	fmt.eprintln()
}

read_file :: proc(path: string, a := context.allocator) -> ([]u8, bool) {
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	fd := posix.open(cpath, {})
	if fd < 0 {return nil, false}
	defer posix.close(fd)
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK {return nil, false}
	buf := make([]u8, int(st.st_size), a)
	done := 0
	for done < len(buf) {
		want := uint(len(buf)) - uint(done)
		n := posix.read(fd, raw_data(buf[done:]), want)
		if n <= 0 {
			delete(buf, a)
			return nil, false
		}
		done += int(n)
	}
	return buf, true
}

file_size :: proc(dir, name: string) -> u64 {
	st: posix.stat_t
	path := strings.clone_to_cstring(fmt.tprintf("%s/%s", dir, name), context.temp_allocator)
	if posix.stat(path, &st) != .OK {return 0}
	return u64(st.st_size)
}

open_dir :: proc(path: string) -> i32 {
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	return i32(posix.open(cpath, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
}

count_fds :: proc() -> int {
	n := 0
	for fd in 0 ..< 256 {
		if posix.fcntl(posix.FD(fd), .GETFD) != -1 {n += 1}
	}
	return n
}

Case :: struct {
	name, format, failure, golden: string,
}

parse_cases :: proc(text: string) -> [dynamic]Case {
	cases: [dynamic]Case
	rest := text
	for line in strings.split_lines_iterator(&rest) {
		t := strings.trim_space(line)
		if len(t) == 0 || t[0] == '#' {continue}
		f := strings.fields(t, context.temp_allocator)
		if len(f) != 4 {
			check(false, "bad cases line %q", t)
			continue
		}
		append(&cases, Case{f[0], f[1], f[2], f[3]})
	}
	return cases
}

base_limits :: proc() -> anydoc.Limits {
	l := anydoc.DEFAULT_LIMITS
	l.documents = 50
	return l
}

run_batch :: proc(
	dirfd: i32,
	op: anydoc.Operation,
	policy: anydoc.Policy,
	names: []string,
	limits: anydoc.Limits,
	probe: ^local.Probe = nil,
	allocator := context.allocator,
) -> (
	anydoc.Batch,
	anydoc.Reject,
) {
	req := anydoc.Request {
		operation = op,
		policy    = policy,
		limits    = limits,
		names     = names,
	}
	grant := local.Grant {
		dir  = dirfd,
		read = true,
	}
	return local.run(&req, &grant, probe, allocator)
}

// A slot the run never reached is exactly the zero value.
untouched :: proc(it: anydoc.Item) -> bool {
	return it.format == .Unknown && it.failure == .None && it.input_bytes == 0 && it.markdown == nil && !it.truncated
}

Cancel_At :: struct {
	polls, at: int,
}

cancel_at :: proc(ctx: rawptr) -> bool {
	c := (^Cancel_At)(ctx)
	c.polls += 1
	return c.polls > c.at
}

// Largest prefix of `full` that is at most `cap` bytes and ends on a scalar boundary.
boundary_prefix :: proc(full: []u8, cap: int) -> []u8 {
	end := min(cap, len(full))
	for end > 0 && end < len(full) && full[end] & 0xC0 == 0x80 {end -= 1}
	return full[:end]
}

Env :: struct {
	dir, pub, tests: string,
	dirfd:           i32,
}

golden :: proc(env: Env, name: string) -> []u8 {
	data, ok := read_file(fmt.tprintf("%s/golden/%s", env.tests, name), context.temp_allocator)
	check(ok, "missing golden %s", name)
	return data
}

// ---- scenario A: every case in order ---------------------------------------------------

scenario_all :: proc(env: Env, cases: []Case) {
	names := make([]string, len(cases), context.temp_allocator)
	for c, i in cases {names[i] = c.name}
	b, rej := run_batch(env.dirfd, .Convert, .Continue, names, base_limits())
	defer anydoc.batch_release(&b)
	check(rej == .None, "all: rejected %v", rej)
	check(b.completed == len(cases) && b.reason == .Complete, "all: completed %d reason %v", b.completed, b.reason)
	check(b.succeeded + b.failed == b.completed, "all: counts %d + %d != %d", b.succeeded, b.failed, b.completed)
	for c, i in cases {
		if i >= b.completed {break}
		it := b.items[i]
		check(fmt.tprint(it.format) == c.format, "%s: format %v want %s", c.name, it.format, c.format)
		check(fmt.tprint(it.failure) == c.failure, "%s: failure %v want %s", c.name, it.failure, c.failure)
		if c.golden == "-" {
			check(len(it.markdown) == 0 && !it.truncated, "%s: failure carries output", c.name)
		} else {
			want := golden(env, c.golden)
			check(string(it.markdown) == string(want), "%s: markdown %q want %q", c.name, string(it.markdown), string(want))
			check(!it.truncated, "%s: unexpected truncation", c.name)
			check(it.input_bytes == file_size(env.dir, c.name), "%s: input bytes %d", c.name, it.input_bytes)
		}
	}
	failed := 0
	for c in cases {if c.failure != "None" {failed += 1}}
	check(b.failed == failed, "all: failed %d want %d", b.failed, failed)
}

// ---- scenario B/C/D/E: policy, detect and cancellation -----------------------------------

scenario_order :: proc(env: Env) {
	names := []string{"basic.csv", "missing.csv", "notes.txt"}
	b, _ := run_batch(env.dirfd, .Convert, .Stop, names, base_limits())
	check(b.completed == 2 && b.reason == .Stopped, "stop: completed %d reason %v", b.completed, b.reason)
	check(b.succeeded == 1 && b.failed == 1, "stop: counts")
	check(b.items[1].failure == .Io, "stop: item 1 %v", b.items[1].failure)
	check(untouched(b.items[2]), "stop: suffix item was touched")
	check(len(anydoc.batch_results(b)) == 2, "stop: result prefix")
	anydoc.batch_release(&b)

	b, _ = run_batch(env.dirfd, .Convert, .Continue, names, base_limits())
	check(b.completed == 3 && b.reason == .Complete, "continue: completed %d", b.completed)
	check(b.items[0].failure == .None && b.items[1].failure == .Io && b.items[2].failure == .None, "continue: failures")
	check(string(b.items[2].markdown) == string(golden(env, "notes.out")), "continue: third item")
	anydoc.batch_release(&b)

	// Detect: classification without parsing, nothing converted.
	dn := []string{"basic.csv", "three.pdf", "sample.rtf", "bad.rtf", "locked.pdf", "fake.pdf", "sheet.xlsx", "noext", "notes.txt", "readme.md", "zipped.txt"}
	wf := []string{"Csv", "Pdf", "Rtf", "Rtf", "Pdf", "Pdf", "Excel", "Unknown", "Text", "Markdown", "Unknown"}
	wk := []string{"None", "None", "None", "None", "None", "None", "None", "Unsupported", "None", "None", "Unsupported"}
	b, _ = run_batch(env.dirfd, .Detect, .Continue, dn, base_limits())
	check(b.completed == len(dn), "detect: completed %d", b.completed)
	check(len(b.arena) == 0, "detect: arena allocated")
	for name, i in dn {
		if i >= b.completed {break}
		it := b.items[i]
		check(fmt.tprint(it.format) == wf[i] && fmt.tprint(it.failure) == wk[i], "detect %s: %v %v", name, it.format, it.failure)
		check(len(it.markdown) == 0, "detect %s: produced markdown", name)
		if it.failure == .None {check(it.input_bytes == file_size(env.dir, name), "detect %s: size", name)}
	}
	anydoc.batch_release(&b)

	// Cancellation: before the first item, between items, and never.
	three := []string{"basic.csv", "readme.md", "notes.txt"}
	Cancel_Case :: struct {
		at, done: int,
		reason:   anydoc.Reason,
	}
	for cc in ([?]Cancel_Case{{0, 0, .Cancelled}, {1, 1, .Cancelled}, {2, 2, .Cancelled}, {3, 3, .Complete}, {9, 3, .Complete}}) {
		state := Cancel_At {
			at = cc.at,
		}
		probe := local.Probe {
			ctx       = &state,
			cancelled = cancel_at,
		}
		b, _ = run_batch(env.dirfd, .Convert, .Continue, three, base_limits(), &probe)
		check(b.completed == cc.done && b.reason == cc.reason, "cancel at %d: completed %d reason %v", cc.at, b.completed, b.reason)
		for i in cc.done ..< len(three) {
			check(untouched(b.items[i]), "cancel at %d: item %d was touched", cc.at, i)
		}
		anydoc.batch_release(&b)
	}
}

// ---- scenario F: typed limits ------------------------------------------------------------

scenario_limits :: proc(env: Env) {
	one :: proc(e: Env, name: string, lim: anydoc.Limits) -> (anydoc.Item, bool) {
		names := []string{name}
		batch, rej := run_batch(e.dirfd, .Convert, .Stop, names, lim)
		defer anydoc.batch_release(&batch)
		if rej != .None || batch.completed != 1 {return {}, false}
		it := batch.items[0]
		it.markdown = nil // the batch is released on return; keep only the value fields
		return it, true
	}
	notes := file_size(env.dir, "notes.txt")
	l := base_limits()
	l.input_bytes = notes
	it, ok := one(env, "notes.txt", l)
	check(ok && it.failure == .None, "input cap at size: %v", it.failure)
	l.input_bytes = notes - 1
	it, ok = one(env, "notes.txt", l)
	check(ok && it.failure == .Limit, "input cap below size: %v", it.failure)

	// Aggregate input: the second file does not fit the remaining allowance.
	a, bsz := file_size(env.dir, "basic.csv"), file_size(env.dir, "readme.md")
	pair := []string{"basic.csv", "readme.md"}
	l = base_limits()
	l.batch_input_bytes = a
	b, _ := run_batch(env.dirfd, .Convert, .Continue, pair, l)
	check(b.items[0].failure == .None && b.items[1].failure == .Limit, "batch input: %v %v", b.items[0].failure, b.items[1].failure)
	anydoc.batch_release(&b)
	l.batch_input_bytes = a + bsz
	b, _ = run_batch(env.dirfd, .Convert, .Continue, pair, l)
	check(b.items[0].failure == .None && b.items[1].failure == .None, "batch input exact: %v %v", b.items[0].failure, b.items[1].failure)
	anydoc.batch_release(&b)

	// Aggregate output: exhausted allowance is Limit; a remainder truncates on a scalar.
	l = base_limits()
	basic_out := golden(env, "basic.out")
	l.batch_output_bytes = u64(len(basic_out))
	b, _ = run_batch(env.dirfd, .Convert, .Continue, pair, l)
	check(b.items[0].failure == .None && !b.items[0].truncated, "batch output: first")
	check(b.items[1].failure == .Limit, "batch output exhausted: %v", b.items[1].failure)
	anydoc.batch_release(&b)
	l.batch_output_bytes = u64(len(basic_out)) + 5
	b, _ = run_batch(env.dirfd, .Convert, .Continue, pair, l)
	check(b.items[1].failure == .None && b.items[1].truncated && string(b.items[1].markdown) == "# Tit", "batch output remainder: %q", string(b.items[1].markdown))
	check(string(b.items[0].markdown) == string(basic_out), "batch output: first item moved")
	anydoc.batch_release(&b)

	// Per-item output cap at every byte: always the longest whole-scalar prefix.
	Cut :: struct {
		name, golden_name: string,
	}
	for c in ([?]Cut{{"notes.txt", "notes.out"}, {"jp.txt", "jp.out"}, {"japanese.csv", "japanese.out"}, {"sample.rtf", "sample.out"}, {"basic.csv", "basic.out"}}) {
		name := c.name
		full := golden(env, c.golden_name)
		for cap in 1 ..= len(full) + 1 {
			l = base_limits()
			l.markdown_bytes = u64(cap)
			names := []string{name}
			b, _ = run_batch(env.dirfd, .Convert, .Stop, names, l)
			want := boundary_prefix(full, cap)
			check(b.completed == 1 && b.items[0].failure == .None, "%s cap %d: %v", name, cap, b.items[0].failure)
			check(string(b.items[0].markdown) == string(want), "%s cap %d: got %q want %q", name, cap, string(b.items[0].markdown), string(want))
			check(b.items[0].truncated == (cap < len(full)), "%s cap %d: truncated %v", name, cap, b.items[0].truncated)
			anydoc.batch_release(&b)
		}
	}

	// Work and read-attempt caps.
	l = base_limits()
	l.work = notes - 1
	it, ok = one(env, "notes.txt", l)
	check(ok && it.failure == .Limit, "work below: %v", it.failure)
	l.work = notes
	it, ok = one(env, "notes.txt", l)
	check(ok && it.failure == .None, "work at: %v", it.failure)
	l = base_limits()
	l.reads = 1
	it, ok = one(env, "notes.txt", l)
	check(ok && it.failure == .Limit, "reads below: %v", it.failure)
	l.reads = 2
	it, ok = one(env, "notes.txt", l)
	check(ok && it.failure == .None, "reads at: %v", it.failure)
}

// ---- scenario G: rejection before any file access ----------------------------------------

// Stats of a leaf by name, counted in hook builds around the rejections.
leaf_stats: int

leaf_hook :: proc(ctx: rawptr, stage: local.Stage, index: int) {
	if stage == .Before_Leaf {leaf_stats += 1}
}

scenario_reject :: proc(env: Env) {
	valid := []string{"basic.csv"}
	bad_last := []string{"basic.csv", "notes.txt", "a/b"}
	dup := []string{"basic.csv", "basic.csv"}
	when local.HOOKS {
		local.set_hook(local.Hook{ctx = nil, call = leaf_hook})
		// The observer is live: a valid batch reaches its leaf.
		seen, seen_rej := run_batch(env.dirfd, .Convert, .Stop, valid, base_limits())
		check(seen_rej == .None && seen.completed == 1, "reject control: %v", seen_rej)
		anydoc.batch_release(&seen)
		check(leaf_stats > 0, "reject control: the observer saw no leaf")
		leaf_stats = 0
	}
	defer when local.HOOKS {local.set_hook({})}
	// A descriptor that is not a directory: the grant looks present, so only the order of
	// checks decides whether names or the directory are judged first.
	filefd := i32(posix.open(strings.clone_to_cstring(fmt.tprintf("%s/basic.csv", env.dir), context.temp_allocator), {}))
	check(filefd >= 0, "open the non-directory descriptor")
	defer posix.close(posix.FD(filefd))
	Rej_Case :: struct {
		dirfd:   i32,
		granted: bool,
		names:   []string,
		mutate:  proc(r: ^anydoc.Request),
		want:    anydoc.Reject,
	}
	cases := [?]Rej_Case {
		// An invalid directory and an invalid last name: the batch is rejected on its names,
		// proving validation precedes any directory access.
		{filefd, true, bad_last, nil, .Bad_Name},
		{env.dirfd, false, valid, nil, .No_Grant},
		{env.dirfd, true, dup, nil, .Duplicate_Name},
		{env.dirfd, true, valid, proc(r: ^anydoc.Request) {r.overrides = {.Converter}}, .Override},
		{env.dirfd, true, valid, proc(r: ^anydoc.Request) {r.overrides = {.Url}}, .Override},
		{env.dirfd, true, valid, proc(r: ^anydoc.Request) {r.overrides = {.Shell}}, .Override},
		{env.dirfd, true, valid, proc(r: ^anydoc.Request) {r.operation = anydoc.Operation(5)}, .Bad_Operation},
		{env.dirfd, true, valid, proc(r: ^anydoc.Request) {r.policy = anydoc.Policy(5)}, .Bad_Policy},
		{env.dirfd, true, valid, proc(r: ^anydoc.Request) {r.limits.input_bytes = 0}, .Bad_Limits},
		{env.dirfd, true, valid, proc(r: ^anydoc.Request) {r.limits.markdown_bytes = 8_000_001}, .Bad_Limits},
		{env.dirfd, true, valid, proc(r: ^anydoc.Request) {r.limits.documents = 51}, .Bad_Limits},
		{env.dirfd, true, nil, nil, .Bad_Count},
		{filefd, true, valid, nil, .Bad_Directory},
		{-1, true, valid, nil, .No_Grant},
	}
	for c, i in cases {
		req := anydoc.Request {
			operation = .Convert,
			policy    = .Stop,
			limits    = base_limits(),
			names     = c.names,
		}
		if c.mutate != nil {c.mutate(&req)}
		grant := local.Grant {
			dir  = c.dirfd,
			read = c.granted,
		}
		b, rej := local.run(&req, &grant, nil)
		check(rej == c.want, "reject case %d: got %v want %v", i, rej, c.want)
		check(b.items == nil && b.arena == nil && b.completed == 0, "reject case %d: returned a batch", i)
		check(leaf_stats == 0, "reject case %d: %d leaf stats", i, leaf_stats)
		anydoc.batch_release(&b)
	}
	// A nil grant, a public directory and a non-directory descriptor.
	req := anydoc.Request {
		operation = .Convert,
		policy    = .Stop,
		limits    = base_limits(),
		names     = valid,
	}
	b, rej := local.run(&req, nil, nil)
	check(rej == .No_Grant, "nil grant: %v", rej)
	anydoc.batch_release(&b)
	pubfd := open_dir(env.pub)
	check(pubfd >= 0, "open public dir")
	grant := local.Grant {
		dir  = pubfd,
		read = true,
	}
	b, rej = local.run(&req, &grant, nil)
	check(rej == .Bad_Directory, "public directory: %v", rej)
	anydoc.batch_release(&b)
	posix.close(posix.FD(pubfd))
	check(leaf_stats == 0, "a rejected batch reached a file (%d leaf stats)", leaf_stats)
}

// ---- scenario H/I: allocation faults, handle balance, no aliasing -------------------------

Fail :: struct {
	backing:  mem.Allocator,
	seen:     int,
	fail_at:  int,
	injected: bool,
}

fail_proc :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_ptr: rawptr,
	old_size: int,
	loc := #caller_location,
) -> (
	[]byte,
	mem.Allocator_Error,
) {
	f := (^Fail)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		f.seen += 1
		if f.seen == f.fail_at {
			f.injected = true
			return nil, .Out_Of_Memory
		}
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_ptr, old_size, loc)
}

scenario_alloc :: proc(env: Env) {
	names := []string{"basic.csv", "three.pdf", "notes.txt", "sample.rtf"}
	want := []string{"basic.out", "three.out", "notes.out", "sample.out"}
	fds_before := count_fds()
	iterations := 0
	for k in 1 ..= 400 {
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		fa := Fail {
			backing = mem.tracking_allocator(&track),
			fail_at = k,
		}
		allocator := mem.Allocator {
			procedure = fail_proc,
			data      = &fa,
		}
		b, rej := run_batch(env.dirfd, .Convert, .Continue, names, base_limits(), nil, allocator)
		if rej != .None {
			check(rej == .Allocation && fa.injected, "alloc %d: reject %v", k, rej)
			check(b.items == nil && b.arena == nil, "alloc %d: rejected run kept memory", k)
		} else {
			check(b.completed == len(names) && b.reason == .Complete, "alloc %d: completed %d", k, b.completed)
			for i in 0 ..< b.completed {
				it := b.items[i]
				if it.failure == .Allocation {
					check(fa.injected && len(it.markdown) == 0, "alloc %d item %d: spurious allocation failure", k, i)
				} else {
					check(it.failure == .None && string(it.markdown) == string(golden(env, want[i])), "alloc %d item %d: wrong result after fault", k, i)
				}
			}
		}
		anydoc.batch_release(&b)
		check(len(track.allocation_map) == 0, "alloc %d: %d leaked allocations", k, len(track.allocation_map))
		check(len(track.bad_free_array) == 0, "alloc %d: bad free", k)
		injected := fa.injected
		mem.tracking_allocator_destroy(&track)
		iterations += 1
		if !injected {break}
	}
	check(iterations >= 6, "alloc: only %d allocation points exercised", iterations)
	check(count_fds() == fds_before, "descriptor leak: %d before, %d after", fds_before, count_fds())

	// Results stay valid after the scratch of a later run: copies borrow only their own batch.
	first, _ := run_batch(env.dirfd, .Convert, .Continue, names[:2], base_limits())
	snapshot := make([]string, 2, context.temp_allocator)
	for i in 0 ..< 2 {snapshot[i] = strings.clone(string(first.items[i].markdown), context.temp_allocator)}
	second, _ := run_batch(env.dirfd, .Convert, .Continue, names[2:], base_limits())
	for i in 0 ..< 2 {
		check(string(first.items[i].markdown) == snapshot[i] && snapshot[i] == string(golden(env, want[i])), "alias: item %d changed", i)
	}
	check(!ranges_overlap(first.arena, second.arena), "alias: two batches share an arena")
	anydoc.batch_release(&second)
	anydoc.batch_release(&first)
}

ranges_overlap :: proc(a, b: []u8) -> bool {
	if len(a) == 0 || len(b) == 0 {return false}
	a0, a1 := uintptr(raw_data(a)), uintptr(raw_data(a)) + uintptr(len(a))
	b0, b1 := uintptr(raw_data(b)), uintptr(raw_data(b)) + uintptr(len(b))
	return a0 < b1 && b0 < a1
}

// ---- scenario J: injected filesystem races (hook builds only) --------------------------------

Race_Mode :: enum {
	None,
	Symlink_After_Precheck,
	Fifo_After_Precheck,
	Hardlink_After_Precheck,
	Chmod_After_Precheck,
	Swap_After_Precheck,
	Grow_After_Open,
	Shrink_After_Open,
	Grow_After_Read,
	Shrink_After_Read,
	Chmod_After_Read,
	Replace_After_Open,
	Replace_After_Read,
}

Race :: struct {
	mode:    Race_Mode,
	dir:     string,
	target:  string, // the leaf the hook attacks
	counter: int,
	opens:   int,
	content: string, // what a replacement of the target holds
	swapped: bool, // the sole name of the first item's file was replaced
	reads:   int, // After_Read of the first item
}

race: Race

path_in :: proc(name: string) -> cstring {
	return strings.clone_to_cstring(fmt.tprintf("%s/%s", race.dir, name), context.temp_allocator)
}

write_new :: proc(name: string, content: string) -> bool {
	fd := posix.open(path_in(name), {.CREAT, .EXCL, .WRONLY, .CLOEXEC}, transmute(posix.mode_t)u16(0o600))
	if fd < 0 {return false}
	defer posix.close(fd)
	data := transmute([]u8)content
	return posix.write(fd, raw_data(data), uint(len(data))) == len(data)
}

// Replace `target` atomically with a fresh private regular file, never deleting.
fresh_file :: proc(target, content: string) -> bool {
	race.counter += 1
	tmp := fmt.tprintf("swap.new.%d", race.counter)
	if !write_new(tmp, content) {return false}
	return posix.rename(path_in(tmp), path_in(target)) == 0
}

fresh_swap :: proc() -> bool {return fresh_file("swap.csv", "a,b\n1,2\n")}

race_hook :: proc(ctx: rawptr, stage: local.Stage, index: int) {
	if stage == .After_Open {race.opens += 1}
	if stage == .After_Read && index == 0 {race.reads += 1}
	swap := path_in(race.target)
	n := race.counter
	switch race.mode {
	case .None:
	case .Symlink_After_Precheck:
		if stage == .After_Precheck {
			_ = posix.symlink("basic.csv", path_in(fmt.tprintf("swap.sym.%d", n)))
			_ = posix.rename(path_in(fmt.tprintf("swap.sym.%d", n)), swap)
		}
	case .Fifo_After_Precheck:
		if stage == .After_Precheck {
			_ = posix.mkfifo(path_in(fmt.tprintf("swap.fifo.%d", n)), transmute(posix.mode_t)u16(0o600))
			_ = posix.rename(path_in(fmt.tprintf("swap.fifo.%d", n)), swap)
		}
	case .Hardlink_After_Precheck:
		if stage == .After_Precheck {_ = posix.link(swap, path_in(fmt.tprintf("swap.hard.%d", n)))}
	case .Chmod_After_Precheck:
		if stage == .After_Precheck {_ = posix.chmod(swap, transmute(posix.mode_t)u16(0o644))}
	case .Swap_After_Precheck:
		if stage == .After_Precheck {
			_ = write_new(fmt.tprintf("swap.other.%d", n), "c,d\n3,4\n")
			_ = posix.rename(path_in(fmt.tprintf("swap.other.%d", n)), swap)
		}
	case .Grow_After_Open:
		if stage == .After_Open {append_byte(swap)}
	case .Shrink_After_Open:
		if stage == .After_Open {_ = posix.truncate(swap, 2)}
	case .Grow_After_Read:
		if stage == .After_Read {append_byte(swap)}
	case .Shrink_After_Read:
		if stage == .After_Read {_ = posix.truncate(swap, 2)}
	case .Chmod_After_Read:
		if stage == .After_Read {_ = posix.chmod(swap, transmute(posix.mode_t)u16(0o644))}
	case .Replace_After_Open:
		if stage == .After_Open && index == 0 {race.swapped = fresh_file(race.target, race.content)}
	case .Replace_After_Read:
		if stage == .After_Read && index == 0 {race.swapped = fresh_file(race.target, race.content)}
	}
}

append_byte :: proc(path: cstring) {
	fd := posix.open(path, {.WRONLY, .APPEND, .CLOEXEC})
	if fd < 0 {return}
	defer posix.close(fd)
	x := [1]u8{'x'}
	_ = posix.write(fd, &x[0], 1)
}

scenario_races :: proc(env: Env) {
	_ = env
	when local.HOOKS {
		race.dir = env.dir
		race.target = "swap.csv"
		local.set_hook(local.Hook{ctx = nil, call = race_hook})
		defer local.set_hook({})
		Race_Case :: struct {
			mode: Race_Mode,
			want: anydoc.Failure,
		}
		table := [?]Race_Case {
			{.None, .None},
			{.Symlink_After_Precheck, .Denied},
			{.Fifo_After_Precheck, .Denied},
			{.Hardlink_After_Precheck, .Denied},
			{.Chmod_After_Precheck, .Denied},
			{.Swap_After_Precheck, .Io},
			{.Grow_After_Open, .Io},
			{.Shrink_After_Open, .Io},
			{.Grow_After_Read, .Io},
			{.Shrink_After_Read, .Io},
			{.Chmod_After_Read, .Denied},
			{.Replace_After_Open, .Io},
			{.Replace_After_Read, .Io},
		}
		race.content = "a,b\n1,2\n"
		pair := []string{"swap.csv", "basic.csv"}
		for c in table {
			check(fresh_swap(), "race %v: cannot prepare swap.csv", c.mode)
			race.mode = c.mode
			race.swapped = false
			b, rej := run_batch(env.dirfd, .Convert, .Continue, pair, base_limits())
			check(rej == .None && b.completed == 2, "race %v: completed %d", c.mode, b.completed)
			check(b.items[0].failure == c.want, "race %v: got %v want %v", c.mode, b.items[0].failure, c.want)
			if c.want != .None {check(len(b.items[0].markdown) == 0, "race %v: converted a refused file", c.mode)}
			if c.want == .None {check(string(b.items[0].markdown) == "| a | b |\n| --- | --- |\n| 1 | 2 |", "race none: %q", string(b.items[0].markdown))}
			check(b.items[1].failure == .None && string(b.items[1].markdown) == string(golden(env, "basic.out")), "race %v: next item disturbed", c.mode)
			if c.mode == .Replace_After_Open || c.mode == .Replace_After_Read {check(race.swapped, "race %v: no replacement", c.mode)}
			anydoc.batch_release(&b)
		}
		race.mode = .None
		detect_races(env)
		close_faults(env)
	}
}

// The input of one item does not close. `failed` counts the closes asked about.
Close_Fault :: struct {
	index:  int,
	closes: [2]int,
}

close_fails :: proc(ctx: rawptr, index: int) -> bool {
	f := (^Close_Fault)(ctx)
	if index >= 0 && index < len(f.closes) {f.closes[index] += 1}
	return index == f.index
}

// A failed close turns a successful item into Io with no format and no Markdown,
// keeps every debit and leaves the policy to the state machine. A refused item
// keeps its refusal.
close_faults :: proc(env: Env) {
	when local.HOOKS {
		Case :: struct {
			op:          anydoc.Operation,
			first, next: string,
		}
		// The two names differ: admission refuses a duplicate before anything is opened.
		cases := [?]Case {
			{.Detect, "japanese.csv", "basic.csv"},
			{.Detect, "ten-0.epub", "basic.csv"},
			{.Convert, "japanese.csv", "basic.csv"},
			{.Convert, "ten-0.epub", "basic.csv"},
		}
		fault: Close_Fault
		// lifetime: `fault` outlives the hook, which is restored before it ends.
		local.set_hook(local.Hook{ctx = &fault, close_fails = close_fails})
		defer local.set_hook(local.Hook{ctx = nil, call = race_hook})
		fds_before := count_fds()
		for c in cases {
			names := []string{c.first, c.next}
			// The clean batch keeps its arena until the suffix has been compared.
			fault = {index = -1}
			clean, clean_rej := run_batch(env.dirfd, c.op, .Continue, names, base_limits())
			defer anydoc.batch_release(&clean)
			if !two_slots(clean, clean_rej, "clean", c.op, c.first) {continue}
			check(clean.completed == 2 && clean.succeeded == 2 && fault.closes == {1, 1}, "close %v %s: clean run %d %d %v", c.op, c.first, clean.completed, clean.succeeded, fault.closes)

			fault = {index = 0}
			b, rej := run_batch(env.dirfd, c.op, .Continue, names, base_limits())
			defer anydoc.batch_release(&b)
			if !two_slots(b, rej, "continue", c.op, c.first) {continue}
			check(b.completed == 2 && b.succeeded == 1 && b.failed == 1, "close %v %s: completed %d succeeded %d", c.op, c.first, b.completed, b.succeeded)
			check(fault.closes == {1, 1}, "close %v %s: %v closes", c.op, c.first, fault.closes)
			item := b.items[0]
			check(item.failure == .Io && item.format == .Unknown && len(item.markdown) == 0, "close %v %s: %v %v", c.op, c.first, item.failure, item.format)
			check(b.items[1].failure == .None && b.items[1].format == .Csv, "close %v %s: next item disturbed", c.op, c.first)
			check(string(b.items[1].markdown) == string(clean.items[1].markdown), "close %v %s: next Markdown %q", c.op, c.first, string(b.items[1].markdown))
			check(b.budget == clean.budget, "close %v %s: budget %v want %v", c.op, c.first, b.budget, clean.budget)

			fault = {index = 0}
			stopped, stop_rej := run_batch(env.dirfd, c.op, .Stop, names, base_limits())
			defer anydoc.batch_release(&stopped)
			if !two_slots(stopped, stop_rej, "stop", c.op, c.first) {continue}
			check(stopped.completed == 1 && stopped.reason == .Stopped && stopped.items[0].failure == .Io, "close %v %s: stop %d %v", c.op, c.first, stopped.completed, stopped.reason)
			check(untouched(stopped.items[1]), "close %v %s: suffix touched", c.op, c.first)
			check(fault.closes == {1, 0}, "close %v %s: stop %v closes", c.op, c.first, fault.closes)
		}

		// A refusal is not replaced by the failed close.
		if !fresh_file("swap.csv", "a,b\n1,2\n") {
			check(false, "close denied: cannot prepare swap.csv")
		} else {
			race.target, race.mode = "swap.csv", .Chmod_After_Read
			fault = {index = 0}
			local.set_hook(local.Hook{ctx = &fault, call = race_hook, close_fails = close_fails})
			b, rej := run_batch(env.dirfd, .Convert, .Continue, []string{"swap.csv", "basic.csv"}, base_limits())
			defer anydoc.batch_release(&b)
			if two_slots(b, rej, "denied", .Convert, "swap.csv") {
				check(b.completed == 2 && b.items[0].failure == .Denied, "close denied: %d %v", b.completed, b.items[0].failure)
				check(fault.closes == {1, 1}, "close denied: %v closes", fault.closes)
			}
			race.mode = .None
			check(fresh_file("swap.csv", "a,b\n1,2\n"), "close denied: cannot restore swap.csv")
		}
		check(count_fds() == fds_before, "close faults: %d descriptors before, %d after", fds_before, count_fds())
	}
}

// A two-name batch that was admitted has two slots. Anything else is a failure and
// its slots must not be read.
two_slots :: proc(b: anydoc.Batch, rej: anydoc.Reject, run: string, op: anydoc.Operation, name: string) -> bool {
	ok := rej == .None && len(b.items) == 2
	check(ok, "close %v %s: %s run rejected %v with %d slots", op, name, run, rej, len(b.items))
	return ok
}

// Detect reads only a head and still rechecks its descriptor, for text and Office names.
detect_races :: proc(env: Env) {
	when local.HOOKS {
		Target :: struct {
			name, content: string,
			format:        anydoc.Format,
		}
		targets := [?]Target{{"swap.csv", "a,b\n1,2\n", .Csv}, {"swap.docx", "PK\x03\x04body", .Docx}}
		Case :: struct {
			mode: Race_Mode,
			want: anydoc.Failure,
		}
		table := [?]Case{{.None, .None}, {.Grow_After_Read, .Io}, {.Chmod_After_Read, .Denied}, {.Replace_After_Open, .Io}, {.Replace_After_Read, .Io}}
		for target in targets {
			race.target, race.content = target.name, target.content
			reads, input: u64
			for c in table {
				check(fresh_file(target.name, target.content), "detect %v: cannot prepare %s", c.mode, target.name)
				race.mode, race.reads, race.swapped = c.mode, 0, false
				b, rej := run_batch(env.dirfd, .Detect, .Continue, []string{target.name, "basic.csv"}, base_limits())
				check(rej == .None && b.completed == 2, "detect %v: completed %d", c.mode, b.completed)
				if b.completed == 2 {
					item := b.items[0]
					check(item.failure == c.want, "detect %s %v: got %v want %v", target.name, c.mode, item.failure, c.want)
					check(len(item.markdown) == 0, "detect %v: published bytes", c.mode)
					check(c.want != .None || item.format == target.format, "detect %v: format %v", c.mode, item.format)
					check(c.want == .None || item.format == .Unknown, "detect %v: stale format %v", c.mode, item.format)
					check(b.items[1].failure == .None && b.items[1].format == .Csv, "detect %v: next item disturbed", c.mode)
				}
				// A file replaced at the open is refused before anything is read or debited.
				refused_early := c.mode == .Replace_After_Open
				check(race.reads == (0 if refused_early else 1), "detect %v: %d After_Read hooks", c.mode, race.reads)
				if c.mode == .Replace_After_Open || c.mode == .Replace_After_Read {check(race.swapped, "detect %v: no replacement", c.mode)}
				if c.mode == .None {reads, input = b.budget.reads, b.budget.input}
				if !refused_early {
					check(b.budget.reads == reads && b.budget.input == input, "detect %v: debits %d %d", c.mode, b.budget.reads, b.budget.input)
				}
				anydoc.batch_release(&b)
			}
		}
		race.mode = .None
		race.target = "swap.csv"
	}
}

// ---- scenario K: EPUB ---------------------------------------------------------------------
// Prices are written here again from docs/migration/epub.md, never read from the package.

MIB :: u64(1 << 20)
EPUB_MARKER :: u64(58)
OPEN_SCALE :: u64(32)
OPEN_CAP :: 48 * MIB
IMPORT_CAP :: 128 * MIB
OCCURRENCE :: u64(4096)

eval_term :: proc(term: string, size: u64) -> (value: i64, ok: bool) {
	switch {
	case term == "size":
		return i64(size), true
	case term == "marker":
		return i64(min(size, EPUB_MARKER)), true
	case term == "open":
		return i64(4 * size + min(OPEN_CAP, OPEN_SCALE * size)), true
	case strings.has_prefix(term, "import:"):
		occ, parsed := strconv.parse_u64(term[len("import:"):])
		return i64(min(IMPORT_CAP, OPEN_SCALE * size + OCCURRENCE * occ)), parsed
	}
	return strconv.parse_i64(term)
}

// Integers and the terms above joined by + and -, evaluated left to right.
eval :: proc(expr: string, size: u64) -> (total: i64, ok: bool) {
	sign := i64(1)
	start := 0
	for i in 0 ..= len(expr) {
		if i < len(expr) && expr[i] != '+' && expr[i] != '-' {continue}
		if i > start {
			value, parsed := eval_term(expr[start:i], size)
			if !parsed {return 0, false}
			total += sign * value
		}
		if i < len(expr) {sign = 1 if expr[i] == '+' else -1}
		start = i + 1
	}
	return total, true
}

// One batch per row of stress_cases.txt, with explicit limits and exact budget checks.
scenario_stress :: proc(env: Env, text: string) {
	rest := text
	rows := 0
	for line in strings.split_lines_iterator(&rest) {
		t := strings.trim_space(line)
		if len(t) == 0 || t[0] == '#' {continue}
		f := strings.fields(t, context.temp_allocator)
		if len(f) != 12 {
			check(false, "bad stress line %q", t)
			continue
		}
		rows += 1
		label := fmt.tprintf("stress %s %s work=%s md=%s", f[1], f[0], f[2], f[3])
		size := file_size(env.dir, f[0])
		check(size > 0, "%s: missing fixture", label)
		l := base_limits()
		if f[2] != "-" {
			v, ok := eval(f[2], size)
			check(ok && v > 0, "%s: bad work cap", label)
			l.work = u64(v)
		}
		if f[3] != "-" {
			v, ok := eval(f[3], size)
			check(ok && v > 0, "%s: bad output cap", label)
			l.markdown_bytes = u64(v)
		}
		op := anydoc.Operation.Convert
		if f[1] == "Detect" {op = .Detect}
		b, rej := run_batch(env.dirfd, op, .Continue, []string{f[0]}, l)
		check(rej == .None && b.completed == 1, "%s: rejected %v completed %d", label, rej, b.completed)
		if b.completed == 1 {
			it := b.items[0]
			check(fmt.tprint(it.format) == f[4], "%s: format %v want %s", label, it.format, f[4])
			check(fmt.tprint(it.failure) == f[5], "%s: failure %v want %s", label, it.failure, f[5])
			check(fmt.tprint(it.truncated) == f[6], "%s: truncated %v want %s", label, it.truncated, f[6])
			used := [4]u64{b.budget.input, b.budget.work, b.budget.reads, b.budget.output}
			names := [4]string{"input", "work", "reads", "output"}
			for k in 0 ..< 4 {
				if f[7 + k] == "-" {continue}
				want, ok := eval(f[7 + k], size)
				check(ok && u64(want) == used[k], "%s: %s %d want %s (%d)", label, names[k], used[k], f[7 + k], want)
			}
			switch f[11] {
			case "-":
				check(len(it.markdown) == 0, "%s: markdown %q want empty", label, string(it.markdown))
			case "*":
			case:
				want := golden(env, f[11])
				check(string(it.markdown) == string(want), "%s: markdown %q want %q", label, string(it.markdown), string(want))
			}
			if f[5] != "None" {check(len(it.markdown) == 0, "%s: failure carries output", label)}
		}
		anydoc.batch_release(&b)
	}
	check(rows >= 40, "only %d stress rows", rows)
}

scenario_epub_batches :: proc(env: Env) {
	spring := string(golden(env, "spring.out"))
	size := file_size(env.dir, "ten-0.epub")
	each, ok := eval("marker+open+import:3+9+13", size)
	check(ok, "ten books: bad expression")

	// Ten small books fit one default batch.
	ten: [10]string
	for i in 0 ..< len(ten) {ten[i] = fmt.tprintf("ten-%d.epub", i)}
	limits := anydoc.DEFAULT_LIMITS
	b, rej := run_batch(env.dirfd, .Convert, .Continue, ten[:], limits)
	check(rej == .None && b.completed == 10 && b.succeeded == 10 && b.reason == .Complete, "ten: rejected %v completed %d succeeded %d", rej, b.completed, b.succeeded)
	for i in 0 ..< b.completed {
		check(b.items[i].format == .Epub && string(b.items[i].markdown) == spring, "ten %d: %v %q", i, b.items[i].format, string(b.items[i].markdown))
	}
	check(b.budget.work == 10 * u64(each) && b.budget.work <= limits.work, "ten: work %d want %d", b.budget.work, 10 * each)
	check(b.budget.input == 10 * size && b.budget.reads == 20 && b.budget.output == 130, "ten: budget %v", b.budget)
	anydoc.batch_release(&b)

	// Mixed order: failures neither move nor disturb the neighbours' Markdown.
	mixed := []string{"春.epub", "badopf.epub", "flags1.epub", "Mixed.EpUb", "plain.epub"}
	want := [5]anydoc.Failure{.None, .Malformed, .Unsupported, .None, .Unsupported}
	b, _ = run_batch(env.dirfd, .Convert, .Continue, mixed, base_limits())
	check(b.completed == 5 && b.succeeded == 2 && b.failed == 3, "mixed: completed %d succeeded %d", b.completed, b.succeeded)
	for i in 0 ..< b.completed {
		check(b.items[i].failure == want[i], "mixed %d: %v want %v", i, b.items[i].failure, want[i])
		expected := spring if want[i] == .None else ""
		check(string(b.items[i].markdown) == expected, "mixed %d: markdown %q", i, string(b.items[i].markdown))
	}
	check(b.budget.output == 26, "mixed: output %d", b.budget.output)
	anydoc.batch_release(&b)

	// Stop commits the failing item and leaves the suffix untouched.
	b, _ = run_batch(env.dirfd, .Convert, .Stop, mixed, base_limits())
	check(b.completed == 2 && b.reason == .Stopped && b.items[1].failure == .Malformed, "stop: completed %d reason %v", b.completed, b.reason)
	for i in 2 ..< len(mixed) {check(untouched(b.items[i]), "stop: item %d was touched", i)}
	anydoc.batch_release(&b)

	// Cancellation between books keeps the finished prefix.
	state := Cancel_At {
		at = 1,
	}
	probe := local.Probe {
		ctx       = &state,
		cancelled = cancel_at,
	}
	b, _ = run_batch(env.dirfd, .Convert, .Continue, ten[:3], base_limits(), &probe)
	check(b.completed == 1 && b.reason == .Cancelled, "cancel: completed %d reason %v", b.completed, b.reason)
	check(string(b.items[0].markdown) == spring, "cancel: first book %q", string(b.items[0].markdown))
	for i in 1 ..< 3 {check(untouched(b.items[i]), "cancel: item %d was touched", i)}
	anydoc.batch_release(&b)
}

// Fail every allocation of one book in turn: a closed failure or a correct result, never a leak.
scenario_epub_alloc :: proc(env: Env) {
	spring := string(golden(env, "spring.out"))
	fds_before := count_fds()
	for op in ([?]anydoc.Operation{.Detect, .Convert}) {
		injected_points := 0
		for k in 1 ..= 4000 {
			track: mem.Tracking_Allocator
			mem.tracking_allocator_init(&track, context.allocator)
			fa := Fail {
				backing = mem.tracking_allocator(&track),
				fail_at = k,
			}
			allocator := mem.Allocator {
				procedure = fail_proc,
				data      = &fa,
			}
			b, rej := run_batch(env.dirfd, op, .Continue, []string{"春.epub"}, base_limits(), nil, allocator)
			if rej != .None {
				check(rej == .Allocation && fa.injected, "epub alloc %v %d: reject %v", op, k, rej)
			} else {
				it := b.items[0]
				if it.failure == .Allocation {
					check(fa.injected && len(it.markdown) == 0, "epub alloc %v %d: spurious allocation failure", op, k)
				} else {
					// Any other outcome must be the full correct result, never a remapped failure.
					check(it.failure == .None && it.format == .Epub, "epub alloc %v %d: %v", op, k, it.failure)
					if op == .Convert {check(string(it.markdown) == spring, "epub alloc %v %d: result %q", op, k, string(it.markdown))}
				}
			}
			anydoc.batch_release(&b)
			check(len(track.allocation_map) == 0, "epub alloc %v %d: %d leaked allocations", op, k, len(track.allocation_map))
			check(len(track.bad_free_array) == 0, "epub alloc %v %d: bad free", op, k)
			injected := fa.injected
			mem.tracking_allocator_destroy(&track)
			if !injected {break}
			injected_points += 1
		}
		check(injected_points >= 10, "epub alloc %v: only %d allocation points", op, injected_points)
	}
	check(count_fds() == fds_before, "epub alloc: descriptor leak")
}

// Filesystem races against a book through both operations (hook builds only).
scenario_epub_races :: proc(env: Env) {
	_ = env
	when local.HOOKS {
		spring := string(golden(env, "spring.out"))
		book, ok := read_file(fmt.tprintf("%s/春.epub", env.dir), context.temp_allocator)
		check(ok, "epub races: cannot read the book")
		race.dir = env.dir
		race.target = "swap.epub"
		local.set_hook(local.Hook{ctx = nil, call = race_hook})
		defer {
			local.set_hook({})
			race.target = "swap.csv"
			race.mode = .None
		}
		Race_Case :: struct {
			mode: Race_Mode,
			want: anydoc.Failure,
		}
		table := [?]Race_Case {
			{.None, .None},
			{.Symlink_After_Precheck, .Denied},
			{.Fifo_After_Precheck, .Denied},
			{.Hardlink_After_Precheck, .Denied},
			{.Chmod_After_Precheck, .Denied},
			{.Swap_After_Precheck, .Io},
			{.Grow_After_Open, .Io},
			{.Shrink_After_Open, .Io},
			{.Grow_After_Read, .Io},
			{.Shrink_After_Read, .Io},
			{.Chmod_After_Read, .Denied},
		}
		pair := []string{"swap.epub", "春.epub"}
		for op in ([?]anydoc.Operation{.Detect, .Convert}) {
			for c in table {
				check(fresh_file("swap.epub", string(book)), "epub race %v: cannot prepare swap.epub", c.mode)
				race.mode = c.mode
				b, rej := run_batch(env.dirfd, op, .Continue, pair, base_limits())
				check(rej == .None && b.completed == 2, "epub race %v %v: completed %d", op, c.mode, b.completed)
				check(b.items[0].failure == c.want, "epub race %v %v: got %v want %v", op, c.mode, b.items[0].failure, c.want)
				if c.want != .None {check(len(b.items[0].markdown) == 0, "epub race %v %v: converted a refused file", op, c.mode)}
				if c.want == .None {
					check(b.items[0].format == .Epub, "epub race %v none: format %v", op, b.items[0].format)
					if op == .Convert {check(string(b.items[0].markdown) == spring, "epub race none: %q", string(b.items[0].markdown))}
				}
				check(b.items[1].failure == .None && b.items[1].format == .Epub, "epub race %v %v: next item disturbed", op, c.mode)
				anydoc.batch_release(&b)
			}
		}
	}
}

main :: proc() {
	if len(os.args) != 4 {
		fmt.eprintln("usage: consumer <private dir> <public-mode dir> <tests/anydoc>")
		os.exit(2)
	}
	env := Env {
		dir   = os.args[1],
		pub   = os.args[2],
		tests = os.args[3],
	}
	env.dirfd = open_dir(env.dir)
	if env.dirfd < 0 {
		fmt.eprintln("cannot open the private directory")
		os.exit(2)
	}
	defer posix.close(posix.FD(env.dirfd))
	text, ok := read_file(fmt.tprintf("%s/cases.txt", env.tests), context.temp_allocator)
	if !ok {
		fmt.eprintln("cannot read cases.txt")
		os.exit(2)
	}
	cases := parse_cases(string(text))
	check(len(cases) >= 30, "only %d cases", len(cases))
	scenario_all(env, cases[:])
	office_text, office_ok := read_file(fmt.tprintf("%s/office_cases.txt", env.tests), context.temp_allocator)
	if !office_ok {
		fmt.eprintln("cannot read office_cases.txt")
		os.exit(2)
	}
	office_cases := parse_cases(string(office_text))
	check(len(office_cases) >= 20, "only %d office cases", len(office_cases))
	scenario_all(env, office_cases[:])
	scenario_order(env)
	scenario_limits(env)
	scenario_reject(env)
	scenario_alloc(env)
	scenario_races(env)
	stress, stress_ok := read_file(fmt.tprintf("%s/stress_cases.txt", env.tests), context.temp_allocator)
	if !stress_ok {
		fmt.eprintln("cannot read stress_cases.txt")
		os.exit(2)
	}
	scenario_stress(env, string(stress))
	scenario_epub_batches(env)
	scenario_epub_alloc(env)
	scenario_epub_races(env)
	if failures > 0 {
		fmt.eprintfln("anydoc consumer: %d failures", failures)
		os.exit(1)
	}
	fmt.println("anydoc consumer ok")
}
