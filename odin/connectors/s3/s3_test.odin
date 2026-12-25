#+test
package connector_s3

import "core:mem"
import "core:strings"
import "core:testing"
import secret "../secret"
import transport "../transport"
import http "../../../vendor/odin-http-client/odin/http"
import s3xml "../../../vendor/soko/odin/s3xml"

// The signatures and the cursor digest were computed apart from this package
// with Python's hmac and hashlib.
@(private = "file")
KEY_ID :: "AKIAIOSFODNN7EXAMPLE"
@(private = "file")
SECRET_KEY :: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"
@(private = "file")
TIME :: i64(1369353600) // 20130524T000000Z
@(private = "file")
ENDPOINT :: "https://s3.us-east-1.amazonaws.com"
@(private = "file")
HOST :: "s3.us-east-1.amazonaws.com"
@(private = "file")
OBJECT :: "reports/a b+ü.txt"

@(private = "file")
account :: proc() -> Account {
	return {
		endpoint = ENDPOINT,
		region = "us-east-1",
		key_id = KEY_ID,
		bucket = "examplebucket",
		prefix = "reports/",
		rights = {.Read, .Write},
		max_bytes = MAX_OBJECT,
	}
}

@(test)
parse_accepts_and_refuses :: proc(t: ^testing.T) {
	login := []string{"login", "--account", "reports", "--endpoint", ENDPOINT + "/", "--region=eu-west-1", "--bucket", "acme-data"}
	r, ok := parse(login)
	testing.expect(t, ok)
	testing.expect_value(t, r.verb, Verb.Login)
	testing.expect_value(t, r.name, "reports")
	testing.expect_value(t, r.account.endpoint, ENDPOINT)
	testing.expect_value(t, r.account.region, "eu-west-1")
	testing.expect_value(t, r.account.bucket, "acme-data")
	testing.expect_value(t, r.account.prefix, "")
	testing.expect_value(t, r.account.rights, Rights{.Read})
	testing.expect_value(t, r.account.max_bytes, MAX_OBJECT)
	testing.expect(t, !r.replace)

	r, ok = parse({"login", "--account=a", "--endpoint=https://h.test", "--region", "r", "--bucket=bkt",
		"--prefix=reports/", "--allow", "delete,read,write", "--max-bytes=1", "--replace"})
	testing.expect(t, ok)
	testing.expect_value(t, r.account.prefix, "reports/")
	testing.expect_value(t, r.account.rights, Rights{.Read, .Write, .Delete})
	testing.expect_value(t, r.account.max_bytes, 1)
	testing.expect(t, r.replace)

	r, ok = parse({"accounts"})
	testing.expect(t, ok && r.verb == .Accounts)
	r, ok = parse({"logout", "--account", "a"})
	testing.expect(t, ok && r.verb == .Logout && r.name == "a")
	r, ok = parse({"check", "--account=a"})
	testing.expect(t, ok && r.verb == .Check)
	r, ok = parse({"put", "--account", "a", "--key", "k/x", "--if-match", `"e"`, "--if-none-match=*"})
	testing.expect(t, ok && r.verb == .Put && r.key == "k/x" && r.if_match == `"e"` && r.if_none_match == "*")
	r, ok = parse({"get", "--account", "a", "--key=--odd", "--range", "0-18446744073709551615"})
	testing.expect(t, ok && r.verb == .Get && r.key == "--odd")
	wanted, ranged := r.range.?
	testing.expect(t, ranged && wanted.first == 0 && wanted.last == max(u64))
	r, ok = parse({"head", "--account", "a", "--key", "k"})
	testing.expect(t, ok && r.verb == .Head)
	r, ok = parse({"delete", "--account", "a", "--key", "k"})
	testing.expect(t, ok && r.verb == .Delete)
	r, ok = parse({"list", "--account", "a"})
	testing.expect(t, ok && r.verb == .List)
	testing.expect_value(t, r.limit, DEFAULT_LIST)
	_, has_prefix := r.prefix.?
	testing.expect(t, !has_prefix)
	r, ok = parse({"list", "--account", "a", "--prefix=", "--delimiter", "/", "--limit=1000", "--cursor", "c"})
	testing.expect(t, ok && r.delimiter == "/" && r.limit == 1000 && r.cursor == "c")
	listed, listed_set := r.prefix.?
	testing.expect(t, listed_set && listed == "")

	for args in ([][]string{{}, {"--help"}, {"-h"}, {"login", "--help"}, {"put", "-h"}}) {
		r, ok = parse(args)
		testing.expect(t, ok && r.verb == .Help)
	}

	refused := [][]string {
		{"copy"},
		{"put", "--account", "a"}, // missing key
		{"head", "--key", "k"}, // missing account
		{"login", "--account", "a", "--region", "r", "--bucket", "bkt"}, // missing endpoint
		{"accounts", "--account", "a"},
		{"head", "--account", "a", "--key", "k", "--range", "0-1"}, // misplaced
		{"head", "--account", "a", "--key", "k", "--unknown", "1"},
		{"head", "--account", "a", "--account", "a", "--key", "k"}, // repeated
		{"head", "--account", "a", "--key"}, // no value
		{"head", "--account", "a", "--key", "--odd"},
		{"head", "--account", "a", "--key="},
		{"head", "--account", "A", "--key", "k"},
		{"head", "--account", "a", "--key", "a/../b"},
		{"get", "--account", "a", "--key", "k", "--range", "2-1"},
		{"get", "--account", "a", "--key", "k", "--range", "01-2"},
		{"get", "--account", "a", "--key", "k", "--range", "+1-2"},
		{"get", "--account", "a", "--key", "k", "--range", "1-18446744073709551616"},
		{"get", "--account", "a", "--key", "k", "--range", "1"},
		{"get", "--account", "a", "--key", "k", "--if-match", "a b"},
		{"list", "--account", "a", "--limit", "0"},
		{"list", "--account", "a", "--limit", "1001"},
		{"list", "--account", "a", "--limit", "01"},
		{"list", "--account", "a", "--delimiter", "12345678901234567"},
		{"list", "--account", "a", "--cursor="},
		{"login", "--account", "a", "--endpoint", "http://h.test", "--region", "r", "--bucket", "bkt"},
		{"login", "--account", "a", "--endpoint", "https://h.test", "--region", "r r", "--bucket", "bkt"},
		{"login", "--account", "a", "--endpoint", "https://h.test", "--region", "r", "--bucket", "B"},
		{"login", "--account", "a", "--endpoint", "https://h.test", "--region", "r", "--bucket", "bkt", "--prefix", "x"},
		{"login", "--account", "a", "--endpoint", "https://h.test", "--region", "r", "--bucket", "bkt", "--allow", "read,read"},
		{"login", "--account", "a", "--endpoint", "https://h.test", "--region", "r", "--bucket", "bkt", "--allow", "read,"},
		{"login", "--account", "a", "--endpoint", "https://h.test", "--region", "r", "--bucket", "bkt", "--max-bytes", "0"},
		{"login", "--account", "a", "--endpoint", "https://h.test", "--region", "r", "--bucket", "bkt", "--max-bytes", "67108865"},
		{"login", "--account", "a", "--endpoint", "https://h.test", "--region", "r", "--bucket", "bkt", "--replace=yes"},
	}
	for args in refused {
		_, accepted := parse(args)
		testing.expectf(t, !accepted, "accepted %v", args)
	}
}

