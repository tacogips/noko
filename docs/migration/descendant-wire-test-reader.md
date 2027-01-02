# D55 descendant reply reader

## Invariant and diagnosis

A successful read supplies the existing assertions with the complete typed
value of exactly one original reply. Every byte belongs to a checked JSON
document. Substitution must be reversible at one uniquely identified array
position. No expected value supplies any part of the observed tree.

At D `9f6193715b781fe4a80df74cf3823cef27ee1c18`, the supplied
`.riela/incoming/dm126.log` records main compile exit 0 and execution exit 1.
The corresponding `.riela/incoming/main/compile.log` and
`.riela/incoming/main/execute.log` cover the failed run. Nine of ten passed.
Only `web_sessions_descendant_wire_policy` failed, twice at 836 (cut false,
then true) and once at 855 (A still at 64 edges and true after B reopens).
B at 853 has five edges. Line 523 hides the error kind. The log establishes
neither a depth error nor valid production bytes.

In `web_sessions_darwin.odin`, `web_tree_children` adds an array and a
wrapper per edge. Envelope, data and result start at three open containers.
Wrapper 64 reaches 131, its empty children or digest 132, and the digest's
empty gateVisitCounts object 133. The supplied `core/encoding/json/types.odin`
defaults MAX_DEPTH to 128. In `parser.odin`, parse_array and parse_object_body
increment before checking for excess. Even array 63 reaches 129. This is
distinct from the mounted raw result rule of 131 and request depth 12.
Neither limit changes.

## One private reader

In S (`odin/cmd/noko/web_sessions_darwin_test.odin`) replace only the RHS
of line 522 with
`descendant_parse_reply(reply, f.edges, fields, virtual.arena_allocator(&arena))`.
Append the following signature's implementation after line 856.

```odin
@(private = "file")
descendant_parse_reply :: proc(reply: string, edges: int, fields: []Descendant_Field, a: mem.Allocator) -> (json.Value, json.Error)
```

Use existing imports. Keep the caller's original byte checks. Refuse raw
NUL anywhere (core at_end tolerates trailing NUL padding). First parse
the unmodified reply with `json.parse(reply, .JSON, true, a)`. Return that
result directly except on `.Max_Depth_Exceeded` for exactly 64 edges, one
field of kind .Tree and length 1 through 45532. Never retry a syntax,
duplicate key, allocation or other error. No flag, parser internals,
production, vendor, fixture, harness, selector or tooling changes.

1. Use `tok := json.make_tokenizer(reply, .JSON, true)` and
   `token, err := json.get_token(&tok)`. Count only .Open_Bracket and
   .Close_Bracket tokens. Strings including escaped keys and bracket text
   are atomic. The only arrays here are the 65 nested children arrays,
   including the terminal empty one. Require exactly 65 opens followed
   by 65 closes in the bracket subsequence. Reject excess before increment,
   early closes, invalid tokens, errors and nonprogress. Allow at most
   len(reply) non-EOF tokens, each advancing tok.offset within the input,
   then require .EOF with error .EOF at byte len(reply). Record lo at
   open 33 and hi at close 33 using token.offset. Require
   `0 <= lo < hi < len(reply)` and the corresponding literal brackets.
   These are a matched pair regardless of object member order.
2. Parse `reply[lo:hi+1]` as inner. For outer use
   `strings.concatenate({reply[:lo+1], reply[hi:]}, a)`, checking the
   allocation error before use. This retains both brackets as an empty
   array. Parse both complete documents with `json.parse(..., .JSON, true, a)`.
   Require both successes and a singleton inner json.Array. For this
   fixture outer needs at most 69 containers and inner 66. Core checks
   delimiters, separators, escapes, duplicate decoded keys, numbers and
   end of input in each. The entire suffix stays in outer. Replacing its
   empty array bytes with the original inner span recovers the input
   exactly, including whitespace. Neither document can hide a second value.
3. In outer require json.Object at envelope, data and the selected field
   by decoded key. From that result follow exactly 32 children links,
   each a singleton json.Array containing a json.Object. Require wrapper
   32's existing children to be an empty json.Array. This path consumes
   all 33 outer arrays, so that slot must be the retained pair. Replace
   only this existing map value with inner, without adding a key. Check
   readback for the same singleton backing storage. Return outer and
   .None only after the replacement. Object lookup imposes no wire key
   order. Array order and all sibling values remain intact.

Borrow reply and fields synchronously. Use the caller's growing arena for
both parses, the initial attempt and scratch. Map and array views borrow
arena storage. Keep no element pointer across a map update. Move inner
once and clear the local after transfer. No independent frees or resets.
Return nil and the original JSON error on parse failure, .Unexpected_Token
on shape or boundary failure and an allocation error on scratch failure.
The caller destroys the arena before deleting the original reply on every
path. Keep bounds checks enabled.

## Acceptance

Leave lines 523–856 and all earlier checks except the call expression
byte-identical. The same assertions must inspect data only, exact aliases
and cardinalities, all 18 digest entries plus the two root extras, typed
integers, strings, booleans, nulls, empty counts and engine fields, every
three-key wrapper, IDs 10 through 74 and parents, every singleton and the
empty tail. Check both global cuts and every local cut including the
repeated read. Preserve budgets, calls, bindings, grants, aliases, input
12/13, both byte ceilings, exact error replies, two-tree Result_Nodes
refusal and monitored leaf 74 Depth refusal at raw 132.

For diagnosis the coordinator can observe the first parse error on each
unchanged failing call in a scoped diagnostic run. Under the supplied
default, only Max_Depth_Exceeded followed by successful complete segment
parses, unique reinsertion and all original comparisons supports the
reader diagnosis. A depth error alone can mask later corruption. If a
check fails, inspect the same untouched offline reply with an independent
strict full-document decoder capable of 133 levels, rejecting duplicate
keys and trailing input. Invalid bytes or wrong values leave a production
issue open. A correct independent tree localizes further investigation to
the reader. Never repair output or substitute that decoder for acceptance.

During focused review exercise reordered keys around the split and escaped
strings, malformed syntax inside and outside, duplicate keys, a broken
join, trailing token or NUL, and changes to a scalar type, edge or cut on
either side. Valid equivalent values must survive and corruptions must
fail parsing or existing assertions. Use temporary controls within existing
checks, with no new registered test or gate.

For the implementation amend only S's exact append pin and inverse in
`current-ledger-witnesses-imports.md`. Retain historical D as preimage
(blob `0fa66ec68c28f28825b9aa1cba28b18812788ff7`). Independently pin the
reviewed new 100644 S blob and its LF suffix from 241 through final LF by
exact bytes, lengths, line counts and SHA-256, recording the full Git blob
ID. Never derive expected bytes from the candidate under check. Require
the one RHS substitution and exact helper append forward and reverse to
D. Require unchanged 8047-byte prefix plus that new pinned suffix and
invert by removing precisely that suffix and the same six imports at
5, 7, 8, 10, 12 and 19 to recover C S byte for byte. Keep declaration
positions, T, ledger exclusions, projections and all other pins intact.

Implementation and verification remain open. The coordinator retains
scoped native check, fatal-memory main 10/10 on current sources, safety,
both public GraphQL gates, existing controls, proofs and current replay
under the parent evidence rules. Record checked revision, modes, complete
foreground log paths and terminal exits. Reuse only intact matching
evidence. This is fixture decoding with the existing tokenizer and parser.
No new state machine or verified calculation requires Quint or Lean work.
All remaining parent gates stand, with the full suite at final integration.
