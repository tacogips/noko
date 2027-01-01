# Private comparison of desktop delivery results

Design against `b3a41081556cb72e0e0ce1b00e2d5e1e68c36df1`. Take only the supplied-output comparison from the private desktop item in `gap-native-product91.json`. This refines step 3 of [approval custody](desktop-image-approval.md#form-the-request-under-one-lease). A match means three supplied observations agree with independently supplied expectations. It cannot establish that any command ran or that delivery succeeded.

## Private interface

Add only a standard-library comparison in `odin/cmd/noko-desktop-image/release_launcher.py` and an independent consumer in `tests/desktop_image/test_delivery_validation.py` in the implementation slice. No entry point, import-time work beyond definitions, launcher imports, Odin dependency changes, environment access, file or process operations, logging or callbacks. Python checks the envelope. Odin retains every product, admission and receipt decision.

```python
@dataclass(frozen=True, slots=True)
class DeliveryExpected:
    version: str
    minimum_build_number: int
    build_number: int
    build_pin: str
    bundle_pin: str
    tree_digest: str

DeliveryResult = tuple[int, bytes, bytes]

def delivery_outputs_match(expected: DeliveryExpected, *,
                           build: DeliveryResult, stage: DeliveryResult,
                           inspect: DeliveryResult) -> bool: ...
```

All arguments required. Borrow immutable caller values for this call only. Check exact runtime types, including the record, plain three-tuples and every leaf, before use. Reject subclasses, coercions, missing fields and bool as int. Return only True after all comparisons, False for invalid data including decoding or recursion failure. Never publish partial values, exceptions containing input, cached results, pins or a reusable token. An interrupted call or resource failure yields no match and the caller must stop. No mutable session or ordering inference from argument positions.

The independent caller supplies the full reviewed VERSION and floor and selected number, plus the expected build generation and build.record digest (B), staged generation and whole bundle.record digest (S), and unsigned tree digest (T). Use separate retained observations under the same lease, never any of these JSON documents, a pin copied from argv alone, a sibling result or a value computed from the other pins. Tests supply independent constants. The tree and sidecar have different meanings. Compare each to its own expectation without inventing a relationship between their bytes.

* Require 1..128 ASCII bytes for V. Follow `desktopdelivery/bundle.odin:short_version` and `packaging/catalog.odin:valid_version`. Three dot-separated decimal components of 1..9 digits each, no leading zero except zero itself. Optional `-` prerelease then optional `+` metadata, each a nonempty dot-separated list of nonempty ASCII alphanumeric or hyphen identifiers. Reject padded all-digit prerelease identifiers. Compare the entire string including suffixes, case sensitive.
* Require `1 <= minimum_build_number <= N <= 18446744073709551615`. N is the selected build number. Each pin is exactly 97 ASCII characters, 32 lowercase hex digits, a literal colon and 64 lowercase hex digits. Each component and the separate 64 lowercase hex digits of T must decode to a nonzero value. Check lengths before scanning. No trimming or case folding.

## What delivery writes

[Dispatch](../../odin/cmd/noko-desktop-delivery/main_darwin.odin) populates Result. [report](../../odin/cmd/noko-desktop-delivery/output_darwin.odin) projects Output with enum names, writes the JSON then a single LF. [build](../../odin/desktopdelivery/local/build_darwin.odin) and [stage](../../odin/desktopdelivery/local/stage_darwin.odin) publish through operation_outcome. Clean publication sets Committed without a transaction. Stage then inspects for version, number and tree while retaining its publication outcome. Inspect uses describe_bundle and the clean `refusal(.None)` path in local/io_darwin.odin, hence Allow and Unchanged.

Use this closed JSON schema by example for all three bodies. Replace V and the five table variables with their string contents, and the example 42 with N as an unquoted decimal integer. Empty cells shown as `""` mean a present empty string. Require every key exactly once and no other keys at either level.

```json
{"verb":"OP","status":"ok","version":"V","build_number":42,"sequence":0,"build_pin":"BP","bundle_pin":"SP","current":"","previous":"","state":"","tree_digest":"TREE","phase":"PH","transaction":"","review":"","provisioning":"unprovisioned","decision":"Allow","primary":"None","cleanup":"None","passkeys_available":false,"recovery_required":false,"remaining":[],"changes":null,"plan":{"artifact":"","entitlements":"","cask":"","actions":[]}}
```

| Supplied slot and intended delivery argv | OP | BP | SP | TREE | PH |
| --- | --- | --- | --- | --- | --- |
| build --version V --build-number N | build | B | `""` | `""` | Committed |
| stage --build B | stage | `""` | S | T | Committed |
| inspect --bundle S | inspect | `""` | S | T | Unchanged |

In particular the stage output has **no build pin value**. Reject an echoed B there. Both later rows must independently match S and T. The state root is absent, so state_text returns the empty string. Installer receipt parsing would require a root. The image command's string-only 4096-byte result, delivery package plan and abbreviated encoding-failure body are also different protocols.

One serializer detail needs independent confirmation. Output assigns backed zero-length slices to remaining and plan.actions and leaves changes nil outside preview. The schema shows the expected nil spelling `null`. [launcher_receipt.py](../../odin/cmd/noko-desktop-delivery/launcher_receipt.py) permits either null or [] for changes and the managed launcher fixture uses null. Neither establishes the pinned core:encoding/json bytes. Before accepting the implementation, require raw successful delivery captures for all three from the pinned command, including the empty fields and LF. Freeze the observed spelling in the independent vectors and validator. If different, keep acceptance open for review of the precise correction. Do not silently accept both, omit keys or change the emitter. The comparison and synthetic controls can be developed independently of that evidence.

## Bounded rejection

1. Use the exact [OfflineRun.invoke](../../odin/cmd/noko-desktop-delivery/offline_launcher.py) return layout in each slot. The first element is the converted wait exit code, never a raw wait word. Require exact int zero, exact bytes stdout of 2..262144 bytes including LF and exact bytes stderr of length zero. Check all lengths before decoding. Preserve the launcher's 262145 and 8193 byte overflow probes and 8192 byte diagnostics limit. No truncation or stripping. Missing wait, exceptions, timeout, signal, failed cleanup or incomplete capture must never be converted to a clean tuple.
2. Require first byte `{`, last two bytes `}\n` (hex 7d 0a), no earlier LF or any CR. Decode just the body as strict UTF-8 without BOM. Use a single whole-document JSON decode with a rejecting object_pairs_hook at every level, comparing decoded keys before insertion. Reject floats, nonfinite constants and integer tokens other than 0 or canonical positive ASCII decimals up to 20 digits and u64 max before conversion. Reject malformed nesting and recursion errors. No prefix parser, whitespace suffix, second value or fallback. Object order and interior JSON spacing carry no meaning.
3. Compare exact key sets, primitive types then values, including both false flags and integer sequence zero. Require the specified empty collections and nested object. Reject extra content even when harmless to the selected verb. Compare one document at a time and release temporary objects before the next. No unbounded reads, diagnostic formatting or caller-provided parsers.

## Limits of the observation

Build and stage choose fresh IDs inside the child. The approved inputs alone cannot predict B or S. No independent production source for the full expected tuple is established here. This retrospective comparison cannot bootstrap the next invocation. A later reviewed owner must independently retain the actual generation and record pins and bind the exact issued argv, authorization, consumed grant where required, run and waited child to each observation. A converted zero alone cannot prove identity, reap, EOF, descendant containment or cleanup. A replay with equally stale expectations is indistinguishable. Leave live use blocked without those independent facts.

Step 4 still requires a separate held workspace bound to the run metadata owner and a clean `local.inspect_staged` on S. Retain the complete dd.Bundle and all eight real member rows, compare build digest to B's digest, V, N, T, reviewed icon and independent compiler expectations. Keep its owned version alive through use and release once with its allocator. No member, creation identity, release mode or provenance can be reconstructed from the three lines. Preserve consumed source admission, creation pin continuity, authenticated external owner and reviewed exchange, independent review, native effects, waited reinspection and sole launcher receipt requirements. Leave direct image denial, dry delivery, NOKODLV1, descriptors, grants, defaults, signing, installation and publication untouched.

## Offline acceptance after implementation

The coordinator can run `python3 -B -m unittest discover -s tests/desktop_image -p test_delivery_validation.py`. Use three hand-authored byte literals and independently chosen expectations with distinct pin components and tree. Never generate expected bytes through production helpers. Include the confirmed serializer vectors. No child, host decision, workspace, credentials or live service. Require a positive triple and one-fault negatives in every applicable slot.

* Exercise number 1, floor equality, u64 max, full suffixes and version length 128. Reject below-floor, zero, overflow, padded, malformed and 129-byte versions, changed suffixes and number mismatches. Mutate each pin half and T separately in expectations and output, including all-zero, uppercase, wrong width, separator, swapped digests and jointly stale stage and inspect.
* Swap slots, repeat a verb, substitute package or image output, change phase, status, decision, either error, either flag, state, sequence, transaction, review, provisioning, inventory or plan. Remove each key, inject members, duplicate equal or conflicting keys including escaped aliases in plan, and substitute null, bool, number, string, array and object across types.
* Cover absent tuples, wrong arity, mutable buffers, False or missing exit, negative signal, nonzero exit and one diagnostic byte through overflow. Reject every truncation, BOM, invalid UTF-8, CRLF, missing or extra LF, space after the object, NUL, concatenation, long integers, exponents, NaN, deep nesting and excess bytes. Pad inside a valid object to exactly 262144 with spaces, then add one. A later clean call must be independent of a rejection.

This is bounded decoding and equality only. No new state machine or exact algorithm, hence no additional Quint or Lean obligation. Preserve all existing proof, model, replay, refutation, mutation, dry golden, command journey, custody, safety, package, importer, mode, sanitizer and integration gates. The coordinator retains those checks, independent review and final default and release suites. Require the exact checked revision, complete logs and terminal exit statuses. No tests, builds or formal checks ran for this design.
