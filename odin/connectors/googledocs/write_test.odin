#+test
// The changes: routes and bodies, arguments, guards, documents, batch request
// names, the upload step and the failures. Expected values are written by hand
// from section 5 of noko-gdocs-write.md and the Rust tests at 3c7ee38. The loop
// over the parts and all sockets are in tests/google_docs/write_check.py.
package connector_googledocs

import "core:os"
import "core:strings"
import "core:testing"
import google "../google"
import transport "../transport"

@(private = "file")
RANGE :: "A 1!B2:C/3?x=1&y"
@(private = "file")
RANGE_ENCODED :: "A%201%21B2%3AC%2F3%3Fx%3D1%26y"
@(private = "file")
D :: "https://docs.googleapis.com/v1/documents"
@(private = "file")
S :: "https://sheets.googleapis.com/v4/spreadsheets"
@(private = "file")
V :: "https://www.googleapis.com/drive/v3"
@(private = "file")
SAD :: "?supportsAllDrives=true"

// The files that the lines name, by their placeholder.
@(private = "file")
FILES := [?][2]string {
	{"F_DOC", `{"title":"x"}`},
	{"F_SHEETS", `{"requests":[{"addSheet":{}}]}`},
	{"F_VALUES", `{"values":[[2]]}`},
	{"F_DATA", `{"data":[]}`},
	{"F_OPTION", `{"valueInputOption":"USER_ENTERED","data":[]}`},
	{"F_RANGES", `{"ranges":["A1"]}`},
	{"F_FILTERS", `{"dataFilters":[]}`},
}

@(private = "file")
Change_Case :: struct {
	line, url, body: string,
}

