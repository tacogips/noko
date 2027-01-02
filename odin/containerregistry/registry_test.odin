#+test
package containerregistry

import "core:mem"
import "core:strings"
import "core:testing"

@(private = "file")
podman :: proc(image: string) -> Target {
	return Target{runtime = .Podman, image = image}
}

@(test)
removal_truth_table :: proc(t: ^testing.T) {
	for member in ([2]bool{false, true}) {
		for selected in ([2]bool{false, true}) {
			for force in ([2]bool{false, true}) {
				testing.expect_value(t, removal_allowed(member, selected, force), member && !(selected && !force))
			}
		}
	}
}

@(test)
names_images_and_paths_are_bounded :: proc(t: ^testing.T) {
	long := strings.repeat("a", 4096, context.temp_allocator)
	testing.expect(t, valid_new_name("a-1") && valid_new_name(long[:63]))
	for bad in ([]string{"", "-a", "A", "a_b", long[:64], "default", "auto", "podman", "docker", "apple-container", "a b"}) {
		testing.expectf(t, !valid_new_name(bad), "new name %q", bad)
	}
	testing.expect(t, valid_stored_name("A_b-1") && valid_stored_name(long[:64]))
	for bad in ([]string{"", "_a", long[:65], "auto", "docker"}) {
		testing.expectf(t, !valid_stored_name(bad), "stored name %q", bad)
	}
	testing.expect(t, valid_image("sha256:abc", 512) && valid_image(long[:512], 512) && valid_image(long[:1024], 1024))
	testing.expect(t, !valid_image(long[:513], 512) && !valid_image(long[:1025], 1024))
	for bad in ([]string{"", "-a", "a b", "a\n", "a\"", "é"}) {
		testing.expectf(t, !valid_image(bad, 512), "image %q", bad)
	}
	longest := strings.concatenate({"/", long[:4095]}, context.temp_allocator)
	testing.expect(t, valid_path(longest) && valid_path("/a b/c\"d"))
	over := strings.concatenate({"/", long[:4096]}, context.temp_allocator)
	for bad in ([]string{"", "/", "a/b", "/a/", "//a", "/a/./b", "/a/../b", "/a\tb", "/a\x7f", over}) {
		testing.expect(t, !valid_path(bad))
	}
}

@(test)
transitions_keep_references_and_order :: proc(t: ^testing.T) {
	s: Snapshot
	snapshot_init(&s)
	defer snapshot_destroy(&s)
	testing.expect_value(t, register(&s, "zed", podman("z:1"), false), Status.Ok)
	testing.expect_value(t, register(&s, "abc", podman("a:1"), false), Status.Ok)
	testing.expect_value(t, s.profiles[0].name, "abc")
	testing.expect_value(t, s.selected.kind, Default_Kind.None)
	testing.expect_value(t, register(&s, "abc", podman("a:2"), false), Status.Exists)
	testing.expect_value(t, s.profiles[0].target.image, "a:1")
	testing.expect_value(t, select_profile(&s, "nope"), Status.Unavailable)
	testing.expect_value(t, select_profile(&s, "abc"), Status.Ok)
	testing.expect_value(t, register(&s, "abc", Target{runtime = .Docker, image = "a:3"}, true), Status.Ok)
	testing.expect(t, is_selected(&s, "abc"))
	testing.expect_value(t, remove(&s, "zed", false), Status.Ok)
	testing.expect(t, is_selected(&s, "abc"))
	testing.expect_value(t, remove(&s, "abc", false), Status.Selected)
	testing.expect_value(t, len(s.profiles), 1)
	// The argument may alias the profile being removed.
	testing.expect_value(t, remove(&s, s.profiles[0].name, true), Status.Ok)
	testing.expect_value(t, s.selected.kind, Default_Kind.None)
	testing.expect_value(t, remove(&s, "abc", true), Status.Unavailable)
	testing.expect_value(t, select_target(&s, podman("c:1")), Status.Ok)
	testing.expect_value(t, register(&s, "abc", podman("a:1"), false), Status.Ok)
	testing.expect_value(t, remove(&s, "abc", false), Status.Ok)
	testing.expect_value(t, s.selected.target.image, "c:1")
	clear_default(&s)
	clear_default(&s)
	testing.expect_value(t, s.selected.kind, Default_Kind.None)
}

