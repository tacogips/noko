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

// The top of a document that scan accepted. Depth 1 is inside the document,
// depth 2 inside the "requests" list and depth 3 inside one request.
@(private)
inspect :: proc(data: []u8, batch: Batch) -> Shape {
	text := strings.trim(string(data), " \t\r\n")
	if len(text) < 2 {return {}}
	s := Shape {
		object = text[0] == '{' && text[len(text) - 1] == '}',
		array  = text[0] == '[' && text[len(text) - 1] == ']',
		plain  = true,
	}
	if !s.object && !s.array {return {}}
	s.rows = s.array
	options, lists, names, depth := 0, 0, 0, 0
	good, wanted, inside := true, false, false
	last: json.Token
	t := json.make_tokenizer(text, .JSON)
	for {
		k, terr := json.get_token(&t)
		if k.kind == .EOF || terr != .None {break}
		opens := k.kind == .Open_Brace || k.kind == .Open_Bracket
		closes := k.kind == .Close_Brace || k.kind == .Close_Bracket
		item := !closes && k.kind != .Comma
		if wanted {
			wanted = false
			inside = k.kind == .Open_Bracket
			good &&= inside
		} else if inside && depth == 2 && item {
			good &&= k.kind == .Open_Brace
			names = 0
		}
		if s.array && depth == 1 && item && k.kind != .Open_Bracket {s.rows = false}
		if k.kind == .Colon && s.object && depth == 1 {
			if strings.index_byte(last.text, '\\') >= 0 {s.plain = false}
			switch last.text {
			case `"valueInputOption"`:
				options += 1
			case `"requests"`:
				lists += 1
				wanted = true
			}
		} else if k.kind == .Colon && inside && depth == 3 {
			names += 1
			good &&= known_request(batch, last.text)
		}
		if opens {depth += 1}
		if closes {
			if inside && depth == 3 && names != 1 {good = false}
			depth -= 1
			if depth == 1 {inside = false}
		}
		last = k
	}
	if options > 1 || lists > 1 {s.plain = false}
	s.option = options > 0
	s.requests = lists == 1 && good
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
document_body :: proc(r: ^Request, o: Option, b: ^strings.Builder) -> Outcome {
	c := &COMMANDS[r.op]
	owned: []u8
	defer delete(owned)
	data := transmute([]u8)r.values[o] // lifetime: the arguments, which the caller of run owns
	if o == .Input_File || o == .Json_File {
		read, st := read_input(r.values[o], INPUT_LIMIT)
		if st == .Invalid_Argument {return bad_body("The input must be a regular file.")}
		if st != .Ok {return {status = st}}
		owned, data = read, read
	}
	found, err := scan(data, "")
	delete(found.next)
	if err != nil {return {status = .Memory}}
	if !found.valid || found.nodes > MAX_NODES {
		return bad_body("The content must be valid JSON with at most 16384 values.")
	}
	shape := inspect(data, c.batch)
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
compose_body :: proc(r: ^Request, b: ^strings.Builder) -> Outcome {
	c := &COMMANDS[r.op]
	for o in r.seen & DOCUMENTS {return document_body(r, o, b)}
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
build_body :: proc(r: ^Request, b: ^strings.Builder) -> Outcome {
	if COMMANDS[r.op].change == .Delete {return {status = .Ok}}
	o := compose_body(r, b)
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