// The first row has every option, the second the required ones only.
@(private = "file")
CHANGES := #partial [Operation][2]Change_Case {
	.Document_Create = {
		{"document create --title My", D, `{"title":"My"}`},
		{"document create --json-file F_DOC", D, `{"title":"x"}`},
	},
	.Document_Update = {
		{"document batch-update --document-id d1 --text Hi", D + "/d1:batchUpdate",
		 `{"requests":[{"insertText":{"text":"Hi","endOfSegmentLocation":{}}}]}`},
		{`document batch-update --document-id d1 --json {"requests":[{"insertText":{}}]}`, D + "/d1:batchUpdate",
		 `{"requests":[{"insertText":{}}]}`},
	},
	.Spreadsheet_Create = {
		{"spreadsheet create --title Q", S, `{"properties":{"title":"Q"}}`},
		{"spreadsheet create --title Q", S, `{"properties":{"title":"Q"}}`},
	},
	.Spreadsheet_Update = {
		{"spreadsheet batch-update --spreadsheet-id s1 --confirm-spreadsheet-id s1 --input-file F_SHEETS",
		 S + "/s1:batchUpdate", `{"requests":[{"addSheet":{}}]}`},
		{"spreadsheet batch-update --spreadsheet-id s1 --confirm-spreadsheet-id s1 --input-file F_SHEETS",
		 S + "/s1:batchUpdate", `{"requests":[{"addSheet":{}}]}`},
	},
	.Sheet_Copy = {
		{"sheet copy-to --spreadsheet-id s1 --sheet-id 7 --destination-spreadsheet-id s2", S + "/s1/sheets/7:copyTo",
		 `{"destinationSpreadsheetId":"s2"}`},
		{"sheet copy-to --spreadsheet-id s1 --sheet-id 7 --destination-spreadsheet-id s2", S + "/s1/sheets/7:copyTo",
		 `{"destinationSpreadsheetId":"s2"}`},
	},
	.Values_Append = {
		{"values append --spreadsheet-id s1 --range RANGE --value-input-option USER_ENTERED --major-dimension COLUMNS --json-values [[1]]",
		 S + "/s1/values/" + RANGE_ENCODED + ":append?valueInputOption=USER_ENTERED",
		 `{"majorDimension":"COLUMNS","values":[[1]]}`},
		{`values append --spreadsheet-id s1 --range A1 --value-input-option RAW --values [["a",1]]`,
		 S + "/s1/values/A1:append?valueInputOption=RAW", `{"majorDimension":"ROWS","values":[["a",1]]}`},
	},
	.Values_Update = {
		{"values update --spreadsheet-id s1 --range RANGE --value-input-option RAW --major-dimension ROWS --values [[3]]",
		 S + "/s1/values/" + RANGE_ENCODED + "?valueInputOption=RAW", `{"majorDimension":"ROWS","values":[[3]]}`},
		{"values update --spreadsheet-id s1 --range A1 --value-input-option RAW --input-file F_VALUES",
		 S + "/s1/values/A1?valueInputOption=RAW", `{"values":[[2]]}`},
	},
	.Values_Clear = {
		{"values clear --spreadsheet-id s1 --range RANGE --confirm-range RANGE",
		 S + "/s1/values/" + RANGE_ENCODED + ":clear", `{}`},
		{"values clear --spreadsheet-id s1 --range A1 --confirm-range A1", S + "/s1/values/A1:clear", `{}`},
	},
	.Values_Batch_Update = {
		{"values batch-update --spreadsheet-id s1 --input-file F_DATA --value-input-option RAW",
		 S + "/s1/values:batchUpdate", `{"valueInputOption":"RAW","data":[]}`},
		{"values batch-update --spreadsheet-id s1 --input-file F_OPTION", S + "/s1/values:batchUpdate",
		 `{"valueInputOption":"USER_ENTERED","data":[]}`},
	},
	.Values_Batch_Clear = {
		{"values batch-clear --spreadsheet-id s1 --input-file F_RANGES --confirm-clear", S + "/s1/values:batchClear",
		 `{"ranges":["A1"]}`},
		{"values batch-clear --spreadsheet-id s1 --input-file F_RANGES --confirm-clear", S + "/s1/values:batchClear",
		 `{"ranges":["A1"]}`},
	},
	.Values_Filter_Clear = {
		{"values batch-clear-by-data-filter --spreadsheet-id s1 --input-file F_FILTERS --confirm-clear",
		 S + "/s1/values:batchClearByDataFilter", `{"dataFilters":[]}`},
		{"values batch-clear-by-data-filter --spreadsheet-id s1 --input-file F_FILTERS --confirm-clear",
		 S + "/s1/values:batchClearByDataFilter", `{"dataFilters":[]}`},
	},
	.Values_Filter_Update = {
		{"values batch-update-by-data-filter --spreadsheet-id s1 --input-file F_DATA --value-input-option RAW",
		 S + "/s1/values:batchUpdateByDataFilter", `{"valueInputOption":"RAW","data":[]}`},
		{"values batch-update-by-data-filter --spreadsheet-id s1 --input-file F_OPTION",
		 S + "/s1/values:batchUpdateByDataFilter", `{"valueInputOption":"USER_ENTERED","data":[]}`},
	},
	.Folders_Create = {
		{"folders create --name Box --parent-id root", V + "/files" + SAD,
		 `{"name":"Box","parents":["root"],"mimeType":"application/vnd.google-apps.folder"}`},
		{"folders create --name Box --parent-id root", V + "/files" + SAD,
		 `{"name":"Box","parents":["root"],"mimeType":"application/vnd.google-apps.folder"}`},
	},
	.Files_Upload = {
		{"files upload --input f --name r.pdf --parent-id root --mime-type application/pdf --max-bytes 5",
		 "https://www.googleapis.com/upload/drive/v3/files?supportsAllDrives=true&uploadType=resumable",
		 `{"mimeType":"application/pdf","name":"r.pdf","parents":["root"]}`},
		{"files upload --input f --name r.pdf --parent-id root --mime-type application/pdf",
		 "https://www.googleapis.com/upload/drive/v3/files?supportsAllDrives=true&uploadType=resumable",
		 `{"mimeType":"application/pdf","name":"r.pdf","parents":["root"]}`},
	},
	.Files_Copy = {
		{"files copy --file-id f1 --confirm-file-id f1 --name n --parent-id p", V + "/files/f1/copy" + SAD,
		 `{"name":"n","parents":["p"]}`},
		{"files copy --file-id f1 --confirm-file-id f1", V + "/files/f1/copy" + SAD, `{}`},
	},
	.Files_Rename = {
		{"files rename --file-id f1 --confirm-file-id f1 --name n", V + "/files/f1" + SAD, `{"name":"n"}`},
		{"files rename --file-id f1 --confirm-file-id f1 --name n", V + "/files/f1" + SAD, `{"name":"n"}`},
	},
	.Files_Move = {
		{"files move --file-id f1 --confirm-file-id f1 --add-parents a,b --remove-parents c",
		 V + "/files/f1?addParents=a%2Cb&removeParents=c&supportsAllDrives=true", `{}`},
		{"files move --file-id f1 --confirm-file-id f1 --remove-parents c",
		 V + "/files/f1?removeParents=c&supportsAllDrives=true", `{}`},
	},
	.Files_Trash = {
		{"files trash --file-id f1 --confirm-file-id f1", V + "/files/f1" + SAD, `{"trashed":true}`},
		{"files trash --file-id f1 --confirm-file-id f1", V + "/files/f1" + SAD, `{"trashed":true}`},
	},
	.Files_Untrash = {
		{"files untrash --file-id f1 --confirm-file-id f1", V + "/files/f1" + SAD, `{"trashed":false}`},
		{"files untrash --file-id f1 --confirm-file-id f1", V + "/files/f1" + SAD, `{"trashed":false}`},
	},
	.Files_Delete = {
		{"files delete --file-id f1 --confirm-file-id f1 --acknowledge-permanent-delete", V + "/files/f1" + SAD, ""},
		{"files delete --file-id f1 --confirm-file-id f1 --acknowledge-permanent-delete", V + "/files/f1" + SAD, ""},
	},
	.Permissions_Create = {
		{"permissions create --file-id f1 --type user --role writer --email a@b.test --acknowledge-broad-access",
		 V + "/files/f1/permissions" + SAD, `{"type":"user","role":"writer","emailAddress":"a@b.test"}`},
		{"permissions create --file-id f1 --type domain --role commenter --domain example.test --acknowledge-broad-access",
		 V + "/files/f1/permissions" + SAD, `{"type":"domain","role":"commenter","domain":"example.test"}`},
	},
	.Permissions_Update = {
		{"permissions update --file-id f1 --permission-id p1 --confirm-permission-id p1 --role reader",
		 V + "/files/f1/permissions/p1" + SAD, `{"role":"reader"}`},
		{"permissions update --file-id f1 --permission-id p1 --confirm-permission-id p1 --role reader",
		 V + "/files/f1/permissions/p1" + SAD, `{"role":"reader"}`},
	},
	.Permissions_Delete = {
		{"permissions delete --file-id f1 --permission-id p1 --confirm-permission-id p1",
		 V + "/files/f1/permissions/p1" + SAD, ""},
		{"permissions delete --file-id f1 --permission-id p1 --confirm-permission-id p1",
		 V + "/files/f1/permissions/p1" + SAD, ""},
	},
	.Comments_Create = {
		{"comments create --file-id f1 --content C", V + "/files/f1/comments?fields=%2A", `{"content":"C"}`},
		{"comments create --file-id f1 --content C", V + "/files/f1/comments?fields=%2A", `{"content":"C"}`},
	},
	.Comments_Update = {
		{"comments update --file-id f1 --comment-id c1 --confirm-comment-id c1 --content C",
		 V + "/files/f1/comments/c1?fields=%2A", `{"content":"C"}`},
		{"comments update --file-id f1 --comment-id c1 --confirm-comment-id c1 --content C",
		 V + "/files/f1/comments/c1?fields=%2A", `{"content":"C"}`},
	},
	.Comments_Delete = {
		{"comments delete --file-id f1 --comment-id c1 --confirm-comment-id c1", V + "/files/f1/comments/c1", ""},
		{"comments delete --file-id f1 --comment-id c1 --confirm-comment-id c1", V + "/files/f1/comments/c1", ""},
	},
	.Replies_Create = {
		{"replies create --file-id f1 --comment-id c1 --content ok --action resolve",
		 V + "/files/f1/comments/c1/replies?fields=%2A", `{"content":"ok","action":"resolve"}`},
		{"replies create --file-id f1 --comment-id c1 --content ok", V + "/files/f1/comments/c1/replies?fields=%2A",
		 `{"content":"ok"}`},
	},
	.Replies_Update = {
		{"replies update --file-id f1 --comment-id c1 --reply-id r1 --confirm-reply-id r1 --content C",
		 V + "/files/f1/comments/c1/replies/r1?fields=%2A", `{"content":"C"}`},
		{"replies update --file-id f1 --comment-id c1 --reply-id r1 --confirm-reply-id r1 --content C",
		 V + "/files/f1/comments/c1/replies/r1?fields=%2A", `{"content":"C"}`},
	},
	.Replies_Delete = {
		{"replies delete --file-id f1 --comment-id c1 --reply-id r1 --confirm-reply-id r1",
		 V + "/files/f1/comments/c1/replies/r1", ""},
		{"replies delete --file-id f1 --comment-id c1 --reply-id r1 --confirm-reply-id r1",
		 V + "/files/f1/comments/c1/replies/r1", ""},
	},
	.Revisions_Update = {
		{"revisions update --file-id f1 --revision-id n1 --confirm-revision-id n1 --keep-forever --publish",
		 V + "/files/f1/revisions/n1", `{"keepForever":true,"published":true}`},
		{"revisions update --file-id f1 --revision-id n1 --confirm-revision-id n1 --publish",
		 V + "/files/f1/revisions/n1", `{"published":true}`},
	},
}

