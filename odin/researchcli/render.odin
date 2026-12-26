package researchcli

import "core:mem"
import "core:strings"

// One JSON or text output. failed stays set from the first write that did not
// fit, and nothing is written after it, so a later successful growth cannot
// leave a hole. A caller checks failed once, before it commits or prints.
@(private)
Out :: struct {
	text:   strings.Builder,
	failed: bool,
}

@(private)
out_make :: proc(allocator: mem.Allocator) -> (o: Out) {
	builder, err := strings.builder_make(allocator)
	if err != nil {return Out{failed = true}}
	return Out{text = builder}
}

@(private)
out_release :: proc(o: ^Out) {
	strings.builder_destroy(&o.text)
}

@(private)
out_string :: proc(o: ^Out) -> string {
	return strings.to_string(o.text)
}

@(private)
put :: proc(o: ^Out, s: string) {
	if !o.failed && strings.write_string(&o.text, s) != len(s) {o.failed = true}
}

// One JSON string literal. Input is valid UTF-8.
@(private)
json_string :: proc(o: ^Out, text: string) {
	digits := "0123456789abcdef"
	put(o, `"`)
	plain := 0 // start of the run not yet written
	for i in 0 ..< len(text) {
		c := text[i]
		if c >= 0x20 && c != '"' && c != '\\' {continue}
		put(o, text[plain:i])
		plain = i + 1
		switch c {
		case '"': put(o, `\"`)
		case '\\': put(o, `\\`)
		case '\n': put(o, `\n`)
		case '\r': put(o, `\r`)
		case '\t': put(o, `\t`)
		case:
			escape := [6]u8{'\\', 'u', '0', '0', digits[c >> 4], digits[c & 0x0f]}
			put(o, string(escape[:]))
		}
	}
	put(o, text[plain:])
	put(o, `"`)
}

@(private)
json_strings :: proc(o: ^Out, items: []string) {
	put(o, "[")
	for item, i in items {
		if i > 0 {put(o, ",")}
		json_string(o, item)
	}
	put(o, "]")
}
