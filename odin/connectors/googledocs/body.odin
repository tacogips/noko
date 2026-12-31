// The JSON body of a change: built from options, or a document of the caller
// that is checked and sent as written (noko-gdocs-write.md, section 5). Pure
// apart from reading the input file and the caller's allocator.
package connector_googledocs

import "core:encoding/json"
import "core:strings"
import google "../google"

@(private)
Batch :: enum u8 {
	None,
	Docs,
	Sheets,
}

// The request names of core/src/catalog.rs of the Rust version, sorted.
@(private)
DOCS_REQUESTS := [?]string{
	"addDocumentTab", "createFooter", "createFootnote", "createHeader", "createNamedRange", "createParagraphBullets",
	"deleteContentRange", "deleteFooter", "deleteHeader", "deleteNamedRange", "deleteParagraphBullets",
	"deletePositionedObject", "deleteTab", "deleteTableColumn", "deleteTableRow", "insertDate", "insertInlineImage",
	"insertPageBreak", "insertPerson", "insertRichLink", "insertSectionBreak", "insertTable", "insertTableColumn",
	"insertTableRow", "insertText", "mergeTableCells", "pinTableHeaderRows", "replaceAllText", "replaceImage",
	"replaceNamedRangeContent", "unmergeTableCells", "updateDocumentStyle", "updateDocumentTabProperties",
	"updateNamedStyle", "updateParagraphStyle", "updateSectionStyle", "updateTableCellStyle",
	"updateTableColumnProperties", "updateTableRowStyle", "updateTextStyle",
}
@(private)
SHEETS_REQUESTS := [?]string{
	"addBanding", "addChart", "addConditionalFormatRule", "addDataSource", "addDimensionGroup", "addFilterView",
	"addNamedRange", "addProtectedRange", "addSheet", "addSlicer", "addTable", "appendCells", "appendDimension",
	"autoFill", "autoResizeDimensions", "cancelDataSourceRefresh", "clearBasicFilter", "copyPaste",
	"createDeveloperMetadata", "cutPaste", "deleteBanding", "deleteConditionalFormatRule", "deleteDataSource",
	"deleteDeveloperMetadata", "deleteDimension", "deleteDimensionGroup", "deleteDuplicates", "deleteEmbeddedObject",
	"deleteFilterView", "deleteNamedRange", "deleteProtectedRange", "deleteRange", "deleteSheet", "deleteTable",
	"duplicateFilterView", "duplicateSheet", "findReplace", "insertDimension", "insertRange", "mergeCells",
	"moveDimension", "pasteData", "randomizeRange", "refreshDataSource", "repeatCell", "setBasicFilter",
	"setDataValidation", "sortRange", "textToColumns", "trimWhitespace", "unmergeCells", "updateBanding",
	"updateBorders", "updateCells", "updateChartSpec", "updateConditionalFormatRule", "updateDataSource",
	"updateDeveloperMetadata", "updateDimensionGroup", "updateDimensionProperties", "updateEmbeddedObjectBorder",
	"updateEmbeddedObjectPosition", "updateFilterView", "updateNamedRange", "updateProtectedRange",
	"updateSheetProperties", "updateSlicerSpec", "updateSpreadsheetProperties", "updateTable",
}

// The options that hold a whole document.
@(private)
DOCUMENTS :: bit_set[Option]{.Input_File, .Json, .Json_File, .Json_Values, .Values}

// The member of each option in a body; written in the order of the enum.
@(private)
BODY_NAMES := #partial [Option]string {
	.Mime_Type    = "mimeType",
	.Title        = "title",
	.Name         = "name",
	.Parent_Id    = "parents",
	.Destination  = "destinationSpreadsheetId",
	.Content      = "content",
	.Action       = "action",
	.Type         = "type",
	.Role         = "role",
	.Email        = "emailAddress",
	.Domain       = "domain",
	.Keep_Forever = "keepForever",
	.Publish      = "published",
}

// The target of each confirming option. The default .Account means none.
@(private)
CONFIRMS := #partial [Option]Option {
	.Confirm_Spreadsheet = .Spreadsheet_Id,
	.Confirm_Range       = .Range,
	.Confirm_File        = .File_Id,
	.Confirm_Permission  = .Permission_Id,
	.Confirm_Comment     = .Comment_Id,
	.Confirm_Reply       = .Reply_Id,
	.Confirm_Revision    = .Revision_Id,
}

@(private)
Shape :: struct {
	object, array: bool,
	rows:          bool, // an array that holds only arrays
	plain:         bool, // no top level name has an escape; the two names below occur at most once
	option:        bool, // a top level "valueInputOption"
	requests:      bool, // one "requests" list; each item is an object with one known name
}

