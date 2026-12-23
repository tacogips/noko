package researchcli

import "core:strings"

// One JSON string literal. Input is valid UTF-8.
@(private)
json_string :: proc(b: ^strings.Builder, text: string) {
	digits := "0123456789abcdef"
	strings.write_byte(b, '"')
	for i in 0 ..< len(text) {
		c := text[i]
		switch c {
		case '"': strings.write_string(b, "\\\"")
		case '\\': strings.write_string(b, "\\\\")
		case '\n': strings.write_string(b, "\\n")
		case '\r': strings.write_string(b, "\\r")
		case '\t': strings.write_string(b, "\\t")
		case 0 ..< 0x20:
			strings.write_string(b, "\\u00")
			strings.write_byte(b, digits[c >> 4])
			strings.write_byte(b, digits[c & 0x0f])
		case:
			strings.write_byte(b, c)
		}
	}
	strings.write_byte(b, '"')
}

@(private)
json_strings :: proc(b: ^strings.Builder, items: []string) {
	strings.write_byte(b, '[')
	for item, i in items {
		if i > 0 {strings.write_byte(b, ',')}
		json_string(b, item)
	}
	strings.write_byte(b, ']')
}
