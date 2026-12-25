#+test
package workcontrol

import "core:testing"

@(private = "file")
DOC :: `mutation Work($a:String!,$b:String!){f(a:$a,b:$b){x}}`
@(private = "file")
NAMES := [2]string{"a", "b"}

@(private = "file")
ok :: proc(body: string) -> bool {
	return wc_envelope_ok(transmute([]u8)body, DOC, NAMES[:])
}

@(test)
envelope_accepts_only_the_closed_shape :: proc(t: ^testing.T) {
	testing.expect(t, ok(`{"query":"mutation Work($a:String!,$b:String!){f(a:$a,b:$b){x}}","variables":{"a":"1","b":"2"}}`))
	testing.expect(t, ok(` { "variables" : { "b" : "2" , "a" : "1" } , "query" : "mutation Work($a:String!,$b:String!){f(a:$a,b:$b){x}}" } `))
	// Escapes decode before the comparison, so an escaped spelling is equal.
	testing.expect(t, ok(`{"query":"mutation Work($a:String!,$b:String!){f(a:$a,b:$b){x}}","variables":{"a":"1","b":""}}`))
	testing.expect(t, ok(`{"query":"mutation Work($a:String!,$b:String!){f(a:$a,b:$b){x}}","variables":{"a":"é😀","b":"\n"}}`))
}

@(test)
envelope_refuses_every_other_shape :: proc(t: ^testing.T) {
	q :: `"query":"mutation Work($a:String!,$b:String!){f(a:$a,b:$b){x}}"`
	v :: `"variables":{"a":"1","b":"2"}`
	bad := []string {
		``,
		`{}`,
		`[]`,
		`{` + q + `}`,
		`{` + v + `}`,
		`{` + q + `,` + v + `,"operationName":null}`,
		`{` + q + `,` + v + `,"extensions":{}}`,
		`{` + q + `,` + q + `,` + v + `}`,
		`{` + q + `,` + v + `,` + v + `}`,
		// A duplicate spelled with an escape is still a duplicate.
		`{` + q + `,"query":"x",` + v + `}`,
		`{` + q + `,"variables":{"a":"1","a":"2","b":"3"}}`,
		`{` + q + `,"variables":{"a":"1","a":"2"}}`,
		`{` + q + `,"variables":{"a":"1"}}`,
		`{` + q + `,"variables":{"a":"1","b":"2","c":"3"}}`,
		`{` + q + `,"variables":{"a":1,"b":"2"}}`,
		`{` + q + `,"variables":{"a":null,"b":"2"}}`,
		`{` + q + `,"variables":{"a":{"x":"1"},"b":"2"}}`,
		`{` + q + `,"variables":null}`,
		`{` + q + `,"variables":[]}`,
		// Document variants the engine could merge or skip.
		`{"query":"mutation Work($a:String!,$b:String!){f(a:$a,b:$b){x}} ",` + v + `}`,
		`{"query":"mutation Work($a:String!,$b:String!){f(a:$a,b:$b){x x}}",` + v + `}`,
		`{"query":"mutation Work($a:String!,$b:String!){g:f(a:$a,b:$b){x}}",` + v + `}`,
		`{"query":"mutation Work($a:String!,$b:String! = \"d\"){f(a:$a,b:$b){x}}",` + v + `}`,
		`{"query":1,` + v + `}`,
		// Trailing bytes and malformed strings.
		`{` + q + `,` + v + `}x`,
		`{` + q + `,` + v + `,}`,
		`{` + q + `,` + v,
		`{"query":"mutation \ud83d","variables":{"a":"1","b":"2"}}`,
		`{` + q + `,"variables":{"a":"\x","b":"2"}}`,
		"{" + q + ",\"variables\":{\"a\":\"1\n\",\"b\":\"2\"}}",
	}
	for body in bad { testing.expect(t, !ok(body), body) }
}