@(test)
account_text :: proc(t: ^testing.T) {
	subject, scopes, st := account_encode(account())
	defer delete(subject)
	defer delete(scopes)
	testing.expect_value(t, st, Status.Ok)
	testing.expect_value(t, subject, "noko-s3 1 https://s3.us-east-1.amazonaws.com us-east-1 AKIAIOSFODNN7EXAMPLE")
	testing.expect_value(t, scopes, "read,write 67108864 examplebucket reports/")
	back, ok := account_decode(subject, scopes)
	testing.expect(t, ok)
	testing.expect_value(t, back, account())

	for prefix in ([]string{"", "my reports/"}) {
		a := account()
		a.prefix = prefix
		s, c, encoded := account_encode(a)
		defer delete(s)
		defer delete(c)
		testing.expect_value(t, encoded, Status.Ok)
		got, decoded := account_decode(s, c)
		testing.expect(t, decoded && got.prefix == prefix)
	}

	bad := [][2]string {
		{"noko-s3 2 https://s3.us-east-1.amazonaws.com us-east-1 AKIAIOSFODNN7EXAMPLE", "read,write 67108864 examplebucket reports/"},
		{subject, "write,read 67108864 examplebucket reports/"},
		{subject, "read,write 067108864 examplebucket reports/"},
		{subject, "read,write  67108864 examplebucket reports/"},
		{subject, "read,write 67108864 examplebucket"},
		{subject, "read,write 67108865 examplebucket reports/"},
		{subject, "list 67108864 examplebucket reports/"},
		{"noko-s3 1 http://s3.us-east-1.amazonaws.com us-east-1 AKIAIOSFODNN7EXAMPLE", "read 1 examplebucket "},
	}
	for pair in bad {
		_, decoded := account_decode(pair[0], pair[1])
		testing.expectf(t, !decoded, "decoded %q %q", pair[0], pair[1])
	}
}

