package localweb

Account_Authority_Fields :: struct {
	host, origin: Account_Field,
}

// Observe a complete parsed header slice against the prepared listener port.
// Borrow the slice and backing bytes only through return.
account_authority_fields :: proc(headers: []Header, port: u16) -> Account_Authority_Fields {
	fields := Account_Authority_Fields{host = .absent, origin = .absent}
	for header in headers {
		if eq_fold(header.name, "Host") {
			if fields.host != .absent {
				fields.host = .duplicate
			} else {
				fields.host = .exact if names_port(header.value, "localhost:", port) else .wrong
			}
		} else if eq_fold(header.name, "Origin") {
			if fields.origin != .absent {
				fields.origin = .duplicate
			} else {
				fields.origin = .exact if names_port(header.value, "http://localhost:", port) else .wrong
			}
		}
	}
	return fields
}
