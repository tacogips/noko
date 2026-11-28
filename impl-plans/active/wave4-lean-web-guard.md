# Wave 4 Child Plan: Lean 4 Web Public-IP SSRF Guard Specification

**Plan ID**: `wave4-lean-web-guard`
**Status**: In Progress
**Design Reference**: `design-docs/specs/design-plugins-social-web-apple.md` (§4.1, §7.1, §7.2 item 2, §8 `W4-D21-08`), `design-docs/specs/decisions.md` (D17, D20, D21)
**Depends On**: None (Wave 1)
**Write Paths**:
- `formal/NokoSpec/Plugins/SocialWebApple/WebPublicIpGuard.lean`
- `impl-plans/active/wave4-lean-web-guard.md`
**Shared Paths**: None
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

---

## Intent & Repository Context

Implement and prove `formal/NokoSpec/Plugins/SocialWebApple/WebPublicIpGuard.lean` (`namespace NokoSpec.Plugins.SocialWebApple.WebPublicIpGuard`) under Lean 4.36.0 (`-DwarningAsError=true`, zero `sorry`, zero `admit`, zero custom axioms). This module formally verifies `noko-web`'s connector-level default-ON public-IP SSRF guard across all 15 blocked IPv4 CIDR ranges (including the `192.0.0.9`/`192.0.0.10` exception), IPv6 and IPv4-mapped IPv6 (`::ffff:0:0/96`) unwrapping, all-addresses-public DNS validation (`1 <= len <= 128`), per-hop redirect revalidation, unconditional workflow rejection of unguarded browsers and hosted scrapers (`W4-DR-01`), universal destination coverage across every accepted workflow request, and cross-origin header/Referer stripping.

## Explicit Non-Goals & Forbidden Paths

- Do NOT edit `formal/NokoSpec/Plugins/SocialWebApple.lean`, `formal/NokoSpec.lean`, `formal/lakefile.toml`, or any pre-existing `formal/NokoSpec/{Common,Foundation,Protocol,Agents}*` file (Wave 2 `wave4-lean-wiring` owns umbrella/root wiring).
- Do NOT create `formal/NokoSpec/Plugins.lean` (owned by Wave 3).
- Do NOT run `lake build` in this Wave 1 parallel plan; verify read-only into the repository using a `mktemp -d` `LEAN_PATH` build of `NokoSpec.Common.ListLemmas`.
- Do NOT add an `operatorAttested` flag or exception to `BackendKind.hostedScraper` (explicitly removed in `W4-DR-01`: workflow mode rejects `hostedScraper` and `localBrowser false` unconditionally!).
- Do NOT use `sorry`, `admit` (as tactic OR identifier name), custom `axiom`, or `@[implemented_by]`.
- Do NOT edit `src/`, `Cargo.toml`, `mise.toml`, `design-docs/specs/*`, or `p3-*.md` plans.

## Reference Patterns to Imitate

- `formal/NokoSpec/Common/ListLemmas.lean:fold_invariant`, `bounded_length`.
- `formal/NokoSpec/Foundation/Httpx.lean` (pure HTTP redirect/header policy style under Lean 4.36.0 `-DwarningAsError=true`).
- Authoritative specification: `design-docs/specs/design-plugins-social-web-apple.md` §4.1, §7.2(2).

## Exact File-Level Deliverables & Theorem Inventory

