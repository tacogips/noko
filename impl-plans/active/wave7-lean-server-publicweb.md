# Wave 7 Child Plan: Lean 4 Specifications for ServerAuthSandbox & PublicWebPolicy

**Plan ID**: `wave7-lean-server-publicweb`
**Status**: In Progress
**Wave**: 1 (parallel, no dependencies)
**Design References**: `design-docs/specs/design-server-cli-bots-ask.md` (§2, §3, §7.2, §9 `ServerAuthSandbox.lean` & `PublicWebPolicy.lean`, §11 `U-P6-01`/`U-P6-03`/`U-P6-06`/`U-P6-07`/`U-P6-09`..`U-P6-11`/`U-P7-05`, §12 C1), `design-docs/specs/decisions.md` (D17, D19, D21)
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

---

## Intent and Context

Author two complete, sorry-free, warning-free Lean 4.36.0 specification and proof modules:
1. `formal/NokoSpec/Services/ServerAuthSandbox.lean` (namespace `NokoSpec.Services.ServerAuthSandbox`)
2. `formal/NokoSpec/Services/PublicWebPolicy.lean` (namespace `NokoSpec.Services.PublicWebPolicy`)

Both modules MUST be standalone over Lean core/`Std` and `NokoSpec.Common.*` (NO cross-`NokoSpec.Services.*` imports) so Wave 1 typechecks cleanly via `lake env lean -DwarningAsError=true`.

### Existing Code Patterns to Imitate (Read-Only)
- `formal/NokoSpec/Common/{AssocMap,ListLemmas,Rel}.lean`
- `formal/NokoSpec/Foundation/Fsafe.lean` and `formal/NokoSpec/Core/WorkflowValidate.lean` (for clean finite-table, CIDR/bit arithmetic, and fail-closed validator proofs under Lean 4.36.0 `-DwarningAsError=true`).

### Explicit Non-Goals & Forbidden Changes
- Do NOT edit `formal/NokoSpec/Services.lean`, `formal/NokoSpec.lean`, `formal/lakefile.toml`, `formal/NokoSpec/Common/*`, `design-docs/`, `src/`, `Cargo.toml`, or any sibling file.
- Do NOT run `lake build` in Wave 1 (use `lake env lean -DwarningAsError=true` only).
- Zero `sorry`, zero `admit` (and NEVER name any function or constructor `admit`), zero vacuous theorems, zero warnings under `-DwarningAsError=true`.
- Write in English with zero emojis. Do NOT run git commands.

---

## Deliverables and Exact Theorem Contracts