// The words of a line; placeholders become the range or a path. The result
// lives in the temporary allocator.
@(private = "file")
words :: proc(line, dir: string) -> []string {
	out := strings.split(line, " ", context.temp_allocator)
	for &word in out {
		if word == "RANGE" {word = RANGE}
		for file in FILES {
			if word == file[0] {word = strings.concatenate({dir, "/", file[0]}, context.temp_allocator)}
		}
	}
	return out
}

// A folder that holds the files of FILES; remove it with os.remove_all.
@(private = "file")
files_folder :: proc(t: ^testing.T) -> string {
	dir, err := os.make_directory_temp("", "gdocs-write-*", context.temp_allocator)
	testing.expect(t, err == nil)
	for file in FILES {
		path := strings.concatenate({dir, "/", file[0]}, context.temp_allocator)
		testing.expect(t, os.write_entire_file(path, file[1]) == nil)
	}
	return dir
}

@(private = "file")
input_path :: proc(t: ^testing.T, dir, text: string) -> string {
	path := strings.concatenate({dir, "/input.json"}, context.temp_allocator)
	testing.expect(t, os.write_entire_file(path, text) == nil)
	return path
}

// The status of the body of one command, and the body itself.
@(private = "file")
body_of :: proc(t: ^testing.T, args: []string, loc := #caller_location) -> (Status, string) {
	r, parsed := cli_parse(args)
	testing.expectf(t, parsed == .Ok, "%q: %v", args, parsed, loc = loc)
	b: strings.Builder
	defer strings.builder_destroy(&b)
	o := build_body(&r, &b)
	return o.status, strings.clone(strings.to_string(b), context.temp_allocator)
}

