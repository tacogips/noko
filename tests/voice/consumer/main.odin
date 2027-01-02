// An external consumer of the public surface of odin/voice.
package main

import "core:os"
import "core:strings"
import v "../../../odin/voice"

main :: proc() {
	req, err := v.parse({"listen", "--inbox", "x", "--voice-processing", "false"})
	if err != .None || req.op != .Listen || req.voice_processing {os.exit(1)}
	if v.unavailable_reason(.Linux) == "" || v.unavailable_reason(.Darwin) != "" {os.exit(2)}
	if !v.frame_length_ok(2) || v.frame_length_ok(3) {os.exit(3)}
	bytes, ok := v.wav_bytes({1, -1})
	if !ok || len(bytes) != 48 {os.exit(4)}
	delete(bytes)

	// Both encoders keep their first signatures. The builder stays the caller's.
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	strings.write_string(&b, "p:")
	v.json_quote(&b, "\"\\\x01\n")
	if strings.to_string(b) != `p:"\"\\\u0001\n"` {os.exit(5)}
	line := v.render_line(480, "/a\nb", -120)
	defer delete(line)
	if line != "{\"durationMs\":30,\"path\":\"/a\\nb\",\"peakDb\":-120.0}\n" {os.exit(6)}
}
