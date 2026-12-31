# Catalogparity A · Darwin list helper

## Decision

Conditionally accept the following inseparable pair in the private
`service_child_profile_darwin.odin` renderer for `darwin-list-v1` only.
Keep the shipped `--fixed` helper frozen. Its list comes from compiled
data. No directory may supply even one entry.

```scheme
(allow file-read-data file-test-existence (literal "/"))
(deny syscall-unix (syscall-number SYS_getdirentries SYS_getdirentries64 SYS_getattrlistbulk))
```

The reported signal 6 in libignition before main is consistent with
dyld needing a root descriptor as the base for `openat` (Apple's
`dyld-support.sb`, lines 65–75). The existing metadata rule alone cannot
provide that open. Seatbelt applies the exception to the whole image,
including main. The literal covers only the root vnode. Each descendant
still needs its own authorization. The unconditional syscall denial must
prevent enumeration even with an open descriptor. Startup alone cannot
establish that property.

Keep [the Darwin launch contract](catalogparity.md#darwin-launch-boundary)
in full. Retain deny-default, sole literal copy exec, unchanged copy and
runtime file reads/maps, and metadata-only traversal elsewhere. No import,
subtree, other directory data, user file, policy, credential, Mach lookup,
fork, spawn, other exec, write or network grant. Preserve profile escaping,
32 KiB bound and termination, both parent bindings, independent digest,
locked recheck, pinned copy and cwd, empty environment, EOF stdin, descriptor
isolation, all budgets, supervision, reap, cleanup and receipt checks.

## Support and refusal

Limit eligibility to explicitly reviewed native macOS build and architecture
pairs (arm64 and x86_64 qualify separately). Require confirmation that the
three denies are enforced and cover every enumeration interface available
to that ABI. Leave any gap or unknown build unsupported. No build is
qualified by this note. Use trusted host identity at inspection and final
admission. Unknown support or missing backend means unavailable, with no
helper start. Keep existing denial and stale-selection precedence.
Rendering, installation or exec failure yields no receipt. Preserve
uncertainty after possible entry. Never drop a deny, retry with a different
profile or launch directly.

## Required offline validation

1. Extend the literal renderer checks to compare the complete rule set,
   including exactly one pair and unchanged ancestor rules. Retain all
   existing CLI and host cases in `tests/catalogparity/service_child.py`,
   including shipped success, entry capture, bad profile and cleanup.
2. Add a separate digest-pinned native fixture in private synthetic HOME.
   Through the real invoke path require entry, successful read-only open
   of literal root and explicit permission denial (EPERM or EACCES) on
   enumeration for each named interface and ordinary directory iteration.
   Use fresh descriptors, check closes, and require clean exit and exact
   sorted status items. Open failure, EOF, unsupported calls, signals,
   timeout or missing output cannot count as denial.
3. On the same host run the identical fixture bytes with the same arguments,
   empty environment and EOF outside Seatbelt in the test harness only.
   Require each corresponding operation to return at least one entry.
   Discard names immediately and emit only fixed status labels. Keep the
   sibling denial and independently check that another synthetic directory
   cannot be opened for data under confinement and opens in the control.
   Require zero entries into the helper for unsupported hosts and rejected
   profiles. Leave acceptance open if any control is unavailable.