@(test)
write_routes :: proc(t: ^testing.T) {
	dir := files_folder(t)
	defer os.remove_all(dir)
	buffer := make([]u8, URL_LIMIT, context.temp_allocator)
	changes := 0
	for rows, op in CHANGES {
		testing.expectf(t, (rows[0].line != "") == (COMMANDS[op].change != .None), "%v: a row for each change only", op)
		if rows[0].line == "" {continue}
		changes += 1
		for row in rows {
			r, parsed := cli_parse(words(row.line, dir))
			testing.expectf(t, parsed == .Ok, "%s: %v", row.line, parsed)
			testing.expect_value(t, r.op, op)
			testing.expect_value(t, write_problem(&r), "")
			url, fits := build_url(&r, "", buffer)
			testing.expect(t, fits)
			testing.expect_value(t, url, row.url)
			b: strings.Builder
			defer strings.builder_destroy(&b)
			o := build_body(&r, &b)
			testing.expectf(t, o.status == .Ok, "%s: %v %s", row.line, o.status, o.detail)
			testing.expect_value(t, strings.to_string(b), row.body)
		}
	}
	testing.expect_value(t, changes, 30)
}

@(test)
write_arguments :: proc(t: ^testing.T) {
	expect :: proc(t: ^testing.T, line: string, want: Parsed, loc := #caller_location) {
		_, got := cli_parse(words(line, "d"))
		testing.expectf(t, got == want, "%s: got %v, want %v", line, got, want, loc = loc)
	}
	// One wrong word for each closed list.
	expect(t, "values append --spreadsheet-id s1 --range A1 --value-input-option raw --values [[1]]", .Usage)
	expect(t, "values append --spreadsheet-id s1 --range A1 --value-input-option RAW --major-dimension rows --values [[1]]", .Usage)
	expect(t, "replies create --file-id f1 --comment-id c1 --content x --action done", .Usage)
	expect(t, "permissions create --file-id f1 --type public --role reader", .Usage)
	expect(t, "permissions create --file-id f1 --type anyone --role owner", .Usage)
	MOVE :: "files move --file-id f1 --confirm-file-id f1 --add-parents "
	expect(t, MOVE + "a,b", .Ok)
	expect(t, MOVE + "a,,b", .Usage)
	expect(t, MOVE + ",a", .Usage)
	expect(t, MOVE + "a,", .Usage)
	UPLOAD :: "files upload --input f --name n --parent-id p --mime-type t/u --max-bytes "
	r, parsed := cli_parse(words(UPLOAD + "67108864", "d"))
	testing.expect_value(t, parsed, Parsed.Ok)
	testing.expect_value(t, r.max_bytes, u64(67108864))
	expect(t, UPLOAD + "67108865", .Usage)
	expect(t, UPLOAD + "0", .Usage)
	expect(t, "values batch-clear --spreadsheet-id s1 --input-file f --confirm-clear=1", .Usage)
	expect(t, "values clear --spreadsheet-id s1 --range . --confirm-range .", .Usage)
	expect(t, "files delete --file-id f1 --confirm-file-id f1 --acknowledge-permanent-delete=true", .Usage)
	expect(t, "document get --document-id d1 --title x", .Usage)

	// Leaving out any option of a required-only line is refused, by the parser
	// or by write_problem.
	for rows in CHANGES {
		if rows[1].line == "" {continue}
		args := words(rows[1].line, "d")
		for i in 2 ..< len(args) {
			if !strings.has_prefix(args[i], "--") {continue}
			width := i + 1 < len(args) && !strings.has_prefix(args[i + 1], "--") ? 2 : 1
			rest := make([dynamic]string, 0, len(args), context.temp_allocator)
			append(&rest, ..args[:i])
			append(&rest, ..args[i + width:])
			q, got := cli_parse(rest[:])
			testing.expectf(t, got == .Usage || (got == .Ok && write_problem(&q) != ""), "%s without %s", rows[1].line, args[i])
		}
	}

	long := strings.repeat("x", 8 * 1024 + 1, context.temp_allocator)
	_, got := cli_parse({"comments", "create", "--file-id", "f1", "--content", long})
	testing.expect_value(t, got, Parsed.Ok)
}

