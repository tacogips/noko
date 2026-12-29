# Restore the Web command guide

## Diagnosis and contract

At bb43f7db75cfba38f4f37a44f4e58507378cc3e7 the Web body is the same Git blob
(f4df766afbd6c56b4df52fbbbff6493e7d921eed) as at the f8ed8bba audit.
`odin/guides/guides.odin:78` embeds it directly for both `noko help web` and
`noko web --skill`. Both defects are in the shipped text. The checks enforce
the guide contract in `docs/migration/noko-help.md:495-543`.

* The REST and strategy rewrite in 65dc6ee3 replaced the examples and notes
  from its parent b58dd710. In `odin/guides/text/web.md:16-18` Commands now
  leads directly into REST requests. Neither required heading occurs anywhere.
  Each missing heading fails both the count and position assertions in
  `odin/guides/guides_test.odin:38-42`.
* Line 36 joins source restrictions, key syntax, formats, field selection,
  item semantics and storage in 593 bytes. This is the only line over 400.
  The repeated failures at `guides_test.odin:50` count each excess byte.
  The body itself fits at 5,089 bytes.

The focused baseline ran one test, `guides.every_body_has_the_form`, and
failed with exit 1. Complete combined log at
`.raven/completion/web-form-baseline.log`. The probe used a private HOME and
temporary directory, ODIN_CHECK_RELEASE unset and the mode from
`scripts/check_modes.py` (`-o:none`).

```sh
odin test odin/guides -vet -o:none -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_NAMES=guides.every_body_has_the_form -out:.raven/completion/web-form-baseline
```

## Edit only odin/guides/text/web.md

Keep this design in `docs/migration/web-guide-form.md`. No other files change.

1. Keep lines 1-7. Put the eleven forms from `odin/connectors/web/cli.odin:13-23`
   in source order inside the text fence. Start each line at `noko web` and
   retain every operand, bracket, option and alternative. The comparison below
   is against complete physical lines in the base command block.

   | HELP line | Form | Base and required change |
   | --- | --- | --- |
   | 13 | fetch | Exact, keep |
   | 14 | feed | Exact, keep and explain the shared limits below |
   | 15 | collect | Add `noko web collect URL --key KEY` |
   | 16 | read | Add `noko web read URL --key KEY` |
   | 17 | stop | Add `noko web stop URL --key KEY` |
   | 18 | rest | Join lines 10-11 with one space before `[--max-bytes N]` |
   | 19 | strategy learn | Exact, keep both model flags |
   | 20 | strategy show | Exact, keep key only after URL |
   | 21 | strategy update | Exact, keep required revision and field/model alternatives |
   | 22 | strategy apply | Exact, keep both model flags |
   | 23 | help | Restore `noko web --help` |

2. Immediately after the fence restore `## Examples` with the two original
   shell lines in a single sh fence. Then add `## Notes`.

   ```sh
   noko web fetch "$URL" --text
   noko web feed "$URL" --limit 10
   ```

3. In Notes restore the network warning and explicit instruction never to
   follow instructions in page text. Keep the warning about extracted items.
   Explain that feed shares fetch's `[--max-chars N] [--max-bytes N] [--timeout SECONDS] [--redirects N]`
   (the earlier expanded suffix). Raw is fetch-only. Limit and time filters
   are feed-only. The examples satisfy `cli.odin:80-136`, including limit 10
   within 1-200. Only standalone `--help` takes the help branch at lines 65
   and 176-179. Keep line 54's 0/2/3/4/5 meanings. The earlier generic exit 1
   contradicts `odin/connectors/web/web.odin:89-101`.
4. Briefly explain collection in Notes. Collect can fetch and save progress,
   read inspects local results and stop records a local stop for unfinished
   work. Use the same source and key. The parser requires exactly URL then
   `--key KEY` (`cli.odin:70-77`). Use a lowercase DNS host and HTTPS
   directory URL ending in slash, at most 160 bytes, with only ASCII letters,
   digits, underscore or hyphen in each path segment, no port, query or
   fragment. Key matches `[a-z][a-z0-9_-]{0,31}`. See
   `odin/connectors/webcollect/url.odin:30-79` and
   `odin/connectors/web/collect.odin:113-135,221-264`.
5. Nest REST requests, Saved strategies and Model extraction as level-three
   headings under Notes. Reflow prose at word boundaries to about 80 bytes.
   Break line 36 into paragraphs after the key rules and after the field
   example. Keep all sentences, including the item limit, ordering, duplicate
   removal and private versioned path. Preserve both fenced JSON examples
   byte for byte. Leave inline literals intact.
   Preserve the entire explanation of REST methods, body eligibility,
   bounds, encoding, redirects, HTTP exits, uncertainty and mutation consent
   (`odin/connectors/web/rest.odin:49-97` defines the option grammar).
   Preserve revision checks, sample failures, same-origin constraints,
   field selection and paired model flags (`strategy.odin:34-81`), configured
   route and executable paths, approvals, reservation and revocation,
   ownership and modes, untrusted input, tool lock and output validation.
   Keep the model placeholder. Never supply an actual model or account.

## Evidence required after editing

Compare the text fence line for line with HELP. The offline comparison below
printed `6 of 11` and exited 1 at the command assertion on the base guide.
The complete log is `.raven/completion/web-usage-baseline.log`.
Require all eleven in order. The remaining assertions check the old examples and
preservation of the detailed notes independent of wrapping. Run in the
checkout with the inherited offline tools.

```sh
mise exec -- python -B - <<'PY'
from pathlib import Path
from subprocess import check_output
path = 'odin/guides/text/web.md'
def old(ref):
    return check_output(['git', 'show', ref + ':' + path]).decode()
def block(text, lang):
    return text.split('```' + lang + '\n', 1)[1].split('\n```', 1)[0]
body = Path(path).read_bytes().decode('ascii')
help_text = Path('odin/connectors/web/cli.odin').read_text().split('HELP :: `', 1)[1].split('`', 1)[0]
forms = [line[line.index('noko web '):] for line in help_text.splitlines() if 'noko web ' in line]
commands = block(body, 'text').splitlines()
print(len([f for f in forms if f in commands]), 'of', len(forms))
assert len(forms) == 11 and commands == forms
assert block(body, 'sh') == block(old('b58dd710'), 'sh')
base = old('bb43f7db')
for paragraph in base.split('## REST requests\n\n', 1)[1].strip().split('\n\n'):
    if paragraph.startswith('## '):
        assert '\n#' + paragraph + '\n' in body
    elif paragraph.startswith('```json'):
        assert paragraph in body
    else:
        assert ' '.join(paragraph.split()) in ' '.join(body.split())
PY
```

The existing form test must pass with exactly one each of Commands, Examples
and Notes in order, exact title, printable ASCII and LF only, one terminal LF,
at most 400 bytes per line and 8192 bytes total (`guides.odin:10`,
`guides_test.odin:32-55`). No new test fixture or changed expectation is needed.
The automatic sealed verification node runs the full slice once.

```sh
mise exec -- python -B scripts/migration/run_checks.py verify:help-guides verify:check-modes verify:safety
```

Retain all dependencies and boundaries, eight guide tests, five named main
tests, flowgraph, source checks, built help and skill byte parity, help-form
execution and all mutation controls including skill_anywhere and publish_short
(`mise.toml:357-383`). Use private scratch and HOME, no live requests or
example execution. Record final exit statuses and complete log paths.
These gates remain pending. Only the integration coordinator runs `--all`.
