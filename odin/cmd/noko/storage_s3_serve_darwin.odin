#+build darwin
package main

import "core:strconv"
import "core:sys/posix"
import storagecli "../../storagecli"
import s3serve "../../storagecli/s3serve"

STORAGE_S3_SERVE_USAGE :: "Usage: noko storage s3 serve --dir-fd D --grant-fd G --signing-fd S\n"
STORAGE_S3_SERVE_HELP :: STORAGE_S3_SERVE_USAGE +
	"Mount a private filesystem store at an ephemeral 127.0.0.1 HTTP endpoint.\n" +
	"Inherit distinct descriptors 3–255 for the directory, v1 grant channel, and signing pipe.\n" +
	"Keep the grant channel open and silent. Send NKFS1, 32 lowercase hex access-ID digits,\n" +
	"64 lowercase hex secret digits, then LF and EOF on the signing pipe.\n" +
	"Sign with the supplied ASCII credentials, region us-east-1, and service s3.\n" +
	"Sign Host, x-amz-date, x-amz-content-sha256, and Content-Type when present.\n" +
	"Use PUT, GET, HEAD, or DELETE on /BUCKET/KEY. List with GET on /BUCKET\n" +
	"and list-type=2, prefix, max-keys, and optional continuation-token query fields.\n"

storage_s3_serve_main :: proc(args: []string) -> int {
	if len(args) == 1 && (args[0] == "--help" || args[0] == "-h") {
		return 0 if storagecli.write_text(1, STORAGE_S3_SERVE_HELP) else 1
	}
	fds: [3]posix.FD
	if len(args) == 6 && args[0] == "--dir-fd" && args[2] == "--grant-fd" && args[4] == "--signing-fd" {
		for &fd, i in fds {
			raw := args[2*i+1]
			v, ok := strconv.parse_u64(raw, 10)
			if !ok || v < 3 || v > 255 || len(raw) > 3 {
				break
			}
			for ch in transmute([]u8)raw {
				if ch < '0' || ch > '9' {ok = false}
			}
			if !ok {break}
			fd = posix.FD(v)
		}
	}
	if fds[2] == 0 || fds[0] == fds[1] || fds[0] == fds[2] || fds[1] == fds[2] {
		_ = storagecli.write_text(2, STORAGE_S3_SERVE_USAGE)
		return 2
	}
	return s3serve.serve({fds[0], fds[1], fds[2]}, {in_fd = 0, out_fd = 1, err_fd = 2})
}
