# Media durability and lifecycle

**Status: Pending owner ratification.** This document records observed reference behavior and a proposed Noko durability contract; it does not imply that all of the proposed mechanisms are implemented.

## Overview

The Phase 6 media plan leaves expiry, playback, durable publication and Audio Segments custody for closeout. Riela 0.3.13's speech implementation treats `notAfter` as a request deadline: after validating options, empty text is skipped and a request is expired only when the current instant is strictly later than `notAfter`. Expired requests return no path, do not play or use the cache, and do not call a provider. This is not an artifact retention policy. The inspected reference does not specify a time-to-live or a sweep of previously published artifacts; the reference supplies no artifact retention period.

## Technical Details

### Expiry and playback

Proposed decision pending owner ratification: speech bindings would expire 30 days after publication, using Unix wall-clock seconds and a strict later-than comparison. Production publication currently records no expiry, preserving existing retention until the policy is ratified and safe regeneration is available. The sweep and expiry-bound playback handle are dormant for those publications; tests exercise them with explicit expiries. On custody access, the sweep under the publication lock verifies the catalog binding, manifest and bytes before unlinking an expired artifact and its manifest. The authority currently cannot conditionally remove its binding, so subsequent access to an explicitly expired identity fails closed; it cannot yet regenerate. An opaque playback handle holds the custody lock, binds the authenticated reference and its expiry, and refuses resolution after expiry. It is an internal lease primitive; playback execution and a user-facing handle interface remain unimplemented. A crash between unlinking the artifact and its manifest may leave the manifest for operator cleanup.


Riela defaults `play` to false, uses `/usr/bin/afplay` on macOS after synthesis or a cache hit, waits for completion under the deadline, and reports `played` only on success. It rejects playback on non-macOS. Noko must not treat a caller-supplied path as authority or weaken its pinned-root custody to reproduce that interface.

### Publication and recovery

The private host binding store is the authority for the exact grant and request, with first-winner compare-and-swap. Artifact and manifest bytes are authenticated against the stored binding before reuse. Cancellation before the authority commit rolls back the attempt; once the authority commit succeeds publication wins. An ambiguous commit must preserve its candidate until authority is re-read. Per-attempt journal records must identify only files owned by that attempt and record sufficient request identity and digests to distinguish a committed winner. A process-shared lock must cover publication, recovery and sweep so that recovery cannot delete a live writer's candidate. On startup, recover abandoned attempts under that lock: quarantine incomplete temporary files, discard uncommitted attempt-owned outputs, and retain only a candidate whose committed catalog binding, manifest and bytes all verify. Do not infer authority from a mutable manifest alone. An unreadable or ambiguous catalog is a fail-closed recovery error, not permission to delete.

Cross-process verification must reopen the same host-controlled authority in a second process, verify the selected binding and its digest, and demonstrate both first-winner behavior and safe recovery across the publication boundary. The authority and artifact roots must retain their admitted identities throughout the operation.

Coverage is split across the media library tests: custody tests exercise the fault boundary, recovery tests exercise reopen and cross-process catalog verification, lifecycle tests exercise expiry and handle rejection, and tool-probe tests exercise persistent cache reopening and digest changes. The `media_durability` integration test separately covers cross-process binding-store first-winner behavior; it does not itself exercise publication or the media recovery lock.

New publications record a private attempt journal before writing output. Publication and reconciliation hold the same process-shared lock. Because the cache constructor knows the state root but not the output root, reconciliation runs when that output root is first accessed. It removes journaled uncommitted attempts and quarantines, and retains a journaled committed candidate only after checking its binding, manifest and bytes. An unreadable authority or unverifiable committed candidate fails closed. Legacy unjournaled attempts and quarantines cannot be attributed safely by this mechanism and remain for a separately designed cleanup.

### Audio Segments

The reference defaults to 180-second targets, accepts 30–600 seconds, defaults silence detection to -35 dB and 0.4 seconds, normalizes mono 16 kHz 48 kbps MP3, and chooses the closest silence midpoint within 20% of each target, otherwise the target. A final segment shorter than 25% of the target is merged into its predecessor. Noko admits the input and tools under host custody, bounds process output and retains staging until verified teardown. It publishes the normalized audio and all segments as one authenticated batch; partial publication is not a valid result. Cancellation and process failure must not leave a committed partial batch. Cache hits must revalidate authority, manifests and artifact content.

### Tool admission cache

The admission cache is an optimization, not authority. Each lookup must inspect the configured engine's image config digest before consulting a persisted entry keyed by engine and digest. A changed digest evicts stale admission. Persist successful tool versions and probe time with an atomic owner-only write under the host app root; corrupt or unverifiable data is a cache miss, never an admission.

## Usage Examples

A speech request with a `notAfter` instant in the past returns the expired outcome without invoking a provider. A request exactly at that instant is not expired by the reference comparison. The sweep deletes a verified artifact after its recorded retention expiry once no playback handle holds the custody lock.

## References

- [Phase 6 media plan](../../impl-plans/active/p6-media-http-tts.md), especially its durable authority and Audio Segments progress entries.
- Riela 0.3.13 source: `Sources/RielaCLI/TextToSpeechAddon.swift`, `MediaPipelineAddons.swift`, and `MediaPipelineMediaLogic.swift` (read-only local reference).
- [Reference index](../references/README.md).