@(test)
endpoint_rules :: proc(t: ^testing.T) {
	clean, host, ok := endpoint_parse(ENDPOINT)
	testing.expect(t, ok && clean == ENDPOINT && host == HOST)
	clean, host, ok = endpoint_parse("https://ref.supabase.co/storage/v1/s3")
	testing.expect(t, ok && clean == "https://ref.supabase.co/storage/v1/s3" && host == "ref.supabase.co")
	clean, host, ok = endpoint_parse("https://h.test/")
	testing.expect(t, ok && clean == "https://h.test" && host == "h.test")
	for text in ([]string{
		"http://localhost:9000",
		"http://storage.example.test",
		"https://@h.test",
		"https://u@h.test",
		"https://h.test?x",
		"https://h.test#f",
		"https://h.test:9000",
		"https://127.0.0.1",
		"https://H.test",
		"https://h.test/a/../b",
		"https://h.test//a",
		"https://h.test//",
		"https://h.test/a%20b",
		"https://h.0x1f",
		"https://localhost",
		"https://",
	}) {
		_, _, accepted := endpoint_parse(text)
		testing.expectf(t, !accepted, "accepted %q", text)
	}
}

@(private = "file")
credential :: proc(key_id, private_key: string, extra := "") -> string {
	return strings.concatenate({`{"version":1,"active":{"accessKeyId":"`, key_id, `","secretAccessKey":"`, private_key, `"`, extra, `}}`}, context.temp_allocator)
}

@(test)
credential_file :: proc(t: ^testing.T) {
	text := credential(KEY_ID, SECRET_KEY)
	key_id, private_key, st := credential_parse(transmute([]u8)text)
	testing.expect_value(t, st, Status.Ok)
	testing.expect_value(t, key_id, KEY_ID)
	testing.expect_value(t, secret.expose(private_key), SECRET_KEY)
	delete(key_id)
	secret.destroy(&private_key)

	refused := []string {
		credential(KEY_ID, SECRET_KEY, `,"sessionToken":"x"`),
		credential(KEY_ID, SECRET_KEY, `,"principalId":"p"`),
		`{"version":1,"principalId":"p","active":{"accessKeyId":"k","secretAccessKey":"0123456789abcdef"}}`,
		`{"version":2,"active":{"accessKeyId":"k","secretAccessKey":"0123456789abcdef"}}`,
		`{"version":"1","active":{"accessKeyId":"k","secretAccessKey":"0123456789abcdef"}}`,
		credential("k", "0123456789abcde"), // 15 bytes
		credential("k", "0123456789 abcdef"),
		credential("k/x", SECRET_KEY),
		`{"version":1,"version":1,"active":{"accessKeyId":"k","secretAccessKey":"0123456789abcdef"}}`,
		`[1]`,
		`{"version":1,"active":{"accessKeyId":"k","secretAccessKey":"0123456789abcdef"`,
		``,
	}
	for body in refused {
		id, key, status := credential_parse(transmute([]u8)body)
		testing.expectf(t, status == .Bad_Credential && id == "" && key == nil, "%q gave %v", body, status)
		delete(id)
		secret.destroy(&key)
	}
}

