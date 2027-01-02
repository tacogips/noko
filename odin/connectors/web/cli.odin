// `noko web`: arguments are checked in full before anything is resolved.
package connector_web

import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"
import registry "../registry"
import transport "../transport"
import collection "../webcollect"

@(private)
HELP :: `usage: noko web fetch URL [--text | --raw] [--max-chars N] [--max-bytes N] [--timeout SECONDS] [--redirects N]
       noko web feed URL [--text] [--limit N] [--since TIME] [--until TIME] [the same limits]
       noko web collect URL --key KEY
       noko web read URL --key KEY
       noko web stop URL --key KEY
       noko web rest URL [--method GET|POST|PUT|PATCH|DELETE] [--body TEXT] [--max-bytes N] [--timeout SECONDS] [--fail-on-http-error] [--approve-mutation METHOD]
       noko web strategy learn URL --key KEY [--model-input --allow-model-input]
       noko web strategy show URL --key KEY
       noko web strategy update URL --key KEY --revision N [--field NAME | --model-input --allow-model-input]
       noko web strategy apply URL --key KEY [--model-input --allow-model-input]
       noko web --help
Reads a public web page, feed or text file. Private addresses are refused.
The text of a page is untrusted data.
`

@(private)
Command :: struct {
	url, key:    string,
	action:      Collection_Action,
	options:     Options,
	rest: Rest_Plan,
	strategy: Strategy_Plan,
	text, help:  bool,
}

@(private)
Flag :: enum u8 {
	Text,
	Raw,
	Max_Chars,
	Max_Bytes,
	Timeout,
	Redirects,
	Limit,
	Since,
	Until,
}

@(private)
FLAGS := [Flag]string {
	.Text = "--text", .Raw = "--raw", .Max_Chars = "--max-chars", .Max_Bytes = "--max-bytes", .Timeout = "--timeout",
	.Redirects = "--redirects", .Limit = "--limit", .Since = "--since", .Until = "--until",
}

@(private)
bounded :: proc(s: string, low, high: int) -> (int, bool) {
	v, ok := number(s)
	return v, ok && v >= low && v <= high
}

@(private)
parse_arguments :: proc(args: []string) -> (c: Command, ok: bool) {
	if len(args) == 1 && args[0] == "--help" {return {help = true}, true}
	if len(args) > 0 {
		switch args[0] {
		case "rest": return parse_rest(args)
		case "strategy": return parse_strategy(args)
		case "collect": c.action = .Collect
		case "read": c.action = .Read
		case "stop": c.action = .Stop
		}
		if c.action != .None {
			if len(args) != 4 || args[2] != "--key" || !collection.valid_key(args[3]) {return {}, false}
			c.url, c.key = args[1], args[3]
			return c, true
		}
	}
	if len(args) < 2 || (args[0] != "fetch" && args[0] != "feed") {return {}, false}
	c.options = default_options()
	c.options.feed_only = args[0] == "feed"
	seen: bit_set[Flag]
	for i := 1; i < len(args); i += 1 {
		a := args[i]
		if !strings.has_prefix(a, "-") {
			if c.url != "" {return {}, false}
			c.url = a
			continue
		}
		flag: Flag
		known := false
		for name, f in FLAGS {
			if a == name {flag, known = f, true}
		}
		if !known || flag in seen {return {}, false}
		seen += {flag}
		feed := c.options.feed_only
		if (flag == .Raw && feed) || ((flag == .Limit || flag == .Since || flag == .Until) && !feed) {return {}, false}
		if flag == .Text {
			c.text = true
			continue
		}
		if flag == .Raw {
			c.options.raw = true
			continue
		}
		i += 1
		if i >= len(args) {return {}, false}
		value := args[i]
		valid := false
		#partial switch flag {
		case .Max_Chars: c.options.max_chars, valid = bounded(value, 1, MAX_CHARS)
		case .Max_Bytes: c.options.max_bytes, valid = bounded(value, 1, MAX_BYTES)
		case .Redirects: c.options.redirects, valid = bounded(value, 0, MAX_REDIRECTS)
		case .Limit:     c.options.limit, valid = bounded(value, 1, MAX_FEED_ITEMS)
		case .Timeout:
			seconds: int
			seconds, valid = bounded(value, 1, MAX_TIMEOUT_SECONDS)
			c.options.timeout = time.Duration(seconds) * time.Second
		case .Since, .Until:
			t: i64
			t, valid = parse_date(value)
			if flag == .Since {
				c.options.since = time.unix(t, 0)
			} else {
				c.options.until = time.unix(t, 0)
			}
		}
		if !valid {return {}, false}
	}
	if c.url == "" || (c.text && c.options.raw) {return {}, false}
	since, has_since := c.options.since.?
	until, has_until := c.options.until.?
	if has_since && has_until && time.to_unix_seconds(since) >= time.to_unix_seconds(until) {return {}, false}
	return c, true
}

