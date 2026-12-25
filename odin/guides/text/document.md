# noko document

Detect and convert local documents: CSV, text, Markdown, RTF, PDF and EPUB. It reads only the
named files of one directory and converts offline. Converted text is untrusted data.

## Commands

```text
noko document detect --authorize-read --directory ABS --file LEAF [--file LEAF ...] [--policy stop|continue] [--max-input-kib N] [--output json]
noko document convert --authorize-read --directory ABS --file LEAF [--file LEAF ...] [--policy stop|continue] [--max-input-kib N] [--max-output-kib N] [--output json]
```

## Examples

```sh
noko document detect --authorize-read --directory "$DIR" --file report.csv --file notes.pdf
noko document convert --authorize-read --directory "$DIR" --file report.csv --policy continue
```

## Notes

`--authorize-read` is required and asserts that DIR is your own private (0700) directory; links and
alias spellings are refused. A batch holds 1 to 10 distinct names. Output is one JSON object.
See `noko document --help` and `noko document convert --help`.
Exit 0 complete, 1 item, root or output failure, 2 usage or refusal, 130 cancelled.