@(test)
capacity_admits_replacement_only :: proc(t: ^testing.T) {
	testing.expect_value(t, register_decision(false, false, MAX_PROFILES - 1), Status.Ok)
	testing.expect_value(t, register_decision(false, false, MAX_PROFILES), Status.Capacity)
	testing.expect_value(t, register_decision(false, true, MAX_PROFILES), Status.Capacity)
	testing.expect_value(t, register_decision(true, true, MAX_PROFILES), Status.Ok)
	testing.expect_value(t, register_decision(true, false, 1), Status.Exists)
}

@(test)
resolution_precedence :: proc(t: ^testing.T) {
	s: Snapshot
	snapshot_init(&s)
	defer snapshot_destroy(&s)
	_, status := resolve(&s, "", false, {})
	testing.expect_value(t, status, Resolution.No_Default)
	testing.expect_value(t, register(&s, "one", Target{runtime = .Podman, image = "p:1", runner_path = "/r/p"}, false), Status.Ok)
	testing.expect_value(t, register(&s, "two", Target{runtime = .Docker, image = "d:1"}, false), Status.Ok)
	testing.expect_value(t, register(&s, "pear", Target{runtime = .Apple_Container, image = "x:1", runner_path = "/r/c"}, false), Status.Ok)
	testing.expect_value(t, select_profile(&s, "one"), Status.Ok)

	got, ok := resolve(&s, "two", true, {profile = "one", has_profile = true, runtime = "bogus", has_runtime = true})
	testing.expect_value(t, ok, Resolution.Ok)
	testing.expect_value(t, got.image, "d:1")
	got, ok = resolve(&s, "", false, {image = "p:2", has_image = true})
	testing.expect_value(t, got.image, "p:2")
	testing.expect_value(t, got.runner_path, "/r/p")
	got, ok = resolve(&s, "", false, {runtime = "docker", has_runtime = true, image = "d:9", has_image = true})
	testing.expect_value(t, got.runtime, Runtime.Docker)
	testing.expect_value(t, got.runner_path, "")
	_, ok = resolve(&s, "", false, {runtime = "docker", has_runtime = true})
	testing.expect_value(t, ok, Resolution.Missing_Image)
	_, ok = resolve(&s, "", false, {profile = "one", has_profile = true, runtime = "docker", has_runtime = true})
	testing.expect_value(t, ok, Resolution.Runtime_Mismatch)
	_, ok = resolve(&s, "", false, {profile = "none", has_profile = true})
	testing.expect_value(t, ok, Resolution.Profile_Unavailable)
	_, ok = resolve(&s, "", false, {image = "-bad", has_image = true})
	testing.expect_value(t, ok, Resolution.Invalid_Image)
	_, ok = resolve(&s, "pear", true, {})
	testing.expect_value(t, ok, Resolution.Apple_Not_Admitted)
}

// Fails one chosen allocation and forwards the rest.
@(private = "file")
Failing :: struct {
	backing:   mem.Allocator,
	remaining: int,
}

@(private = "file")
failing_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	f := cast(^Failing)data
	if mode == .Alloc || mode == .Alloc_Non_Zeroed || mode == .Resize || mode == .Resize_Non_Zeroed {
		if f.remaining == 0 {return nil, .Out_Of_Memory}
		f.remaining -= 1
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old, old_size, loc)
}

@(test)
every_allocation_failure_leaves_a_whole_snapshot :: proc(t: ^testing.T) {
	// The tracking allocator of the test runner reports any partial allocation left behind.
	for budget in 0 ..< 32 {
		f := Failing{context.allocator, budget}
		s: Snapshot
		snapshot_init(&s, mem.Allocator{failing_proc, &f})
		defer snapshot_destroy(&s)
		status := register(&s, "one", Target{runtime = .Podman, image = "p:1", runner_path = "/r/p"}, false)
		if status != .Ok {
			testing.expect_value(t, status, Status.Out_Of_Memory)
			testing.expect_value(t, len(s.profiles), 0)
			continue
		}
		if select_profile(&s, "one") != .Ok {testing.expect_value(t, s.selected.kind, Default_Kind.None)}
		if select_target(&s, podman("c:1")) != .Ok {testing.expect(t, s.selected.kind != .Concrete)}
		if register(&s, "one", podman("p:2"), true) != .Ok {testing.expect_value(t, s.profiles[0].target.image, "p:1")}
	}
}
