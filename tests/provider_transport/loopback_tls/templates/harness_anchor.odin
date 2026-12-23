#+build darwin
package providertransport

// TEST-ONLY. Staged by check.py into a disposable copy of this package. S6 of
// adapter-design.md calls harness_set_anchor inside trust_evaluate, in the
// private trust helper, on the one SecTrustRef of the evaluation in progress.
// The anchor is the disposable synthetic CA of this case, read from the file
// `anchor.der` in the helper's working directory. Nothing is installed, no
// keychain or trust setting is written, and the policy (SSL for the exact
// authority), dates, no network fetch and the evaluation itself stay production.
// With anchors-only set, no system root can vouch for the chain in this
// evaluation, so only the case's CA is accepted.

import "core:c"
import "core:sys/posix"

foreign import hnsec "system:Security.framework"

HARNESS_ANCHOR_FILE :: "anchor.der"
HARNESS_ANCHOR_MAX :: 4096

@(default_calling_convention = "c")
foreign hnsec {
	@(private)
	SecTrustSetAnchorCertificates :: proc(trust: rawptr, anchors: rawptr) -> i32 ---
	@(private)
	SecTrustSetAnchorCertificatesOnly :: proc(trust: rawptr, only: u8) -> i32 ---
}

// Total length of one DER SEQUENCE, or 0 when the header is not one. Used to
// require exactly one certificate and nothing after it.
@(private)
harness_der_total :: proc(b: []u8) -> int {
	if len(b) < 2 || b[0] != 0x30 { return 0 }
	if b[1] < 0x80 { return 2 + int(b[1]) }
	k := int(b[1] & 0x7f)
	if k < 1 || k > 2 || len(b) < 2 + k { return 0 }
	l := 0
	for i in 0 ..< k {
		l = l << 8 | int(b[2 + i])
	}
	return 2 + k + l
}

@(private)
harness_set_anchor :: proc(trust: rawptr) -> bool {
	if trust == nil { return false }
	// Read-only (O_RDONLY is the empty access mode), relative to the cwd.
	fd := posix.open(cstring(HARNESS_ANCHOR_FILE), {.CLOEXEC, .NOFOLLOW})
	if fd < 0 { return false }
	defer posix.close(fd)
	buf: [HARNESS_ANCHOR_MAX + 1]u8
	n := 0
	for {
		r := posix.read(fd, raw_data(buf[n:]), c.size_t(len(buf) - n))
		if r == 0 { break }
		if r < 0 {
			if posix.errno() == .EINTR { continue }
			return false
		}
		n += int(r)
		if n > HARNESS_ANCHOR_MAX { return false }
	}
	if n == 0 || harness_der_total(buf[:n]) != n { return false }

	data := CFDataCreate(nil, &buf[0], n)
	if data == nil { return false }
	cert := SecCertificateCreateWithData(nil, data)
	CFRelease(data)
	if cert == nil { return false }
	defer CFRelease(cert)
	refs := [1]rawptr{cert}
	anchors := CFArrayCreate(nil, &refs[0], 1, nil)
	if anchors == nil { return false }
	defer CFRelease(anchors)
	if SecTrustSetAnchorCertificates(trust, anchors) != 0 { return false }
	return SecTrustSetAnchorCertificatesOnly(trust, 1) == 0
}
