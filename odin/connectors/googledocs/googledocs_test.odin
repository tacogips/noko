#+test
package connector_googledocs

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:testing"
import google "../google"
import registry "../registry"

@(private = "file")
RANGE :: "A 1!B2:C/3?x=1&y"
@(private = "file")
RANGE_ENCODED :: "A%201%21B2%3AC%2F3%3Fx%3D1%26y"

// Splits a command line at spaces, then puts in the values that hold spaces or
// reserved characters. The result lives in the temporary allocator.
@(private = "file")
words :: proc(line: string) -> []string {
	out := strings.split(line, " ", context.temp_allocator)
	for &word in out {
		switch word {
		case "RANGE": word = RANGE
		case "QUERY": word = "a b&c"
		case "TOKEN": word = "t+/="
		}
	}
	return out
}

@(private = "file")
Route :: struct {
	full, full_url, bare, bare_url: string,
}

@(private = "file")
D :: "https://docs.googleapis.com/v1/documents"
@(private = "file")
S :: "https://sheets.googleapis.com/v4/spreadsheets/s1"
@(private = "file")
V :: "https://www.googleapis.com/drive/v3"

// The reads. The test `routes` requires a row for each read and no other one;
// write_test.odin holds the rows of the changes.
@(private = "file")
ROUTES := #partial [Operation]Route {
	.Document_Get = {
		"document get --document-id d1 --include-tabs-content true --suggestions-view-mode SUGGESTIONS_INLINE",
		D + "/d1?includeTabsContent=true&suggestionsViewMode=SUGGESTIONS_INLINE",
		"document get --document-id d1", D + "/d1",
	},
	.Spreadsheet_Get = {"spreadsheet get --spreadsheet-id s1", S, "spreadsheet get --spreadsheet-id s1", S},
	.Spreadsheet_Filter = {
		"spreadsheet get-by-data-filter --spreadsheet-id s1 --input-file f", S + ":getByDataFilter",
		"spreadsheet get-by-data-filter --spreadsheet-id s1 --input-file f", S + ":getByDataFilter",
	},
	.Values_Get = {
		"values get --spreadsheet-id s1 --range RANGE", S + "/values/" + RANGE_ENCODED,
		"values get --spreadsheet-id s1 --range A1", S + "/values/A1",
	},
	.Values_Batch_Get = {
		"values batch-get --spreadsheet-id s1 --range RANGE", S + "/values:batchGet?ranges=" + RANGE_ENCODED,
		"values batch-get --spreadsheet-id s1 --range A1", S + "/values:batchGet?ranges=A1",
	},
	.Values_Filter = {
		"values batch-get-by-data-filter --spreadsheet-id s1 --input-file f", S + "/values:batchGetByDataFilter",
		"values batch-get-by-data-filter --spreadsheet-id s1 --input-file f", S + "/values:batchGetByDataFilter",
	},
	.Metadata_Get = {
		"developer-metadata get --spreadsheet-id s1 --metadata-id m1", S + "/developerMetadata/m1",
		"developer-metadata get --spreadsheet-id s1 --metadata-id m1", S + "/developerMetadata/m1",
	},
	.Metadata_Search = {
		"developer-metadata search --spreadsheet-id s1 --input-file f", S + "/developerMetadata:search",
		"developer-metadata search --spreadsheet-id s1 --input-file f", S + "/developerMetadata:search",
	},
	.About_Get = {"about get", V + "/about?fields=%2A", "about get", V + "/about?fields=%2A"},
	.Changes_Start = {
		"changes start-token --drive-id v1", V + "/changes/startPageToken?driveId=v1&supportsAllDrives=true",
		"changes start-token", V + "/changes/startPageToken",
	},
	.Changes_List = {
		"changes list --drive-id v1 --page-token TOKEN --page-size 5 --page-all --max-pages 2",
		V + "/changes?driveId=v1&pageSize=5&pageToken=t%2B%2F%3D&supportsAllDrives=true&includeItemsFromAllDrives=true",
		"changes list --page-token TOKEN", V + "/changes?pageToken=t%2B%2F%3D",
	},
	.Drives_List = {
		"shared-drives list --query QUERY --page-size 5 --page-token TOKEN --page-all --max-pages 2",
		V + "/drives?q=a%20b%26c&pageSize=5&pageToken=t%2B%2F%3D",
		"shared-drives list", V + "/drives",
	},
	.Drives_Get = {"shared-drives get --drive-id v1", V + "/drives/v1", "shared-drives get --drive-id v1", V + "/drives/v1"},
	.Files_List = {
		"files list --drive-id v1 --query QUERY --page-size 5 --page-token TOKEN --page-all --max-pages 2",
		V + "/files?driveId=v1&q=a%20b%26c&pageSize=5&pageToken=t%2B%2F%3D&corpora=drive&supportsAllDrives=true&includeItemsFromAllDrives=true",
		"files list", V + "/files",
	},
	.Files_Get = {
		"files get --file-id f1", V + "/files/f1?supportsAllDrives=true",
		"files get --file-id f1", V + "/files/f1?supportsAllDrives=true",
	},
	.Files_Download = {
		"files download --file-id f1 --max-bytes 5 --output o --overwrite", V + "/files/f1?supportsAllDrives=true&alt=media",
		"files download --file-id f1", V + "/files/f1?supportsAllDrives=true&alt=media",
	},
	.Files_Export = {
		"files export --file-id f1 --mime-type application/pdf --max-bytes 5 --output o --overwrite",
		V + "/files/f1/export?mimeType=application%2Fpdf",
		"files export --file-id f1 --mime-type text/plain", V + "/files/f1/export?mimeType=text%2Fplain",
	},
	.Permissions_List = {
		"permissions list --file-id f1 --page-size 5 --page-token TOKEN --page-all --max-pages 2",
		V + "/files/f1/permissions?pageSize=5&pageToken=t%2B%2F%3D&supportsAllDrives=true",
		"permissions list --file-id f1", V + "/files/f1/permissions?supportsAllDrives=true",
	},
	.Permissions_Get = {
		"permissions get --file-id f1 --permission-id p1", V + "/files/f1/permissions/p1?supportsAllDrives=true",
		"permissions get --file-id f1 --permission-id p1", V + "/files/f1/permissions/p1?supportsAllDrives=true",
	},
	.Comments_List = {
		"comments list --file-id f1 --page-size 5 --page-token TOKEN --page-all --max-pages 2",
		V + "/files/f1/comments?pageSize=5&pageToken=t%2B%2F%3D&fields=%2A",
		"comments list --file-id f1", V + "/files/f1/comments?fields=%2A",
	},
	.Comments_Get = {
		"comments get --file-id f1 --comment-id c1", V + "/files/f1/comments/c1?fields=%2A",
		"comments get --file-id f1 --comment-id c1", V + "/files/f1/comments/c1?fields=%2A",
	},
	.Replies_List = {
		"replies list --file-id f1 --comment-id c1 --page-size 5 --page-token TOKEN --page-all --max-pages 2",
		V + "/files/f1/comments/c1/replies?pageSize=5&pageToken=t%2B%2F%3D&fields=%2A",
		"replies list --file-id f1 --comment-id c1", V + "/files/f1/comments/c1/replies?fields=%2A",
	},
	.Replies_Get = {
		"replies get --file-id f1 --comment-id c1 --reply-id r1", V + "/files/f1/comments/c1/replies/r1?fields=%2A",
		"replies get --file-id f1 --comment-id c1 --reply-id r1", V + "/files/f1/comments/c1/replies/r1?fields=%2A",
	},
	.Revisions_List = {
		"revisions list --file-id f1 --page-size 5 --page-token TOKEN --page-all --max-pages 2",
		V + "/files/f1/revisions?pageSize=5&pageToken=t%2B%2F%3D",
		"revisions list --file-id f1", V + "/files/f1/revisions",
	},
	.Revisions_Get = {
		"revisions get --file-id f1 --revision-id n1", V + "/files/f1/revisions/n1",
		"revisions get --file-id f1 --revision-id n1", V + "/files/f1/revisions/n1",
	},
	.Revisions_Download = {
		"revisions download --file-id f1 --revision-id n1 --max-bytes 5 --output o --overwrite",
		V + "/files/f1/revisions/n1?alt=media",
		"revisions download --file-id f1 --revision-id n1", V + "/files/f1/revisions/n1?alt=media",
	},
}

