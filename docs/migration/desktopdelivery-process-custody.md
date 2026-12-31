# Darwin delivery child custody

## Failure and scope

The incoming `inspect-exit.py` drains both pipes and observes the exact
leader with `WEXITED | WNOWAIT`. In `childexit1.log`, exits 0, 7 and 19
each give EPERM for both group signal zero and SIGKILL before reap, then
ESRCH for signal zero after reap. In `version-unit.log` the byte predicate
succeeds but `build_gates_roles_on_captured_compiler_version` gets primary
None and cleanup Recovery_Required before any role starts. The unconditional
EPERM failure in [kill_group](../../odin/desktopdelivery/local/child_darwin.odin)
explains both the missing role marker and the retained workspace.

Change only private teardown in that file, with Darwin regressions beside it.
Follow [the Apple installer's capture and reap_group](../../odin/connectors/applehelper/install.py).
Keep the synchronous owner, spawn attributes, exclusive wait responsibility,
working directory, descriptor mappings, environment and public result intact.
No new supervisor, dependencies, authority or delivery transaction states.

## Release condition

For every spawned child, clean teardown requires uninterrupted custody through
the last destructive signal, exact terminal reap, subsequent proof of group
absence and successful stream cleanup. EOF says nothing about descendants.
A successful group kill may have reached only some members. EPERM alone
cannot distinguish a zombie from a live member we cannot signal.

1. Keep the private group established at spawn with PGID equal to the
   positive leader PID. Never issue a group operation for PID <= 1.
   In `drain_child` retain an initially false, per-call exit observation
   across iterations. Set it only on successful WEXITED, WNOWAIT, WNOHANG
   waitid for this PID with matching si_pid. No event or EINTR supplies no
   evidence. A hard wait error invalidates custody even after a prior match.
   Keep the normal break conditional on exit and both EOFs. Continue reading
   after early exit and waiting after early EOF.
2. On every owned path, including normal completion and errors after spawn,
   attempt SIGKILL on the original group before consuming the leader.
   Capture errno immediately on failure. Success and ESRCH may proceed.
   Only EPERM with that exact exit observation may also proceed provisionally.
   All other failures latch cleanup Recovery_Required, even if the group
   later disappears. On abort retain the direct PID SIGKILL fallback for
   a possibly running owned leader, including after group denial. Skip it
   for an already observed terminal leader. Never send either signal after
   lost custody. Preserve recovery on that path and attempt the existing
   exact child wait without inferring ownership from a numeric lookup.
3. Keep one consuming waitpid for that PID, retry EINTR and require the
   matching terminal result. Keep code initialized to -1, setting it only
   from WEXITSTATUS on WIFEXITED. A signal death stays distinguishable
   from exit zero. Failed or ambiguous reap means recovery. Never use a
   later probe to repair lost custody or a failed wait. Finish descriptor
   cleanup on every path.
4. After exact reap, only a **signal-zero** group probe is permitted.
   Use `kill(-pid, 0)` immediately and require ESRCH, including after
   successful SIGKILL or pre-reap ESRCH. Retry presence or EPERM at most
   every 20 ms, handling EINTR within the same monotonic five-second
   cleanup budget as the Apple group check. Cap sleeps by remaining time.
   Other errors or expiry mean cleanup Recovery_Required. A reused group
   can conservatively delay or prevent release. Never target it for
   termination, retry a destructive signal or persist the number for later.
   This proves absence of the original group, with no claim about tools
   deliberately escaping it.

The extra deadline bounds the observation loop only. Keep the 15 s probe
and 180 s build deadlines, cancellation checks, 20 ms polling, independent
128 KiB stream caps, short reads, EINTR/EAGAIN handling and bounded discard
on abort. Preserve the existing exact reaping obligation even on abort.
Do not abandon a child on a timer. If both signals are denied to a running
leader, a synchronous wait can still depend on its exit. No local timeout
can safely turn that into release.

Keep primary and cleanup errors independent. Preserve first errors, including
post-spawn setup and close failures. Never erase a failure on eventual ESRCH.
Close both ends exactly once per owner, including on failed spawn, and release
capture storage only after the synchronous call. Use local scalars and the
existing buffers. No deferred result edits or new allocations are needed.

## Caller obligations

* Keep [compiler_invocations](../../odin/desktopdelivery/local/build_darwin.odin)
  checking both errors before accepting version bytes or advancing roles.
  Preserve exact version grammar, zero status and empty stderr, otherwise
  Unsupported. Check App, CLI and Storage separately. Nonzero build status
  remains IO after clean teardown. Keep partial output ownership accounting,
  image validation, sync, full readback, input revalidation and receipt checks.
  The existing per-role seal attempt before error dispatch cannot authorize
  publication. No later role or pin on failure.
* Keep [product_probes and storage_probe](../../odin/desktopdelivery/local/probe_darwin.odin)
  comparing complete stdout and stderr and exact codes for CLI version (0),
  app help (0), invalid app argument (2) and descriptor-based storage list
  (0, both streams empty). Preserve Image on mismatch and both tree checks
  around probes. Never start the desktop.
* Unproved absence blocks clean release even with correct bytes and exit zero.
  Keep the existing build and stage cleanup guards and `operation_outcome`.
  Close local handles, retain the private scratch and pending generation for
  recovery, report the transaction and Recovery_Required, and issue no pin,
  receipt, metadata seal or publication. No new lock or lease semantics.

## Required evidence before acceptance

1. Run real Darwin children through `run_child` with exits 0, 7 and 19,
   signal death, both EOF orders and trailing bytes after leader exit.
   Check exact codes, both byte slices and error channels. Keep the existing
   compiler test unchanged, including role exit 19, bad version, stderr,
   failed probe, marker, empty workspace and Unchanged assertions.
2. Use a pipe handshake to prove a live same-group descendant closed both
   capture writers before the leader exits. Have it block independently
   until killed. Exercise zero and failed leaders. Require group disappearance
   at return and independent evidence of descendant termination. Also keep
   a writer open through timeout and cancellation, including a waitable
   leader. Check primary errors, exact reap, bounded drain and cleanup.
   Test each stream at cap and cap plus one, pre-cancel, read and close
   faults, and repeated runs with stable descriptor counts and no zombies.
   Give fixtures independent bounded teardown on assertion failure.
3. Exercise the production decision with scripted syscall outcomes and
   monotonic time through a private test seam where needed. Assert call order
   and signal arguments. Cover observed EPERM then exact reap and ESRCH,
   unobserved EPERM even with later ESRCH, lost wait, mismatched PID,
   interrupted waits, failed reap and unexpected errors. For each permitted
   group-kill result check transient presence then ESRCH, persistent success,
   persistent EPERM and repeated EINTR through deadline. Simulate ID reuse.
   Require zero destructive calls after loss or reap. Verify unresolved
   cases reach build and stage recovery with retained evidence and no
   publication. Never manufacture a real permission failure against a
   foreign process.
4. Coordinator owns Darwin local tests with fatal bad memory, vet at
   `-o:none`, safety, package and importer checks. Include the delivery
   command, build_stage, install and deskproof approval, custody and install
   consumers and private witnesses. Rebuild and independently pin changed
   consumers. Repeat offline exporter and native delivery acceptance on the
   reviewed candidate with fresh observations, both versions, all three
   roles, inspection, relocation, probes and existing negative controls.
   Preserve command, install, rollback and recovery gates.
5. This refines syscall evidence for existing finality. No codec, arithmetic,
   grant, journal or modeled job transition changes. The [deskproof](deskproof.md)
   handoff wait concerns the job owner. It does not establish Darwin tool
   group absence. Keep all Lean obligations, Quint invariants, bounds,
   refutations, mutation controls, current-consumer replays and final
   integration gates. Native regressions must establish the syscall ordering
   and refusal above. Record each final exit status and complete log path.

Design only. Implementation and all verification remain pending.
