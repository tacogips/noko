package connector_registry

// This is a help block limit, independent of the family's request bounds.
SOCIAL_HELP_BLOCK_CAP :: 8192

// Returns only complete, validated social registrations. The fixed keys also
// preserve the extension order independently of init order.
social_families :: proc "contextless" () -> ([Social_Family]^Family, bool) {
	families: [Social_Family]^Family
	if table_validate(&table) != .None {return {}, false}
	for family in table.rows[:table.n] {
		if family.social != nil {
			families[social_family(family.id)] = family
		}
	}
	return families, true
}

@(private)
social_token :: proc "contextless" (text: string) -> bool {
	if text == "" {return false}
	for c, i in transmute([]u8)text {
		if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') {continue}
		if i == 0 || (c != '-' && c != '_' && c != '.') {return false}
		if c == '.' && (i == len(text)-1 || text[i-1] == '.') {return false}
	}
	return true
}

@(private)
social_id_matches :: proc "contextless" (qualified, family, name: string) -> bool {
	PREFIX :: "noko.connector."
	if len(qualified) < len(PREFIX) || qualified[:len(PREFIX)] != PREFIX {return false}
	tail := qualified[len(PREFIX):]
	return len(tail) > len(family) && tail[:len(family)] == family &&
	       tail[len(family)] == '.' && tail[len(family)+1:] == name
}

@(private)
social_example_prefix :: proc "contextless" (text, family, name: string) -> bool {
	PREFIX :: "noko connector "
	if len(text) < len(PREFIX) || text[:len(PREFIX)] != PREFIX {return false}
	tail := text[len(PREFIX):]
	if len(tail) <= len(family) || tail[:len(family)] != family || tail[len(family)] != ' ' {return false}
	op := tail[len(family)+1:]
	return len(op) > len(name) && op[:len(name)] == name && op[len(name)] == ' '
}

@(private)
social_text :: proc "contextless" (text: string, allow_lines: bool) -> bool {
	for c in transmute([]u8)text {
		if c == '\n' && allow_lines {continue}
		if c < ' ' || c == 127 {return false}
	}
	return true
}

@(private)
social_row_valid :: proc "contextless" (family: string, row: Social_Operation, op: Operation) -> bool {
	if op.effect > .Delete || op.id != row.name || !social_token(row.name) ||
	   !social_id_matches(row.id, family, row.name) ||
	   row.result <= .Invalid || row.result > .Text ||
	   !social_example_prefix(row.syntax, family, row.name) ||
	   !social_example_prefix(row.example, family, row.name) ||
	   (row.example2 != "" && !social_example_prefix(row.example2, family, row.name)) ||
	   row.effect == "" || row.rights == "" || row.limits == "" {
		return false
	}
	// Reserve the space for labels, fixed fields and line breaks.
	remaining := SOCIAL_HELP_BLOCK_CAP - 512
	for field in ([?]string{row.id, row.name, row.syntax, row.example, row.example2, row.effect, row.rights, row.limits}) {
		if len(field) > remaining || !social_text(field, false) {return false}
		remaining -= len(field)
	}
	return true
}

@(private)
social_metadata_valid :: proc "contextless" (family: ^Family) -> bool {
	kind := social_family(family.id)
	meta := family.social
	if kind == .Invalid {return meta == nil}
	if meta == nil || family.any_host || family.configured_host ||
	   len(meta.operations) != len(family.operations) ||
	   meta.guide == "" || len(meta.guide) > SOCIAL_HELP_BLOCK_CAP ||
	   !social_text(meta.guide, true) {
		return false
	}
	for row, i in meta.operations {
		if !social_row_valid(family.id, row, family.operations[i]) {return false}
	}
	for command, i in meta.commands {
		if len(command.words) == 0 {return false}
		for word in command.words {
			if !social_token(word) {return false}
		}
		alias_found := command.operation == ""
		for operation in family.operations {
			if command.words[0] == operation.id {return false}
			if command.operation == operation.id {alias_found = true}
		}
		if !alias_found {return false}
		for prior in meta.commands[:i] {
			if social_words_match(prior.words, command.words) ||
			   social_words_match(command.words, prior.words) {return false}
		}
	}
	return true
}

// Match an exact, tokenized prefix. The family parser owns the remaining argv.
social_words_match :: proc "contextless" (argv, words: []string) -> bool {
	if len(words) == 0 || len(argv) < len(words) {return false}
	for word, i in words {
		if argv[i] != word {return false}
	}
	return true
}
