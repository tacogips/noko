#+test
package cachepolicy

import "core:testing"

@(private = "file")
value_of :: proc(source: string) -> Value {
	value, ok := parse(source, context.temp_allocator)
	assert(ok)
	return value
}

@(private = "file")
shown :: proc(source: string, input: Value, limit := 1000) -> string {
	result, ok := render_string(source, input, limit, context.temp_allocator)
	if !ok {return "refused"}
	return canonical(result, context.temp_allocator)
}

@(test)
templates_insert_values_and_text :: proc(t: ^testing.T) {
	input := value_of(`{"a":{"b":[1,2]},"s":"x","n":null,"t":"{{s}}"}`)
	// A whole template keeps the JSON type.
	testing.expect_value(t, shown("{{a.b}}", input), `[1,2]`)
	testing.expect_value(t, shown(" {{ input.a }} ", input), `{"b":[1,2]}`)
	// An embedded one inserts text; null inserts nothing.
	testing.expect_value(t, shown("k-{{s}}-{{n}}-{{a.b}}", input), `"k-x--[1,2]"`)
	// Inserted data is not rendered again.
	testing.expect_value(t, shown("{{t}}", input), `"{{s}}"`)
	testing.expect_value(t, shown("<{{t}}>", input), `"<{{s}}>"`)
	for bad in ([]string{"{{missing}}", "a{{s", "a}}", "{{a..b}}", "{{s}}{{"}) {
		testing.expectf(t, shown(bad, input) == "refused", "admitted %q", bad)
	}
	testing.expect_value(t, shown("123{{s}}", input, 3), "refused")
}

@(test)
render_is_bounded_by_its_budget :: proc(t: ^testing.T) {
	input := value_of(`{"s":"abc"}`)
	config := value_of(`{"k":"{{s}}"}`)
	// Member name plus two, then the five bytes of "abc" with its quotes.
	budget := 8
	result, ok := render(config, input, &budget, 0, 100, context.temp_allocator)
	testing.expect(t, ok)
	testing.expect_value(t, canonical(result, context.temp_allocator), `{"k":"abc"}`)
	testing.expect_value(t, budget, 0)
	budget = 7
	_, ok = render(config, input, &budget, 0, 100, context.temp_allocator)
	testing.expect(t, !ok)
}
