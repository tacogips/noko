package pdfcli

// Help and diagnostic lines (design section 10), rendered into a caller buffer.
// Only static text and decimal argument numbers are ever formatted: no argv
// byte, path, file size, errno, page text, document string or native error.

import "core:fmt"
import "../cliargs"

HELP_TEXT :: `noko pdf: inspect local PDF files and write new ones (macOS).

usage:
  noko pdf info  FILE
  noko pdf pages [--pages SPEC] FILE
  noko pdf text  [--pages SPEC] [--max-text-bytes N] FILE
  noko pdf outline FILE
  noko pdf validate FILE
  noko pdf attachments FILE
  noko pdf images FILE
  noko pdf extract-attachments --output-dir DIR FILE
  noko pdf extract-images --output-dir DIR FILE
  noko pdf merge FILE FILE... --output FILE
  noko pdf split FILE (--each-page | --ranges 'LIST;LIST...') --output-dir DIR
  noko pdf extract-pages FILE --pages LIST --output FILE
  noko pdf delete-pages FILE --pages LIST --output FILE
  noko pdf reorder FILE --order LIST --output FILE
  noko pdf rotate FILE --pages LIST --degrees 90|180|270|-90 --output FILE
  noko pdf set-metadata FILE [--title T] [--author T] [--subject T]
                             [--keywords T] [--creator T] [--producer T] --output FILE
  noko pdf clear-metadata FILE --output FILE
  noko pdf optimize FILE --output FILE
  noko pdf encrypt FILE --user-password-file F [--owner-password-file F]
                        [--algorithm aes-256|aes-128] --output FILE
  noko pdf decrypt FILE [--password-file F] --output FILE
  noko pdf --help | -h | noko pdf COMMAND --help

commands:
  info   page count and PDF version
  pages  page number, displayed width and height in points, and rotation
  text   text of each selected page (UTF-8), blank pages give empty text
  outline  bookmarks in document order: title (UTF-8), level and page; level is
           the nesting depth from 0 (top) to 15; page is one-based, or null
           when the destination is missing or does not name a page of this
           file; a valid file without bookmarks gives an empty list; at most
           20000 bookmarks and 16 MiB of titles; no action is run
  validate, attachments, images, extract-attachments, extract-images
           strict bounded checks of a simple unencrypted classic-xref PDF.
           validate reports the page count. attachments and images list
           embedded files and page images. The extract commands write each
           decoded attachment or raw image sample into one new directory
           (attachments or images) inside --output-dir. Damaged and
           unsupported files are refused whole with a fixed finding code.
  merge, split, extract-pages, delete-pages, reorder, rotate, set-metadata,
  clear-metadata, optimize, encrypt, decrypt
           write new files. An input is never changed and an existing path is
           never replaced; split creates DIR, which must not exist. A LIST is
           N, N-M or N- joined by commas, in the order written, each page once.
           Page subsets remove the structure tree and page labels with a
           warning. This is not a redaction tool: a resource shared by a kept
           and a removed page is copied whole. A password comes from a file
           (/dev/fd/0 for standard input), never from an argument; trailing
           line ends are ignored. A new password is 1 to 127 printable ASCII
           characters (aes-128: 1 to 32). RC4 files can be decrypted but not
           created.

options:
  --output-dir DIR      extract commands only: an existing absolute directory
                        owned by you with mode 0700 and no symbolic links in
                        its path; the new directory must not exist yet
  --pages SPEC          pages to report, in the order written, e.g. 3,1 or 1,3-5,8-
                        N is one page, N-M a range, N- from N to the last page;
                        N is 1 to 100000 without a leading zero; at most 32 items
                        and 512 bytes; a page may be named only once: overlapping
                        items are an error, never merged, dropped or repeated;
                        the default is every page
  --max-text-bytes N    text budget in UTF-8 bytes, 1 to 16777216, default 1048576;
                        text stops at the budget and says truncated
  --help, -h            show this text

FILE is one ordinary local file; -- allows a name that starts with -. Standard
input, URLs and remote names are refused as FILE, and only decrypt reads an
encrypted document. The
answer is one line of JSON on standard output, printed only after every check
passed.

limits: file 64 MiB, 100000 pages in the document, 10000 selected pages. The
native parser's CPU time and private memory are not bounded by these limits.
limits of the write commands: 64 files and 256 MiB of input, 10000 pages,
1000 parts, 512 MiB per output, 4 GiB for all parts, password file 4096 bytes.

exit codes:
  0 success or help         1 internal, memory or output failure
  2 usage error or page out of range    3 not a regular file
  4 empty, invalid PDF or unusable page size    5 over a limit
  6 encrypted document      7 the file could not be opened or read
  (outline: 5 also when the outline exceeds its fixed limits)
  (extract: 3 also for a refused directory or an existing destination, 7 also
  for a failed write; 4 and 5 also for damaged, unsupported or oversized files)
  (write commands: 2 also for a page outside the document, 3 also for an
  existing output or unusable directory, 4 also for a damaged or unsupported
  PDF, 6 password missing or wrong, 7 also for a failed write)
`

// Static name of the option a diagnostic refers to, "" when there is none.
@(private)
diag_option_name :: proc "contextless" (diag: cliargs.Diagnostic, cmd: Command) -> string {
	switch diag.option {
	case cliargs.OPT_REMOTE:
		return "remote"
	case cliargs.OPT_ALL_REMOTES:
		return "all-remotes"
	case cliargs.OPT_HELP:
		return "help"
	case cliargs.OPT_NONE:
		return ""
	}
	table := options_of(cmd)
	k := int(diag.option)
	if k >= 0 && k < len(table) {
		return table[k].long
	}
	return ""
}

// Usage shape for the argv stops: two lines. `K` is the position after `noko`:
// `noko` is 0, `pdf` is 1 (design 10, review R1).
render_usage :: proc(buf: []u8, d: Decision) -> string {
	if d.stop != .Syntax {
		return fmt.bprintf(buf, "noko: usage: %s\nnoko: try 'noko pdf --help'\n", stop_message(d.stop))
	}
	name := diag_option_name(d.diag, d.command)
	number := int(d.diag.arg_index) + int(d.offset) + ARG_BASE + 1
	if len(name) > 0 {
		return fmt.bprintf(
			buf,
			"noko: usage: %s: --%s (argument %d)\nnoko: try 'noko pdf --help'\n",
			cliargs.message(d.diag.code),
			name,
			number,
		)
	}
	return fmt.bprintf(
		buf,
		"noko: usage: %s (argument %d)\nnoko: try 'noko pdf --help'\n",
		cliargs.message(d.diag.code),
		number,
	)
}

// One line for every other nonzero stop.
render_error :: proc(buf: []u8, stop: Stop) -> string {
	return fmt.bprintf(buf, "noko: error: %s\n", stop_message(stop))
}
