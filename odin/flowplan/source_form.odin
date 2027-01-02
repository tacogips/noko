package flowplan

// Positive recognition of the one older durable form, on the bounded validated
// structure and before any compilation. It selects a compiler and accepts
// nothing. The older finite compiler still validates the whole grammar.
import "core:mem"

// Old_Wait is a noko-local-v1 source whose only question is at one transition
// target with exactly item, prompt and response. Everything else is Other and
// takes the strict typed compiler, including every ambiguous or damaged input.
Source_Form :: enum u8 {Other, Old_Wait, Out_Of_Memory}

@(private)
Form_Scan :: struct {
	tokens: [65536]Token,
	pool: [1048576]u8,
}

source_form :: proc(source: []u8, a: mem.Allocator) -> Source_Form {
	if len(source) == 0 || len(source) > 1048576 {return .Other}
	w, err := new(Form_Scan, a)
	if err != nil {return .Out_Of_Memory}
	defer {
		mem.zero_item(w)
		free(w, a)
	}
	result := scan(source, w.pool[:len(source)], w.tokens[:])
	if result.code != .None {return .Other}
	s := Schema{pool = w.pool[:len(source)], tape = w.tokens[:result.count]}
	return .Old_Wait if old_wait(&s) else .Other
}

// The value token of the only member called name. Zero with a zero count means
// absent. A repeated decoded key reports its count so the caller fails closed.
@(private)
only_member :: proc(s: ^Schema, obj: u32, name: string) -> (value: u32, count: int) {
	if s.tape[obj].kind != .Object {return 0, 0}
	for key := obj+1; key < s.tape[obj].next; key = s.tape[key+1].next {
		if decoded(s, key) != name {continue}
		value = key+1
		count += 1
	}
	return
}

@(private)
old_wait :: proc(s: ^Schema) -> bool {
	format, formats := only_member(s, 0, "format")
	if formats != 1 || s.tape[format].kind != .Text || decoded(s, format) != "noko-local-v1" {return false}
	edges, lists := only_member(s, 0, "transitions")
	if lists != 1 || s.tape[edges].kind != .Array {return false}
	found := 0
	for i := edges+1; i < s.tape[edges].next; i = s.tape[i].next {
		target, targets := only_member(s, i, "target")
		if targets > 1 {return false}
		if targets == 0 {continue}
		decl, decls := only_member(s, target, "fanoutDecl")
		if decls > 1 {return false}
		if decls == 0 {continue}
		question, questions := only_member(s, decl, "question")
		if questions == 0 {continue}
		if questions != 1 || s.tape[question].kind != .Object {return false}
		members := 0
		for key := question+1; key < s.tape[question].next; key = s.tape[key+1].next {
			members += 1
		}
		_, items := only_member(s, question, "item")
		_, prompts := only_member(s, question, "prompt")
		_, responses := only_member(s, question, "response")
		if members != 3 || items != 1 || prompts != 1 || responses != 1 {return false}
		found += 1
	}
	return found == 1
}