@(test)
routes :: proc(t: ^testing.T) {
	buffer := make([]u8, URL_LIMIT, context.temp_allocator)
	for row, op in ROUTES {
		testing.expectf(t, (row.full != "") == (COMMANDS[op].change == .None), "%v: a row for each read only", op)
		if row.full == "" {continue}
		for pair in ([][2]string{{row.full, row.full_url}, {row.bare, row.bare_url}}) {
			r, parsed := cli_parse(words(pair[0]))
			testing.expect_value(t, parsed, Parsed.Ok)
			testing.expect_value(t, r.op, op)
			url, fits := build_url(&r, "", buffer)
			testing.expect(t, fits)
			testing.expect_value(t, url, pair[1])
		}
	}
	// A cursor takes the place of --page-token.
	r, _ := cli_parse(words("files list --page-token first --page-all"))
	url, _ := build_url(&r, "a+/=&b", buffer)
	testing.expect_value(t, url, V + "/files?pageToken=a%2B%2F%3D%26b")
	// The URL that does not fit fails as a whole.
	small: [40]u8
	_, fits := build_url(&r, "", small[:])
	testing.expect(t, !fits)
	// A query that would not fit into the request line is refused here.
	text := strings.repeat("q", 8 * 1024, context.temp_allocator)
	long, parsed := cli_parse({"files", "list", "--query", text})
	testing.expect_value(t, parsed, Parsed.Ok)
	_, fits = build_url(&long, "", buffer)
	testing.expect(t, !fits)
	long.values[.Query] = text[:8000]
	_, fits = build_url(&long, "", buffer)
	testing.expect(t, fits)
}

@(private = "file")
expect_parse :: proc(t: ^testing.T, args: []string, want: Parsed, loc := #caller_location) {
	_, got := cli_parse(args)
	testing.expectf(t, got == want, "%q: got %v, want %v", args, got, want, loc = loc)
}

@(test)
arguments :: proc(t: ^testing.T) {
	for args in ([][]string{{}, {"--help"}, {"-h"}, {"help"}}) {
		r, parsed := cli_parse(args)
		testing.expect(t, r.help && parsed == .Ok)
	}
	r, parsed := cli_parse({"files", "list", "--query=a=b", "--account", "work", "--dry-run"})
	testing.expect_value(t, parsed, Parsed.Ok)
	testing.expect_value(t, r.values[.Query], "a=b")
	testing.expect_value(t, r.values[.Account], "work")
	testing.expect(t, .Dry_Run in r.seen && !r.help)
	defaults, _ := cli_parse({"files", "list"})
	testing.expect_value(t, defaults.values[.Account], "google-personal")
	testing.expect_value(t, defaults.max_bytes, u64(8 * 1024 * 1024))
	testing.expect_value(t, defaults.max_pages, 10)

	for line in ([]string {
		"files list --query a --query b", // a repeat
		"files list --file-id f1", // an option of another command
		"files list --base-url x",
		"files list --query", // no value
		"files list --query --page-all", // a separate value that looks like an option
		"files list --query=", // empty
		"files list extra",
		"files list --page-all=true",
		"files list --dry-run=1",
		"files list --max-pages 2", // without --page-all
		"files download --file-id f1 --overwrite", // without --output
		"files download --file-id f1 --overwrite=1 --output o",
		"files get", // a missing id
		"changes list", // a missing page token
		"changes list --page-all",
		"files export --file-id f1", // a missing type
		"files get --file-id a/b",
		"files get --file-id ..",
		"files get --file-id a%2f",
		"values get --spreadsheet-id s1 --range .",
		"values get --spreadsheet-id s1 --range ..",
		"document get --document-id d1 --include-tabs-content yes",
		"document get --document-id d1 --suggestions-view-mode NONE",
		"files list --account Work",
	}) {
		expect_parse(t, words(line), .Usage)
	}
	expect_parse(t, {"files", "get", "--file-id", "a b"}, .Usage)
	expect_parse(t, {"files", "list", "--query", "a\xffb"}, .Usage)
	expect_parse(t, {"files", "list", "--query", "a\x00b"}, .Usage)
	long := strings.repeat("x", 8 * 1024 + 1, context.temp_allocator)
	expect_parse(t, {"files", "list", "--query", long}, .Usage)
	expect_parse(t, {"files", "list", "--query", long[:8 * 1024]}, .Ok)
	id := strings.repeat("i", 1025, context.temp_allocator)
	expect_parse(t, {"files", "get", "--file-id", id}, .Usage)
	expect_parse(t, {"files", "get", "--file-id", id[:1024]}, .Ok)
	for mode in ([]string{"DEFAULT_FOR_CURRENT_ACCESS", "SUGGESTIONS_INLINE", "PREVIEW_SUGGESTIONS_ACCEPTED", "PREVIEW_WITHOUT_SUGGESTIONS"}) {
		expect_parse(t, {"document", "get", "--document-id", "d1", "--suggestions-view-mode", mode}, .Ok)
	}
	// As a query value a range cannot change the path.
	expect_parse(t, words("values batch-get --spreadsheet-id s1 --range .."), .Ok)
	for line in ([]string{"files", "files remove", "file list", "--dry-run files", "auth login"}) {
		expect_parse(t, words(line), .Unknown_Command)
	}
}

