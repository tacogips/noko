// An external consumer of the public surface of odin/voice.
package main

import "core:os"
import v "../../../odin/voice"

main :: proc() {
	req, err := v.parse({"listen", "--inbox", "x", "--voice-processing", "false"})
	if err != .None || req.op != .Listen || req.voice_processing {os.exit(1)}
	if v.unavailable_reason(.Linux) == "" || v.unavailable_reason(.Darwin) != "" {os.exit(2)}
	if !v.frame_length_ok(2) || v.frame_length_ok(3) {os.exit(3)}
	bytes, ok := v.wav_bytes({1, -1})
	if !ok || len(bytes) != 48 {os.exit(4)}
	delete(bytes)
}
