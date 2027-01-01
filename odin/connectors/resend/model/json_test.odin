#+test
package resend_model

import "core:encoding/json"
import "core:testing"

@(test)
resend_rejects_ambiguous_json :: proc(t: ^testing.T) {
	bad := [?]string{
		`{"value":1,"\u0076alue":2}`, `{"value":9223372036854775808}`, `{"value":-9223372036854775809}`,
		`{"value":2e10000}`, `{"value":1,}`, `{"value":1} []`, "{\"value\":\"\xff\"}",
		"{\"value\":1}\x00", "{\"value\":1}\x00{}", `{"value":"unfinished`, `{"value":[1`,
	}
	for value in bad {
		doc: Document
		_, ok := open(&doc, value, 1024)
		close(&doc)
		testing.expect(t, !ok)
	}
	doc: Document
	defer close(&doc)
	value, ok := open(&doc, `{"Unknown":{"MiXeD":1},"SecretEcho":"%66ixture%2fkey"}`, 1024)
	testing.expect(t, ok && sanitize(&value, "fixture/key"))
	bytes, rendered := marshal_safe(value, "fixture/key", 1024)
	defer delete(bytes)
	testing.expect(t, rendered)
	check: Document
	defer close(&check)
	result, decoded := open(&check, string(bytes), 1024)
	root, object := result.(json.Object)
	maps, nested := root["Unknown"].(json.Object)
	_, removed := root["SecretEcho"].(json.Null)
	mixed, integer := maps["MiXeD"].(json.Integer)
	testing.expect(t, decoded && object && nested && removed && integer && mixed == 1)
}

@(test)
resend_json_accepts_complete_document :: proc(t: ^testing.T) {
	inputs := [?]string{
		`{"value":42}`, " \n\t{\"value\":42}\r\n",
	}
	for input in inputs {
		doc: Document
		defer close(&doc)
		value, valid := open(&doc, input, 1024)
		obj, object := value.(json.Object)
		n, integral := integer(obj, "value")
		testing.expect(t, valid && object && integral && n == 42)
	}
}