@(test)
numbers :: proc(t: ^testing.T) {
	for c in ([]struct {
		value: string,
		want:  Parsed,
	}{{"0", .Usage}, {"1", .Ok}, {"1000", .Ok}, {"1001", .Usage}, {"+5", .Usage}, {"5x", .Usage}}) {
		expect_parse(t, {"files", "list", "--page-size", c.value}, c.want)
	}
	for c in ([]struct {
		value: string,
		want:  Parsed,
		pages: int,
	}{{"0", .Usage, 0}, {"1", .Ok, 1}, {"100", .Ok, 100}, {"101", .Usage, 0}}) {
		r, parsed := cli_parse({"files", "list", "--page-all", "--max-pages", c.value})
		testing.expect_value(t, parsed, c.want)
		if parsed == .Ok {testing.expect_value(t, r.max_pages, c.pages)}
	}
	for c in ([]struct {
		value: string,
		want:  Parsed,
		bytes: u64,
	} {
		{"0", .Usage, 0},
		{"1", .Ok, 1},
		{"67108864", .Ok, 67108864},
		{"67108865", .Ok, 67108864},
		{"18446744073709551615", .Ok, 67108864},
		{"18446744073709551616", .Usage, 0},
		{"-1", .Usage, 0},
	}) {
		r, parsed := cli_parse({"files", "download", "--file-id", "f1", "--max-bytes", c.value})
		testing.expectf(t, parsed == c.want, "--max-bytes %s: %v", c.value, parsed)
		if parsed == .Ok {testing.expect_value(t, r.max_bytes, c.bytes)}
	}
}

// Words near the commands that exist in neither version.
@(test)
unknown_commands :: proc(t: ^testing.T) {
	commands := [?]string {
		"files shred", "document delete", "spreadsheet delete", "sheet copy", "values delete", "folders delete",
		"drives create",
	}
	for line in commands {expect_parse(t, words(line), .Unknown_Command)}
	err: strings.Builder
	defer strings.builder_destroy(&err)
	testing.expect_value(t, report_parse(.Unknown_Command, &err), 2)
	testing.expect_value(t, strings.to_string(err), `{"error":{"code":"FORBIDDEN_COMMAND","message":"noko gdocs has no such command. Run: noko gdocs --help"}}` + "\n")
	// The one command of Rust that is refused, with or without further words.
	for line in ([]string{"files replace-content", "files replace-content --file-id f1 --input x"}) {
		expect_parse(t, words(line), .Unavailable)
	}
	strings.builder_reset(&err)
	testing.expect_value(t, report_parse(.Unavailable, &err), 5)
	testing.expect_value(t, strings.to_string(err), `{"error":{"code":"COMMAND_UNAVAILABLE","message":"noko cannot check a file before it replaces the content, so this command is not available."}}` + "\n")
}

@(test)
family_matches_the_commands :: proc(t: ^testing.T) {
	testing.expect_value(t, registry.validate(), registry.Registry_Error.None)
	family, found := registry.find("googledocs")
	testing.expect(t, found)
	if !found {return}
	testing.expect_value(t, len(family.operations), 56)
	testing.expect_value(t, len(family.hosts), 4)
	testing.expect_value(t, len(family.hosts), len(HOSTS))
	testing.expect_value(t, len(family.credential_hosts), len(HOSTS))
	for host, i in HOSTS {
		testing.expect_value(t, family.hosts[i], host)
		testing.expect_value(t, family.credential_hosts[i], host)
	}
	testing.expect_value(t, family.credential_header, "Authorization")
	testing.expect_value(t, family.credential_prefix, "Bearer ")
	BASE :: "https://www.googleapis.com/auth/"
	for op in Operation {
		want: string
		effect := registry.Effect.Read
		#partial switch op {
		case .Document_Get:                                 want = BASE + "documents.readonly"
		case .Spreadsheet_Get ..= .Metadata_Search:         want = BASE + "spreadsheets.readonly"
		case .About_Get ..= .Revisions_Download:            want = BASE + "drive.readonly"
		case .Document_Create, .Document_Update:            want, effect = BASE + "documents", .Write
		case .Spreadsheet_Create ..= .Values_Filter_Update: want, effect = BASE + "spreadsheets", .Write
		case .Files_Delete, .Permissions_Delete, .Comments_Delete, .Replies_Delete:
			want, effect = BASE + "drive.file", .Delete
		case:
			want, effect = BASE + "drive.file", .Write
		}
		matches := 0
		for row in family.operations {
			if row.id != operation_id(op) {continue}
			matches += 1
			testing.expect_value(t, row.effect, effect)
			testing.expect_value(t, row.scope, want)
		}
		testing.expectf(t, matches == 1, "%v has %d rows", op, matches)
		lower := strings.to_lower(fmt.tprint(op), context.temp_allocator)
		testing.expect_value(t, operation_id(op), lower)
	}
}

