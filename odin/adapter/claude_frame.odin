#+build darwin
package adapter

import claude "../../vendor/miko/claude"

// Exact size, including the final LF, of the one stdin record that the pinned
// Miko Claude driver writes for this prompt and an empty system prompt. Fails
// with (0, false) above the driver frame cap. It only measures: success says
// nothing about input validity and authorizes no launch.
claude_frame_bytes :: proc(prompt: string) -> (size: u64, ok: bool) {
	return claude.request_bytes(prompt, "", CLAUDE_FRAME_BYTES)
}
