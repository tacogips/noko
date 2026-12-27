#+test
#+build darwin
package knowledgecli

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(private)
source_args :: proc(dir, action, name, gen: string, topic := "") -> []string {
	base := []string{"source", action, name, "--store", dir, "--output", "json"}
	if action == "inspect" {return cat(base)}
	base = cat(base, []string{"--generation", gen})
	if action == "test" {return base}
	token := []string{"--actor", "user", "--confirm", action, "user", name, gen}
	if action == "revoke" {return cat(base, token)}
	selectors := []string{"--library", "lib", "--notebook", "book", "--topicless"}
	scope_token := []string{"lib", "book", "topicless"}
	if topic != "" {
		selectors = []string{"--library", "lib", "--notebook", "book", "--topic", topic}
		scope_token = []string{"lib", "book", "topic", topic}
	}
	return cat(base, selectors, token, scope_token)
}

@(private)
source_list_args :: proc(dir, name, gen: string) -> []string {
	return cat([]string{"list", "--store", dir, "--output", "json", "--source", name, "--generation", gen})
}

@(private)
source_expect_run :: proc(t: ^testing.T, dir: string, argv: []string, code: int, evidence: string, hook: ^Source_Hook = nil) {
	r := exec(t, dir, argv, "", context.allocator, hook)
	defer run_free(&r)
	testing.expectf(t, r.code == code, "status: got %d want %d (%s)", r.code, code, r.err)
	text := r.out if code == 0 else r.err
	testing.expectf(t, strings.contains(text, evidence), "expected %s in %s", evidence, text)
	if code != 0 {testing.expect_value(t, r.out, "")}
}

@(private)
source_seed :: proc(t: ^testing.T, dir: string) {
	for topic, i in ([]string{"", "east"}) {
		id := fmt.tprintf("%d", 7 + i)
		result := exec(t, dir, cat([]string{"create", id}, scoped(dir, topic),
			consent("create", id, topic, u64(i), 0), []string{"--stdin"}), "# 東京検索\nprivate body\n")
		testing.expectf(t, result.code == 0, "fixture: %s", result.err)
		run_free(&result)
	}
}

@(test)
source_requested_generation_is_checked :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := private_store(t)
	defer delete(dir)
	source_expect_run(t, dir, source_args(dir, "create", "alpha", "0"), 0, `"generation":"1"`)
	source_expect_run(t, dir, source_args(dir, "rotate", "alpha", "1", "east"), 0, `"generation":"2"`)
	source_expect_run(t, dir, source_list_args(dir, "alpha", "1"), 1, "source-stale")
	source_expect_run(t, dir, source_args(dir, "rotate", "alpha", "1"), 1, "source-stale")
}

@(test)
source_east_selection_has_exact_ids :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := private_store(t)
	defer delete(dir)
	source_seed(t, dir)
	source_expect_run(t, dir, source_args(dir, "create", "beta", "0", "east"), 0, `"generation":"1"`)
	result := exec(t, dir, source_list_args(dir, "beta", "1"))
	defer run_free(&result)
	testing.expect(t, result.code == 0)
	testing.expectf(t, strings.contains(result.out, `"id":"8"`) && !strings.contains(result.out, `"id":"7"`),
		"wrong IDs: %s", result.out)
}

@(private)
Source_Interleave :: struct {
	t: ^testing.T,
	dir: string,
	at: Source_Boundary,
	argv: []string,
	stdin: string,
	code: int,
	reason: string,
	hits: int,
}

@(private)
source_interleave :: proc(data: rawptr, at: Source_Boundary) -> bool {
	job := (^Source_Interleave)(data)
	if at == job.at {
		job.hits += 1
		result := exec(job.t, job.dir, job.argv, job.stdin)
		defer run_free(&result)
		testing.expect_value(job.t, result.code, job.code)
		if job.code != 0 {testing.expect(job.t, strings.contains(result.err, job.reason))}
	}
	return true
}