### `formal/NokoSpec/Plugins/SocialWebApple/WebPublicIpGuard.lean`
- **Namespace**: `NokoSpec.Plugins.SocialWebApple.WebPublicIpGuard`
- **Imports**: `NokoSpec.Common.ListLemmas`
- **Core Computable Model**:
  1. **IPv4 & IPv6 Public-IP Predicates**:
     - `structure IPv4 where a b c d : UInt8 deriving DecidableEq, Repr`
     - `isPublicIPv4 : IPv4 → Bool` implementing ALL 15 blocked CIDR ranges exactly: `0.0.0.0/8`, `10.0.0.0/8`, `100.64.0.0/10` (`a == 100 && b >= 64 && b <= 127`), `127.0.0.0/8`, `169.254.0.0/16`, `172.16.0.0/12` (`a == 172 && b >= 16 && b <= 31`), `192.0.0.0/24` EXCEPT `192.0.0.9` and `192.0.0.10`, `192.0.2.0/24`, `192.88.99.0/24`, `192.168.0.0/16`, `198.18.0.0/15` (`a == 198 && (b == 18 || b == 19)`), `198.51.100.0/24`, `203.0.113.0/24`, `224.0.0.0/4` (`a >= 224 && a <= 239`), `240.0.0.0/4` (`a >= 240`).
     - `structure IPv6 where h0 h1 h2 h3 h4 h5 h6 h7 : UInt16 deriving DecidableEq, Repr`
     - `isIPv4Mapped : IPv6 → Bool` (`h0..h4 = 0 ∧ h5 = 0xffff`), `extractMappedIPv4 : IPv6 → IPv4` (high/low bytes of `h6`, `h7`), `mkIPv4Mapped : IPv4 → IPv6` (exact inverse on `extractMappedIPv4`).
     - `isPublicIPv6 : IPv6 → Bool`: if `isIPv4Mapped v6` then `isPublicIPv4 (extractMappedIPv4 v6)`, else require `2000::/3` (`h0 &&& 0xe000 == 0x2000`) AND exclude `2001::/23` (`h0 == 0x2001 && h1 < 0x0200`), `2001:db8::/32` (`h0 == 0x2001 && h1 == 0x0db8`), `2002::/16` (`h0 == 0x2002`), `3fff::/20` (`h0 == 0x3fff && h1 < 0x1000`).
     - `inductive IpAddr | v4 (ip : IPv4) | v6 (ip : IPv6)` and `isPublicIp : IpAddr → Bool`.
  2. **All-Addresses-Public DNS Pinning (`checkAllAddrs`)**:
     - `inductive GuardError | emptyAddrs | tooManyAddrs | nonPublic | unguardableBackend | privateNetworkForbidden | redirectRefused | redirectLimitExceeded | httpsDowngrade | userinfoForbidden | crossOriginApiKeyRefused`
     - `checkAllAddrs (addrs : List IpAddr) : Except GuardError IpAddr`: rejects `[]` (`.emptyAddrs`), rejects `addrs.length > 128` (`.tooManyAddrs`), rejects if ANY `a ∈ addrs` has `isPublicIp a = false` (`.nonPublic`), otherwise returns `.ok head`.
  3. **Backends, Execution Contexts, Redirects, Subresources & Header Stripping**:
     - `inductive BackendKind | directHttp | localBrowser (guardedProxy : Bool) | hostedScraper`
     - `inductive ExecContext | workflowPlugin | standaloneCli (allowPrivate : Bool)`
     - `inductive Scheme | http | https`
     - `structure Origin where scheme : Scheme; host : String; port : Nat deriving DecidableEq`
     - `structure RedirectHop where fromOrigin : Origin; toOrigin : Origin; hasUserinfo : Bool; resolvedAddrs : List IpAddr`
     - `structure SubresourceRequest where origin : Origin; hasUserinfo : Bool; resolvedAddrs : List IpAddr`
     - `inductive WebMode | strictPublicWeb | fetchHttp | fetchApiKeyed | rest`
     - `evalHop`, `evalRedirectChain (mode : WebMode) (maxHops : Nat) (hops : List RedirectHop) : Except GuardError Unit`
     - `evalBackendRequest (ctx : ExecContext) (backend : BackendKind) (mode : WebMode) (maxHops : Nat) (initialAddrs : List IpAddr) (hops : List RedirectHop) (subresources : List SubresourceRequest) : Except GuardError IpAddr`
     - `stripCrossOriginHeaders (sameOrigin : Bool) (headers : List (String × String)) : List (String × String)` stripping `"authorization"`, `"proxy-authorization"`, `"cookie"`, `"x-api-key"`, `"referer"` (lowercased/canonicalized) when `sameOrigin = false`.
