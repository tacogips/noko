#+test
package anydoc

import "core:testing"

@(test)
office_candidates :: proc(t: ^testing.T) {
	zip := [8]u8{'P', 'K', 3, 4, 20, 0, 0, 0}
	ole := [8]u8{0xd0, 0xcf, 0x11, 0xe0, 0xa1, 0xb1, 0x1a, 0xe1}
	text := [8]u8{'p', 'l', 'a', 'i', 'n', ' ', 't', 'x'}
	Row :: struct {
		name:          string,
		zip, compound: Format,
	}
	rows := [?]Row {
		{"a.docx", .Docx, .Docx},
		{"a.docm", .Docx, .Docx},
		{"a.pptx", .Pptx, .Pptx},
		{"a.pptm", .Pptx, .Pptx},
		{"a.ppsx", .Pptx, .Pptx},
		{"a.ppsm", .Pptx, .Pptx},
		{"a.xlsx", .Excel, .Excel},
		{"a.xlsm", .Excel, .Excel},
		{"a.xls", .Excel, .Excel},
		{"a.odt", .Odt, .Unknown},
		{"a.ods", .Ods, .Unknown},
		{"a.odp", .Odp, .Unknown},
		{"a.doc", .Unknown, .Doc},
		{"a.ppt", .Unknown, .Ppt},
		{"a.pps", .Unknown, .Ppt},
		{"a.pot", .Unknown, .Ppt},
		{"A.DOCX", .Docx, .Docx},
		{"Deck.PpT", .Unknown, .Ppt},
		{"v2.final.xlsx", .Excel, .Excel},
		{"a.xlsb", .Unknown, .Unknown},
		{"a.zip", .Unknown, .Unknown},
		{"docx", .Unknown, .Unknown},
		{"a.", .Unknown, .Unknown},
		{"a.docxx", .Unknown, .Unknown},
	}
	for row in rows {
		z, o, p := zip, ole, text
		testing.expectf(t, office_candidate(row.name, z[:]) == row.zip, "%s with a ZIP head", row.name)
		testing.expectf(t, office_candidate(row.name, o[:]) == row.compound, "%s with a compound head", row.name)
		testing.expectf(t, office_candidate(row.name, p[:]) == .Unknown, "%s with text", row.name)
		testing.expectf(t, office_candidate(row.name, z[:7]) == .Unknown, "%s with a short head", row.name)
	}
	// The pure layer itself still refuses both heads and never converts these formats.
	z := zip
	_, f := detect("a.docx", z[:])
	testing.expect(t, f == .Unsupported)
	testing.expect(t, !magic_matches(.Docx, z[:]))
}