@(test)
guards :: proc(t: ^testing.T) {
	CONFIRM :: "A --confirm option must repeat the value that it confirms."
	ONE :: "Give the content with exactly one option. Run: noko gdocs --help"
	NOTHING :: "There is nothing to change. Run: noko gdocs --help"
	EMAIL :: "--email goes with --type user or group."
	DOMAIN :: "--domain goes with --type domain."
	BROAD :: "Sharing with a domain or with anyone needs --acknowledge-broad-access."
	SHARE :: "permissions create --file-id f1 --role reader --type "
	for c in ([]struct {
		line, want: string,
	} {
		// Each confirming option, with a value that differs in the last byte.
		{"spreadsheet batch-update --spreadsheet-id s1 --confirm-spreadsheet-id s2 --input-file f", CONFIRM},
		{"values clear --spreadsheet-id s1 --range A1 --confirm-range A2", CONFIRM},
		{"files trash --file-id f1 --confirm-file-id f2", CONFIRM},
		{"permissions delete --file-id f1 --permission-id p1 --confirm-permission-id p2", CONFIRM},
		{"comments delete --file-id f1 --comment-id c1 --confirm-comment-id c2", CONFIRM},
		{"replies delete --file-id f1 --comment-id c1 --reply-id r1 --confirm-reply-id r2", CONFIRM},
		{"revisions update --file-id f1 --revision-id n1 --confirm-revision-id n2 --publish", CONFIRM},
		{"document create", ONE},
		{"document create --title a --json {}", ONE},
		{"document batch-update --document-id d1", ONE},
		{"document batch-update --document-id d1 --text a --json {}", ONE},
		{"values update --spreadsheet-id s1 --range A1 --value-input-option RAW", ONE},
		{"files move --file-id f1 --confirm-file-id f1", NOTHING},
		{"revisions update --file-id f1 --revision-id n1 --confirm-revision-id n1", NOTHING},
		{SHARE + "user", EMAIL},
		{SHARE + "group", EMAIL},
		{SHARE + "anyone --email a@b.test --acknowledge-broad-access", EMAIL},
		{SHARE + "domain --acknowledge-broad-access", DOMAIN},
		{SHARE + "user --email a@b.test --domain b.test", DOMAIN},
		{SHARE + "domain --domain b.test", BROAD},
		{SHARE + "anyone", BROAD},
	}) {
		r, parsed := cli_parse(words(c.line, "d"))
		testing.expectf(t, parsed == .Ok, "%s: %v", c.line, parsed)
		testing.expectf(t, write_problem(&r) == c.want, "%s: %q", c.line, write_problem(&r))
		out, err: strings.Builder
		defer strings.builder_destroy(&out)
		defer strings.builder_destroy(&err)
		testing.expect_value(t, run(nil, &r, &out, &err), 2)
		testing.expect_value(t, strings.builder_len(out), 0)
	}

	for line in ([]string {
		"files rename --file-id f1 --confirm-file-id f1 --name n --expected-modified-time t --dry-run",
		"files delete --file-id f1 --confirm-file-id f1 --acknowledge-permanent-delete --expected-modified-time t",
		"permissions update --file-id f1 --permission-id p1 --confirm-permission-id p1 --role reader --expected-role x",
		"permissions delete --file-id f1 --permission-id p1 --confirm-permission-id p1 --expected-role x --dry-run",
	}) {
		r, parsed := cli_parse(words(line, "d"))
		testing.expect_value(t, parsed, Parsed.Ok)
		out, err: strings.Builder
		defer strings.builder_destroy(&out)
		defer strings.builder_destroy(&err)
		testing.expect_value(t, run(nil, &r, &out, &err), 5)
		testing.expect_value(t, strings.to_string(err),
			`{"error":{"code":"COMMAND_UNAVAILABLE","message":"noko cannot check --expected-modified-time or --expected-role yet. Nothing was changed."}}` + "\n")
	}
}

@(test)
documents :: proc(t: ^testing.T) {
	dir := files_folder(t)
	defer os.remove_all(dir)
	VALUES :: []string{"values", "update", "--spreadsheet-id", "s1", "--range", "A1", "--value-input-option", "RAW"}
	join :: proc(a: []string, b: ..string) -> []string {
		out := make([dynamic]string, 0, len(a) + len(b), context.temp_allocator)
		append(&out, ..a)
		append(&out, ..b)
		return out[:]
	}
	st, body := body_of(t, join(VALUES, "--json-values", "[[1]]"))
	testing.expect_value(t, st, Status.Ok)
	testing.expect_value(t, body, `{"majorDimension":"ROWS","values":[[1]]}`)
	st, body = body_of(t, join(VALUES, "--json-values", `{"values":[[1]]}`))
	testing.expect_value(t, st, Status.Ok)
	testing.expect_value(t, body, `{"values":[[1]]}`)
	for extra in ([][]string {
		{"--major-dimension", "ROWS", "--json-values", `{"values":[[1]]}`},
		{"--values", `{"a":1}`},
		{"--values", "[1,2]"},
		{"--values", "[[1],2]"},
		{"--json-values", "\ufeff[[1]]"},
		{"--json-values", "not json"},
		{"--json-values", "1"},
	}) {
		st, _ = body_of(t, join(VALUES, ..extra))
		testing.expectf(t, st == .Invalid_Argument, "%q: %v", extra, st)
	}

	BATCH :: []string{"values", "batch-update", "--spreadsheet-id", "s1", "--input-file"}
	empty := input_path(t, dir, "{}")
	st, body = body_of(t, join(BATCH, empty, "--value-input-option", "RAW"))
	testing.expect_value(t, st, Status.Ok)
	testing.expect_value(t, body, `{"valueInputOption":"RAW"}`)
	st, _ = body_of(t, join(BATCH, empty))
	testing.expect_value(t, st, Status.Invalid_Argument)
	both := input_path(t, dir, `{"valueInputOption":"RAW"}`)
	st, _ = body_of(t, join(BATCH, both, "--value-input-option", "RAW"))
	testing.expect_value(t, st, Status.Invalid_Argument)
	st, body = body_of(t, join(BATCH, both))
	testing.expect_value(t, st, Status.Ok)
	testing.expect_value(t, body, `{"valueInputOption":"RAW"}`)
	list := input_path(t, dir, "[[1]]")
	st, _ = body_of(t, join(BATCH, list, "--value-input-option", "RAW"))
	testing.expect_value(t, st, Status.Invalid_Argument)

	// A JSON document only, not a list, for the other commands.
	st, _ = body_of(t, {"document", "create", "--json", "[]"})
	testing.expect_value(t, st, Status.Invalid_Argument)
}

