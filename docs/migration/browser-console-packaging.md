# Packaging the Noko browser console

## Invariant

For a given installed CLI, every admitted document response has the same body
B, the single immutable UTF-8 document compiled into webcli. Require
`0 < len(B) <= 15_360` in bytes before compression, including every delimiter
and newline. The only executable script and stylesheet are inline. Each CSP
authorization is exactly the standard padded Base64 encoding of SHA-256 of
the corresponding raw inner bytes, prefixed with `sha256-`. The reducer under
test is a contiguous byte slice of that very script and is the function used
by the live UI. A stale pair, ambiguous extraction, mismatch or missing
evidence blocks acceptance.

Navigation grants nothing. Preserve [browser entry](browser-console-entry.md)
in full, including independent admission of every read, and
[browser induction](browser-console-induction.md). No asset lookup, network
dependency for page resources, runtime compilation, decompression, template
substitution, new route or server dependency. The existing bounded same-origin
data reads remain the only application requests. This changes packaging and
presentation only. No transition, exact algorithm, theorem, model, bound or
authority change is proposed.

## One editable file and one shipping path

* Move the present readable document intact to
  `odin/webcli/browser.src.html` before editing it. Keep markup, CSS and the
  strict classic script together for review. Keep descriptive JS names,
  comments, the pure reducer first and the controller after it. Edit only
  this source for UI changes.
* Track generated text at `odin/webcli/browser.html`. Keep the literal
  `#load("browser.html")` in webcli and the existing
  `tests/local_web/browser_replay.py` ASSET path identical. No alternate
  path parameter for acceptance. Literal loads are visible to
  `scripts/noko_artifact.py` input discovery. Never load the source into
  the binary or distribute either file separately.
* Generate a small `odin/webcli/browser_asset_darwin.odin` with package-private
  string constants for the two CSP tokens and a fixed-format comment recording
  recipe version and SHA-256 hex digests of source, recipe inputs, document and
  marked reducer. This is the entire receipt. No timestamp, machine path,
  embedded second script, generated executable or source map. Keep the load,
  compile-time size assertion and mount in hand-written webcli code. Only
  ordinary `run_host` supplies the borrowed document and tokens to the
  optional webhost mount for the serving lifetime. No reverse import into
  webhost, localweb or native screens. Keep other hosts unmounted.
* Review the source diff, regeneration diff and receipt together. Roll back
  as a unit. Never hand-patch output or offer a command to bless its hashes.

## Offline authoring only

Use the measured Terser approach. The local Python standard library can
assemble and check bytes. It has no equivalent JS optimizer. A handwritten
whitespace stripper risks the sticky token regexp, template strings and
automatic semicolon insertion. JavaScriptCore already serves as a replay
engine. Keep it out of production generation.

Proposed authoring files under `scripts/browser/` are `pack.cjs`,
`package.json` and `package-lock.json`. Pin Node 22.14.0 and npm 10.9.2
as authoring choices, exact Terser 5.44.1 as the only direct dependency,
lockfile v3 with exact transitive versions and integrity for every tarball.
Review and supply the complete lock before first generation. Reject version
drift, links, local overrides, missing integrity or missing offline inputs.
No vendored modules, downloaded assets, tracked cache or global tool fallback.
Do not add a tool to mise, package preparation, native checks or release.

For a future author with an already provisioned matching private offline
cache, use the repository private run directory convention. Copy only the
three authoring files into a fresh empty directory there. Set HOME and all
temporary paths inside the run, use a private copy of the offline cache,
clear Node preload/module paths and npm overrides, and disable network.
From that directory use the pinned executables as follows. ROOT is the
absolute checkout and CACHE is the private cache copy.

```sh
npm ci --offline --ignore-scripts --no-audit --no-fund --cache "$CACHE"
node ./pack.cjs --root "$ROOT" --compare
```

For intentional updates use `--write` instead of `--compare`, then compare
again from a second clean private directory. Resolve only the local locked
module. A miss fails offline. Build both outputs in memory, validate before
replacement, write via sibling temporary files and rename each. An interrupted
pair must fail the check. Compare mode never writes. Remove only the private
run on exit. Record the versions, lock digest, complete logs and exits.

