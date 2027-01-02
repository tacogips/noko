package knowledgecli

import sink "../knowledgesink"

// Fixed values survive release of the source and consent images.
Handover_Capture :: struct {
	library, notebook: [256]u8,
	library_len, notebook_len: int,
	consent: sink.Consent,
}

Handover_Error :: enum u8 { Refused, None, Busy, IO }

// Returned strings borrow the capture.
handover_destination :: proc(c: ^Handover_Capture) -> sink.Destination {
	return {string(c.library[:c.library_len]), string(c.notebook[:c.notebook_len])}
}
