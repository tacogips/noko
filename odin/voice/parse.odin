package voice

// Bounded argv admission. Nothing here touches the file system or a process.

import "core:strconv"
import "core:strings"

MAX_TAIL_TOKENS :: 64
MAX_TOKEN_BYTES :: 4096
MAX_SEGMENT_MS :: u64(600000)

HELP :: "Usage: noko voice <listen|devices>\n\n  listen  Capture speech to an inbox\n  devices  List input devices\n\nListen options: --inbox <dir> --device <uid> --threshold-db --min-speech-ms --silence-ms --max-utterance-ms --pre-roll-ms --retain-seconds --voice-processing <true|false> (default: true)\n"

Operation :: enum u8 {
	Devices,
	Listen,
}

// Strings borrow argv and live only as long as the call that owns argv.
Request :: struct {
	op:               Operation,
	help:             bool,
	inbox:            string,
	device:           string,
	has_device:       bool,
	voice_processing: bool,
	config:           Config,
	retain_seconds:   u64,
}

Parse_Error :: enum u8 {
	None,
	Too_Many_Arguments,
	Argument_Too_Long,
	Operation,
	Extra_Operand,
	Unknown_Option,
	Missing_Value,
	Invalid_Threshold,
	Invalid_Number,
	Zero_Maximum,
	Maximum_Too_Long,
	Invalid_Processing,
	Missing_Inbox,
}

parse_error_message :: proc(e: Parse_Error) -> string {
	switch e {
	case .None: return ""
	case .Too_Many_Arguments: return "too many arguments"
	case .Argument_Too_Long: return "argument is too long"
	case .Operation: return "expected listen or devices"
	case .Extra_Operand: return "unexpected operand"
	case .Unknown_Option: return "unknown option"
	case .Missing_Value: return "missing option value"
	case .Invalid_Threshold: return "invalid --threshold-db: expected -120 to 0"
	case .Invalid_Number: return "invalid unsigned number"
	case .Zero_Maximum: return "--max-utterance-ms must be positive"
	case .Maximum_Too_Long: return "--max-utterance-ms exceeds 600000"
	case .Invalid_Processing: return "invalid --voice-processing: expected true or false"
	case .Missing_Inbox: return "missing required --inbox"
	}
	return "invalid usage"
}

default_config :: proc() -> Config {
	return Config{threshold_db = -45, pre_roll_ms = 400, min_speech_ms = 300, silence_ms = 700, max_ms = 15000}
}

// Unsigned decimal u64 with an optional plus sign. Never wraps.
parse_u64 :: proc(s: string) -> (u64, bool) {
	t := s
	if len(t) > 0 && t[0] == '+' {t = t[1:]}
	if len(t) == 0 {return 0, false}
	v := u64(0)
	for i in 0 ..< len(t) {
		c := t[i]
		if c < '0' || c > '9' {return 0, false}
		d := u64(c - '0')
		if v > (max(u64) - d) / 10 {return 0, false}
		v = v * 10 + d
	}
	return v, true
}

// A finite decimal number in [-120, 0]. Names like nan and inf are refused.
parse_threshold :: proc(s: string) -> (f64, bool) {
	digits := false
	for i in 0 ..< len(s) {
		switch s[i] {
		case '0' ..= '9': digits = true
		case '+', '-', '.', 'e', 'E':
		case: return 0, false
		}
	}
	if !digits {return 0, false}
	n: int
	v, ok := strconv.parse_f64(s, &n)
	if !ok || n != len(s) || !(v >= -120 && v <= 0) {return 0, false}
	return v, true
}

parse :: proc(tail: []string) -> (req: Request, err: Parse_Error) {
	if len(tail) > MAX_TAIL_TOKENS {return {}, .Too_Many_Arguments}
	for a in tail {
		if len(a) > MAX_TOKEN_BYTES {return {}, .Argument_Too_Long}
	}
	req.voice_processing = true
	req.config = default_config()
	req.retain_seconds = 600
	if len(tail) == 0 {return {}, .Operation}
	switch tail[0] {
	case "--help", "-h":
		if len(tail) != 1 {return {}, .Extra_Operand}
		req.help = true
		return req, .None
	case "devices": req.op = .Devices
	case "listen": req.op = .Listen
	case: return {}, .Operation
	}
	has_inbox := false
	i := 1
	for i < len(tail) {
		arg := tail[i]
		i += 1
		if arg == "--help" || arg == "-h" {
			req.help = true
			continue
		}
		if len(arg) < 3 || arg[:2] != "--" {
			if len(arg) > 1 && arg[0] == '-' {return {}, .Unknown_Option}
			return {}, .Extra_Operand
		}
		if req.op == .Devices {return {}, .Unknown_Option}
		name, value := arg[2:], ""
		attached := false
		if eq := strings.index_byte(name, '='); eq >= 0 {
			name, value = name[:eq], name[eq + 1:]
			attached = true
		}
		switch name {
		case "inbox", "device", "voice-processing", "threshold-db", "min-speech-ms", "silence-ms", "max-utterance-ms", "pre-roll-ms", "retain-seconds":
		case: return {}, .Unknown_Option
		}
		if !attached {
			if i >= len(tail) {return {}, .Missing_Value}
			value = tail[i]
			// Only the threshold may take a separate value that starts with a dash.
			if name != "threshold-db" && len(value) > 1 && value[0] == '-' {return {}, .Missing_Value}
			i += 1
		}
		if len(value) == 0 {return {}, .Missing_Value}
		switch name {
		case "inbox":
			req.inbox = value
			has_inbox = true
		case "device":
			req.device = value
			req.has_device = true
		case "voice-processing":
			switch value {
			case "true": req.voice_processing = true
			case "false": req.voice_processing = false
			case: return {}, .Invalid_Processing
			}
		case "threshold-db":
			v, ok := parse_threshold(value)
			if !ok {return {}, .Invalid_Threshold}
			req.config.threshold_db = v
		case:
			v, ok := parse_u64(value)
			if !ok {return {}, .Invalid_Number}
			switch name {
			case "min-speech-ms": req.config.min_speech_ms = v
			case "silence-ms": req.config.silence_ms = v
			case "pre-roll-ms": req.config.pre_roll_ms = v
			case "max-utterance-ms":
				if v == 0 {return {}, .Zero_Maximum}
				if v > MAX_SEGMENT_MS {return {}, .Maximum_Too_Long}
				req.config.max_ms = v
			case: req.retain_seconds = v
			}
		}
	}
	if req.op == .Listen && !req.help && !has_inbox {return {}, .Missing_Inbox}
	return req, .None
}
