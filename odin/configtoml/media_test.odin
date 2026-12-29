#+test
package configtoml

import "core:mem"
import "core:strings"
import "core:testing"

@(test)
media_apple_local_requires_both_flags_and_exact_pins :: proc(t: ^testing.T) {
	pin :: "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
	config :: "[sandbox.apple_container]\nenabled = true\n[media.apple_local]\nenabled = true\n" +
	          "cli_sha256 = \"" + pin + "\"\nhelper_sha256 = \"" + pin + "\"\n" +
	          "kernel_sha256 = \"" + pin + "\"\ninit_sha256 = \"" + pin + "\"\n"
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	document, parsed := parse_toml(config, a)
	if !testing.expect(t, parsed) {return}
	pins, accepted := media_apple_local(document)
	testing.expect(t, accepted && pins.cli[0] == 1 && pins.cli[31] == 0xef &&
		pins.cli == pins.helper && pins.cli == pins.kernel && pins.cli == pins.init)
	source := config
	for mutation in ([6][2]string{
		{"enabled = true\n[media.apple_local]", "[media.apple_local]"},
		{"[media.apple_local]\nenabled = true", "[media.apple_local]\nenabled = false"},
		{"cli_sha256", "cli_path"},
		{"init_sha256 = \"" + pin + "\"\n", ""},
		{"kernel_sha256 = \"" + pin, "kernel_sha256 = \"0123456789ABCDEF0123456789abcdef0123456789abcdef0123456789abcdef"},
		{"helper_sha256 = \"" + pin, "helper_sha256 = \"0000000000000000000000000000000000000000000000000000000000000000"},
	}) {
		start := strings.index(config, mutation[0])
		if !testing.expect(t, start >= 0) {return}
		text, alloc := strings.concatenate({source[:start], mutation[1], source[start + len(mutation[0]):]}, a)
		if !testing.expect(t, alloc == nil) {return}
		tree, valid := parse_toml(text, a)
		if !testing.expect(t, valid) {return}
		_, allowed := media_apple_local(tree)
		testing.expectf(t, !allowed, "accepted invalid pin/opt-in %q", mutation[0])
	}
}
