package flowplan

MAX_ENVIRONMENT_NAMES :: 4096
MAX_ENVIRONMENT_NAME_BYTES :: 128

@(private)
schema_environment :: proc(s: ^Schema, array: u32) -> bool {
	if s.tape[array].kind != .Array {return reject(s,array,.Wrong_Type)}
	for i := array+1; i < s.tape[array].next; i = s.tape[i].next {
		if s.environment_count == MAX_ENVIRONMENT_NAMES {return reject(s,i,.Count_Limit)}
		if s.tape[i].kind != .Text {return reject(s,i,.Wrong_Type)}
		if !valid_environment_name(decoded(s,i)) {return reject(s,i,.Invalid_Value)}
		s.environment_count += 1
	}
	return true
}

valid_environment_name :: proc(name: string) -> bool {
	if len(name) == 0 || len(name) > MAX_ENVIRONMENT_NAME_BYTES {return false}
	for i in 0 ..< len(name) {
		c := name[i]
		if c == '_' || c >= 'A' && c <= 'Z' || c >= 'a' && c <= 'z' {continue}
		if i == 0 || c < '0' || c > '9' {return false}
	}
	return true
}

@(private)
collect_environment :: proc(s: ^Schema, b: ^Backing, obj: u32) {
	array := lookup_member(s,obj,"requiredEnvironment")
	if array == 0 {return}
	for i := array+1; i < s.tape[array].next; i = s.tape[i].next {
		name := decoded(s,i)
		known := false
		for span in b.environment[:b.n_environment] {
			if material(s.pool,span) == name {known = true; break}
		}
		if known {continue}
		// The schema bounded occurrences across all declarations before merging.
		b.environment[b.n_environment] = token_span(s.tape[i])
		b.n_environment += 1
	}
}

// Names borrow the compiled plan. These declarations never set a child environment.
required_environment :: proc(p: ^Plan, i: u32) -> (string,bool) {
	b := backing(p)
	if b == nil || i >= b.n_environment {return "",false}
	return material(b.pool,b.environment[i]),true
}