@(test)
source_disclosure_rechecks_after_real_mutations :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := private_store(t)
	defer delete(dir)
	source_seed(t, dir)
	source_expect_run(t, dir, source_args(dir, "create", "alpha", "0"), 0, `"generation":"1"`)
	source_expect_run(t, dir, source_args(dir, "create", "beta", "0", "east"), 0, `"generation":"1"`)
	before := image_of(dir)
	defer delete(before)
	// A list, a title miss and test all pass through the disclosure lock.
	job := Source_Interleave{t = t, dir = dir, at = .After_Scan, argv = source_args(dir, "rotate", "alpha", "1", "east")}
	hook := Source_Hook{&job, source_interleave}
	source_expect_run(t, dir, source_list_args(dir, "alpha", "1"), 1, "source-stale", &hook)
	job.argv = source_args(dir, "revoke", "alpha", "2")
	find := cat([]string{"find"}, source_list_args(dir, "alpha", "2")[1:], []string{"--title", "no title"})
	source_expect_run(t, dir, find, 1, "source-revoked", &hook)
	job.at, job.argv, job.code, job.reason = .Before_Delivery, source_args(dir, "revoke", "beta", "1"), 1, "source-busy"
	source_expect_run(t, dir, source_args(dir, "test", "beta", "1"), 0, `"generation":"1"`, &hook)
	testing.expect(t, same_image(dir, before))
	job.at, job.code, job.stdin = .After_Scan, 0, "# edited during read\n"
	job.argv = cat([]string{"edit", "8"}, scoped(dir, "east"), consent("edit", "8", "east", 2, 1), []string{"--stdin"})
	source_expect_run(t, dir, source_list_args(dir, "beta", "1"), 1, "stale-version", &hook)
	testing.expect_value(t, job.hits, 4)
	source_expect_run(t, dir, source_list_args(dir, "beta", "1"), 0, `"title":"edited during read"`)
	source_expect_run(t, dir, source_args(dir, "inspect", "alpha", ""), 0, `"generation":"3","state":"revoked"`)
}

@(private)
source_fail_at :: proc(data: rawptr, at: Source_Boundary) -> bool {
	return at != (^Source_Boundary)(data)^
}

@(private)
source_catalogue_bytes :: proc(dir: string) -> string {
	fd := i32(posix.open(fmt.ctprintf("%s/knowledge.sources", dir), {.CLOEXEC, .NOFOLLOW}))
	if fd < 0 {return ""}
	defer close_fd(fd)
	return slurp(fd)
}

@(test)
source_publication_cuts_reconcile_distinct_whole_images :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for point in ([]Source_Boundary{.Stage_Created, .Short_Write, .Stage_Sync, .Before_Rename,
		.After_Rename, .Directory_Sync, .Final_Sync, .Readback, .Acknowledgement}) {
		dir := private_store(t)
		defer delete(dir)
		source_seed(t, dir)
		notes := image_of(dir)
		defer delete(notes)
		source_expect_run(t, dir, source_args(dir, "create", "alpha", "0"), 0, `"generation":"1"`)
		source_expect_run(t, dir, source_args(dir, "create", "beta", "0", "east"), 0, `"generation":"1"`)
		old := source_catalogue_bytes(dir)
		defer delete(old)
		cut := point
		hook := Source_Hook{&cut, source_fail_at}
		before := point < .After_Rename
		source_expect_run(t, dir, source_args(dir, "rotate", "alpha", "1", "east"), 1,
			before ? "source-io" : "source-indeterminate", &hook)
		now := source_catalogue_bytes(dir)
		defer delete(now)
		testing.expectf(t, (old == now) == before, "whole image at %v", point)
		if !before {
			source_expect_run(t, dir, source_args(dir, "rotate", "alpha", "1", "east"), 1, "source-stale")
		}
		source_expect_run(t, dir, source_args(dir, "inspect", "alpha", ""), 0,
			before ? `"generation":"1","state":"live","library":"lib","notebook":"book","topicless":true` :
			`"generation":"2","state":"live","library":"lib","notebook":"book","topic":"east"`)
		source_expect_run(t, dir, source_list_args(dir, "beta", "1"), 0, `"id":"8"`)
		testing.expect(t, same_image(dir, notes))
	}
}

@(private)
Source_Swap :: struct { t: ^testing.T, dir, moved, other: cstring, at: Source_Boundary }