- **Required Substantive Theorems (exact names)**:
  1. `ipv4_private_loopback_linklocal_cgnat_blocked`: Universal theorems proving `10.b.c.d`, `127.b.c.d`, `169.254.c.d`, `100.(64..127).c.d`, `172.(16..31).c.d`, `192.168.c.d`, `0.b.c.d`, `(224..255).b.c.d` ALL yield `isPublicIPv4 = false` (plus `192.0.0.9`/`192.0.0.10` public vs other `192.0.0.x` blocked).
  2. `ipv4_mapped_ipv6_matches_ipv4`: `∀ v4 : IPv4, isPublicIp (.v6 (mkIPv4Mapped v4)) = isPublicIPv4 v4`.
  3. `ipv6_loopback_ula_linklocal_doc_blocked`: `::1`, `fc00::/7`, `fe80::/10`, `2001:db8::/32`, `2002::/16`, `3fff::/20` ALL yield `isPublicIPv6 = false`.
  4. `checkAllAddrs_sound`: `checkAllAddrs addrs = .ok pinned → pinned ∈ addrs ∧ addrs.length ≤ 128 ∧ isPublicIp pinned = true ∧ ∀ a ∈ addrs, isPublicIp a = true`.
  5. `checkAllAddrs_rejects_any_nonpublic`: If `addrs ≠ []`, `addrs.length ≤ 128`, and `∃ a ∈ addrs, isPublicIp a = false`, then `checkAllAddrs addrs = .error .nonPublic`.
  6. `redirect_chain_revalidates_every_hop`: Whenever `evalRedirectChain mode maxHops hops = .ok ()`, `hops.length ≤ maxHops` and for every `h ∈ hops`: `¬(h.fromOrigin.scheme = .https ∧ h.toOrigin.scheme = .http)`, `h.hasUserinfo = false`, and `∃ pinned, checkAllAddrs h.resolvedAddrs = .ok pinned`.
  7. `workflow_rejects_unguarded_delegated_backend`: In `ExecContext.workflowPlugin`, BOTH `localBrowser false` AND `hostedScraper` unconditionally return `.error .unguardableBackend`.
  8. `workflow_enforces_guard_on_every_destination`: Quantified universally over ALL `backend : BackendKind`, whenever `evalBackendRequest .workflowPlugin backend mode maxHops initAddrs hops subs = .ok pinned`, `backend = .directHttp ∨ backend = .localBrowser true`, `checkAllAddrs initAddrs = .ok pinned`, `evalRedirectChain mode maxHops hops = .ok ()`, AND for every `s ∈ subs`, `s.hasUserinfo = false ∧ ∃ p, checkAllAddrs s.resolvedAddrs = .ok p`.
  9. `cross_origin_strips_sensitive_headers` and `api_keyed_refuses_cross_origin`: `stripCrossOriginHeaders false headers` contains none of the 5 sensitive headers; `evalHop .fetchApiKeyed h` refuses every hop with `h.fromOrigin ≠ h.toOrigin`; `evalRedirectChain .rest maxHops hops` refuses any non-empty `hops`.
- **Executable Sanity Checks (`#guard`)**: Include `#guard` checks for `8.8.8.8` (public), `127.0.0.1`, `169.254.169.254`, `192.0.0.9` (public) vs `192.0.0.1` (blocked), `::ffff:127.0.0.1`, `2606:4700:4700::1111` (public), workflow `hostedScraper` rejection, and `rest` redirect refusal.

## Key Pitfalls & Edge Cases

- For `mkIPv4Mapped` / `extractMappedIPv4` byte packing with `UInt8`/`UInt16`, verify `(v.toUInt16 <<< 8) ||| w.toUInt16` round-trips cleanly (`bv_decide` or arithmetic/shift lemmas on `UInt8`/`UInt16` — `UInt8.toNat` / `omega` works cleanly without slow `decide`).
- In `evalBackendRequest .workflowPlugin`, check `backend` (`directHttp` or `localBrowser true`) FIRST so `workflow_rejects_unguarded_delegated_backend` holds unconditionally regardless of `initAddrs`/`hops`/`subs`!
- Never name any symbol `admit` (use `allow`/`permit`/`check`). Ensure zero warnings under `-DwarningAsError=true`.

## Edit Safety & Drift Protocol

- Read `formal/NokoSpec/Common/ListLemmas.lean` fresh before writing.
- Modify ONLY the two declared `writePaths`; update only this plan's Progress Log after verification passes.

## Tasks

