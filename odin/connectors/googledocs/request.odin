// The URL of a request. Caller text enters it only as a checked id or percent
// encoded, so it cannot add a segment, a field or a host. Pure.
package connector_googledocs

import google "../google"

// The pinned HTTP client refuses a request line over 8 KiB (MAX_LINE_BYTES). A
// URL of this length always fits into one, with the method and version.
@(private)
URL_LIMIT :: 8 * 1024 - 64

@(private)
QUERY_NAMES := #partial [Option]string {
	.Drive_Id     = "driveId",
	.Range        = "ranges",
	.Include_Tabs = "includeTabsContent",
	.Suggestions  = "suggestionsViewMode",
	.Query        = "q",
	.Page_Size    = "pageSize",
	.Page_Token   = "pageToken",
	.Mime_Type    = "mimeType",
	.Value_Input    = "valueInputOption",
	.Add_Parents    = "addParents",
	.Remove_Parents = "removeParents",
}

@(private)
in_path :: proc(c: ^Command, o: Option) -> bool {
	for id in c.ids {
		if id == o {return true}
	}
	return false
}

@(private)
separate :: proc(w: ^google.Writer, first: ^bool) {
	google.put(w, first^ ? "?" : "&")
	first^ = false
}

@(private)
query_field :: proc(w: ^google.Writer, first: ^bool, name, value: string) {
	separate(w, first)
	google.put(w, name)
	google.put(w, "=")
	google.put_encoded(w, value)
}

// URLs built on this thread; only tests count.
@(private, thread_local)
url_builds: int

// Writes into buffer and returns the used part; false when it does not fit.
// cursor, when not empty, takes the place of --page-token.
@(private)
build_url :: proc(r: ^Request, cursor: string, buffer: []u8) -> (string, bool) {
	when ODIN_TEST {url_builds += 1}
	c := &COMMANDS[r.op]
	w := google.Writer{buffer = buffer}
	google.put(&w, "https://")
	google.put(&w, c.host)
	next, start := 0, 0
	for i in 0 ..< len(c.path) {
		if c.path[i] != '*' {continue}
		google.put(&w, c.path[start:i])
		start = i + 1
		option := c.ids[next]
		next += 1
		// An id is already limited to unreserved characters; a range is free text.
		encode := option == .Range
		when MUTANT == "raw_segment" {
			encode = false
		}
		if encode {
			google.put_encoded(&w, r.values[option])
		} else {
			google.put(&w, r.values[option])
		}
	}
	google.put(&w, c.path[start:])

	first := true
	for name, o in QUERY_NAMES {
		if name == "" || o == .Page_Token || o not_in r.seen || o in c.fields || in_path(c, o) {continue}
		query_field(&w, &first, name, r.values[o])
	}
	if .Paged in c.traits {
		token := cursor != "" ? cursor : r.values[.Page_Token]
		if token != "" {query_field(&w, &first, QUERY_NAMES[.Page_Token], token)}
	}
	if c.fixed != "" {
		separate(&w, &first)
		google.put(&w, c.fixed)
	}
	if c.with_drive != "" && .Drive_Id in r.seen {
		separate(&w, &first)
		google.put(&w, c.with_drive)
	}
	if w.full {return "", false}
	return string(buffer[:w.n]), true
}