@(private = "file")
scanned :: proc(t: ^testing.T, text, token: string) -> Reply {
	r, err := scan(transmute([]u8)text, token, context.temp_allocator)
	testing.expect(t, err == nil)
	return r
}

@(test)
scan_values :: proc(t: ^testing.T) {
	nested :: proc(arrays: int) -> string {
		return strings.concatenate(
			{`{"a":`, strings.repeat("[", arrays, context.temp_allocator), strings.repeat("]", arrays, context.temp_allocator), "}"},
			context.temp_allocator,
		)
	}
	testing.expect(t, scanned(t, nested(127), "").valid)
	testing.expect(t, !scanned(t, nested(128), "").valid)
	array := scanned(t, `[{"a":1}]`, "")
	testing.expect(t, array.valid && !array.object)
	testing.expect(t, !scanned(t, "", "").valid)
	testing.expect(t, !scanned(t, "{}\x00", "").valid)
	testing.expect(t, !scanned(t, "{}\x00x", "").valid)
	testing.expect(t, !scanned(t, `{"a":`, "").valid)
	testing.expect(t, !scanned(t, `<html></html>`, "").valid)
	counted := scanned(t, `{"a":[1,{"b":null}]}`, "")
	testing.expect(t, counted.valid && counted.object)
	testing.expect_value(t, counted.nodes, 5)

	for c in ([]struct {
		text, next: string,
		bad:        bool,
	} {
		{`{}`, "", false},
		{`{"nextPageToken":null}`, "", false},
		{`{"nextPageToken":""}`, "", true},
		{`{"nextPageToken":7}`, "", true},
		{`{"nextPageToken":["a"]}`, "", true},
		{`{"nextPageToken":"a\u002bb","x":[]}`, "a+b", false},
		{`{"nextPageToken":"one","nextPageToken":"two"}`, "one", true},
		{`{"nextPage\u0054oken":"more"}`, "more", false},
		{`{"nextPage\u0054oken":"one","nextPageToken":"two"}`, "one", true},
		{`{"nextPageToken":"one","nextPage\u0054oken":"two"}`, "one", true},
		{`{"nested":{"nextPage\u0054oken":"deep"}}`, "", false},
		{`{"a":{"nextPageToken":"deep"},"b":[{"nextPageToken":"deeper"}]}`, "", false},
		{`{"a":"nextPageToken","b":"x"}`, "", false},
	}) {
		r := scanned(t, c.text, "")
		testing.expectf(t, r.valid && r.next == c.next && r.bad_next == c.bad, "%s: %v", c.text, r)
	}
}

@(test)
scan_finds_the_token :: proc(t: ^testing.T) {
	for c in ([]struct {
		text, token: string,
		leak:        bool,
	} {
		{`{"a":"x canary-tok y"}`, "canary-tok", true},
		{`{"a":"canary\u002dtok"}`, "canary-tok", true},
		{`{"a":"canary\/tok"}`, "canary/tok", true},
		{`{"canary\u002dtok":1}`, "canary-tok", true},
		{`{"a":["b",{"c":"x\ncanary\u002dtok"}]}`, "canary-tok", true},
		{`{"a":"canary\u002dtoj"}`, "canary-tok", false},
		{`{"a":"canary-to"}`, "canary-tok", false},
		{`{"a":"b"}`, "", false},
	}) {
		r := scanned(t, c.text, c.token)
		testing.expectf(t, r.valid && r.leak == c.leak, "%s: %v", c.text, r.leak)
	}
}

@(test)
reasons :: proc(t: ^testing.T) {
	old :: proc(word: string) -> string {
		return strings.concatenate(
			{`{"error":{"code":403,"message":"m","errors":[{"domain":"global","reason":"`, word, `"}]}}`},
			context.temp_allocator,
		)
	}
	new_form :: proc(word: string) -> string {
		return strings.concatenate(
			{`{"error":{"code":403,"status":"PERMISSION_DENIED","details":[{"@type":"type.googleapis.com/google.rpc.ErrorInfo","reason":"`, word, `"}]}}`},
			context.temp_allocator,
		)
	}
	found :: proc(text: string) -> Reason {return reason_of(transmute([]u8)text)}
	for c in ([]struct {
		word: string,
		want: Reason,
	} {
		{"insufficientPermissions", .Scope},
		{"ACCESS_TOKEN_SCOPE_INSUFFICIENT", .Scope},
		{"accessNotConfigured", .Api_Disabled},
		{"SERVICE_DISABLED", .Api_Disabled},
		{"fileNotDownloadable", .Not_Downloadable},
		{"exportSizeLimitExceeded", .Export_Limit},
		{"rateLimitExceeded", .Rate},
		{"userRateLimitExceeded", .Rate},
		{"dailyLimitExceeded", .Rate},
		{"RATE_LIMIT_EXCEEDED", .Rate},
		{"forbidden", .None},
	}) {
		testing.expect_value(t, found(old(c.word)), c.want)
		testing.expect_value(t, found(new_form(c.word)), c.want)
	}
	testing.expect_value(t, found(`{"error":{"message":"rateLimitExceeded","status":"SERVICE_DISABLED"}}`), Reason.None)
	testing.expect_value(t, found(`{"reason":"forbidden","b":{"reason":"accessNotConfigured"}}`), Reason.Api_Disabled)
	testing.expect_value(t, found(`{"reason":"rateLimitExceeded"`), Reason.None)
	testing.expect_value(t, found(""), Reason.None)
}

@(private = "file")
Failing :: struct {
	backing:     runtime.Allocator,
	calls, fail: int, // the allocation with number fail, and only it, fails
}