@(test)
batch_requests :: proc(t: ^testing.T) {
	dir := files_folder(t)
	defer os.remove_all(dir)
	docs :: proc(t: ^testing.T, text: string) -> Status {
		st, _ := body_of(t, {"document", "batch-update", "--document-id", "d1", "--json", text})
		return st
	}
	sheets :: proc(t: ^testing.T, dir, text: string) -> Status {
		path := input_path(t, dir, text)
		st, _ := body_of(t, {"spreadsheet", "batch-update", "--spreadsheet-id", "s1", "--confirm-spreadsheet-id", "s1", "--input-file", path})
		return st
	}
	for c in ([]struct {
		text: string,
		want: Status,
	} {
		{`{"requests":[]}`, .Ok},
		{`{"requests":[{"insertText":{}},{"createFooter":{"a":[1]}}]}`, .Ok},
		{`{"requests":[{"addSheet":{}}]}`, .Invalid_Argument}, // a Sheets name
		{`{"requests":[{"insertText":{},"createFooter":{}}]}`, .Invalid_Argument},
		{`{"requests":[{}]}`, .Invalid_Argument},
		{`{"requests":[["insertText"]]}`, .Invalid_Argument},
		{`{"requests":[],"requests":[]}`, .Invalid_Argument},
		{`{"requests":{}}`, .Invalid_Argument},
		{`{"other":[]}`, .Invalid_Argument},
		{`{"a":{"requests":[]}}`, .Invalid_Argument},
		{`{"reque\u0073ts":[]}`, .Invalid_Argument},
		{`{"requests":[{"insert\u0054ext":{}}]}`, .Invalid_Argument},
		{`[]`, .Invalid_Argument},
	}) {
		testing.expectf(t, docs(t, c.text) == c.want, "%s: %v", c.text, docs(t, c.text))
	}
	testing.expect_value(t, sheets(t, dir, `{"requests":[{"addSheet":{}},{"updateCells":{}}]}`), Status.Ok)
	testing.expect_value(t, sheets(t, dir, `{"requests":[{"insertText":{}}]}`), Status.Invalid_Argument)

	testing.expect_value(t, len(DOCS_REQUESTS), 40)
	testing.expect_value(t, len(SHEETS_REQUESTS), 69)
	for names in ([][]string{DOCS_REQUESTS[:], SHEETS_REQUESTS[:]}) {
		for i in 1 ..< len(names) {
			testing.expectf(t, names[i - 1] < names[i], "%s before %s", names[i - 1], names[i])
		}
	}
}

// Scan and shape come from one walk of the document, up to the largest one.
@(test)
a_document_is_walked_once :: proc(t: ^testing.T) {
	dir := files_folder(t)
	defer os.remove_all(dir)
	batch :: proc(t: ^testing.T, dir, text: string) -> (Status, string) {
		path := input_path(t, dir, text)
		walks = 0
		st, body := body_of(t, {"spreadsheet", "batch-update", "--spreadsheet-id", "s1", "--confirm-spreadsheet-id", "s1", "--input-file", path})
		testing.expect_value(t, walks, 1)
		return st, body
	}
	HEAD :: `{"requests":[{"addSheet":{"title":"`
	TAIL :: `"}}]}`
	filler := strings.repeat("a", INPUT_LIMIT - len(HEAD) - len(TAIL), context.allocator) or_else ""
	defer delete(filler)
	large := strings.concatenate({HEAD, filler, TAIL}, context.allocator) or_else ""
	defer delete(large)
	testing.expect_value(t, len(large), INPUT_LIMIT)
	st, body := batch(t, dir, large)
	testing.expect_value(t, st, Status.Ok)
	testing.expect(t, body == large, "the body is the document as written")

	// The object, "requests", "x" and its items: 16 384 values, then one more.
	for row in ([]struct {
		items: int,
		want:  Status,
	}{{16_381, .Ok}, {16_382, .Invalid_Argument}}) {
		ones := strings.repeat(",1", row.items - 1, context.temp_allocator) or_else ""
		st, _ = batch(t, dir, strings.concatenate({`{"requests":[],"x":[1`, ones, `]}`}, context.temp_allocator))
		testing.expect_value(t, st, row.want)
	}
	for text in ([]string {
		`{"requests":[{"insertText":{}}]}`,
		`{"reque\u0073ts":[]}`,
		`{"requests":[],"valueInputOption":"RAW","valueInputOption":"RAW"}`,
		`{"requests":[],"requests":[]}`,
		`{"requests":[1]}`,
	}) {
		st, _ = batch(t, dir, text)
		testing.expectf(t, st == .Invalid_Argument, "%s: %v", text, st)
	}
	walks = 0
	st, _ = body_of(t, {"values", "update", "--spreadsheet-id", "s1", "--range", "A1", "--value-input-option", "RAW", "--values", "[[1],2]"})
	testing.expect_value(t, st, Status.Invalid_Argument)
	testing.expect_value(t, walks, 1)
}

