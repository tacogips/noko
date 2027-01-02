#+build darwin
package main

// Where one command writes its reply. The zero value is the process streams, so
// only tests supply another.

import pdfcli "../../pdfcli"

Command_Output :: struct {
	data:  rawptr,
	write: proc(data: rawptr, stream: pdfcli.Stream, text: string) -> bool,
}

command_write :: proc(output: Command_Output, stream: pdfcli.Stream, text: string) -> bool {
	if output.write != nil {
		return output.write(output.data, stream, text)
	}
	return pdfcli.write_all(stream, text)
}