@(private = "file")
failing_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	f := (^Failing)(data)
	if mode == .Alloc || mode == .Alloc_Non_Zeroed {
		f.calls += 1
		if f.calls == f.fail {return nil, .Out_Of_Memory}
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
scan_without_memory :: proc(t: ^testing.T) {
	// The cursor is decoded once, for the copy and the search for the token.
	text := `{"nextPageToken":"canary\u002dtok"}`
	for fail in 1 ..= 2 {
		f := Failing{backing = context.allocator, fail = fail}
		allocator := runtime.Allocator{failing_proc, &f}
		r, err := scan(transmute([]u8)text, "canary-tok", allocator)
		if fail < 2 {
			testing.expect_value(t, err, runtime.Allocator_Error.Out_Of_Memory)
			testing.expect(t, !r.valid && r.next == "")
		} else {
			testing.expect(t, err == nil && r.leak)
			testing.expect_value(t, r.next, "canary-tok")
			testing.expect_value(t, f.calls, 1)
		}
		delete(r.next, allocator)
	}
	// Decoding the escaped key and cloning its cursor are independent failures.
	escaped := `{"nextPage\u0054oken":"more"}`
	for fail in 1 ..= 3 {
		f := Failing{backing = context.allocator, fail = fail}
		allocator := runtime.Allocator{failing_proc, &f}
		r, err := scan(transmute([]u8)escaped, "", allocator)
		if fail < 3 {
			testing.expect_value(t, err, runtime.Allocator_Error.Out_Of_Memory)
			testing.expect(t, !r.valid && r.next == "")
		} else {
			testing.expect(t, err == nil && r.valid)
			testing.expect_value(t, r.next, "more")
			testing.expect_value(t, f.calls, 2)
		}
		delete(r.next, allocator)
	}
}

@(private = "file")
Recording :: struct {
	backing:       runtime.Allocator,
	calls, fail:   int, // the allocation with number fail, and only it, fails
	live, unwiped: int, // blocks not yet freed; freed blocks that still held a byte
}

@(private = "file")
recording_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	f := (^Recording)(data)
	if mode == .Alloc || mode == .Alloc_Non_Zeroed {
		f.calls += 1
		if f.calls == f.fail {return nil, .Out_Of_Memory}
	}
	// The block is still ours here, so its bytes can be read.
	if mode == .Free && old_memory != nil {
		for b in ([^]u8)(old_memory)[:old_size] {
			if b != 0 {
				f.unwiped += 1
				break
			}
		}
		f.live -= 1
	}
	made, err := f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
	if (mode == .Alloc || mode == .Alloc_Non_Zeroed) && err == nil {f.live += 1}
	return made, err
}

// Every decoded copy of an answer is wiped before its memory is given back, on
// success and on each failed allocation. A change keeps no cursor at all.
@(test)
scan_wipes_what_it_decodes :: proc(t: ^testing.T) {
	hidden := []string{"https://u/canary-session-1", "https://u/canary-session-2"}
	for c in ([]struct {
		text, token:  string,
		paged:        bool,
		next:         string,
		hidden, leak: bool,
		calls:        int,
	}{
		// A change: an escaped key, an escaped and a literal cursor value.
		{`{"https:\/\/u\/canary-session-1":"r"}`, "", false, "", true, false, 1},
		{`{"nextPageToken":"https:\/\/u\/canary-session-2"}`, "", false, "", true, false, 1},
		{`{"nextPageToken":"https://u/canary-session-1"}`, "", false, "", true, false, 0},
		{`{"x":"aaaaaaaaaaaaaaaaaaaaaaaaaaaa\u002bb"}`, "", false, "", false, false, 1},
		// A read decodes each string once, for the key or the copy and the search.
		{`{"https:\/\/u\/canary-session-1":"r"}`, "", true, "", true, false, 1},
		{`{"nextPageToken":"canary\u002dtok"}`, "canary-tok", true, "canary-tok", false, true, 1},
		{`{"nextPage\u0054oken":"canary\u002dtok"}`, "canary-tok", true, "canary-tok", false, true, 2},
		// No cursor is copied where none is read.
		{`{"nextPageToken":"plain"}`, "", false, "", false, false, 0},
	}) {
		for fail in 0 ..= c.calls {
			f := Recording{backing = context.allocator, fail = fail}
			allocator := runtime.Allocator{recording_proc, &f}
			r, err := scan(transmute([]u8)c.text, c.token, allocator, hidden, c.paged)
			if fail > 0 {
				testing.expectf(t, err == .Out_Of_Memory && !r.valid && r.next == "", "%s: fail %d", c.text, fail)
			} else {
				testing.expectf(t, err == nil && r.valid && r.hidden == c.hidden && r.leak == c.leak, "%s: %v", c.text, r)
				testing.expectf(t, r.next == c.next, "%s: next %q", c.text, r.next)
				testing.expectf(t, f.calls == c.calls, "%s: %d allocations", c.text, f.calls)
				release_decoded(r.next, allocator)
			}
			testing.expectf(t, f.live == 0 && f.unwiped == 0, "%s fail %d: %d live, %d unwiped", c.text, fail, f.live, f.unwiped)
		}
	}
}

