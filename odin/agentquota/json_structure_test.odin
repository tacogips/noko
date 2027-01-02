#+test
package agentquota

import "core:testing"

@(test)
json_structure_validation :: proc(t: ^testing.T) {
 good := [?]string{`{}`, `{"a":[true,null,{"b":-2.3e2}]}`, `{"😀":1,"x":2}`}
 for s in good { testing.expect(t, json_document(transmute([]u8)s,)) }
 bad := [?]string{`[]`, `{} {}`, `{"a":1,}`, `{"a":1,"\u0061":2}`, `{"😀":1,"\uD83D\uDE00":2}`, `{"":1}`, `{"a":[1,]}`, `{"a":truex}`}
 for s in bad { testing.expect(t, !json_document(transmute([]u8)s,)) }
}

// Exercise the documented structural limits separately from provider decoding.
@(test)
json_structure_limit_boundaries :: proc(t: ^testing.T) {
 good := [?]string{
  `{"a":{"b":{"c":{"d":{"e":{"f":{"g":0}}}}}}}`,
  `{"1234567890123456789012345678901234567890123456789012345678901234":0}`,
  `{"a":0,"b":0,"c":0,"d":0,"e":0,"f":0,"g":0,"h":0,"i":0,"j":0,"k":0,"l":0,"m":0,"n":0,"o":0,"p":0,"q":0,"r":0,"s":0,"t":0,"u":0,"v":0,"w":0,"x":0,"y":0,"z":0,"A":0,"B":0,"C":0,"D":0,"E":0,"F":0}`,
 }
 bad := [?]string{
  `{"a":{"b":{"c":{"d":{"e":{"f":{"g":{"h":0}}}}}}}}`,
  `{"12345678901234567890123456789012345678901234567890123456789012345":0}`,
  `{"a":0,"b":0,"c":0,"d":0,"e":0,"f":0,"g":0,"h":0,"i":0,"j":0,"k":0,"l":0,"m":0,"n":0,"o":0,"p":0,"q":0,"r":0,"s":0,"t":0,"u":0,"v":0,"w":0,"x":0,"y":0,"z":0,"A":0,"B":0,"C":0,"D":0,"E":0,"F":0,"G":0}`,
  `{"\u0061":0,"a":1}`,
 }
 for s in good { testing.expect(t, json_document(transmute([]u8)s)) }
 for s in bad { testing.expect(t, !json_document(transmute([]u8)s)) }
}