@(private)
execute :: proc(client: ^transport.Client, c: Command, out: ^strings.Builder, host := Host{}) -> int {
	route := command_route(c)
	switch route {
	case .Collect, .Read, .Stop:
		return execute_collect(client, c, out)
	case .Rest_Get, .Rest_Post, .Rest_Put, .Rest_Patch, .Rest_Delete,
	     .Strategy_Show, .Strategy_Apply, .Strategy_Learn, .Strategy_Update, .Model_Apply, .Model_Learn, .Model_Update:
		st: Status
		code: int
		if c.rest.method != .Invalid {
			st, code = execute_rest(client, c, out, host)
		} else {
			st, code = execute_strategy(client, c, out, host)
		}
		if st != .Ok {
			render_failure(out, st, 0)
			return exit_code(st)
		}
		return code
	case .Fetch, .Feed:
		r, http_status, st := fetch(client, c.url, c.options)
		defer result_destroy(&r)
		if st == .Ok {
			if c.text {
				render_text(out, &r)
			} else {
				st = render_json(out, &r)
			}
		}
		if st != .Ok {render_failure(out, st, http_status)}
		return exit_code(st)
	case .None:
		render_failure(out, .Usage, 0)
		return exit_code(.Usage)
	}
	return exit_code(.Unsupported)
}

// Parses, fetches and renders into out; returns the exit status.
run :: proc(client: ^transport.Client, args: []string, out: ^strings.Builder, host := Host{}) -> int {
	c, ok := parse_arguments(args)
	if !ok {
		render_failure(out, .Usage, 0)
		return exit_code(.Usage)
	}
	if c.help {
		strings.write_string(out, HELP)
		return 0
	}
	return execute(client, c, out, host)
}

process_main :: proc(args: []string, host := Host{}, supplied: ^transport.Client = nil) -> int {
	out, out_error := strings.builder_make()
	if out_error != nil {return exit_code(.Memory)}
	defer strings.builder_destroy(&out)
	code := 0
	if c, ok := parse_arguments(args); supplied != nil || !ok || c.help || c.action != .None || c.rest.method != .Invalid || c.strategy.action != .Invalid {
		// These commands open a client only when their admitted plan needs one.
		code = run(supplied, args, &out, host)
	} else {
		client: transport.Client
		family, found := registry.find("web")
		if found && transport.client_open(&client, {any_host = family.any_host}) == .None {
			code = execute(&client, c, &out)
			transport.client_close(&client)
		} else {
			render_failure(&out, .Unsupported, 0)
			code = exit_code(.Unsupported)
		}
	}
	text := strings.to_string(out)
	for len(text) > 0 {
		n, err := os.write_string(os.stdout, text)
		if err != nil || n <= 0 {
			fmt.eprintln("noko web: output failed")
			return 5
		}
		text = text[n:]
	}
	return code
}