@(private = "file")
Answer :: struct {
	end:           u64,
	complete:      bool,
	acked, offset: u64, // offset: the one after the step
	step:          Upload_Step,
}

@(private = "file")
play :: proc(t: ^testing.T, total: u64, answers: []Answer, loc := #caller_location) {
	u := Upload{total = total}
	for a, i in answers {
		next, step := upload_next(u, a.end, a.complete, a.acked)
		testing.expectf(t, step == a.step && next.offset == a.offset, "answer %d: %v at %d", i, step, next.offset, loc = loc)
		u = next
	}
}

@(test)
upload_steps :: proc(t: ^testing.T) {
	C :: u64(262145)
	// Four answers without progress.
	play(t, C, {{C, false, 0, 0, .Again}, {C, false, 0, 0, .Again}, {C, false, 0, 0, .Again}, {C, false, 0, 0, .Invalid}})
	play(t, 20, {{20, false, 10, 10, .Again}, {20, false, 10, 10, .Again}, {20, true, 0, 10, .Done}})
	// Three stalls, progress, three stalls, done.
	play(t, 20, {
		{20, false, 0, 0, .Again}, {20, false, 0, 0, .Again}, {20, false, 0, 0, .Again},
		{20, false, 10, 10, .Again}, {20, false, 10, 10, .Again}, {20, false, 10, 10, .Again}, {20, false, 10, 10, .Again},
		{20, true, 0, 10, .Done},
	})
	// Going back, past the end, an early 2xx, and all bytes acknowledged.
	play(t, 20, {{20, false, 10, 10, .Again}, {20, false, 5, 10, .Invalid}})
	play(t, 20, {{20, false, 10, 10, .Again}, {20, false, 0, 10, .Invalid}})
	play(t, 20, {{20, false, 21, 0, .Invalid}})
	play(t, 20, {{10, true, 0, 0, .Unknown}})
	play(t, 20, {{20, false, 20, 0, .Unknown}})
	// The 255th answer is taken, the 256th ends the upload.
	next, step := upload_next({offset = 0, total = 1000, parts = 254}, 500, false, 1)
	testing.expect_value(t, step, Upload_Step.Again)
	testing.expect_value(t, next.parts, 255)
	_, step = upload_next({offset = 0, total = 1000, parts = 255}, 500, false, 1)
	testing.expect_value(t, step, Upload_Step.Invalid)

	for c in ([]struct {
		value: string,
		count: int,
		bytes: u64,
		ok:    bool,
	} {
		{"", 0, 0, true},
		{"bytes=0-0", 1, 1, true},
		{"bytes=0-", 1, 0, false},
		{"bytes=1-5", 1, 0, false},
		{"bytes=0-5 ", 1, 0, false},
		{"Bytes=0-5", 1, 0, false},
		{"bytes=0-18446744073709551615", 1, 0, false},
		{"bytes=0-5", 2, 0, false},
	}) {
		bytes, ok := acked_bytes(c.value, c.count)
		testing.expectf(t, ok == c.ok && bytes == c.bytes, "%q %d: %d %v", c.value, c.count, bytes, ok)
	}

	for c in ([]struct {
		url, host: string,
	} {
		{"https://www.googleapis.com/upload/x?upload_id=1", "www.googleapis.com"},
		{"https://upload.googleapis.com/x", "upload.googleapis.com"},
		{"http://upload.googleapis.com/x", ""},
		{"https://upload.googleapis.com:443/x", ""},
		{"https://user@upload.googleapis.com/x", ""},
		{"https://upload.googleapis.com/x#fragment", ""},
		{"https://upload.googleapis.com.evil.test/x", ""},
		{"https://upload.googleapis.com", ""},
		{"https://upload.googleapis.com/a b", ""},
	}) {
		host, ok := session_host(c.url)
		testing.expectf(t, host == c.host && ok == (c.host != ""), "%s: %q %v", c.url, host, ok)
	}
}

