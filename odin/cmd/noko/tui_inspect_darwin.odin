#+build darwin
package main

import "core:fmt"
import "core:strconv"
import "core:sys/posix"
import q "../../agentquota"
import ca "../../configadmin"
import fr "../../flowrun"
import helpout "../../helpout"
import quota "../../quotacli"
import tui "../../tui"
import tc "../../tuicontrol"
import wb "../../workboard"

@(private)
Inspect_Option :: enum {Profile, Board, Topic, Topics, Bot, Quota_Fd, Route, Source}

@(private)
Inspect_Config :: struct {
	profile, board, topic, topics, bot: string,
	quota: quota.Parsed,
	help: bool,
}

@(private)
inspect_parse :: proc(tail: []string) -> (cfg: Inspect_Config, ok: bool) {
	if len(tail) == 1 && tail[0] == "--help" {return {help = true}, true}
	if len(tail) % 2 != 0 {return {}, false}
	seen: bit_set[Inspect_Option]
	route, source: string
	for i := 0; i < len(tail); i += 2 {
		option: Inspect_Option
		value := tail[i + 1]
		switch tail[i] {
		case "--profile-dir": option, cfg.profile = .Profile, value
		case "--board": option, cfg.board = .Board, value
		case "--topic": option, cfg.topic = .Topic, value
		case "--topics": option, cfg.topics = .Topics, value
		case "--bot": option, cfg.bot = .Bot, value
		case "--quota-fd": option = .Quota_Fd
		case "--route": option, route = .Route, value
		case "--source": option, source = .Source, value
		case: return {}, false
		}
		if option in seen {return {}, false}
		seen += {option}
		switch option {
		case .Profile, .Board, .Topics:
			if !ca.valid_path(value) {return {}, false}
		case .Topic:
			if _, valid := wb.topic_make(value); !valid {return {}, false}
		case .Bot:
			bot, valid := strconv.parse_u64(value, 10)
			if !valid || bot == 0 || value[0] == '0' {return {}, false}
			for ch in value {
				if ch < '0' || ch > '9' {return {}, false}
			}
		case .Quota_Fd:
			if value != "3" {return {}, false}
		case .Route, .Source:
		}
	}
	if (.Board in seen) != (.Topic in seen) ||
	   (.Topics in seen) != (.Bot in seen) || (.Topics in seen && .Board not_in seen) {
		return {}, false
	}
	if seen & {.Quota_Fd, .Route, .Source} != {} {
		if seen & {.Quota_Fd, .Route, .Source} != {.Quota_Fd, .Route, .Source} {return {}, false}
		cfg.quota = quota.parse({"--route", route, "--source", source})
		if cfg.quota.kind != .Run || !q.supported(q.Key{
			route = cfg.quota.route, source = cfg.quota.source, account = 1, generation = 1, transport = .Response,
		}) {return {}, false}
	}
	return cfg, true
}

@(private)
Inspect_Context :: struct {
	cfg: Inspect_Config,
	home: string,
	quota_owned: bool,
	quota_sample: q.Snapshot,
	quota_problem: string,
}

@(private)
inspect_read :: proc(user: rawptr, stamp: tc.Inspect_Stamp, stop: tui.Inspect_Stop, page: ^tui.Inspect_Page) -> tui.Inspect_Status {
	ctx := (^Inspect_Context)(user)
	switch stamp.pane {
	case .Menu: return .Failed
	case .Agents: return inspect_mesh(ctx, stamp, stop, page)
	case .Activity: return inspect_activity(ctx, stamp, stop, page)
	case .Plugins: return inspect_plugins(ctx, stamp, stop, page)
	case .Settings: return inspect_settings(ctx, stamp, stop, page)
	case .Work: return inspect_work(ctx, stamp, stop, page)
	case .Workflows: return inspect_workflows(ctx, stamp, stop, page)
	}
	return .Failed
}

@(private)
inspect_main :: proc(tail: []string) -> int {
	cfg, ok := inspect_parse(tail)
	if !ok {
		fmt.eprintln("noko tui: invalid inspection options\n" + tui.INSPECT_HELP)
		return 2
	}
	if cfg.help {
		return helpout.write_help(tui.INSPECT_HELP + "\n")
	}
	if !tui.inspect_available() {
		fmt.eprintln("noko tui: inspection requires terminal input and output")
		return 1
	}
	ctx := Inspect_Context{cfg = cfg, home = process_home()}
	if cfg.quota.kind == .Run {
		stat: posix.stat_t
		flags := posix.fcntl(3, .GETFL)
		if flags < 0 || flags & 3 != 0 || posix.fstat(3, &stat) != .OK || !posix.S_ISFIFO(stat.st_mode) {
			fmt.eprintln("noko tui: quota fd 3 must be the read end of a separate pipe")
			return 1
		}
		if posix.fcntl(3, .SETFL, flags | i32(posix.O_NONBLOCK)) < 0 {
			_ = posix.close(3)
			fmt.eprintln("noko tui: cannot prepare quota fd 3")
			return 1
		}
		ctx.quota_owned = true
	}
	// lifetime: inspect_main owns ctx and its descriptor until the reader joins.
	fr.native_ignore_sigpipe()
	ran := tui.inspect_main({&ctx, inspect_read})
	closed := !ctx.quota_owned || posix.close(3) == .OK
	if !ran || !closed {
		fmt.eprintln("noko tui: inspection terminal or cleanup failed")
		return 1
	}
	return 0
}

@(private)
inspect_line :: proc(page: ^tui.Inspect_Page, format: string, args: ..any) -> bool {
	buf: [tui.INSPECT_TEXT]u8
	return tui.inspect_add(page, fmt.bprintf(buf[:], format, ..args))
}

@(private)
inspect_item :: proc(page: ^tui.Inspect_Page, key: tc.Inspect_Key, format: string, args: ..any) -> bool {
	buf: [tui.INSPECT_TEXT]u8
	return key.kind != .None && tui.inspect_add(page, fmt.bprintf(buf[:], format, ..args), key)
}
