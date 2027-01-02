#+build darwin
// Opens the browser without putting the URL, which holds the state and the
// challenge, into an argument list that other local users can read.
package connector_google

import "core:os"
import "core:strings"
import "core:time"

@(private)
LAUNCH_WAIT :: 10 * time.Second

@(private)
url_safe :: proc(url: string) -> bool {
	if url == "" {return false}
	for i in 0 ..< len(url) {
		switch url[i] {
		case 'A' ..= 'Z', 'a' ..= 'z', '0' ..= '9', '.', '_', '~', '%', '&', '=', ':', '/', '?', '-':
		case:
			return false
		}
	}
	return true
}

// program is /usr/bin/osascript in the shipped command; tests pass a fake.
launch :: proc(program: string, url: string) -> bool {
	if !url_safe(url) {return false}
	script := strings.concatenate({"open location \"", url, "\"\n"}, context.temp_allocator)
	input, output, perr := os.pipe()
	if perr != nil {return false}
	empty: [1]string
	process, err := os.process_start({command = {program, "-"}, env = empty[:0], stdin = input})
	os.close(input)
	if err != nil {
		os.close(output)
		return false
	}
	written, werr := os.write(output, transmute([]u8)script)
	os.close(output)
	state, wait_err := os.process_wait(process, LAUNCH_WAIT)
	if wait_err != nil {
		_ = os.process_kill(process)
		_, _ = os.process_wait(process)
		return false
	}
	return werr == nil && written == len(script) && state.success
}