@(private)
known_request :: proc(batch: Batch, quoted: string) -> bool {
	when MUTANT == "names_unchecked" {
		return true
	}
	names: []string
	switch batch {
	case .None:
	case .Docs:   names = DOCS_REQUESTS[:]
	case .Sheets: names = SHEETS_REQUESTS[:]
	}
	if len(quoted) < 2 {return false}
	for name in names {
		if name == quoted[1:len(quoted) - 1] {return true}
	}
	return false
}

// The shape of a document, taken token by token in the walk of scan. Depth 1 is
// inside the document, depth 2 inside the "requests" list and depth 3 inside one
// request.
@(private)
Walk :: struct {
	batch:                         Batch,
	shape:                         Shape,
	options, lists, names, depth:  int,
	good, wanted, inside:          bool,
	last:                          json.Token,
}

@(private)
walk_open :: proc(data: []u8, batch: Batch) -> Walk {
	w := Walk{batch = batch, good = true}
	text := strings.trim(string(data), " \t\r\n")
	if len(text) < 2 {return w}
	w.shape = {
		object = text[0] == '{' && text[len(text) - 1] == '}',
		array  = text[0] == '[' && text[len(text) - 1] == ']',
		plain  = true,
	}
	w.shape.rows = w.shape.array
	return w
}

@(private)
walk_step :: proc(w: ^Walk, k: json.Token) {
	if !w.shape.object && !w.shape.array {return}
	opens := k.kind == .Open_Brace || k.kind == .Open_Bracket
	closes := k.kind == .Close_Brace || k.kind == .Close_Bracket
	item := !closes && k.kind != .Comma
	if w.wanted {
		w.wanted = false
		w.inside = k.kind == .Open_Bracket
		w.good &&= w.inside
	} else if w.inside && w.depth == 2 && item {
		w.good &&= k.kind == .Open_Brace
		w.names = 0
	}
	if w.shape.array && w.depth == 1 && item && k.kind != .Open_Bracket {w.shape.rows = false}
	if k.kind == .Colon && w.shape.object && w.depth == 1 {
		if strings.index_byte(w.last.text, '\\') >= 0 {w.shape.plain = false}
		switch w.last.text {
		case `"valueInputOption"`:
			w.options += 1
		case `"requests"`:
			w.lists += 1
			w.wanted = true
		}
	} else if k.kind == .Colon && w.inside && w.depth == 3 {
		w.names += 1
		w.good &&= known_request(w.batch, w.last.text)
	}
	if opens {w.depth += 1}
	if closes {
		if w.inside && w.depth == 3 && w.names != 1 {w.good = false}
		w.depth -= 1
		if w.depth == 1 {w.inside = false}
	}
	w.last = k
}

// The shape of a document that scan accepted; all false when it is neither an
// object nor a list.
@(private)
walk_close :: proc(w: ^Walk) -> Shape {
	s := w.shape
	if !s.object && !s.array {return {}}
	if w.options > 1 || w.lists > 1 {s.plain = false}
	s.option = w.options > 0
	s.requests = w.lists == 1 && w.good
	return s
}

// The text as a JSON string; false when the builder could not grow. The exact
// length is reserved first, so no byte can be lost on the way.
@(private)
emit_string :: proc(b: ^strings.Builder, text: string) -> bool {
	size := 2
	for i in 0 ..< len(text) {
		switch c := text[i]; {
		case c == '"' || c == '\\' || c == '\n': size += 2
		case c < 0x20:                           size += 6
		case:                                    size += 1
		}
	}
	if reserve(&b.buf, len(b.buf) + size) != nil {return false}
	google.write_json_string(b, text)
	return true
}

@(private)
bad_body :: proc(detail: string) -> Outcome {
	return {status = .Invalid_Argument, detail = detail}
}