Define recipe v1 precisely.

1. Read raw bytes, require strict UTF-8 without BOM, CR or NUL and exactly
   one terminal LF. Require exactly one literal bare style pair followed by
   one literal bare script pair, matching the parsed elements. Reject extra
   or ambiguous tags. Split by byte offsets. Keep style and all surrounding
   HTML verbatim. Keep CSS compact in source. Avoid a second minifier.
2. Pass the complete script inner text once to the local Terser JS API as
   a string, with these options and all remaining defaults from the lock.

   ```js
   {ecma:2022, compress:{passes:3}, mangle:{reserved:["s","e","reduce"]},
    format:{comments:/^replay:/}}
   ```

   Insert only the UTF-8 bytes of nonempty `result.code` between the original
   tags, with no added LF. No property mangling, unsafe transforms, bundling,
   injected helpers or postprocessing. Reject a raw closing-tag collision,
   changed script boundaries or failed replay grammar. Marker survival alone
   does not establish a closed slice. If the optimizer moves a declaration
   across a marker, revise the source or separately review a new pinned
   recipe and repeat sizing and replay. Never compensate in the runner.
3. Hash the final slices including whitespace and comments, excluding tags.
   Hash the reducer including both markers as returned by `reducer_source()`.
   For the recipe digest use SHA-256 of the concatenated lowercase fixed-width
   SHA-256 hex strings of the three authoring files in the order listed above,
   ASCII without separators. Emit the receipt in a single canonical layout
   and compare both generated files byte for byte.

## Cheap mandatory check

Add `tests/local_web/browser_asset.py` using only Python stdlib and the
existing replay extractor. Invoke it unconditionally from
`odin/localweb/check.py` in the existing web bootstrap gate and before
acceptance replay. Keep the shared validation callable free of runner side
effects. Run the same check against checkout inputs before accepting release
artifacts. No npm, Node, Terser, browser, install, network or regeneration
in this check. Keep ordinary Odin builds direct.

Independently read both documents as bytes, enforce the encoding and shape
above and compare the exact prefix through the script opening tag and suffix
from its closing tag. Cross-check raw ranges against parsed content. Reject
extra scripts/styles, event or style attributes, external resources, base
URLs and CSP overrides. Recompute all digests, tokens and the entire expected
receipt from actual inputs and require byte equality. Enforce the body cap
here and at compile time. Report only lengths, digests and failing component.
This catches independent drift even for a source-only comment or recipe
change. A coordinated rewrite of output and receipt requires the independent
offline regeneration comparison at change review. A digest alone cannot
establish that the compiler produced the bytes.

Exercise in-memory controls for missing files, malformed UTF-8, CRLF, an
extra byte at 15,360, exact fit, source-only and lock-only changes, edited
packed code, style whitespace, swapped hashes, duplicate blocks or markers,
reversed markers and a missing strict prefix. Require the intended failure
for each, including a changed script with a refreshed body digest but stale
CSP. Keep fixtures separate from the production path.

## Budget and operator experience

The supplied readable baseline is 20,622 bytes. The private experiment
estimated 15,380 bytes, already 20 over. Its sizing script adds a constant
2,053 to script length. Measure the actual assembled file every time.
Neither estimate qualifies for shipment. Aim for 15,000 bytes or less to
leave room for maintenance. Report markup, style, script and total separately,
counting tags in markup. Only the 15,360 ceiling is normative.

First remove redundant HTML attribute quotes on safe tokens and needless
inter-block whitespace, preserving visible spaces, labels and preformatted
content. Use short meaningful DOM IDs consistently in markup, selectors,
labels and lookups. Factor repeated disabled-state assignments through a
local helper, share repeated observation copy and consolidate repeated
validation expressions only where identical. Measure each change after
packing. Keep wire keys, displayed distinctions, all limits, error precedence,
duplicate-key checks, exact BigInt handling and every post-await identity
check. If still over, keep integration blocked.