@(private)
source_swap :: proc(data: rawptr, at: Source_Boundary) -> bool {
	job := (^Source_Swap)(data)
	if job.at == at {
		testing.expect(job.t, posix.rename(job.dir, job.moved) == 0)
		testing.expect(job.t, posix.rename(job.other, job.dir) == 0)
	}
	return true
}

@(test)
source_unsafe_leaves_and_replacement_fail_closed :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := private_store(t)
	defer delete(dir)
	other := private_store(t)
	defer delete(other)
	source_expect_run(t, dir, source_args(dir, "create", "alpha", "0"), 0, `"generation":"1"`)
	frozen := source_catalogue_bytes(dir)
	defer delete(frozen)
	target := fmt.ctprintf("%s/knowledge.sources", other)
	leaf := fmt.ctprintf("%s/knowledge.sources", dir)
	list := cat([]string{"source", "list", "--store", other})
	fd := open_new(string(target), frozen)
	testing.expect(t, fd >= 0)
	close_fd(fd)
	source_expect_run(t, other, list, 1, "source-foreign")
	testing.expect(t, posix.unlink(target) == .OK)
	testing.expect(t, posix.symlink(leaf, target) == .OK)
	source_expect_run(t, other, list, 1, "source-unsafe")
	testing.expect(t, posix.unlink(target) == .OK)
	testing.expect(t, posix.link(leaf, target) == .OK)
	source_expect_run(t, other, list, 1, "source-unsafe")
	testing.expect(t, posix.unlink(target) == .OK)
	testing.expect(t, posix.mkdir(target, transmute(posix.mode_t)u16(0o700)) == .OK)
	source_expect_run(t, other, list, 1, "source-unsafe")
	testing.expect(t, posix.rmdir(target) == .OK)
	fd = open_new(string(target), "corrupt")
	close_fd(fd)
	source_expect_run(t, other, list, 1, "source-corrupt")
	testing.expect(t, posix.chmod(target, transmute(posix.mode_t)u16(0o644)) == .OK)
	source_expect_run(t, other, list, 1, "source-unsafe")
	testing.expect(t, posix.unlink(target) == .OK)

	for at in ([]Source_Boundary{.After_Scan, .Before_Rename}) {
		alias := private_store(t)
		defer delete(alias)
		source_expect_run(t, other, source_args(other, "create", "alpha", "0"), 0, `"generation":"1"`)
		swap := Source_Swap{t, fmt.ctprintf("%s", other), fmt.ctprintf("%s.moved.%v", other, at), fmt.ctprintf("%s", alias), at}
		hook := Source_Hook{&swap, source_swap}
		argv := source_list_args(other, "alpha", "1")
		if at == .Before_Rename {argv = source_args(other, "rotate", "alpha", "1", "east")}
		source_expect_run(t, other, argv, 1, "source-foreign", &hook)
		source_expect_run(t, string(swap.moved), source_args(string(swap.moved), "inspect", "alpha", ""), 0, `"generation":"1"`)
		source_expect_run(t, other, source_list_args(other, "alpha", "1"), 1, "source-missing")
	}
}

@(test)
source_abandoned_stage_is_never_promoted :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := private_store(t)
	defer delete(dir)
	stage := fmt.tprintf("%s/knowledge.sources.stage", dir)
	fd := open_new(stage, "incomplete prior stage")
	testing.expect(t, fd >= 0)
	close_fd(fd)
	source_expect_run(t, dir, source_list_args(dir, "alpha", "1"), 1, "source-missing")
	source_expect_run(t, dir, source_args(dir, "create", "alpha", "0"), 0, `"generation":"1"`)
	testing.expect(t, posix.access(fmt.ctprintf("%s", stage)) != .OK)
}

@(private)
Source_Sizes :: struct {
	inner: mem.Allocator,
	sizes: map[rawptr]int,
	wrong: int,
}

