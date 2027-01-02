#+test
package flowcore

// Expected values are typed by hand. Nothing here derives them from the code
// under test.

import "core:fmt"
import "core:strings"
import "core:testing"

@(private = "file")
refusal_of :: proc(source: string) -> Call_Refusal {
	rows: [MAX_CALL_PARAMETERS]Call_Row
	pool := make([]u8, max(len(source), 1))
	defer delete(pool)
	n, why := call_object(transmute([]u8)source, &rows, pool)
	if why != .None && n != 0 {return .None} // a refusal gives no row
	return why
}

@(test)
call_objects_bind_by_name :: proc(t: ^testing.T) {
	source := ` { "a" : "x\u0041" , "b":[1, 2], "c": true, "d\u0041":{"k": " s "} } `
	rows: [MAX_CALL_PARAMETERS]Call_Row
	pool: [128]u8
	n, why := call_object(transmute([]u8)source, &rows, pool[:])
	testing.expect_value(t, why, Call_Refusal.None)
	want := [?][2]string{{"a", "xA"}, {"b", "[1,2]"}, {"c", "true"}, {"dA", `{"k":" s "}`}}
	if !testing.expect_value(t, n, len(want)) {return}
	for w, i in want {
		testing.expect_value(t, string(pool[rows[i].name.off:][:rows[i].name.len]), w[0])
		testing.expect_value(t, string(pool[rows[i].value.off:][:rows[i].value.len]), w[1])
	}
	testing.expect_value(t, refusal_of(`{}`), Call_Refusal.None)
}

@(test)
call_object_refusals_name_their_rule :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	members :: proc(count: int) -> string {
		b := strings.builder_make(context.temp_allocator)
		strings.write_byte(&b, '{')
		for i in 0 ..< count {
			if i > 0 {strings.write_byte(&b, ',')}
			fmt.sbprintf(&b, `"p%d":1`, i)
		}
		strings.write_byte(&b, '}')
		return strings.to_string(b)
	}
	value :: proc(bytes: int) -> string {
		return strings.concatenate({`{"a":"`, strings.repeat("x", bytes, context.temp_allocator), `"}`}, context.temp_allocator)
	}
	name :: proc(bytes: int) -> string {
		return strings.concatenate({`{"`, strings.repeat("n", bytes, context.temp_allocator), `":1}`}, context.temp_allocator)
	}
	testing.expect_value(t, refusal_of(``), Call_Refusal.Json)
	testing.expect_value(t, refusal_of(`{`), Call_Refusal.Json)
	testing.expect_value(t, refusal_of(`[]`), Call_Refusal.Object)
	testing.expect_value(t, refusal_of(`"a"`), Call_Refusal.Object)
	testing.expect_value(t, refusal_of(members(64)), Call_Refusal.None)
	testing.expect_value(t, refusal_of(members(65)), Call_Refusal.Count)
	testing.expect_value(t, refusal_of(`{"a":1,"\u0061":2}`), Call_Refusal.Name)
	testing.expect_value(t, refusal_of(`{"":1}`), Call_Refusal.Name)
	testing.expect_value(t, refusal_of(name(128)), Call_Refusal.None)
	testing.expect_value(t, refusal_of(name(129)), Call_Refusal.Name)
	testing.expect_value(t, refusal_of(`{"a":""}`), Call_Refusal.Value)
	testing.expect_value(t, refusal_of(`{"a":"x\u0000"}`), Call_Refusal.Value)
	testing.expect_value(t, refusal_of(value(4096)), Call_Refusal.None)
	testing.expect_value(t, refusal_of(value(4097)), Call_Refusal.Value)
	// A pool shorter than the text is refused before anything is read.
	rows: [MAX_CALL_PARAMETERS]Call_Row
	pool: [4]u8
	source := `{"a":1}`
	_, why := call_object(transmute([]u8)source, &rows, pool[:])
	testing.expect_value(t, why, Call_Refusal.Json)
}
