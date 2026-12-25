// The restricted GraphQL text of `noko calendar graphql`: one root field, no
// arguments, aliases, directives or fragments. The selection filters nothing.
package connector_calendar

MAX_QUERY :: 65_536
MAX_QUERY_DEPTH :: 16

@(private)
is_letter :: proc "contextless" (c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_'
}

@(private)
is_word :: proc "contextless" (c: u8) -> bool {
	return is_letter(c) || (c >= '0' && c <= '9')
}

// The single root field, borrowed from input.
root_field :: proc(input: string) -> (string, bool) {
	if len(input) > MAX_QUERY {return "", false}
	i, depth := 0, 0
	root := ""
	finished := false
	for i < len(input) {
		c := input[i]
		switch c {
		case ' ', '\t', '\n', '\f', '\r', ',':
			i += 1
		case '#':
			for i < len(input) && input[i] != '\n' {i += 1}
		case '{':
			if finished {return "", false}
			depth += 1
			if depth > MAX_QUERY_DEPTH {return "", false}
			i += 1
		case '}':
			if depth == 0 {return "", false}
			depth -= 1
			i += 1
			if depth == 0 {finished = true}
		case:
			if !is_letter(c) {return "", false}
			start := i
			for i < len(input) && is_word(input[i]) {i += 1}
			word := input[start:i]
			if (len(word) >= 2 && word[:2] == "__") || word == "fragment" {return "", false}
			if depth == 0 {
				if finished || word != "query" {return "", false}
			} else if depth == 1 {
				if root != "" {return "", false}
				root = word
			}
		}
	}
	if !finished || depth != 0 || root == "" {return "", false}
	return root, true
}