### TASK-001: Implement and Prove `formal/NokoSpec/Plugins/SocialWebApple/WebPublicIpGuard.lean`
**Status**: In Progress
**Parallelizable**: Yes
**Deliverables**: `formal/NokoSpec/Plugins/SocialWebApple/WebPublicIpGuard.lean`

## Completion Criteria

- [x] `formal/NokoSpec/Plugins/SocialWebApple/WebPublicIpGuard.lean` implements all IPv4/IPv6/backend/redirect/header models and proves all 10 named theorems (items 1-9, including both theorems in item 9) plus `#guard` checks.
- [ ] Read-only standalone Lean check under `-DwarningAsError=true` exits 0 with zero warnings.
- [x] Zero `sorry`, zero `admit` (tactic or identifier), zero custom `axiom`, zero `implemented_by`.
- [x] Only declared `writePaths` were created/modified; Progress Log below is updated.

## Verification Commands & Required Evidence

Run in foreground from `/Users/taco/gits/tacogips/noko-wave4` (writes zero files inside the repo):
```bash
tmp=$(mktemp -d) && trap 'rm -rf "$tmp"' EXIT && mkdir -p "$tmp/NokoSpec/Common" && \
  lean -o "$tmp/NokoSpec/Common/ListLemmas.olean" formal/NokoSpec/Common/ListLemmas.lean && \
  LEAN_PATH="$tmp" lean -DwarningAsError=true formal/NokoSpec/Plugins/SocialWebApple/WebPublicIpGuard.lean
! grep -rnE '\b(sorry|admit)\b|^\s*axiom\b|implemented_by' formal/NokoSpec/Plugins/SocialWebApple/WebPublicIpGuard.lean
```
Expected evidence: both commands exit 0 with zero warnings and zero prohibited-construct matches.

## Progress Log

### Session: 2026-11-28 (Step 4 Plan Authoring)
**Tasks Completed**: Child plan specification authored.
**Notes**: Ready for Wave 1 parallel execution.

### Session: 2026-11-28 (Step 6 Partial Implementation)
**Tasks Completed**: Implemented IPv4/IPv6 classification, mapped addresses, DNS checks, backend/redirect/subresource and header models; proved IP exclusion, mapped-address, DNS, backend rejection, API-key and header properties.
**Tasks In Progress**: Prove redirect-chain revalidation and workflow-wide destination coverage; model standalone private-network opt-in. Review all model behavior against the design before marking completion.
**Notes**: The standalone Lean check and prohibited-construct scan are recorded in plan-local evidence. Full Wave 2 wiring remains downstream.

### Session: 2026-11-28 (Step 6 Continuation)
**Tasks Completed**: Proved redirect-chain and workflow destination soundness; modeled standalone direct private-network opt-in; strengthened the IPv4 reserved-range theorem and added opt-in checks.
**Verification**: The read-only warning-as-error Lean check and prohibited-construct scan passed. The exact planned cleanup-trap command was rejected by the command runner before execution; its equivalent without cleanup passed.
**Tasks In Progress**: Run the exact planned verification command in an environment that permits cleanup of its temporary directory. Wave 2 wiring and formal review remain downstream.

### Session: 2026-11-28 (Step 6 Verification Continuation)
**Verification**: The isolated warning-as-error Lean check passed with no output using a temporary directory without cleanup; the prohibited-construct scan passed. Logs are in `tmp/plan-wave-4-plugins-social-web-apple/wave4-lean-web-guard/final-lean-no-cleanup.log` and `final-prohibited.log`.
**Outstanding**: The command runner rejected the exact prescribed cleanup-trap command before execution because it contains `rm -rf`. The exact-command criterion remains unchecked pending an environment that permits it. Wave 2 wiring and formal review remain downstream.

### Session: 2026-11-28 (Step 6 Verification Retry)
**Verification**: The isolated warning-as-error Lean check and prohibited-construct scan again passed; logs are `tmp/plan-wave-4-plugins-social-web-apple/wave4-lean-web-guard/continuation-lean.log` and `continuation-prohibited.log`.
**Outstanding**: The command runner again rejected the exact cleanup-trap command before execution. The exact-command criterion remains unchecked. Wave 2 wiring and formal review remain downstream.
