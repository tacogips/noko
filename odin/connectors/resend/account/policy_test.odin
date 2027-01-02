#+test
package resend_account

import "core:testing"
import "../spec"
import "../../secret"

POLICY :: `{"family":"resend","version":1,"owner":{"uid":501,"device":1,"inode":2},"account":"work","subject":"tenant","role":"reader","origin":"https://api.resend.com","credentialKind":"api-key","operations":["domains.get"],"limits":{"domains.get":{"bytes":8192}},"targets":{"domains":["example.com"],"domain_ids":["d"]}}`

@(test)
resend_policy_reopens_and_bounds_input :: proc(t: ^testing.T) {
	raw: [secret.MAX_BYTES + 1]u8
	for &b in raw {b = ' '}
	copy(raw[:], POLICY)
	owner := Owner{501, 1, 2}
	first, second, over: Policy_Document
	defer policy_close(&first)
	defer policy_close(&second)
	defer policy_close(&over)
	p, ok := policy_open(&first, string(raw[:secret.MAX_BYTES]), "work", "tenant", .Reader, owner)
	testing.expect(t, ok && allows(&p, .Domains_Get, "d", "") && !allows(&p, .Domains_Get, "other", ""))
	_, again := policy_open(&second, string(first.canonical), "work", "tenant", .Reader, owner)
	testing.expect(t, again && string(first.canonical) == string(second.canonical))
	_, excessive := policy_open(&over, string(raw[:]), "work", "tenant", .Reader, owner)
	testing.expect(t, !excessive)
	testing.expect(t, !download_host(spec.ORIGIN) && !download_host("https://download.resend.test:443") &&
		!download_host("https://127.0.0.1") && !download_host("https://download.resend.test.evil/@"))
}