@(test)
admission :: proc(t: ^testing.T) {
	Need :: struct {
		verb:  Verb,
		right: Right,
	}
	needs := [?]Need{{.Check, .Read}, {.Put, .Write}, {.Get, .Read}, {.Head, .Read}, {.List, .Read}, {.Delete, .Delete}}
	for mask in 0 ..< 8 {
		a := account()
		a.rights = {}
		for right, bit in ([?]Right{.Read, .Write, .Delete}) {
			if mask & (1 << uint(bit)) != 0 {a.rights += {right}}
		}
		for need in needs {
			r := Request{verb = need.verb, key = "reports/x"}
			want := need.right in a.rights ? Status.Ok : Status.Not_Allowed
			testing.expectf(t, admit(a, &r, "reports/") == want, "%v with %v", need.verb, a.rights)
		}
	}

	a := account()
	a.rights = {.Read, .Write, .Delete}
	for verb in ([]Verb{.Put, .Get, .Head, .Delete}) {
		for key in ([]string{"reports", "reports/", "reportsx/a", "other/a"}) {
			r := Request{verb = verb, key = key}
			testing.expectf(t, admit(a, &r, "") == .Not_Allowed, "%v %q", verb, key)
		}
		for key in ([]string{"reports/../x", "reports/./x", ""}) {
			r := Request{verb = verb, key = key}
			testing.expectf(t, admit(a, &r, "") == .Usage, "%v %q", verb, key)
		}
		for key in ([]string{"reports//x", "reports/a/"}) {
			r := Request{verb = verb, key = key}
			testing.expectf(t, admit(a, &r, "") == .Ok, "%v %q", verb, key)
		}
	}
	listing := Request{verb = .List}
	testing.expect_value(t, admit(a, &listing, "reports/20"), Status.Ok)
	testing.expect_value(t, admit(a, &listing, "report"), Status.Not_Allowed)
	testing.expect_value(t, admit(a, &listing, ""), Status.Not_Allowed)
}

@(test)
range_rule :: proc(t: ^testing.T) {
	for first in u64(0) ..< 6 {
		for last in first ..< 6 {
			want := Range{first, last}
			for start in u64(0) ..< 6 {
				for end in u64(0) ..< 6 {
					for total in u64(0) ..< 6 {
						// The asked offsets that exist in the object.
						low, high, count := u64(0), u64(0), u64(0)
						for offset in u64(0) ..< total {
							if offset < first || offset > last {continue}
							if count == 0 {low = offset}
							high = offset
							count += 1
						}
						for length in u64(0) ..< 8 {
							expected := count != 0 && start == low && end == high && length == count
							got := range_ok(want, start, end, total, length)
							testing.expectf(t, got == expected, "%v answer %d-%d/%d length %d", want, start, end, total, length)
						}
					}
				}
			}
		}
	}
	top := max(u64)
	testing.expect(t, !range_ok({top, top}, top, top, top, 1))
	testing.expect(t, !range_ok({0, top}, 0, top, 1, 1))
	testing.expect(t, !range_ok({1, 2}, top, 2, 3, 2))
	testing.expect(t, !range_ok({1, 2}, 1, 2, 3, top))
	testing.expect(t, range_ok({0, top}, 0, top - 1, top, top))
}

@(test)
content_range_text :: proc(t: ^testing.T) {
	first, last, total, ok := content_range("bytes 1-2/4")
	testing.expect(t, ok && first == 1 && last == 2 && total == 4)
	for text in ([]string{
		"",
		"bytes */4",
		"bytes 1-2/*",
		"bytes=1-2/4",
		"bytes +1-2/4",
		"bytes 01-2/4",
		"bytes 1-2/123456789012345678901",
		"bytes 1-2/4 ",
		"bytes 1-2/4x",
		"bytes 1/2-4",
		"items 1-2/4",
	}) {
		_, _, _, accepted := content_range(text)
		testing.expectf(t, !accepted, "accepted %q", text)
	}
}

