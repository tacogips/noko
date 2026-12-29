// Closed FFmpeg guest invocations. Only the tool operation and checked numbers
// can vary. The engine never receives an authored program, mount or argument.
package mediatool

import "core:fmt"
import "core:math"

MAX_PRODUCTS :: 128
MAX_VIDEO_SAMPLES :: 10000
FRAME_BYTES :: 17 * 16
HEAD_CAP :: 64 * 1024
SILENCE_CAP :: 4 * 1024 * 1024
JPEG_CAP :: 10_000_000
MP3_CAP :: 25_000_000
MAX_DURATION :: 14400.0

FFMPEG :: "/usr/bin/ffmpeg"
FFPROBE :: "/usr/bin/ffprobe"
GUEST_MOUNT :: "/input/media/input"
INPUT :: "file:/input/media/input"
FORMATS :: "wav,mp3,flac,ogg,mov,matroska,aac"

Operation :: enum u8 {Invalid, Probe, Gray, Frame, Silence, Cut}

Options :: struct {
	at, duration, interval, noise_db, silence_min: f64,
	width, samples: int,
}

Call :: struct {
	op: Operation,
	operands: Options,
	program: string,
	stdout_cap, stderr_cap: int,
	argv: [32]string,
	count: int,
}

@(private)
number :: proc(buf: []u8, value: f64) -> string {
	return fmt.bprintf(buf, "%.6f", value)
}

@(private)
include :: proc(c: ^Call, args: ..string) {
	c.count += copy(c.argv[c.count:], args)
}

// Call borrows the scratch buffer, which must remain stable through the
// guest invocation. Its read-only mount is set by the admitted engine host.
build_call :: proc(op: Operation, opt: Options, scratch: ^[256]u8) -> (Call, bool) {
	if scratch == nil {return {}, false}
	c := Call{op = op, operands = opt, program = FFMPEG, stderr_cap = HEAD_CAP}
	if !closed_operands(op, opt) {return {}, false}
	if op == .Probe {c.program = FFPROBE} else {include(&c, "-nostdin", "-hide_banner", "-nostats")}
	include(&c, "-protocol_whitelist", "file,pipe", "-format_whitelist", FORMATS)
	if op == .Frame || op == .Cut {
		if !(0 <= opt.at && opt.at <= MAX_DURATION) {return {}, false}
		include(&c, "-ss", number(scratch[:32], opt.at))
	}
	if op == .Cut {
		if !(0 < opt.duration && opt.duration <= MAX_DURATION - opt.at) {return {}, false}
		include(&c, "-t", number(scratch[32:64], opt.duration))
	}
	if op != .Probe {include(&c, "-i")}
	include(&c, INPUT)
	switch op {
	case .Invalid: return {}, false
	case .Probe:
		include(&c, "-v", "error", "-show_streams", "-show_format", "-of", "json")
		c.stdout_cap = HEAD_CAP
	case .Gray:
		if !(1 <= opt.interval && opt.interval <= 600) || opt.samples < 1 || opt.samples > MAX_VIDEO_SAMPLES {
			return {}, false
		}
		interval := number(scratch[:32], opt.interval)
		filter := fmt.bprintf(scratch[32:128], "fps=1/%s:round=up,scale=17:16:flags=area,format=gray", interval)
		count := fmt.bprintf(scratch[128:160], "%d", opt.samples)
		include(&c, "-vf", filter, "-frames:v", count, "-f", "rawvideo", "pipe:1")
		c.stdout_cap = opt.samples * FRAME_BYTES
	case .Frame:
		if opt.width < 2 || opt.width > 7680 {return {}, false}
		filter := fmt.bprintf(scratch[64:128], "scale=%d:-2", opt.width)
		include(&c, "-vf", filter, "-frames:v", "1", "-f", "image2pipe", "-vcodec", "mjpeg", "pipe:1")
		c.stdout_cap = JPEG_CAP
	case .Silence:
		if !(-100 <= opt.noise_db && opt.noise_db <= 0) ||
		   !(0.05 <= opt.silence_min && opt.silence_min <= 10) {return {}, false}
		noise := number(scratch[:32], opt.noise_db)
		duration := number(scratch[32:64], opt.silence_min)
		filter := fmt.bprintf(scratch[64:160], "silencedetect=noise=%sdB:d=%s", noise, duration)
		include(&c, "-af", filter, "-f", "null", "pipe:1")
		c.stderr_cap = SILENCE_CAP
	case .Cut:
		include(&c, "-vn", "-codec:a", "libmp3lame", "-b:a", "48k", "-f", "mp3", "pipe:1")
		c.stdout_cap = min(MP3_CAP, int(math.ceil(opt.duration * 6000)) + HEAD_CAP)
	}
	return c, true
}

@(private)
closed_operands :: proc "contextless" (op: Operation, operands: Options) -> bool {
	used := operands
	switch op {
	case .Invalid: return false
	case .Probe:
	case .Gray: used.interval, used.samples = 0, 0
	case .Frame: used.at, used.width = 0, 0
	case .Silence: used.noise_db, used.silence_min = 0, 0
	case .Cut: used.at, used.duration = 0, 0
	}
	return used == (Options{})
}

// The native boundary rederives the complete invocation from checked operands.
@(private)
closed_call :: proc(call: ^Call) -> bool {
	if call == nil {return false}
	scratch: [256]u8
	expected, built := build_call(call.op, call.operands, &scratch)
	return built && expected.program == call.program && expected.stdout_cap == call.stdout_cap &&
	       expected.stderr_cap == call.stderr_cap && expected.count == call.count && expected.argv == call.argv
}