@(private)
source_size_allocator :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
                              old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	tracker := (^Source_Sizes)(data)
	#partial switch mode {
	case .Free, .Resize, .Resize_Non_Zeroed:
		if old != nil {
			allocated, known := tracker.sizes[old]
			// mem.free on a scalar pointer omits the size. Slices and resizes specify it.
			if !known || (allocated != old_size && (mode != .Free || old_size != 0)) {
				tracker.wrong += 1
				if tracker.wrong == 1 {fmt.eprintln(loc, mode, "allocated", allocated, "free/resize", old_size)}
			}
		}
	}
	out, err := tracker.inner.procedure(tracker.inner.data, mode, size, alignment, old, old_size, loc)
	if err != .None {return out, err}
	#partial switch mode {
	case .Free, .Resize, .Resize_Non_Zeroed:
		if old != nil {delete_key(&tracker.sizes, old)}
	}
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if len(out) > 0 {tracker.sizes[raw_data(out)] = size}
	}
	return out, err
}

@(private)
source_open_descriptors :: proc() -> int {
	count := 0
	for fd in 0 ..< 256 {
		if posix.fcntl(posix.FD(fd), .GETFD) >= 0 {count += 1}
	}
	return count
}

@(test)
source_operations_fail_each_allocation :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for kind in ([]string{"list", "find", "test", "source-list", "inspect", "create", "rotate", "revoke"}) {
		dir := private_store(t)
		defer delete(dir)
		source_seed(t, dir)
		source_expect_run(t, dir, source_args(dir, "create", "alpha", "0"), 0, `"generation":"1"`)
		notes := image_of(dir)
		defer delete(notes)
		completed := false
		for n in 1 ..= 1024 {
			argv := source_list_args(dir, "alpha", "1")
			switch kind {
			case "find": argv = cat([]string{"find"}, argv[1:], []string{"--title", "東京検索"})
			case "source-list": argv = cat([]string{"source", "list", "--store", dir, "--output", "json"})
			case "test", "inspect", "revoke": argv = source_args(dir, kind, "alpha", "1")
			case "create": argv = source_args(dir, kind, "beta", "0", "east")
			case "rotate": argv = source_args(dir, kind, "alpha", "1", "east")
			}
			before := source_catalogue_bytes(dir)
			defer delete(before)
			fd_count := source_open_descriptors()
			sizes := Source_Sizes{inner = context.allocator}
			defer delete(sizes.sizes)
			f := Failing{inner = mem.Allocator{source_size_allocator, &sizes}, fail_at = n}
			a := mem.Allocator{failing_proc, &f}
			r := exec(t, dir, argv, "", a)
			exhausted := f.seen < n
			testing.expectf(t, sizes.wrong == 0 && len(sizes.sizes) == 0,
				"%s alloc %d: %d size mismatches, %d unreleased buffers", kind, n, sizes.wrong, len(sizes.sizes))
			testing.expectf(t, source_open_descriptors() == fd_count, "%s alloc %d leaked a descriptor", kind, n)
			if exhausted {
				testing.expectf(t, r.code == 0, "%s never succeeded: %s", kind, r.err)
			} else {
				testing.expectf(t, r.code == 1 && r.out == "" && r.err != "",
					"%s alloc %d succeeded or disclosed output", kind, n)
			}
			indeterminate := strings.contains(r.err, "source-indeterminate")
			run_free(&r)
			testing.expect(t, same_image(dir, notes))
			after := source_catalogue_bytes(dir)
			defer delete(after)
			if !exhausted && !indeterminate {
				testing.expectf(t, after == before, "%s alloc %d changed committed metadata", kind, n)
			}
			if exhausted {
				completed = true
				break
			}
			if indeterminate {
				// The allocation failed during readback. Reopen, then sweep the
				// next allocation from an equivalent predecessor in a fresh store.
				switch kind {
				case "create": source_expect_run(t, dir, source_args(dir, "inspect", "beta", ""), 0, `"generation":"1","state":"live"`)
				case "rotate": source_expect_run(t, dir, source_args(dir, "inspect", "alpha", ""), 0, `"generation":"2","state":"live"`)
				case "revoke": source_expect_run(t, dir, source_args(dir, "inspect", "alpha", ""), 0, `"generation":"2","state":"revoked"`)
				case: testing.expectf(t, false, "%s was indeterminate", kind)
				}
				delete(dir)
				dir = private_store(t)
				source_seed(t, dir)
				source_expect_run(t, dir, source_args(dir, "create", "alpha", "0"), 0, `"generation":"1"`)
			}
		}
		testing.expectf(t, completed, "%s allocation sweep did not finish", kind)
	}
}
