package flowplan

import spec "../connectors/googledocs/spec"

// Values borrow the compiled plan. Operand descriptors are stored inline so
// projecting a view allocates nothing and does not return a stack slice.
Docs_View :: struct {
	version: u8,
	operation: spec.ID,
	account, input_sha256: string,
	operands: [spec.DOCS_OPERAND_LIMIT]spec.Operand,
	count: u8,
}

@(private)
Docs_Record :: struct {
	version: u8,
	operation: spec.ID,
	account, input_sha256: Span,
	options: [spec.DOCS_OPERAND_LIMIT]spec.Option,
	values: [spec.DOCS_OPERAND_LIMIT]Span,
	count: u8,
}

@(private, rodata)
DOCS_FIELDS := [4]string{"op", "version", "account", "operands"}

@(private)
DOCS_OPTIONS :: [7]spec.Option{
	.Document_Id, .Include_Tabs, .Suggestions, .Title, .Text, .Json, .Json_File,
}

@(private)
DOCS_INPUT_DIGEST :: "inputSha256"

docs_operation :: proc "contextless" (qualified: string) -> spec.ID {
	return spec.docs_lookup(qualified, true)
}

// The selection borrows the view's inline descriptors as well as the plan.
docs_selection :: proc(v: ^Docs_View) -> spec.Selection {
	if v == nil || v.count > len(v.operands) {return {}}
	return {v.version, v.operation, v.account, v.operands[:v.count], v.input_sha256}
}

docs_view_valid :: proc(v: Docs_View) -> bool {
	v := v
	s := docs_selection(&v)
	if !spec.docs_selection_valid(s) {return false}
	for operand in v.operands[v.count:] {
		if operand != {} {return false}
	}
	return true
}

@(private)
schema_docs :: proc(s: ^Schema, obj: u32) -> bool {
	f, operands: Fields
	names: [len(DOCS_OPTIONS)+1]string
	for option, i in DOCS_OPTIONS {names[i] = spec.docs_option_name(option)}
	names[len(DOCS_OPTIONS)] = DOCS_INPUT_DIGEST
	if !fields(s, obj, DOCS_FIELDS[:], len(DOCS_FIELDS), &f) ||
	   !positive(s, f.values[1], spec.VERSION) ||
	   !literal_text(s, f.values[2], 64) ||
	   !fields(s, f.values[3], names[:], 0, &operands) {return false}
	view := Docs_View{version = spec.VERSION, operation = docs_operation(decoded(s, f.values[0])),
	                  account = decoded(s, f.values[2])}
	if !spec.docs_account_valid(view.account) {return reject(s, f.values[2], .Invalid_Value)}
	for option, i in DOCS_OPTIONS {
		token := operands.values[i]
		if token == 0 {continue}
		if view.count == len(view.operands) {return reject(s, token, .Count_Limit)}
		if !literal_text(s, token, spec.docs_value_limit(option)) {return false}
		view.operands[view.count] = {option, decoded(s, token), false}
		view.count += 1
	}
	if digest := operands.values[len(DOCS_OPTIONS)]; digest != 0 {
		if !literal_text(s, digest, 64) {return false}
		view.input_sha256 = decoded(s, digest)
		if !spec.docs_hex_valid(view.input_sha256, 64) {return reject(s, digest, .Invalid_Value)}
	}
	return docs_view_valid(view) || reject(s, f.values[3], .Invalid_Value)
}

@(private)
lower_native_docs :: proc(s: ^Schema, obj: u32) -> Native_Operands {
	operands := lookup_member(s, obj, "operands")
	r := Docs_Record{
		version = spec.VERSION,
		operation = docs_operation(decoded(s, lookup_member(s, obj, "op"))),
		account = token_span(s.tape[lookup_member(s, obj, "account")]),
	}
	for option in DOCS_OPTIONS {
		if token := lookup_member(s, operands, spec.docs_option_name(option)); token != 0 {
			r.options[r.count], r.values[r.count] = option, token_span(s.tape[token])
			r.count += 1
		}
	}
	if token := lookup_member(s, operands, DOCS_INPUT_DIGEST); token != 0 {
		r.input_sha256 = token_span(s.tape[token])
	}
	return r
}

@(private)
native_docs_view :: proc(b: ^Backing, operands: ^Native_Operands) -> Native_View {
	r, ok := &operands^.(Docs_Record)
	if !ok || r.count > len(r.options) {return nil}
	v := Docs_View{version = r.version, operation = r.operation, account = material(b.pool, r.account),
	               input_sha256 = material(b.pool, r.input_sha256), count = r.count}
	for i in 0..<r.count {
		v.operands[i] = {r.options[i], material(b.pool, r.values[i]), false}
	}
	if !docs_view_valid(v) {return nil}
	return v
}