Spend saved bytes on a compact header with the Local · read only label,
title, primary Connect action, secondary Refresh and Disconnect, live result
and last observation. Keep the initial script failure message and disabled
controls. Show profile, bound and desired ports, revision or launch defaults
and restart requirement together. Use the existing pale background, white
panels, dark text and a single deep green action accent. Share padding,
border and radius rules. Keep a contrasting focus ring, legible disabled
controls and text for every state. Use system type and tabular numerals for
receipts. No icons, webfonts or decorative requests.

Keep the narrower left column for service overview, workflow sources,
known public instance ID, execution receipts and configured names. Give
details and global cross-check the wider right column above capabilities.
Stack in DOM order at 42rem. Retain native labelled lists, explicit selection,
keyboard submission, polite detail announcements, wrapping detail text and
a visible full selected identity even for long values. Distinguish host
support, availability here and last result. Keep snapshot restart guidance,
empty vs unavailable, pending, conflict, blocked and interrupted states.
Preserve bootstrap and all seven entry-table GETs including definition,
scoped and global detail and masked environment. Keep explicit reconnect,
clearing on invalidation and text-only rendering. No new effect controls.

## Acceptance on the shipped bytes

1. Keep the existing strict IIFE prefix check, unique ordered markers and
   `function reduce(s,e)` signature. Verify production init and update call
   that same binding without a shadow, alternate implementation or test
   branch. Extract the closed marked slice directly from B. No pretty-print,
   repair, source fallback or extra declarations. Compare its digest with
   the installed response slice. Preserve the strict isolated runner and
   compare every observable from init through each step.
2. Record exact unique packed before/after strings for the existing
   `--ticket-edit` and `--revoke-edit` in
   `tests/local_web/browser_replay.md` with each regeneration. Mutate separate
   in-memory copies only. Bypass obsolete rejection for completion alone,
   retaining the stage guard. Retain published detail on revoke alone,
   preserving reset. Require both clean negative rejections, mutant witness
   matches and first safe divergences at zero-based row 7 in `handled` and
   `s.detail` respectively. Keep five comparator controls, strict inventories,
   14 directed traces (180 rows) and 1,000 simulations of 61 rows each.
   Require all 61,180 rows in JavaScriptCore and the offline headless runner
   with its own hashed harness, final pass text, browser result and exits.
   The incoming readable replay log is historical evidence only.
3. Independently compare relocated installed CLI responses to B byte for
   byte across fixtures. Recompute both hashes from the wire and require
   exactly one matching source each for script-src and style-src. Preserve
   default-src, base-uri, form-action, frame-ancestors and object-src at
   'none', connect-src 'self', no unsafe exceptions, exact Content-Length,
   UTF-8 HTML MIME, close, nosniff, DENY, no-referrer and no-store. Verify
   headers fit 1,024 bytes and total fits 16,384 before staged publication.
   Keep fixed JSON failure before publication and all short-send, cleanup,
   refusal and capacity controls. In isolated fixtures change one byte per
   block under unchanged headers and observe CSP blocking each independently.
4. Exercise the actual installed page with synthetic isolated data and
   external network disabled. Inspect DOM, focus order, contrast, wrapping
   at 320 CSS pixels and 200% zoom, desktop columns, keyboard selection,
   live errors and exact request sequence. Cover all seven reads, overlapping
   IDs, stale receipts, late replies, disconnect, restart, denial, revocation,
   malformed and oversize data, injection and secret canaries. Preserve all
   entry document operator gates, direct REST, CLI and authorized GraphQL
   parity, denied writes and durable state checks, role enforcement,
   subscription recovery, collision and bundle evidence. A reducer pass
   cannot establish transport, layout or operator acceptance.
5. Coordinator retains all existing proofs, invariants, negative controls,
   route replay, native package and importer checks, safety, dependency
   isolation, independent review and final integration suite. Reuse only
   intact matching formal evidence. Bind fresh consumer evidence to the
   reviewed commit, actual asset and reducer digests, corpus, edits, tools,
   final exits and full log paths. Missing or incomplete evidence stays open.

Design only. The lock, packed bytes, final size, hashes, mutation strings,
mount, checks and all current acceptance evidence remain to be produced.
