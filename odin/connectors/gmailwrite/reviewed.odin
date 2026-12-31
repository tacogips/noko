package connector_gmailwrite

import "core:mem"
import intent "intent"

REVIEWED_MAIL_LIMIT :: 64 * 1024
REVIEWED_BODY_LIMIT :: intent.BODY_LIMIT

// Prepare the one supported draft shape from caller-owned stdin bytes.
// The returned exact request belongs to a and must be wiped before release.
prepare_reviewed :: proc(data: []u8, a: mem.Allocator) -> ([]u8, Trouble) {
	if len(data) == 0 || len(data) > REVIEWED_MAIL_LIMIT {return nil, {.Mail_Json, ""}}
	scratch := Scrub{backing = context.allocator}
	defer scrub_destroy(&scratch)
	// lifetime: decoded mail and MIME are used only while scratch is alive.
	work := scrub_allocator(&scratch)
	context.temp_allocator = work
	mail, trouble := parse_mail(data, true, true, work)
	if trouble.problem != .None {return nil, trouble}
	mime, problem := mime_build(&mail, "", work)
	if problem.problem != .None {return nil, problem}
	if len(mime) >= MAX_JSON_MIME {return nil, {.Too_Large, ""}}
	body, frozen := payload_build(mime, "", true, work)
	if frozen.problem != .None {return nil, frozen}
	if len(body) > REVIEWED_BODY_LIMIT {return nil, {.Too_Large, ""}}
	out, err := make([]u8, len(body), a)
	if err != nil {return nil, out_of_memory()}
	copy(out, body)
	return out, {}
}
