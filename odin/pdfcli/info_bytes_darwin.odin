#+build darwin
package pdfcli

// Narrow entry for the connector host. It runs the same checks as `noko pdf info` on an
// owned snapshot the caller already read: size bounds, header window, native load with
// quieted diagnostics, page count bound, version and exactly one checked release, whose
// failure withholds a success. It opens no path
// and writes nothing. The caller keeps ownership of `bytes`.
Info_Outcome :: struct {
	stop:  Stop, // .None on success
	pages: u32,
	major: i32,
	minor: i32,
}

info_of_bytes :: proc(bytes: []u8) -> Info_Outcome {
	return info_with(real_host(), bytes)
}

// A success is returned only after the document was released cleanly. `bytes`
// stays borrowed for the call.
@(private)
info_with :: proc(host: Host, bytes: []u8) -> Info_Outcome {
	if len(bytes) == 0 {return {stop = .Input_Empty}}
	if len(bytes) > MAX_INPUT_BYTES {return {stop = .Input_Too_Large}}
	if !has_pdf_header(bytes) {return {stop = .Invalid_Pdf}}
	doc, facts := host.load(host.ctx, bytes, false)
	switch facts.status {
	case .Invalid:
		return {stop = .Invalid_Pdf}
	case .Encrypted:
		return {stop = .Encrypted}
	case .No_Memory:
		return {stop = .No_Memory}
	case .Ok:
	}
	outcome := info_judge(facts)
	if !release_document(host, &doc) && outcome.stop == .None {
		return {stop = .Native_Failed}
	}
	return outcome
}

@(private = "file")
info_judge :: proc(facts: Doc_Facts) -> Info_Outcome {
	if facts.page_count == 0 {return {stop = .Invalid_Pdf}}
	if facts.page_count > MAX_DOC_PAGES {return {stop = .Too_Many_Pages}}
	if facts.major < 0 || facts.major > 99 || facts.minor < 0 || facts.minor > 99 {return {stop = .Native_Failed}}
	return {pages = u32(facts.page_count), major = facts.major, minor = facts.minor}
}
