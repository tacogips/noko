# Native desktop interface

The shell composes one borrowed `appmodel.Desktop_Runtime` in
`appmodel.Env.desktop`. `Env.desktop_hub` is assigned by `hub_create`.
Both outlive Sources and the shell. A missing desktop runtime disables
these local actions. The existing Source and hub APIs still apply.

- **Catalog and Instance** observe with `appmodel.desktop_observe` and
  construct a `Desktop_Key` from the stamp, screen generation, verb,
  exact source key and expected revision. Use `hub_post_desktop` for
  up to 32 inline bytes and an optional single owned input of at most
  524288 bytes. `Source.desktop_act` handles the ticket. Take the input
  once with `hub_take_desktop` and always release it with
  `hub_release_desktop`. The hub stamps results with the original key
  and ticket. Consumer screens also check their own current generation.
- **Admission** is a Source decision. Use `Desktop_Runtime.selection`
  with the observed stamp for a short checked local commit. Fresh
  store authority and the exact frozen target, digest, input and grant
  checks remain with their owners. The selected instance has an explicit
  presence bit, birth digests, row revision and selected revision/digests.
  Its next session and up to three ordered active sessions are in
  `Desktop_Choice`. Catalog choice carries both pinned roots, authority,
  ID, sequence and digests. Arguments in `Desktop_Admission` are the
  exact public tail, borrowed during the calls. The producer consumes
  affirmative approval once before calling Process.
- **Process** supplies `Desktop_Runtime.jobs`, `launch` and `stop`.
  A launch that takes custody copies retained arguments and duplicates
  retained descriptors before returning. Catalog config and store
  descriptors are borrowed by the call. UI return states distinguish
  pending, requested, committed, settled and indeterminate. A job
  report alone cannot establish a durable winner or attach an instance
  session. Keep the private incarnation and child protocol at the owner
  boundary. The display stamp's owner identifier cannot authenticate Open.
- **Timeline** receives a tagged `Run_Reference` with either
  `Default_Run.number` or `Instance_Run.binding` and `session`.
  The latter carries the exact pinned key and admitted digests. Reopen
  against authoritative history. Never translate an instance session to
  a numeric default run. Legacy status-menu opens still use the numeric
  key. The view handoff uses the existing Open_Key event.

The 16-entry hub accounting includes queued, running and undelivered
actions, including desktop actions. A present desktop input is wiped
when rejected during handling, abandoned, consumed and released, or
discarded at shutdown.