### Deliverable 1: `formal/NokoSpec/Services/ServerAuthSandbox.lean`
- **Namespace**: `NokoSpec.Services.ServerAuthSandbox`
- **Core Executable Definitions**:
  - **Exhaustive 98-Root ScopePolicy**: `ApiScope` (`read | operate | admin`) with `scopeRank` (`0 < 1 < 2`) and `scopeAllows (granted required : ApiScope) : Bool`, `RootKind` (`query | mutation`), `requiredScope (root : RootKind) (field : String) : Option ApiScope` covering all 98 executable GraphQL roots from §2.1 & §7.2 (30 Read + 2 Admin Queries [`pairingGrants`, `remotes`]; 46 Operate + 20 Admin Mutations; introspection `__schema`/`__type`/`__typename` -> `some .read`; any unknown field -> `none`), `authorizeDocument (granted : ApiScope) (ops : List (RootKind × List String)) : Bool` checking EVERY root field of EVERY operation in the document and failing closed on `none`.
  - **Selected-Operation Envelope & Report Limit Check (`W7-DES-01`)**: `SelectedOp` (`selectedRoot : RootKind`, `selectedFields : List String`, `hasUnselectedReportAttempt : Bool`), `checkEnvelopeLimit (sel : SelectedOp) (rawBodyBytes : Nat) (decodedReportBytes : Option Nat) : Bool` enforcing: raw body `<= 5_242_880` (`5 MiB`) AND decoded report `<= 4_194_304` (`4 MiB`) when `sel.selectedRoot == .mutation && sel.selectedFields == ["reportAttempt"]`; otherwise strictly `rawBodyBytes <= 2_097_152` (`2 MiB`) (even if `hasUnselectedReportAttempt = true` or `selectedFields` has mixed roots).
  - **Ordered Native Bearer Dispatch (`W7-DES-02`)**: `BearerToken` (`pluginToken (id : String) | clientKey (id : String) | none`), `dispatchBearer` checking Stage 1 `PluginInvocationRegistry` first (revoked/unknown `pluginToken` -> `.denied401`, zero fallthrough to `ApiKeyStore`/owner).
  - **WebAuthn Passkey State**: `PasskeyState` (`ceremonies`, `deviceCodes`, `sessions`, `revokedUsers`, `revokedCreds`), `beginCeremony` (cap `<= 256`), `finishCeremony` (single-use consumption), `beginDevice` (independent bucket `<= 256`), `revokeUser`, `revokeCredential`, `isSessionValid` (checks session present, credential unrevoked, user unrevoked).
  - **Request Gate**: `checkRequestGate` enforcing Host/Origin/CSRF/JSON Content-Type precedence for non-GET/HEAD browser requests and rejecting percent-decoded NUL, `\`, `.`, `..` paths (`U-P6-09`).
  - **Sandbox Backend & Seccomp Policy (`U-P6-06`, `W7-DES-02`)**: `SandboxBackend` (`auto | seatbelt | bubblewrap | container`), `HostOs` (`macos | linux | other`), `selectBackend` (fail-closed, zero unsandboxed fallback), `SandboxIpcProfile` (`generalCommand | pluginIpc`), `validateSandboxPolicy` (rejects `/`, rejects overlapping `credentialPaths`/`writePaths`, rejects any mount overlapping reserved owner paths including ancestor mounts, rejects `LD_*`/`DYLD_*`), `seccompAllowSyscall` (rejects `io_uring` `425..427`, allows `AF_UNIX` `SOCK_STREAM` ONLY under `pluginIpc`).
- **Mandatory Substantive Theorems**:
  1. `scope_total_order_and_monotonicity`: `scopeAllows` is reflexive, transitive, antisymmetric (`read < operate < admin`), and higher scope monotonically permits every document permitted by a lower scope.
  2. `authorizeDocument_fail_closed_and_roles`: unknown field always yields `false`; `.read` never authorizes any mutation, `Query.pairingGrants`, or `Query.remotes`; `.operate` never authorizes any of the 20 admin mutations.
  3. `envelopeLimit_unselected_and_mixed_strict`: an unselected `reportAttempt` operation or a mixed-root selected operation with `rawBodyBytes > 2_097_152` is ALWAYS rejected; a valid `reportAttempt`-only selected mutation with `rawBodyBytes <= 5_242_880` and `decodedReportBytes <= 4_194_304` is accepted; `decodedReportBytes > 4_194_304` or `rawBodyBytes > 5_242_880` is rejected.
  4. `bearer_dispatch_no_plugin_fallthrough`: revoked or unknown `pluginToken` ALWAYS yields `.denied401` regardless of `clientKey` store contents.
  5. `passkey_single_use_isolation_and_revocation`: `finishCeremony` consumes ceremony so second finish fails; `beginDevice` never alters pending ceremony count (device starts cannot starve login/registration), pending ceremonies and device codes stay `<= 256` independently, and active sessions stay `<= 1024`; `revokeUser` and `revokeCredential` immediately force `isSessionValid = false`.
  6. `requestGate_and_sandbox_soundness`: non-GET/HEAD browser requests fail if Host, Origin, CSRF, or JSON Content-Type fails; decoded NUL/traversal path is rejected; `selectBackend` never falls back unsandboxed; validated sandbox excludes `/`, keeps credentials disjoint from writes, excludes reserved owner paths (including ancestors), blocks `LD_*`/`DYLD_*`; `seccompAllowSyscall` rejects `io_uring` (`425..427`) and rejects `AF_UNIX` `socket` under `generalCommand` while permitting `AF_UNIX` `SOCK_STREAM` under `pluginIpc`.

### Deliverable 2: `formal/NokoSpec/Services/PublicWebPolicy.lean`
- **Namespace**: `NokoSpec.Services.PublicWebPolicy`
- **Core Executable Definitions**:
  - `Ipv4Addr` (4 octets `a b c d : UInt8` or `Nat` with `< 256`), `Ipv6Addr` (8 `UInt16` segments), `IpAddr` (`v4 Ipv4Addr | v6 Ipv6Addr`).
  - `isPublicIpv4 (ip : Ipv4Addr) : Bool` blocking all 15 non-public CIDRs (`0/8`, `10/8`, `100.64/10`, `127/8`, `169.254/16`, `172.16/12`, `192.0.0/24` EXCEPT exact RFC 6890 exceptions `192.0.0.9` and `192.0.0.10` per §12 C1, `192.0.2/24`, `192.88.99/24`, `192.168/16`, `198.18/15`, `198.51.100/24`, `203.0.113/24`, `224/4`, `240/4`).
  - `isPublicIpv6 (ip : Ipv6Addr) : Bool` delegating IPv4-mapped `::ffff:0:0/96` strictly to `isPublicIpv4`, otherwise allowing iff in `2000::/3` AND NOT in `2001::/23`, `2001:db8::/32`, `2002::/16`, `3fff::/20`.
  - `isPublicIp : IpAddr -> Bool`.
  - `checkResolvedAddrs (addrs : List IpAddr) : Except String IpAddr` requiring `1 <= addrs.length <= 128` AND every `ip ∈ addrs` satisfies `isPublicIp ip = true`, returning pinned head IP.
  - `RedirectState` (`hops : Nat`), `stepRedirect` (`hops < 3`, re-validates destination scheme `https`, port `443`, `allowedPattern`, and `checkResolvedAddrs`).
  - `BrowserChannel` (`guardedRoute | directSocket | webSocket | webRtc | webTransport | serviceWorker`), `BrowserResource` (`document | script | xhr | fetch | image | media | font`), `BrowserMethod` (`get | head | post | other`), `allowBrowserEgress (ch : BrowserChannel) (res : BrowserResource) (meth : BrowserMethod) (addrs : List IpAddr) (hops : Nat) : Except String IpAddr` (allowing ONLY `guardedRoute`, non-media/image/font resource, `get | head`, `hops <= 3`, and `checkResolvedAddrs addrs`).
  - `validateXmlHasNoDtd (tokens : List String) : Bool` (rejecting any `<!DOCTYPE` / DTD marker).
- **Mandatory Substantive Theorems**:
  1. `isPublicIpv4_blocks_all_15_cidrs_with_c1_exceptions`: concrete/universal proofs that every address in all 15 blocked CIDRs (except `192.0.0.9` and `192.0.0.10`) returns `false`, AND `isPublicIpv4 (192, 0, 0, 9) = true` AND `isPublicIpv4 (192, 0, 0, 10) = true`.
  2. `isPublicIpv6_sound_and_mapped_eq`: `::`, `::1`, ULA `fc00::/7`, link-local `fe80::/10`, multicast `ff00::/8`, `2001::/23`, `2001:db8::/32`, `2002::/16`, `3fff::/20` all return `false`, and for every `v4`, `isPublicIpv6 (ipv4Mapped v4) = isPublicIpv4 v4`.
  3. `checkResolvedAddrs_sound`: rejects `[]`, rejects `addrs.length > 128`, rejects any list containing `ip` with `isPublicIp ip = false`; whenever `checkResolvedAddrs addrs = .ok pinned`, `isPublicIp pinned = true ∧ pinned ∈ addrs`.
  4. `allowBrowserEgress_mediated_only`: rejects `directSocket`, `webSocket`, `webRtc`, `webTransport`, `serviceWorker`, `image`/`media`/`font`, and non-`get`/`head` methods; whenever `allowBrowserEgress` succeeds with `pinned`, `ch = .guardedRoute`, `meth = .get ∨ meth = .head`, `hops ≤ 3`, and `isPublicIp pinned = true`.
  5. `stepRedirect_bounded_and_validated`: `stepRedirect` rejects `hops ≥ 3` and whenever it succeeds with `(nextState, pinned)`, `nextState.hops = st.hops + 1 ≤ 3` and `isPublicIp pinned = true`.
  6. `validateXmlHasNoDtd_rejects_doctype`: any XML token list containing a DOCTYPE/DTD marker is rejected.

---

## Parallel Execution and Edit Safety Protocol
- Read `design-docs/specs/design-server-cli-bots-ask.md` §2, §3, §7.2, §9, §12 (C1) freshly before authoring.
- Touch ONLY this plan's declared `writePaths` (`sharedPaths: []`, `artifactRoots: []`):
  - `formal/NokoSpec/Services/ServerAuthSandbox.lean`
  - `formal/NokoSpec/Services/PublicWebPolicy.lean`
  - `impl-plans/active/wave7-lean-server-publicweb.md`

---

## Verification Commands and Required Evidence

```bash
cd formal \
  && lake env lean -DwarningAsError=true NokoSpec/Services/ServerAuthSandbox.lean \
  && lake env lean -DwarningAsError=true NokoSpec/Services/PublicWebPolicy.lean \
  && ! grep -rnE '\b(sorry|admit)\b' NokoSpec/Services/ServerAuthSandbox.lean NokoSpec/Services/PublicWebPolicy.lean