// The credential value of one signed request; the headers are checked here.
@(private = "file")
sign :: proc(t: ^testing.T, method: http.Method, url: string, extra: []http.Field, body: []u8, out: ^Signed) -> string {
	st := signed_make(out, method, url, KEY_ID, SECRET_KEY, "us-east-1", extra, body, TIME)
	testing.expect_value(t, st, Status.Ok)
	for field in out.fields[:out.count] {
		testing.expect(t, field.name != "host" && field.name != "authorization")
	}
	return secret.expose(out.credential)
}

@(test)
signatures :: proc(t: ^testing.T) {
	url, st := url_build(account(), HOST, OBJECT, "")
	defer delete(url)
	testing.expect_value(t, st, Status.Ok)
	testing.expect_value(t, url, ENDPOINT + "/examplebucket/reports/a%20b%2B%C3%BC.txt")

	plain: Signed
	defer signed_destroy(&plain)
	value := sign(t, .GET, url, nil, nil, &plain)
	testing.expect_value(t, value, "Credential=AKIAIOSFODNN7EXAMPLE/20130524/us-east-1/s3/aws4_request,SignedHeaders=host;x-amz-content-sha256;x-amz-date,Signature=19352dbeb8b9912b8811f827017d20c12b199758860013fbd68ed8d722ee6d15")
	testing.expect_value(t, plain.count, 2)

	conditional: Signed
	defer signed_destroy(&conditional)
	extra := []http.Field{{"range", "bytes=0-9"}, {"if-match", `"abc"`}}
	value = sign(t, .GET, url, extra, nil, &conditional)
	testing.expect(t, strings.has_suffix(value, ",SignedHeaders=host;if-match;range;x-amz-content-sha256;x-amz-date,Signature=3fb71d14268d7b466321197105c5bdc880cfd5d43cebf80f91c34af404681611"), value)
	testing.expect_value(t, conditional.count, 4)

	upload: Signed
	defer signed_destroy(&upload)
	data := "data"
	value = sign(t, .PUT, url, {{"if-none-match", "*"}}, transmute([]u8)data, &upload)
	testing.expect(t, strings.has_suffix(value, ",Signature=3422fc801151e4d3cf4e74f09017bc17e4259b61bf880fc1f8aa41cc60d16aa2"), value)

	query, query_st := list_query("reports/", "/", "page +/=", 2)
	defer delete(query)
	testing.expect_value(t, query_st, Status.Ok)
	testing.expect_value(t, query, "list-type=2&prefix=reports%2F&max-keys=2&delimiter=%2F&continuation-token=page%20%2B%2F%3D")
	list_url, list_st := url_build(account(), HOST, "", query)
	defer delete(list_url)
	testing.expect_value(t, list_st, Status.Ok)
	listing: Signed
	defer signed_destroy(&listing)
	value = sign(t, .GET, list_url, nil, nil, &listing)
	testing.expect(t, strings.has_suffix(value, ",Signature=ff38cb473599b6c46f92a4a078c3ae296aabd484bbf26d82070e2abfc4436a58"), value)

	long := strings.repeat(" ", MAX_TARGET / 3 + 1, context.temp_allocator)
	_, over := url_build(account(), HOST, long, "")
	testing.expect_value(t, over, Status.Too_Large)
}

