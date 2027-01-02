# Opt-in voice input lifecycle

First design. Explicit approval from read-only design review is required before implementation.
The historical baseline is `a5e62e1aa6e2420f1a24de437dcba95ebf516340`.
Scope covers only `Cli.voice.devices` and `Cli.voice.listen`.
No build, proof or test result is claimed here.

## Entry and ownership

Add one exact `args[1] == "voice"` branch after the length guard in
`odin/cmd/noko/main.odin`, before fallback. Follow the search host pattern.
Return the status from `voice.process_main(args[2:])` after cleanup.
Leave root help, operator tables, other routes, pins and proofs alone.

Keep parsing, framing, detection and publication decisions in `odin/voice`.
Expose pure production steps for external replay. Keep storage, descriptors,
child state and inbox operations private. Use target files for Darwin and
unavailable platforms. No provider, UI, service or host imports in voice.
Borrow argv for the call and PCM for one synchronous sink call. Copy any
retained samples or trace inputs. The session owns its allocator-backed
buffers and releases each once on every exit, including partial construction.
Use checked sizes and signed length differences before unsigned conversion.

## Admission

Parse the entire tail before discovery, spawning or inbox access. Accept
`voice --help`, `-h` and help on either operation. Print help on stdout
and return 0. Help waives only the required inbox. Devices accepts no
other options. Reject missing or unknown operations, extra operands,
unknown flags, empty or missing values and invalid numbers on stderr
with status 2. Never echo PCM or raw argv.

Listen accepts separate and attached long values. Validate each occurrence
and use the last value. Allow a separate negative threshold. Require
`--inbox` and optionally take `--device`. Default `--voice-processing`
to true and accept only true or false. Require finite `--threshold-db`
in [-120, 0], default -45. Parse unsigned decimal u64 values without wrap.

| Option | CLI default | Detector default |
| --- | ---: | ---: |
| `--pre-roll-ms` | 400 | 200 |
| `--min-speech-ms` | 300 | 100 |
| `--silence-ms` | 700 | 500 |
| `--max-utterance-ms` | 15000 | 30000 |
| `--retain-seconds` | 600 | n/a |

Require positive maximum duration. Convert milliseconds to 16 samples per
ms. Saturate oversized comparison counts as in the baseline. Check WAV
representability before capture. Proposed port limits are 64 tail tokens,
4096 bytes per token, 1 MiB inventory and 600000 ms per segment. Reject
excess explicitly without truncation. These additional limits need review.
Do not cap total listening time or accumulate the session in memory.

## Helper contract

Valid requests outside macOS fail with status 1 and operation-specific
unavailability. Name Linux there. Never probe a helper on those platforms.
On macOS resolve from the actual executable directory. Try
`../libexec/noko/noko-voice-capture` then `noko-voice-capture` only on
absence. Refuse an unsafe first candidate. Never search PATH. A composition
override must pass identical checks without fallback. The historical
debug test override gives no authority for a new flag or environment hook.
No production config override is assumed in this host.

Require the executable and adjacent `.sha256` to be regular nonlinks,
owned by root or effective uid with mode mask 0022 clear. Require execute
access. Match the first whitespace token of the UTF-8 sidecar exactly
against lowercase SHA-256 of the helper bytes. Reject changed identity
before launch. This checks local integrity only. Spawn directly with
empty environment and no user input. No audio API or permission request
in Noko. Never retry a refused device with the default.

* Run `devices`. Require exit zero and validate the complete JSON array
  before output. Require string uid and name and boolean default. Emit
  compact escaped JSON lines in input order with sorted keys
  `isDefault`, `name`, `uid`. End with a newline even for an empty array.
  One monotonic budget of ten seconds covers every read, interruption,
  diagnostic and the helper's exit. It is checked again before a chunk, an
  end of stream, an exit or the finished list is accepted. Teardown keeps its
  own two second windows. On expiry output nothing. Refuse the
  whole list when a byte of it cannot be retained. Capture has no budget.