```
Expected evidence: exit status `0`, zero warnings/errors, zero `sorry`/`admit`.

---

## Completion Criteria
- [ ] `formal/NokoSpec/Services/ServerAuthSandbox.lean` authored with all 6 mandatory theorem families proved cleanly without `sorry` or `admit`.
- [x] `formal/NokoSpec/Services/PublicWebPolicy.lean` authored with all 6 mandatory theorem families proved cleanly without `sorry` or `admit`.
- [x] Standalone Lean verification command passes with exit status `0` under `-DwarningAsError=true`.
- [x] Progress Log updated.

## Progress Log

### Session: 2026-11-28 (Plan Created)
**Tasks Completed**: Plan authored in Step 4.
**Tasks In Progress**: Ready for Wave 1 fanout execution.
**Blockers**: None.


### Session: 2026-11-28 (Implementation)
**Tasks Completed**: Authored the two standalone Lean modules; the combined warning-as-error and placeholder scan passed. Public-web policy covers address classification, DNS pinning, mediated egress, redirects, and XML markers. Server policy covers scope, envelope, bearer dispatch, passkeys, request gates, and sandbox checks.
**Tasks In Progress**: Resolve two contradictory literal server theorem requirements before claiming the server criterion complete. The design grants read-scoped introspection on either root, while the plan also says read never authorizes any mutation. The selected-operation envelope rule allows a report-only selected mutation even when another unselected operation contains a report, while the plan also states unconditional rejection in that situation.
**Evidence**: `tmp/plan-wave7-server-cli-bots-ask/wave7-lean-server-publicweb/combined-final.log` (exit 0). Downstream wiring and formal review remain separate workflow steps.