@(test)
cursor_text :: proc(t: ^testing.T) {
	binding := Binding{ENDPOINT, "us-east-1", "examplebucket", "reports/", "reports/", "/", 2}
	SEALED :: "s3.1.a363056af5ea1e1ab311ed0245eba4e89ca67529a4c5b43638bfc190ab4aa2e5.70616765202b2f3d"
	cursor, st := cursor_seal(binding, "page +/=")
	defer delete(cursor)
	testing.expect_value(t, st, Status.Ok)
	testing.expect_value(t, cursor, SEALED)
	token, opened := cursor_open(binding, SEALED)
	testing.expect_value(t, opened, Status.Ok)
	testing.expect_value(t, token, "page +/=")
	delete(token)

	others: [7]Binding
	for &other in others {other = binding}
	others[0].endpoint = "https://s3.example.test"
	others[1].region = "eu-west-1"
	others[2].bucket = "otherbucket"
	others[3].account_prefix = ""
	others[4].list_prefix = "reports/x"
	others[5].delimiter = ""
	others[6].limit = 3
	for other, i in others {
		text, status := cursor_open(other, SEALED)
		testing.expectf(t, status == .Bad_Cursor && text == "", "binding %d", i)
		delete(text)
	}

	head := SEALED[:len(SEALED) - len("70616765202b2f3d")]
	// A local listing cursor starts with its own digest.
	local := "a363056af5ea1e1ab311ed0245eba4e89ca67529a4c5b43638bfc190ab4aa2e5.70616765202b2f3d0"
	for text in ([]string{
		strings.concatenate({head, "70616765202B2F3D"}, context.temp_allocator),
		strings.concatenate({head, "707"}, context.temp_allocator),
		head,
		strings.concatenate({head, strings.repeat("61", MAX_TOKEN + 1, context.temp_allocator)}, context.temp_allocator),
		local,
	}) {
		bad, status := cursor_open(binding, text)
		testing.expectf(t, status == .Bad_Cursor, "%q gave %v", text, status)
		delete(bad)
	}
}

@(test)
classification :: proc(t: ^testing.T) {
	Row :: struct {
		code:        transport.Code,
		delivery:    transport.Delivery,
		status:      int,
		reason:      Reason,
		read, write: Status,
	}
	rows := []Row {
		// Nothing was sent.
		{.Connect, .Not_Sent, 0, .None, .Unavailable, .Unavailable},
		{.Resolution, .Not_Sent, 0, .None, .Unavailable, .Unavailable},
		{.Tls_Validation, .Not_Sent, 0, .None, .Untrusted, .Untrusted},
		{.Address_Refused, .Not_Sent, 0, .None, .Address_Refused, .Address_Refused},
		{.Host_Refused, .Not_Sent, 0, .None, .Address_Refused, .Address_Refused},
		{.Unsupported, .Not_Sent, 0, .None, .Unsupported, .Unsupported},
		{.Memory, .Not_Sent, 0, .None, .Memory, .Memory},
		{.Cancelled, .Not_Sent, 0, .None, .Cancelled, .Cancelled},
		// Sent, no definite answer.
		{.Io, .Unknown, 0, .None, .Unavailable, .Unknown_Result},
		{.Timeout, .Unknown, 0, .None, .Unavailable, .Unknown_Result},
		{.Cancelled, .Unknown, 0, .None, .Cancelled, .Unknown_Result},
		{.Io, .Answered, 200, .None, .Unavailable, .Unknown_Result},
		{.Too_Large, .Answered, 200, .None, .Too_Large, .Unknown_Result},
		{.Encoding, .Answered, 200, .None, .Encoding, .Unknown_Result},
		{.Protocol, .Answered, 200, .None, .Bad_Response, .Unknown_Result},
		{.Rate_Limited, .Answered, 429, .None, .Unavailable, .Unavailable},
		// A refusal whose text was not read.
		{.Too_Large, .Answered, 403, .None, .Access_Denied, .Access_Denied},
		{.Io, .Answered, 404, .None, .Not_Found, .Not_Found},
		{.Encoding, .Answered, 412, .None, .Precondition, .Precondition},
		{.Protocol, .Answered, 503, .None, .Unavailable, .Unknown_Result},
		// By status.
		{.None, .Answered, 200, .None, .Ok, .Ok},
		{.None, .Answered, 204, .None, .Ok, .Ok},
		{.None, .Answered, 206, .None, .Ok, .Ok},
		{.None, .Answered, 304, .None, .Not_Modified, .Not_Modified},
		{.None, .Answered, 301, .None, .Wrong_Place, .Wrong_Place},
		{.None, .Answered, 400, .Wrong_Region, .Wrong_Place, .Wrong_Place},
		{.None, .Answered, 401, .None, .Access_Denied, .Access_Denied},
		{.None, .Answered, 403, .None, .Access_Denied, .Access_Denied},
		{.None, .Answered, 403, .Bad_Key, .Key_Refused, .Key_Refused},
		{.None, .Answered, 400, .Bad_Key, .Key_Refused, .Key_Refused},
		{.None, .Answered, 404, .No_Bucket, .No_Bucket, .No_Bucket},
		{.None, .Answered, 404, .None, .Not_Found, .Not_Found},
		{.None, .Answered, 412, .None, .Precondition, .Precondition},
		{.None, .Answered, 416, .None, .Bad_Range, .Bad_Range},
		{.None, .Answered, 408, .None, .Unavailable, .Unknown_Result},
		{.None, .Answered, 409, .None, .Unavailable, .Unavailable},
		{.None, .Answered, 429, .None, .Unavailable, .Unavailable},
		{.None, .Answered, 500, .None, .Unavailable, .Unknown_Result},
		{.None, .Answered, 503, .None, .Unavailable, .Unknown_Result},
		{.None, .Answered, 400, .None, .Rejected, .Rejected},
	}
	for row in rows {
		answer := Answer{row.code, row.delivery, row.status, row.reason}
		testing.expectf(t, classify(.Get, answer) == row.read, "read %v gave %v", row, classify(.Get, answer))
		for verb in ([]Verb{.Put, .Delete}) {
			testing.expectf(t, classify(verb, answer) == row.write, "%v %v gave %v", verb, row, classify(verb, answer))
		}
	}
	missing := Answer{.None, .Answered, 404, .None}
	testing.expect_value(t, classify(.List, missing), Status.No_Bucket)
	testing.expect_value(t, classify(.Check, missing), Status.No_Bucket)
	testing.expect_value(t, classify(.Head, missing), Status.Not_Found)

	for st in Status {
		code, name := exit_of(st)
		testing.expectf(t, (st == .Ok) == (code == 0) && (st == .Ok) == (name == ""), "%v", st)
		testing.expectf(t, !strings.contains_any(message(st), "\"\\\n"), "%v", st)
	}
	no_bucket := "<Error><Code>NoSuchBucket</Code><Message>x</Message></Error>"
	testing.expect_value(t, reason_of(404, transmute([]u8)no_bucket), Reason.No_Bucket)
	denied := "<Error><Code>SignatureDoesNotMatch</Code></Error>"
	testing.expect_value(t, reason_of(403, transmute([]u8)denied), Reason.Bad_Key)
	elsewhere := "<Error><Code>PermanentRedirect</Code></Error>"
	testing.expect_value(t, reason_of(301, transmute([]u8)elsewhere), Reason.Wrong_Region)
	junk := "<html>"
	testing.expect_value(t, reason_of(403, transmute([]u8)junk), Reason.None)
}

