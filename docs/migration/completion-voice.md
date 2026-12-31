# P1 voice-capture-artifact

Design for review. A Mac with a separately staged capture helper must be able
to list inputs and record from the requested input into the selected inbox.
Only explicit listen authorizes capture. Recording grants no transcription,
upload or other downstream authority.

## Source judgement

The gap in the integrated follow-up remains open at
`cfa2a0dd6d2d0b54a2a0c642b1d2db19237c3f16`. At
`a5e62e1aa6e2420f1a24de437dcba95ebf516340`,
`src/commands/voice/helper.rs` discovered and checked the pair, launched
without inherited environment and read framed audio. Under
`tools/apple/voice-capture`, `VoiceCapture.swift` enumerated CoreAudio
inputs and tapped AVAudioEngine. `build.sh` embedded `Info.plist`, signed
the executable in target/apple and hashed the signed bytes. That output
location alone did not install the pair.

Today `odin/cmd/noko/main.odin:314–317` dispatches to voice.
`odin/voice/helper_darwin.odin` implements discovery, spawn, inventory,
capture and teardown. Its only tracked production helper name points to an
external file. There is no corresponding capture build or engine tap.
`odin/connectors/applehelper/Audio.swift` filters output streams for playback.
`tests/voice/fixture/main.odin` exercises the consumer only.
`packaging/homebrew/units.toml:4–12` lists noko and noko-storage.
`odin/desktopdelivery/bundle.odin:24–35` adds noko-app in a fixed layout.
Neither supplies the pair. This is the producer and installation gap reserved
in [the lifecycle design](noko-voice-input-lifecycle.md#integration-handoff)
and required by [the voice surface](surfaces.md#L334).

One incompatibility rules out copying the old file verbatim. The interactive
Rust child could stop on stdin EOF. Today's spawn opens fd 0 on /dev/null
and resets SIGPIPE. The old availableData loop would immediately stop a
healthy capture. Keep Odin unchanged. Use the existing TERM path for this
host, ignoring initial /dev/null EOF. Preserve EOF shutdown for an actual
interactive pipe if supplied directly. No stdin commands or control bytes.

## Voice owner files

Add only these production files under `odin/voicehelper/`, a separate
Darwin executable like the Apple effects bridge. No Odin package, public
API, foreign callback into Odin, runtime compiler or new library dependency.

* `VoiceCapture.swift` owns the common entry, argv validation, input
  selection, inventory serialization, PCM framing, checked writes and stop
  handling. Bind one concrete endpoint at compile time. Pass its selected
  numeric device ID and processing choice together. Reject malformed
  requests before enumerating. Keep stdout exclusively for protocol data.
* `Native.swift` supplies that endpoint. Read the system device list,
  input stream presence, UID, name and default input ID using CoreAudio.
  Check property sizes before allocation and after reads, release returned
  CF values according to ownership and keep the ordered input snapshot
  alive through selection. Exclude output-only devices. Enumerating must
  never start an engine or request recording consent. On capture use
  AVAudioEngine input, apply the processing choice, set the audio unit's
  current device and verify the selected input. Refuse unavailable input,
  permission denial, failed processing, selection, start, conversion or
  device loss. Never silently switch input or disable requested processing.
  Install one bus-zero tap (4096 frames), convert with AVAudioConverter to
  interleaved mono Int16 at 16000 Hz and feed the common writer. Supply
  each source buffer once. Distinguish converter buffering from failure.
* `Info.plist` preserves the original dev.noko.voice-capture identifier,
  Noko Voice Capture name and microphone usage description verbatim.
* `stage.py` is an offline Darwin staging recipe using the standard library
  and local SDK tools. Its only input is a private CLI prefix. Hardwire
  the two production sources and plist. No globs, test source argument,
  dependency downloads, signer lookup or runtime fixture switch.

Use only required system modules (Foundation, Darwin and the audio APIs
actually used). Keep audio imports in Native.swift. The endpoint owns its
engine, tap, converter and observer tokens. Retain callback state until the
last callback returns. Serialize conversion and writes, borrow samples only
during that call and bound storage to current buffers. Validate finite
positive rates, capacity including converter headroom, actual frame count,
byte multiplication and narrowing before use. No growing audio backlog.
Handle EINTR, short writes, broken pipes and failed closes. Keep blocking
work out of signal handlers. Arrange termination before streaming, stop
accepting work, stop the engine, remove the tap and observers, drain active
callbacks and release once on every path including failed start. Avoid
waiting on a callback from itself. A closed reader must unblock the writer.
Report the first failure with nonzero status and a short fixed JSON error
on stderr, without raw device data, argv, system errors or samples.

## Existing contract to exercise unchanged

* Resolve from the real CLI image, first ../libexec/noko/noko-voice-capture,
  then the sibling only on ENOENT or ENOTDIR at candidate lookup. No PATH,
  environment override, auto-install or retry after refusal. Both helper and
  adjacent .sha256 must be readable regular nonlinks, root or effective uid
  owned, mode mask 0022 clear. Preserve no-follow open and descriptor checks,
  execute access, 256 MiB binary limit, 4096-byte UTF-8 sidecar and exact
  lowercase SHA-256 first token. Preserve the pre-spawn device, inode, size,
  mtime and ctime comparison. This is local integrity evidence.
* `devices` emits one complete UTF-8 JSON array plus LF, at most 1048576
  bytes including LF. Objects contain string uid and name and boolean
  default. Odin emits ordered compact lines with isDefault, name, uid and
  a lone LF for an empty list. One monotonic 10000 ms budget after spawn
  covers all inventory reads, diagnostics, interruptions, exit and final
  acceptance. Refuse the whole inventory on failure, timeout or cancellation.
* Consume `capture [--device UID] --voice-processing true|false` as separate
  arguments. Preserve the old helper's omitted-processing default false
  for direct invocation. Odin always supplies the value, default true.
  Select the exact UID when present, otherwise the default input only.
  Emit exactly `{"protocol":1,"sampleRate":16000,"channels":1,"format":"s16le"}`
  plus LF within 4096 bytes before any sample. Follow with little-endian
  u32 byte lengths, even and inclusive 2 through 1048576, each followed
  by precisely that many signed little-endian PCM bytes. No WAV wrapper,
  extra messages or telemetry. Preserve read-ahead, fragmented reads and
  ordered draining in chunks of at most 1600 samples.
* No capture deadline. Keep the empty environment, process group, concurrent
  stderr drain with 8192 bytes retained, interruptible reads, two-second
  boundary EOF exit wait, two-second TERM grace and two-second KILL wait.
  Keep observed failure precedence, no signals after lost ownership or
  reap, single reap and shutdown failure reporting. Cancellation before
  admission fails. After admission discard undelivered data and flush
  delivered samples once on explicit cancellation or clean boundary EOF
  with zero exit. No flush on corrupt, truncated, read or child failure.
* Leave all admission limits (including 64 tokens, 4096 bytes each and
  600000 ms maximum segment), defaults, VAD windows, hysteresis, retention,
  private exclusive WAV publication and output in Odin. Preserve status
  2 for usage, 1 for operational failure and 0 for success. Precommit
  failure leaves prior inbox contents unchanged. Already published files
  survive later failure, including prune or announcement failure.

## Optional staging and rollback

For a private, offline darwin-arm64 tree containing bin/noko and
bin/noko-storage, run `python3 -B odin/voicehelper/stage.py PREFIX`.
Resolve the actual prefix containing those regular executables. Refuse
unsafe or linked staging directories and existing libexec/noko destinations.
Build in a fresh owner-only directory under PREFIX/libexec on the same
filesystem, with a restrictive umask. Embed the plist in __TEXT,__info_plist
using swiftc and the original sectcreate linker arguments. Use ad hoc
codesign (-), verify locally, then hash the final signed bytes. Write exactly
noko-voice-capture (0755) and noko-voice-capture.sha256 (0644, lowercase
hex plus LF). Check sizes, modes, ownership, completed writes and digest
before publishing the directory with Darwin exclusive rename. Never merge
or replace an existing directory. No identity, keychain, notarization or
distribution claim.

On failure remove only owned staging entries, leaving existing outputs
intact and retry possible in a clean slot. Report any incomplete cleanup.
Relocate the whole prefix together. Its bin/noko now sees the preferred
pair without configuration. Keep the previous prefix for rollback and
switch back as a unit. Never delete a substituted file or edit the signed
app, installed keg or archive. The ordinary two-program archive stays
unchanged and continues to refuse voice without a separately staged pair.

## Independent acceptance files

Add `tests/voice_capture/Synthetic.swift` and
`tests/voice_capture/check.py`. Keep the existing lifecycle fixture and
its gate intact. The independent Python driver owns expected bytes,
process deadlines, cleanup and artifact inspection. Compile the same
VoiceCapture.swift with Synthetic.swift replacing only Native.swift in
a separate private tree. Supply deterministic device rows and generated
PCM through that endpoint. Observe selected ID, processing boolean, start,
stop and callback completion with test-only private event records outside
stdout and stderr. No live backend in this executable. No test hook in the
staged executable. Use separate isolated layouts so even a discovery bug
cannot run a real microphone operation.

1. Stage the real product into a fresh CLI tree. Independently inspect the
   relocated Mach-O architecture, embedded plist, signature, native audio
   bindings and production source inputs, absence of the synthetic endpoint,
   exact two leaves, ownership, modes and independently recomputed sidecar.
   Never run real devices or capture. Verify CLI and storage bytes unchanged.
   Check refusal of linked or occupied destinations, failed compiler,
   signing and digest writes, cleanup and successful retry. Preserve sentinels.
2. In another relocated tree run the real CLI by absolute path with empty
   PATH, unrelated cwd, isolated HOME, XDG, profile and inbox. Install the
   synthetic build with its own valid digest. Compare raw helper inventory
   and CLI lines including escaping, order, empty list and default. Include
   a distinct nondefault UID with spaces. Check omitted UID, explicit UID,
   true by default and explicit false at the endpoint. Unknown UID, absent
   default, permission refusal, processing failure and device loss must
   fail without fallback. Help and invalid arguments cause zero starts.
3. Independently decode header and frame bytes. With /dev/null stdin send
   4800 samples of 4096 followed by 11200 zeros across uneven frames at
   CLI defaults. Hold open until one announcement arrives, proving silence
   triggered publication before EOF. Reopen exactly one private 0600 WAV,
   compare all 44 header bytes and 32000 payload bytes, 1000 ms, canonical
   path and peak against the input. Cancel while still streaming silence.
   Require bounded successful exit, stop and drain evidence, no second
   file, surviving child, group or open pipe. Also cancel before header
   and during active speech, check the existing refusal and single-flush
   rules. Synchronize on observed events, never a guessed sleep.
4. Exercise both slots with distinguishable fixtures. Prove preference and
   sibling success on absence. Remove both, remove the preferred digest,
   change its bytes, corrupt the preferred executable with a good sibling,
   clear execute permission, link or make either file writable by others.
   Require status 1, no helper event, output or WAV in refusal cases.
   Retain owner and identity-change controls. Exercise stalled inventory,
   blocked capture, broken output, short writes and nonzero exit before
   publication. Keep the lifecycle suite's malformed streams, time bounds,
   negative controls, mutants, exact vectors and replays unchanged.

## Integration boundary

Only the coordinator integrates a new independent acceptance invocation
in shared `mise.toml` if needed and owns scheduling, safety, package,
importer, lifecycle, archive, desktop and final checks. No edits here to
shared tasks, validation scripts, packaging catalog, formula, bundle,
CLI dispatcher, Odin voice sources, models or proofs. Use existing check
modes and private scratch rules, keep generated binaries under .raven,
record revision, inputs, final exits and complete log paths. Missing,
timed-out or incomplete evidence stays open.

This restores an adapter under existing contracts. No new transition or
exact algorithm is proposed. If either becomes necessary, stop for a
separately reviewed amendment. Simulate then verify a changed Quint
machine before implementation. State the Lean theorem before Odin for
a changed exact algorithm. Preserve every existing obligation. Source
review alone establishes no runtime result. Synthetic checks cannot
certify physical capture, consent, real processing or signed distribution.