* Run `capture [--device UID] --voice-processing true|false` as separate
  arguments. Read one JSON line within 4096 bytes. Require integer
  protocol 1, sampleRate 16000, channels 1 and format string `s16le`.
  Preserve read-ahead. Assemble a four-byte little-endian u32 byte count.
  Accept only even lengths from 2 through 1048576. Read exactly that
  payload before delivering signed little-endian i16 samples. Drain one
  frame in order through reads of at most 1600 samples before reading
  another. Reject impossible source counts. Short reads resume at the
  first missing byte. Partial prefix or payload at EOF is failure.

Check cancellation before each read and interrupt blocked I/O. Header
cancellation fails startup. After admission, explicit cancellation stops
reads and discards undelivered data. Flush delivered samples once on that
stop or clean prefix-boundary EOF with successful child exit. Never flush
on corruption, read failure or nonzero exit. An end of stream, a read error
or an observed exit is judged as such even when a cancellation arrives with
it, and a lost child or an expired exit wait stays a failure. A device
inventory instead refuses everything once cancelled or expired. Drain stderr concurrently,
keeping at most 8192 bytes. Own cleanup from spawn even on header refusal.
The helper leads its own process group. Observe its exit without reaping,
so that its pid and group id cannot be reused. Close pipes, send TERM to the
group unless the leader has exited and nothing holds stderr, allow two
seconds, send KILL to the group, then reap once and signal nothing further.
Bound exit waits and make them interruptible.
If the helper is ever found not to be our child, signal nothing further,
close both pipes and report failed shutdown.
Report the first failure, including shutdown failure if otherwise successful.
Return 1 on unavailable, capture, inbox or output failure and 0 on success.

## Segment invariant

For each 160-sample window and the final nonempty short window compute
`sqrt(sum(s²)/n)/32768` in f64 with widened samples. Speech means
`rms >= 10^((thresholdDb - delta)/20)`. Delta is 6 while active and 0
otherwise. Classify once per window. Chunk boundaries cannot change output.

Let L be the maximum sample count. Between pushes pending length is below
160. Idle nonspeech keeps only the newest `min(preRoll,L-1)` samples.
On onset move that suffix into the segment without counting it as voiced.
Take `min(remaining,L-used)` each step. Count speech toward cumulative
voiced length and reset silence. Otherwise add to consecutive silence.
Finish at L or after a nonspeech take reaches hangover. Emit exactly when
voiced length reaches or exceeds minimum at finish. Reset counters and
activity. Continue a split speech window immediately. Discard any remaining
silence in that window. Flush finishes any active tail once. Stream each
result before reusing its storage. No segment exceeds L.

## Private commit

Validate positive retention count and a single safe `voice-*.wav` component
before creating a directory. Use a private owner-only root and descriptor
relative operations without following links. Generate
`voice-<epoch-ns>-<sequence>.wav` starting at one. Check overflow and
refuse collisions. Write all bytes to a private temporary file with mode
0600. Encode a 44-byte canonical RIFF/WAVE PCM header, mono 16000 Hz,
32000 bytes/s, alignment 2, 16 bits, then little-endian samples. Check
u32 data and RIFF sizes. Sync, atomically publish without replacement
and sync the directory. Close the staged writer before publishing and refuse
on a failed close. Publish or remove the staged name only while it still
holds the file this commit created. Fail closed where these guarantees are
unavailable.

Before publication a failed write leaves prior entries and bytes unchanged.
Remove owned temporary state and any newly created empty inbox on rollback.
Do not prune or announce. After publication prune only regular matching
files. Ignore vanished entries. Remove age strictly above retention, then
oldest by ascending (mtime ns, name) until at most 1000 remain. Zero
seconds disables both limits, so nothing is listed. Remove nothing unless
the whole listing was read and its stream closed cleanly. After successful pruning flush one sorted
JSON line with `durationMs` equal to sample count divided by 16 rounded
down, canonical absolute `path` and finite `peakDb` equal to
`20 log10(max(abs(widened sample))/32768)` or -120 for zero.
Stop on first error. Directory sync, prune, canonicalization or output
failure after publication can leave committed files or partial output.
Report this gap explicitly. Never promise session rollback or retry blindly.

## Offline acceptance

