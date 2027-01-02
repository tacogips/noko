#+test
package nodecataloglocal

import "core:mem/virtual"
import "core:strings"
import "core:testing"

@(private = "file")
check :: proc(t: ^testing.T, data: string, want: Parse_Error, loc := #caller_location) {
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	_, err := parse_json(data, virtual.arena_allocator(&arena))
	testing.expect_value(t, err, want, loc = loc)
}

@(test)
test_json_grammar_is_strict :: proc(t: ^testing.T) {
	check(t, `{"a":[1,-2.5e3,true,false,null,"é\ud83d\ude00"]}`, .None)
	for bad in ([]string{``, `{`, `{}x`, `{"a":1,}`, `[1,]`, `01`, `1.`, `{"a" 1}`, `{a:1}`, `"\ud800"`, `"\udc00"`, `"\x"`, "\"a\nb\"", "\"\xff\"", `tru`}) {
		check(t, bad, .Invalid)
	}
}

@(test)
test_json_duplicate_keys_are_ambiguous :: proc(t: ^testing.T) {
	check(t, `{"id":"a","id":"b"}`, .Invalid)
	check(t, `{"id":"a","\u0069d":"b"}`, .Invalid)
}

@(test)
test_json_depth_bound :: proc(t: ^testing.T) {
	open := strings.repeat("[", MAX_DEPTH + 1)
	close := strings.repeat("]", MAX_DEPTH + 1)
	defer delete(open)
	defer delete(close)
	exact := strings.concatenate({open[1:], close[1:]})
	over := strings.concatenate({open, close})
	defer delete(exact)
	defer delete(over)
	check(t, exact, .None)
	check(t, over, .Limit)
}
