package runhost

// Bounded diagnostic of a blocked rerun. It prints only the logical instance
// and a fixed reason word. It never prints names, paths, payloads or grants.

import re "../rerunevidence"

@(private)
BLOCKED_LINE_BYTES :: 128

// Build the whole line including LF into buf. A reason without a public word or
// a short buffer yields no line.
@(private)
blocked_line :: proc(b: re.Blocker, buf: []u8) -> (line: string, ok: bool) {
	word, named := re.blocker_word(b.reason)
	if !named {return "", false}
	out := Builder{buf = buf[:min(len(buf), BLOCKED_LINE_BYTES)], ok = true}
	bput(&out, "noko: workflow rerun: rerun_blocked step=")
	bput_u64(&out, u64(b.instance.step))
	bput(&out, " wave=")
	bput_u64(&out, u64(b.instance.wave))
	bput(&out, " item=")
	bput_u64(&out, u64(b.instance.item))
	bput(&out, " reason=")
	bput(&out, word)
	bput(&out, "\n")
	if !out.ok {return "", false}
	return string(out.buf[:out.n]), true
}