@(test)
messages :: proc(t: ^testing.T) {
	HINT :: "For a Google Doc, Sheet or Slides file use: noko gdocs files export --mime-type application/pdf"
	LOGIN :: "Run: noko google auth login --account google-personal"
	for c in ([]struct {
		media:   bool,
		outcome: Outcome,
		code:    string,
		exit:    int,
		text:    string,
	} {
		{false, {status = .Unset}, "PROVIDER_ERROR", 5, "No result."},
		{false, {status = .Invalid_Argument, detail = "d"}, "INVALID_ARGUMENT", 2, "d"},
		{false, {status = .Forbidden_Command}, "FORBIDDEN_COMMAND", 2, "noko gdocs has no such command. Run: noko gdocs --help"},
		{false, {status = .Input_Too_Large}, "INPUT_TOO_LARGE", 2, "The input is too large."},
		{false, {status = .Output_Exists}, "OUTPUT_EXISTS", 2, "The output file exists. Add --overwrite to replace it."},
		{false, {status = .Output_Required}, "OUTPUT_REQUIRED", 2, "This file is not text. Add --output PATH."},
		{false, {status = .Redaction_Failure}, "REDACTION_FAILURE", 2, "The reply holds the access token, so it was not printed."},
		{true, {status = .Unsupported_Document}, "UNSUPPORTED_DOCUMENT", 2, "Google cannot download this file as it is. " + HINT},
		{false, {status = .Stale_Remote_State}, "STALE_REMOTE_STATE", 3, "Google reports that the data changed. Read it again."},
		{false, {status = .Sign_In, sign_in = .Not_Signed_In}, "AUTH_REQUIRED", 4, `There is no Google sign-in for "google-personal". ` + LOGIN + " --service drive:reader"},
		{false, {status = .Sign_In, sign_in = .Busy}, "TEMPORARY", 5, "Another noko process is using this account. Try again."},
		{false, {status = .Sign_In, sign_in = .Store_Failed}, "STORE", 1, "The credential store could not be used."},
		{false, {status = .Auth_Required}, "AUTH_REQUIRED", 4, `Google no longer accepts the sign-in of "google-personal". ` + LOGIN},
		{false, {status = .Scope_Mismatch}, "SCOPE_MISMATCH", 4, `The Google account "google-personal" has not allowed drive:reader. ` + LOGIN + " --service drive:reader"},
		{false, {status = .Api_Disabled}, "API_DISABLED", 4, "The Google Drive API is not enabled in your Google Cloud project. Enable it there and try again."},
		{false, {status = .Access_Denied}, "ACCESS_DENIED", 4, "Google refused this account access."},
		{true, {status = .Access_Denied}, "ACCESS_DENIED", 4, "Google refused this account access. " + HINT},
		{false, {status = .Not_Found}, "NOT_FOUND", 5, "Google found nothing with this id, or the account cannot see it."},
		{false, {status = .Rate_Limited}, "RATE_LIMITED", 5, "Google limits the rate of requests. Try again later."},
		{false, {status = .Provider_Error, http = 503}, "PROVIDER_ERROR", 5, "Google answered with HTTP status 503."},
		{false, {status = .Response_Invalid}, "PROVIDER_RESPONSE_INVALID", 5, "Google sent a reply that noko cannot use."},
		{false, {status = .Response_Limit}, "RESPONSE_LIMIT_EXCEEDED", 5, "The reply is larger than the limit."},
		{true, {status = .Response_Limit}, "RESPONSE_LIMIT_EXCEEDED", 5, "The reply is larger than the limit. Raise it with --max-bytes (at most 67108864)."},
		{false, {status = .Transport_Failure, code = .Timeout}, "TRANSPORT_FAILURE", 5, "Google was not reached: timeout"},
		{false, {status = .Output_Failed}, "OUTPUT_FAILED", 5, "The output file could not be written."},
		{false, {status = .Cancelled}, "CANCELLED", 130, "Cancelled."},
		{false, {status = .Memory}, "MEMORY", 1, "Out of memory."},
		{false, {status = .Unsupported}, "UNSUPPORTED", 1, "noko gdocs is not supported on this system."},
	}) {
		r, _ := cli_parse(words(c.media ? "files download --file-id f1" : "files list"))
		got, want: strings.Builder
		defer strings.builder_destroy(&got)
		defer strings.builder_destroy(&want)
		testing.expect_value(t, write_failure(&got, c.outcome, &r), c.exit)
		google.write_error(&want, c.code, c.text)
		testing.expect_value(t, strings.to_string(got), strings.to_string(want))
	}
	for c in ([]struct {
		status: int,
		want:   Status,
	}{{201, .Provider_Error}, {307, .Provider_Error}, {400, .Provider_Error}, {401, .Auth_Required}, {403, .Access_Denied}, {404, .Not_Found}, {409, .Stale_Remote_State}, {412, .Stale_Remote_State}, {429, .Rate_Limited}, {500, .Provider_Error}}) {
		testing.expect_value(t, status_of_http(c.status, nil), c.want)
	}
}

// Refuses every request for memory.
@(private = "file")
no_memory :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		return nil, .Out_Of_Memory
	}
	return nil, nil
}

// 8 128 bytes are URL_LIMIT, and the list without a token is 41 of them,
// "?pageToken=" another 11.
@(test)
provider_cursor_rules :: proc(t: ^testing.T) {
	r, parsed := cli_parse(words("files list --page-all"))
	testing.expect_value(t, parsed, Parsed.Ok)
	buffer := make([]u8, URL_LIMIT, context.temp_allocator)
	long := strings.repeat("a", 8077, context.temp_allocator) or_else ""
	testing.expect_value(t, len(long), 8077)
	url, fits := build_url(&r, long[:8076], buffer)
	testing.expect(t, fits && len(url) == 8128, "the boundary")
	accepted :: proc(r: ^Request, cursor: string, buffer: []u8) -> bool {
		_, ok := usable_cursor(r, cursor, buffer)
		return ok
	}
	testing.expect(t, accepted(&r, long[:8076], buffer))
	testing.expect(t, !accepted(&r, long, buffer))
	slashes := strings.repeat("/", 3000, context.temp_allocator) or_else ""
	testing.expect_value(t, len(slashes), 3000)
	testing.expect(t, !accepted(&r, slashes, buffer))
	testing.expect(t, !accepted(&r, "a\x00b", buffer))
	testing.expect(t, accepted(&r, "--opaque=+/", buffer))
}

// The starting cursor is recorded before anything is sent. Without memory for it
// nothing is: the session here has no environment to send with.
@(test)
no_request_without_the_starting_cursor :: proc(t: ^testing.T) {
	r, parsed := cli_parse(words("files list --page-all --page-token X"))
	testing.expect_value(t, parsed, Parsed.Ok)
	s := Session{r = &r}
	buffer: [64]u8
	out: strings.Builder
	context.allocator = runtime.Allocator{procedure = no_memory}
	o := read_pages(&s, "", buffer[:], &out)
	testing.expect_value(t, o.status, Status.Memory)
	testing.expect_value(t, len(out.buf), 0)
}

// Refuses the first growth once armed, and no other.
@(private = "file")
Once :: struct {
	backing: runtime.Allocator,
	armed:   bool,
	hits:    int,
}

