package localweb

Account_Head_Inputs :: struct {
	peer_loopback:        bool,
	announced:            u64,
	cookie_field_present: bool,
}

// Observe the supplied scalars and Cookie field presence in a parsed head.
// Borrow the header slice and its names through return and return facts by value.
account_head_inputs :: proc(headers: []Header, peer_loopback: bool, announced: u64) -> Account_Head_Inputs {
	inputs := Account_Head_Inputs{
		peer_loopback = peer_loopback,
		announced = announced,
	}
	for header in headers {
		if eq_fold(header.name, "Cookie") {
			inputs.cookie_field_present = true
		}
	}
	return inputs
}