// A document from a file or an argument, checked and written into b.
@(private)
document_body :: proc(r: ^Request, o: Option, b: ^strings.Builder, verified: Maybe([]u8) = nil) -> Outcome {
	c := &COMMANDS[r.op]
	owned: []u8
	defer delete(owned)
	data := transmute([]u8)r.values[o] // lifetime: the arguments, which the caller of run owns
	if input, present := verified.?; present {
		data = input
	} else if o == .Input_File || o == .Json_File {
		read, st := read_input(r.values[o], INPUT_LIMIT)
		if st == .Invalid_Argument {return bad_body("The input must be a regular file.")}
		if st != .Ok {return {status = st}}
		owned, data = read, read
	}
	walk := walk_open(data, c.batch)
	found, err := scan(data, "", paged = false, walk = &walk)
	if err != nil {return {status = .Memory}}
	if !found.valid || found.nodes > MAX_NODES {
		return bad_body("The content must be valid JSON with at most 16384 values.")
	}
	shape := walk_close(&walk)
	if (!shape.object && !shape.array) || !shape.plain {
		return bad_body("The content must start with an object or a list and write each top name once, without escapes.")
	}
	text := strings.trim(string(data), " \t\r\n")
	ok := true
	switch {
	case c.batch != .None:
		if !shape.requests {
			return bad_body(`A batch body needs one "requests" list whose items each have exactly one known request name.`)
		}
		ok = emit(b, text)
	case .Major_Dimension in c.optional && shape.array:
		if !shape.rows {return bad_body("A list of values must hold only lists, one for each row.")}
		dimension := .Major_Dimension in r.seen ? r.values[.Major_Dimension] : "ROWS"
		ok = emit(b, `{"majorDimension":"`) && emit(b, dimension) && emit(b, `","values":`) && emit(b, text) && emit(b, "}")
	case !shape.object || o == .Values || .Major_Dimension in r.seen:
		return bad_body("The content must be an object; --values and --major-dimension go with a list of rows only.")
	case .Value_Input in c.fields:
		if shape.option == (.Value_Input in r.seen) {
			return bad_body("Give valueInputOption in the file or with --value-input-option, exactly one of them.")
		}
		if shape.option {
			ok = emit(b, text)
			break
		}
		// {} counts one value, the object itself.
		ok = emit(b, `{"valueInputOption":"`) && emit(b, r.values[.Value_Input]) && emit(b, found.nodes == 1 ? `"` : `",`) && emit(b, text[1:])
	case:
		ok = emit(b, text)
	}
	return {status = ok ? .Ok : .Memory}
}

@(private)
compose_body :: proc(r: ^Request, b: ^strings.Builder, verified: Maybe([]u8) = nil) -> Outcome {
	c := &COMMANDS[r.op]
	for o in r.seen & DOCUMENTS {return document_body(r, o, b, verified)}
	ok := true
	if .Text in r.seen {
		ok = emit(b, `{"requests":[{"insertText":{"text":`) && emit_string(b, r.values[.Text]) && emit(b, `,"endOfSegmentLocation":{}}}]}`)
		return {status = ok ? .Ok : .Memory}
	}
	ok = emit(b, "{")
	if c.wrap != "" {ok = ok && emit(b, `"`) && emit(b, c.wrap) && emit(b, `":{`)}
	first := true
	for name, o in BODY_NAMES {
		if name == "" || o not_in c.fields || o not_in r.seen {continue}
		ok = ok && (first || emit(b, ",")) && emit(b, `"`) && emit(b, name) && emit(b, `":`)
		first = false
		#partial switch o {
		case .Keep_Forever, .Publish:
			ok = ok && emit(b, "true")
		case .Parent_Id:
			ok = ok && emit(b, "[") && emit_string(b, r.values[o]) && emit(b, "]")
		case:
			ok = ok && emit_string(b, r.values[o])
		}
	}
	if c.constant != "" {ok = ok && (first || emit(b, ",")) && emit(b, c.constant)}
	ok = ok && emit(b, c.wrap != "" ? "}}" : "}")
	return {status = ok ? .Ok : .Memory}
}

// Writes the body of a change into b, which the caller owns. A DELETE has none.
@(private)
build_body :: proc(r: ^Request, b: ^strings.Builder, verified: Maybe([]u8) = nil) -> Outcome {
	if COMMANDS[r.op].change == .Delete {return {status = .Ok}}
	o := compose_body(r, b, verified)
	if o.status == .Ok && strings.builder_len(b^) > INPUT_LIMIT {return {status = .Input_Too_Large}}
	return o
}

// The first thing that is wrong with the options of a change, or "".
@(private)
write_problem :: proc(r: ^Request) -> string {
	c := &COMMANDS[r.op]
	for target, o in CONFIRMS {
		if target == .Account || o not_in r.seen {continue}
		differs := r.values[o] != r.values[target]
		when MUTANT == "confirm_ignored" {
			differs = false
		}
		if differs {return "A --confirm option must repeat the value that it confirms."}
	}
	if c.one_of != {} && card(c.one_of & r.seen) != 1 {
		return "Give the content with exactly one option. Run: noko gdocs --help"
	}
	if c.any_of != {} && c.any_of & r.seen == {} {return "There is nothing to change. Run: noko gdocs --help"}
	if .Type in r.seen {
		kind := r.values[.Type]
		if (kind == "user" || kind == "group") != (.Email in r.seen) {return "--email goes with --type user or group."}
		if (kind == "domain") != (.Domain in r.seen) {return "--domain goes with --type domain."}
		if (kind == "domain" || kind == "anyone") && .Acknowledge_Broad not_in r.seen {
			return "Sharing with a domain or with anyone needs --acknowledge-broad-access."
		}
	}
	return ""
}