1. Build the real pinned Noko CLI in debug and `-o:speed`. Run both
   against only a test-built native helper in a private executable layout
   with its real digest. Use canned inventories and generated numeric PCM.
   Isolate both discovery slots, home, cwd, config and inbox. No symlink
   roots, live input, audio, permissions, host enumeration, personal files,
   network, UI, secrets or services. Assert argv, empty environment,
   stdout bytes, stderr category, status and spawn count. Check help,
   near misses, invalid booleans, NaN, infinity, overflow and every cap
   at and beyond its boundary. Require zero effects on refusal before spawn.
   Exercise both unavailable operations through the production platform
   decision and missing-helper binaries. Require native non-macOS execution
   for claims about that binary. Never enable capture there for tests.
2. Check preference, missing or mismatched digest, unsafe modes on either
   file, links, owner rejection, wrong device, malformed inventory and
   protocol 2. Fragment every prefix and sample, coalesce header and data,
   test zero, odd, oversized and truncated frames, exact maximum, stderr
   flood, blocked reads, cancellation, nonzero exit and broken output.
   Assert bounded completion and no surviving child or open handles.
3. Reproduce 184 versus 185 at -45 dB, active versus idle 110, full-scale
   -32768 at 0 dB, pre-roll order, 480 voiced samples split into 240 and
   240 at 15 ms without pre-roll, and rejection of 10 ms under a 20 ms
   minimum. Compare partitions, partial EOF and cancellation without a
   second read. Check exact WAV bytes for [1, -1], JSON values and modes.
   Run twice with zero retention. Test age equality, ties, unrelated files,
   zero count, unsafe roots, collisions and injected short or failed writes.
   Compare private snapshots and distinguish post-commit failures.
4. Run warning-free pinned Lean proofs with executable boundary examples
   and no placeholders or added axioms. Prove the inclusive comparator
   given ordered finite RMS and cutoff, exact frame length acceptance,
   minimum and hangover decisions, suffix bound and positive bounded take
   for used below L and nonempty remainder. Prove that enough fuel completes
   a split with positive bounded takes, the first within the remaining space,
   adding up to the input. Leftover input is never a take. Native vectors check floating math, encoding and OS behavior.
5. Check Quint with fixed seeds and deterministic witnesses for admission,
   fragmented reads, split, drop, publish, cancel, refusal and reap. A tail
   stays pending until completed. A refused sink fails the step and nothing
   after it is processed. An admitted frame is delivered once, whole.
   Record init and all action inputs. Replay from a separate Odin consumer
   through production steps using only inputs. Compare phase, pending,
   suffix, used, voiced, silence, ordered emissions, sink attempts, delivered
   frames and samples, errors and ownership (both streams) after init and
   every step. Require each mutant to diverge in its named witness: comparator,
   odd-length, cap, reorder, double-flush, missing-reap, missing-stderr-close,
   drop-pending, ignore-sink, lost-frame and short-frame. The last two act on
   the maximum frame only.
   Minimize genuine failures and retain replayed regressions under tests.
6. Check compiler dependency closure and external positive and negative
   imports. Require host to voice and reject access to private adapters.
   Run tracked allocation and failure cleanup tests in both modes.
   Missing prerequisites, empty suites or missing witnesses fail the gate.

## Integration handoff

Add only `verify:voice-input-lifecycle` to the existing `tasks.test`
dependencies in mise.toml. Keep all previous commands. Use pinned tools.
Resolve `python3 -B scripts/odin_paths.py` before changing HOME. Use
`mktemp -d "$root/run.XXXXXXXX"` for private scratch and all three temp
variables. Separate binaries and traces under .raven. Clean only owned
run paths. Record deterministic counts, seeds, final statuses and complete
log paths. Incomplete logs cannot pass.

The verification node owns these foreground commands after implementation.

```sh
git diff --check HEAD
mise exec -- odin check odin/cmd/noko -thread-count:1 -no-entry-point -vet
mise exec -- odin check odin/voice -thread-count:1 -no-entry-point -vet
mise run --jobs 1 verify:voice-input-lifecycle
```

The coordinator runs `mise run test` on integrated sources. Keep gaps open
for any unavailable platform evidence or unsupported durable state.
Fixture results cannot certify physical microphones, device UIDs, macOS
recording consent, AVFoundation processing, installed helper packaging,
code signing or actual live capture.