@(private = "file")
listing :: proc(rows: string, truncated := false, token := "") -> string {
	return strings.concatenate({
		`<?xml version="1.0"?><ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Name>examplebucket</Name><MaxKeys>2</MaxKeys><IsTruncated>`,
		truncated ? "true" : "false",
		"</IsTruncated>",
		token,
		rows,
		"</ListBucketResult>",
	}, context.temp_allocator)
}

@(private = "file")
row :: proc(key: string, etag := "&quot;e&quot;") -> string {
	return strings.concatenate({"<Contents><Key>", key, "</Key><LastModified>t</LastModified><ETag>", etag, "</ETag><Size>7</Size></Contents>"}, context.temp_allocator)
}

@(private = "file")
FOLDER :: "<CommonPrefixes><Prefix>reports/x/</Prefix></CommonPrefixes>"

@(test)
page_rules :: proc(t: ^testing.T) {
	good := listing(strings.concatenate({row("reports/a"), FOLDER}, context.temp_allocator), true, "<NextContinuationToken>n</NextContinuationToken>")
	page, st := page_read(transmute([]u8)good, "reports/", 2, "")
	testing.expect_value(t, st, Status.Ok)
	testing.expect_value(t, len(page.contents), 1)
	testing.expect_value(t, len(page.common_prefixes), 1)
	if len(page.contents) == 1 {
		testing.expect_value(t, page.contents[0].key, "reports/a")
		testing.expect_value(t, page.contents[0].etag, `"e"`)
		testing.expect_value(t, page.contents[0].size, u64(7))
	}
	s3xml.destroy_list_objects_v2(&page)

	long := strings.concatenate({"<NextContinuationToken>", strings.repeat("n", MAX_TOKEN + 1, context.temp_allocator), "</NextContinuationToken>"}, context.temp_allocator)
	doctype, _ := strings.replace(listing(row("reports/a")), "?>", "?><!DOCTYPE x>", 1, context.temp_allocator)
	bad := []string {
		listing(row("other/a")),
		listing(strings.concatenate({row("reports/a"), row("reports/b"), FOLDER}, context.temp_allocator)),
		listing(row("reports/a", "a b")),
		listing(row("reports/a"), true),
		listing(row("reports/a"), true, "<NextContinuationToken>same</NextContinuationToken>"),
		listing(row("reports/a"), true, long),
		doctype,
		"<Error><Code>InternalError</Code><Message>m</Message></Error>",
		listing("<Contents><Key>reports/a</Key><LastModified>t</LastModified><ETag>e</ETag></Contents>"),
		"",
	}
	for body in bad {
		got, status := page_read(transmute([]u8)body, "reports/", 2, "same")
		testing.expectf(t, status == .Bad_Response, "%q gave %v", body, status)
		s3xml.destroy_list_objects_v2(&got)
	}
}