@(test)
write_messages :: proc(t: ^testing.T) {
	TRASH :: "files trash --file-id f1 --confirm-file-id f1"
	CLEAR :: "values clear --spreadsheet-id s1 --range A1 --confirm-range A1"
	UPLOAD :: "files upload --input f --name n --parent-id p --mime-type t/u"
	DRIVE :: " With this sign-in noko can change only files that it created or that were opened with it."
	GONE :: " The file was not created."
	for c in ([]struct {
		line:    string,
		outcome: Outcome,
		code:    string,
		exit:    int,
		text:    string,
	} {
		{TRASH, {status = .Outcome_Unknown}, "OUTCOME_UNKNOWN", 5, "Google may have made the change. Check the result before you run the command again."},
		{TRASH, {status = .Outcome_Unknown, detail = "d"}, "OUTCOME_UNKNOWN", 5, "d"},
		{TRASH, {status = .Command_Unavailable, detail = "d"}, "COMMAND_UNAVAILABLE", 5, "d"},
		{TRASH, {status = .Redaction_Failure, detail = "made"}, "REDACTION_FAILURE", 2, "made"},
		{UPLOAD, {status = .Input_Too_Large}, "INPUT_TOO_LARGE", 2, "The input is too large. Raise it with --max-bytes (at most 67108864)."},
		{CLEAR, {status = .Input_Too_Large}, "INPUT_TOO_LARGE", 2, "The input is too large."},
		{TRASH, {status = .Access_Denied}, "ACCESS_DENIED", 4, "Google refused this account access." + DRIVE},
		{TRASH, {status = .Not_Found}, "NOT_FOUND", 5, "Google found nothing with this id, or the account cannot see it." + DRIVE},
		{CLEAR, {status = .Not_Found}, "NOT_FOUND", 5, "Google found nothing with this id, or the account cannot see it."},
		{"files get --file-id f1", {status = .Not_Found}, "NOT_FOUND", 5, "Google found nothing with this id, or the account cannot see it."},
		{UPLOAD, {status = .Transport_Failure, code = .Timeout}, "TRANSPORT_FAILURE", 5, "Google was not reached: timeout" + GONE},
		{UPLOAD, {status = .Cancelled}, "CANCELLED", 130, "Cancelled." + GONE},
		{UPLOAD, {status = .Provider_Error, http = 500}, "PROVIDER_ERROR", 5, "Google answered with HTTP status 500." + GONE},
		{UPLOAD, {status = .Response_Invalid}, "PROVIDER_RESPONSE_INVALID", 5, "Google sent a reply that noko cannot use." + GONE},
		{UPLOAD, {status = .Rate_Limited}, "RATE_LIMITED", 5, "Google limits the rate of requests. Try again later." + GONE},
		{TRASH, {status = .Cancelled}, "CANCELLED", 130, "Cancelled."},
		{CLEAR, {status = .Sign_In, sign_in = .Scope_Missing}, "AUTH_REQUIRED", 4,
		 `The Google account "google-personal" has not allowed sheets:writer. Run: noko google auth login --account google-personal --service sheets:writer`},
	}) {
		r, parsed := cli_parse(words(c.line, "d"))
		testing.expect_value(t, parsed, Parsed.Ok)
		got, want: strings.Builder
		defer strings.builder_destroy(&got)
		defer strings.builder_destroy(&want)
		testing.expect_value(t, write_failure(&got, c.outcome, &r), c.exit)
		google.write_error(&want, c.code, c.text)
		testing.expect_value(t, strings.to_string(got), strings.to_string(want))
	}

	// Each kind against the statuses of an answer without a failure.
	STATUSES := [7]int{200, 204, 302, 308, 400, 404, 500}
	O :: Status.Ok
	P :: Status.Provider_Error
	N :: Status.Not_Found
	U :: Status.Outcome_Unknown
	WANT := [Kind][7]Status {
		.Read  = {O, P, P, P, P, N, P},
		.Write = {O, O, U, U, P, N, U},
		.Start = {O, O, P, P, P, N, P},
		.Part  = {O, O, P, O, P, N, P},
		.Last  = {O, O, U, O, P, N, U},
		.Probe = {O, O, P, O, P, N, P},
	}
	for row, kind in WANT {
		for want, i in row {
			sent := Sent{status = STATUSES[i]}
			got := outcome_of(kind, &sent).status
			testing.expectf(t, got == want, "%v %d: %v, want %v", kind, STATUSES[i], got, want)
		}
	}
	// Failures: the request never left, or it may have arrived.
	for c in ([]struct {
		code:            transport.Code,
		delivery:        transport.Delivery,
		status:          int,
		before, changes: Status,
	} {
		{.Connect, .Not_Sent, 0, .Transport_Failure, .Transport_Failure},
		{.Io, .Unknown, 0, .Transport_Failure, .Outcome_Unknown},
		{.Timeout, .Unknown, 0, .Transport_Failure, .Outcome_Unknown},
		{.Cancelled, .Unknown, 0, .Cancelled, .Outcome_Unknown},
		{.Cancelled, .Not_Sent, 0, .Cancelled, .Cancelled},
		{.Too_Large, .Answered, 200, .Response_Limit, .Outcome_Unknown},
		{.Too_Large, .Answered, 400, .Provider_Error, .Provider_Error},
	}) {
		for kind in Kind {
			sent := Sent{status = c.status, failure = {code = c.code, delivery = c.delivery, status = c.status}}
			want := kind == .Write || kind == .Last ? c.changes : c.before
			got := outcome_of(kind, &sent).status
			testing.expectf(t, got == want, "%v %v %d: %v, want %v", kind, c.code, c.status, got, want)
		}
	}
}
