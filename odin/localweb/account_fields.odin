package localweb

Account_Field :: enum u8 {
	unobserved,
	absent,
	exact,
	wrong,
	duplicate,
}

Account_Fields :: struct {
	site, mode, dest:     Account_Field,
	authorization, riela: bool,
}

// Observe the complete parsed header slice. Borrow names and values only
// during the call and return scalar facts by value.
account_fetch_fields :: proc(headers: []Header) -> Account_Fields {
	RIELA_PREFIX :: "X-Riela-"
	fields := Account_Fields{site = .absent, mode = .absent, dest = .absent}
	for header in headers {
		if eq_fold(header.name, "Sec-Fetch-Site") {
			fields.site = account_fetch_field(fields.site, header.value, "same-origin")
		} else if eq_fold(header.name, "Sec-Fetch-Mode") {
			fields.mode = account_fetch_field(fields.mode, header.value, "same-origin")
		} else if eq_fold(header.name, "Sec-Fetch-Dest") {
			fields.dest = account_fetch_field(fields.dest, header.value, "empty")
		} else if eq_fold(header.name, "Authorization") {
			fields.authorization = true
		} else if len(header.name) >= len(RIELA_PREFIX) &&
		          eq_fold(header.name[:len(RIELA_PREFIX)], RIELA_PREFIX) {
			fields.riela = true
		}
	}
	return fields
}

@(private = "file")
account_fetch_field :: proc(prior: Account_Field, value, expected: string) -> Account_Field {
	if prior != .absent {return .duplicate}
	return .exact if value == expected else .wrong
}