@(private = "file")
once_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	f := (^Once)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if f.armed {
			f.armed = false
			f.hits += 1
			return nil, .Out_Of_Memory
		}
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

// The cursor is quoted whole in front of the pages, and a builder that cannot
// make room is left as it was.
@(test)
page_envelope_keeps_every_byte :: proc(t: ^testing.T) {
	CURSOR :: "a\"b\\c\x01"
	for c in ([]struct {
		cursor, pages, want: string,
	} {
		{CURSOR, "{}", `{"nextPageToken":"a\"b\\c\u0001","pages":[{}]}` + "\n"},
		{"", "{},{}", `{"nextPageToken":null,"pages":[{},{}]}` + "\n"},
	}) {
		out := strings.builder_make(context.allocator)
		defer strings.builder_destroy(&out)
		start, opened := envelope_open(&out)
		testing.expect(t, opened && emit(&out, c.pages) && envelope_close(&out, start, c.cursor))
		testing.expect_value(t, strings.to_string(out), c.want)
	}

	f := Once{backing = context.allocator}
	out := strings.builder_make_len_cap(0, 8, runtime.Allocator{once_proc, &f})
	defer strings.builder_destroy(&out)
	f.armed = true
	_, opened := envelope_open(&out)
	testing.expect(t, !opened)
	testing.expect_value(t, f.hits, 1)
	testing.expect_value(t, len(out.buf), 0)
}

@(private = "file", thread_local)
downloads: int

// Arms the refusal that follows the reservation, then answers as a saved file of
// the largest size.
@(private = "file", thread_local)
receipt_growth: ^Once

@(private = "file")
serve_download :: proc(s: ^Session, call: Call) -> (Sent, Outcome) {
	downloads += 1
	if receipt_growth != nil {receipt_growth.armed = true}
	return Sent{status = 200, bytes = max(u64)}, {status = .Ok}
}

// Without room for the line nothing is fetched, so no target changes. With
// exactly that room the line needs no more.
@(private = "file")
check_receipt_room :: proc(t: ^testing.T) {
	r, parsed := cli_parse(words("files download --file-id f1 --output o"))
	testing.expect_value(t, parsed, Parsed.Ok)
	s := Session{r = &r}
	downloads, receipt_growth = 0, nil
	refused: strings.Builder
	refused.buf.allocator = runtime.Allocator{procedure = no_memory}
	testing.expect_value(t, read_media(&s, "", &refused, serve_download).status, Status.Memory)
	testing.expect_value(t, downloads, 0)
	testing.expect_value(t, len(refused.buf), 0)

	f := Once{backing = context.allocator}
	out: strings.Builder
	out.buf.allocator = runtime.Allocator{once_proc, &f}
	defer strings.builder_destroy(&out)
	receipt_growth = &f
	defer receipt_growth = nil
	testing.expect_value(t, read_media(&s, "", &out, serve_download).status, Status.Ok)
	testing.expect_value(t, strings.to_string(out), `{"bytes":18446744073709551615}` + "\n")
	testing.expect_value(t, downloads, 1)
	testing.expect_value(t, f.hits, 0)
}

// A file that has its name but no synced folder is not reported as unwritten.
@(test)
unsynced_download_is_named :: proc(t: ^testing.T) {
	check_receipt_room(t)
	sent := Sent{status = 200, failure = {code = .File, delivery = .Answered, status = 200, published = true}}
	o := outcome_of(.Read, &sent)
	testing.expect_value(t, o.status, Status.Output_Failed)
	testing.expect_value(t, o.detail, UNSYNCED_TEXT)
	sent.failure.published = false
	testing.expect_value(t, outcome_of(.Read, &sent).detail, "")

	r, _ := cli_parse(words("files download --file-id f1 --output o"))
	got, want: strings.Builder
	defer strings.builder_destroy(&got)
	defer strings.builder_destroy(&want)
	testing.expect_value(t, write_failure(&got, o, &r), 5)
	google.write_error(&want, "OUTPUT_FAILED", UNSYNCED_TEXT)
	testing.expect_value(t, strings.to_string(got), strings.to_string(want))
}

// The answers of a paged read, given in place of Google.
@(private = "file")
Served :: struct {
	page:  proc(f: ^Served, index: int) -> []u8,
	texts: []string,
	big:   []u8, // one buffer for every large page
	heads: []string, // the four bytes of the cursor of each large page
	urls:  [16]string, // temporary memory
	count: int,
}

@(private = "file", thread_local)
served: ^Served

@(private = "file")
serve_page :: proc(s: ^Session, call: Call) -> (Sent, Outcome) {
	f := served
	if f.count >= len(f.urls) {return {}, {status = .Provider_Error}}
	f.urls[f.count] = strings.clone(call.url, context.temp_allocator) or_else ""
	body := f.page(f, f.count)
	f.count += 1
	// The body is borrowed: a response without a client's one releases nothing.
	sent := Sent{status = 200}
	sent.response.status, sent.response.body = 200, body
	return sent, {status = .Ok}
}

@(private = "file")
text_page :: proc(f: ^Served, index: int) -> []u8 {
	return transmute([]u8)f.texts[min(index, len(f.texts) - 1)]
}

@(private = "file")
big_page :: proc(f: ^Served, index: int) -> []u8 {
	copy(f.big[len(`{"nextPageToken":`):], f.heads[index])
	return f.big
}

// Runs a paged read as execute does, the first URL included.
@(private = "file")
run_pages :: proc(r: ^Request, f: ^Served, out: ^strings.Builder) -> Status {
	buffer: [URL_LIMIT]u8
	url, fits := build_url(r, "", buffer[:])
	if !fits {return .Input_Too_Large}
	s := Session{r = r}
	served = f
	defer served = nil
	return read_pages(&s, url, buffer[:], out, serve_page).status
}

