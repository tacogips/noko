#+test
package main
import catalog "../../catalog"
import "core:testing"

@(test)
response_format_test :: proc(t: ^testing.T) {
 key := catalog.Snapshot{id = "demo", sequence = 2}; key.authority[0] = 1
 items := []catalog.Receipt_Item{{key = key}}
 receipt := catalog.Receipt{commit = 3, items = items}
 buf: [512]u8
 s, ok := receipt_json(buf[:], receipt)
 testing.expect(t, ok && s == "{\"commit\":\"3\",\"snapshots\":[\"01000000000000000000000000000000/demo/2\"]}\n")
 _, short := receipt_json(buf[:8], receipt); testing.expect(t, !short)
 raw, copied := raw_export(buf[:], []u8{65, 10, 0}); testing.expect(t, copied && len(raw) == 3 && raw[2] == 0)
 testing.expect(t, catalog_exit(.Cancelled) == 130 && catalog_exit(.Deadline) == 124 && catalog_exit(.Conflict) == 1)
}

@(test)
page_response_test :: proc(t: ^testing.T) {
 entry := catalog.Page_Entry{id_len = 4, sequence = 2, commit = 3}
 copy(entry.id[:], "demo")
 entries := []catalog.Page_Entry{entry}
 reply := catalog.Reply{entries = entries, count = 1}
 buf: [512]u8
 s, ok := pages_json(buf[:], reply, .List)
 testing.expect(t, ok && s == `{"entries":[{"id":"demo","sequence":"2","commit":"3","kind":0}],"next":null}` + "\n")
 _, short := pages_json(buf[:8], reply, .List)
 testing.expect(t, !short)
 testing.expect(t, catalog_pages([]string{"versions"}) == 2)
}

@(test)
detail_response_test :: proc(t: ^testing.T) {
 detail := catalog.Detail{id_len = 4, sequence = 1, commit = 1}
 copy(detail.id[:], "demo")
 detail.authority[0] = 1
 buf: [2048]u8
 response, ok := detail_json(buf[:], detail)
 testing.expect(t, ok && len(response) > 0)
 testing.expect(t, ok && response == `{"id":"demo","snapshot":"01000000000000000000000000000000/demo/1","commit":"1","parent":"0","restore":"0","kind":0,"revision":"0000000000000000000000000000000000000000000000000000000000000000","instance":"0000000000000000000000000000000000000000000000000000000000000000","graph":{"entry":0,"max_issues":0,"node_steps":[],"step_node":[],"edges":[]}}` + "\n")
}