// Fails every allocation from the number fail_at on.
@(private = "file")
Failing :: struct {
	backing:        mem.Allocator,
	count, fail_at: int,
	failed:         bool,
}

@(private = "file")
failing_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	f := (^Failing)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if size > 0 {
			f.count += 1
			if f.count >= f.fail_at {
				f.failed = true
				return nil, .Out_Of_Memory
			}
		}
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

// One constructor: it reports its status and releases what it built.
@(private = "file")
Build :: proc(allocator: mem.Allocator) -> Status

@(private = "file")
sweep :: proc(t: ^testing.T, name: string, build: Build) {
	for fail_at in 1 ..= 500 {
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		defer mem.tracking_allocator_destroy(&track)
		f := Failing{backing = mem.tracking_allocator(&track), fail_at = fail_at}
		st := build({failing_proc, &f})
		testing.expectf(t, st == (f.failed ? .Memory : .Ok), "%s at %d: %v", name, fail_at, st)
		testing.expectf(t, len(track.allocation_map) == 0, "%s at %d leaks", name, fail_at)
		if !f.failed {
			testing.expectf(t, fail_at > 1, "%s never allocated", name)
			return
		}
	}
	testing.expectf(t, false, "%s never succeeded", name)
}

@(test)
memory_failures :: proc(t: ^testing.T) {
	sweep(t, "account", proc(a: mem.Allocator) -> Status {
		subject, scopes, st := account_encode(account(), a)
		delete(subject, a)
		delete(scopes, a)
		return st
	})
	sweep(t, "credential", proc(a: mem.Allocator) -> Status {
		text := credential(KEY_ID, SECRET_KEY)
		key_id, private_key, st := credential_parse(transmute([]u8)text, a)
		delete(key_id, a)
		secret.destroy(&private_key)
		return st
	})
	sweep(t, "url", proc(a: mem.Allocator) -> Status {
		url, st := url_build(account(), HOST, OBJECT, "", a)
		delete(url, a)
		return st
	})
	sweep(t, "signature", proc(a: mem.Allocator) -> Status {
		signed: Signed
		defer signed_destroy(&signed)
		return signed_make(&signed, .GET, ENDPOINT + "/examplebucket/x", KEY_ID, SECRET_KEY, "us-east-1", nil, nil, TIME, a)
	})
	sweep(t, "page", proc(a: mem.Allocator) -> Status {
		body := listing(row("reports/a"), true, "<NextContinuationToken>n</NextContinuationToken>")
		page, st := page_read(transmute([]u8)body, "reports/", 2, "", a)
		if st == .Ok {s3xml.destroy_list_objects_v2(&page, a)}
		return st
	})
}