// P pages take P URL builds, one more when the page limit returns a token that
// was checked and not sent.
@(test)
pages_build_each_url_once :: proc(t: ^testing.T) {
	long := strings.repeat("a", 8077, context.temp_allocator) or_else ""
	longest := strings.concatenate({`{"nextPageToken":"`, long[:8076], `"}`}, context.temp_allocator)
	over := strings.concatenate({`{"nextPageToken":"`, long, `"}`}, context.temp_allocator)
	for row, i in ([]struct {
		max_pages:      string,
		texts:          []string,
		status:         Status,
		requests:       int,
		builds:         int,
		last_url, head: string,
	} {
		{"3", {`{"nextPageToken":"a+b"}`, `{"nextPageToken":"c"}`, `{}`}, .Ok, 3, 3, V + "/files?pageToken=c", `{"nextPageToken":null,`},
		{"3", {`{"nextPageToken":"a+b"}`, `{"nextPageToken":"c"}`, `{"nextPageToken":"z"}`}, .Ok, 3, 4, V + "/files?pageToken=c", `{"nextPageToken":"z",`},
		{"1", {`{}`}, .Ok, 1, 1, V + "/files", `{"nextPageToken":null,`},
		{"3", {longest, `{}`}, .Ok, 2, 2, "", `{"nextPageToken":null,`},
		{"3", {over, `{}`}, .Response_Invalid, 1, 2, V + "/files", ""},
	}) {
		r, parsed := cli_parse({"files", "list", "--page-all", "--max-pages", row.max_pages})
		testing.expect_value(t, parsed, Parsed.Ok)
		f := Served{page = text_page, texts = row.texts}
		out: strings.Builder
		defer strings.builder_destroy(&out)
		url_builds = 0
		testing.expectf(t, run_pages(&r, &f, &out) == row.status, "row %d", i)
		testing.expectf(t, f.count == row.requests && url_builds == row.builds, "row %d: %d requests, %d builds", i, f.count, url_builds)
		if f.count == 0 {continue}
		if row.last_url == "" {
			testing.expect_value(t, len(f.urls[f.count - 1]), 8128)
		} else {
			testing.expect_value(t, f.urls[f.count - 1], row.last_url)
		}
		if f.count > 1 && row.last_url != "" {testing.expect_value(t, f.urls[1], V + "/files?pageToken=a%2Bb")}
		testing.expect(t, row.head == "" ? len(out.buf) == 0 : strings.has_prefix(strings.to_string(out), row.head))
	}
}

// Counts the blocks as large as a page that are live at once.
@(private = "file")
Large :: struct {
	backing:     runtime.Allocator,
	live, peak:  int,
	refuse_over: int, // 0 refuses nothing
}

@(private = "file")
LARGE_BLOCK :: 4 * 1024 * 1024

@(private = "file")
large_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	f := (^Large)(data)
	grows := mode == .Alloc || mode == .Alloc_Non_Zeroed || mode == .Resize || mode == .Resize_Non_Zeroed
	if grows && f.refuse_over > 0 && size > f.refuse_over {return nil, .Out_Of_Memory}
	made, err := f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
	if err != nil {return made, err}
	if (mode == .Free || mode == .Resize || mode == .Resize_Non_Zeroed) && old_memory != nil && old_size >= LARGE_BLOCK {f.live -= 1}
	if grows && size >= LARGE_BLOCK {
		f.live += 1
		f.peak = max(f.peak, f.live)
	}
	return made, err
}

// Eight pages near the largest reply. The output is the one buffer that holds
// them: the cursor goes in front of them without a second copy, and a failure
// after many pages or in a growth leaves nothing.
@(test)
large_pages_are_held_once :: proc(t: ^testing.T) {
	PAGE :: 8 * 1024 * 1024 - 64
	HEAD :: `{"nextPageToken":"c0","x":"`
	big := make([]u8, PAGE)
	defer delete(big)
	for &b in big {b = 'a'}
	copy(big, HEAD)
	copy(big[PAGE - 2:], `"}`)
	full := []string{`"c0"`, `"c1"`, `"c2"`, `"c3"`, `"c4"`, `"c5"`, `"c6"`, `null`}
	quoted := []string{`"c0"`, `"c1"`, `"c2"`, `"c3"`, `"c4"`, `"c5"`, `"c6"`, `"\""`}
	broken := []string{`"c0"`, `"c1"`, `"c2"`, `"c3"`, `"c4"`, `"c5"`, `"c6"`, `nul,`}
	for row, i in ([]struct {
		heads:       []string,
		refuse_over: int,
		status:      Status,
		prefix:      string,
	} {
		{full, 0, .Ok, `{"nextPageToken":null,"pages":[`},
		{quoted, 0, .Ok, `{"nextPageToken":"\"","pages":[`},
		{broken, 0, .Response_Invalid, ""},
		{full, 24 * 1024 * 1024, .Memory, ""},
	}) {
		r, parsed := cli_parse(words("files list --page-all --max-pages 8"))
		testing.expect_value(t, parsed, Parsed.Ok)
		f := Served{page = big_page, big = big, heads = row.heads}
		counted := Large{backing = context.allocator, refuse_over = row.refuse_over}
		out := strings.builder_make(runtime.Allocator{large_proc, &counted})
		defer strings.builder_destroy(&out)
		status: Status
		{
			context.allocator = runtime.Allocator{large_proc, &counted}
			status = run_pages(&r, &f, &out)
		}
		testing.expectf(t, status == row.status, "row %d: %v", i, status)
		testing.expectf(t, counted.peak == 1, "row %d: %d large blocks at once", i, counted.peak)
		if row.status != .Ok {
			testing.expect_value(t, len(out.buf), 0)
			continue
		}
		testing.expect_value(t, f.count, 8)
		text := strings.to_string(out)
		testing.expect_value(t, len(text), len(row.prefix) + 8 * PAGE + 7 + 3)
		if len(text) != len(row.prefix) + 8 * PAGE + 7 + 3 {continue}
		testing.expect(t, strings.has_prefix(text, row.prefix) && strings.has_suffix(text, "]}\n"))
		for page in 0 ..< 8 {
			at := len(row.prefix) + page * (PAGE + 1)
			testing.expectf(t, text[at:at + PAGE] == string(big_page(&f, page)), "row %d: page %d", i, page)
			if page < 7 {testing.expect_value(t, text[at + PAGE], u8(','))}
		}
	}
}
