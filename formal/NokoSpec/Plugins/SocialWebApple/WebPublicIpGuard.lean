import NokoSpec.Common.ListLemmas

namespace NokoSpec.Plugins.SocialWebApple.WebPublicIpGuard

structure IPv4 where
  a : UInt8
  b : UInt8
  c : UInt8
  d : UInt8
  deriving DecidableEq, BEq, Repr

def isPublicIPv4 (ip : IPv4) : Bool :=
  let ⟨a, b, c, d⟩ := ip
  !(a == 0 || a == 10 || (a == 100 && b >= 64 && b <= 127) || a == 127 ||
    (a == 169 && b == 254) || (a == 172 && b >= 16 && b <= 31) ||
    (a == 192 && b == 0 && c == 0 && !(d == 9) && !(d == 10)) ||
    (a == 192 && b == 0 && c == 2) || (a == 192 && b == 88 && c == 99) ||
    (a == 192 && b == 168) || (a == 198 && (b == 18 || b == 19)) ||
    (a == 198 && b == 51 && c == 100) || (a == 203 && b == 0 && c == 113) ||
    a >= 224)

structure IPv6 where
  h0 : UInt16
  h1 : UInt16
  h2 : UInt16
  h3 : UInt16
  h4 : UInt16
  h5 : UInt16
  h6 : UInt16
  h7 : UInt16
  deriving DecidableEq, BEq, Repr

def isIPv4Mapped (v : IPv6) : Bool :=
  v.h0 == 0 && v.h1 == 0 && v.h2 == 0 && v.h3 == 0 && v.h4 == 0 && v.h5 == 0xffff

def extractMappedIPv4 (v : IPv6) : IPv4 :=
  ⟨(v.h6 >>> 8).toUInt8, v.h6.toUInt8, (v.h7 >>> 8).toUInt8, v.h7.toUInt8⟩

def mkIPv4Mapped (v : IPv4) : IPv6 :=
  ⟨0, 0, 0, 0, 0, 0xffff, (v.a.toUInt16 <<< 8) ||| v.b.toUInt16,
    (v.c.toUInt16 <<< 8) ||| v.d.toUInt16⟩

def isPublicIPv6 (v : IPv6) : Bool :=
  if isIPv4Mapped v then isPublicIPv4 (extractMappedIPv4 v)
  else (v.h0 &&& 0xe000) == 0x2000 &&
    !(v.h0 == 0x2001 && v.h1 < 0x0200) &&
    !(v.h0 == 0x2001 && v.h1 == 0x0db8) &&
    !(v.h0 == 0x2002) && !(v.h0 == 0x3fff && v.h1 < 0x1000)

inductive IpAddr where
  | v4 (ip : IPv4)
  | v6 (ip : IPv6)
  deriving DecidableEq, BEq, Repr

def isPublicIp : IpAddr → Bool
  | .v4 ip => isPublicIPv4 ip
  | .v6 ip => isPublicIPv6 ip

inductive GuardError where
  | emptyAddrs | tooManyAddrs | nonPublic | unguardableBackend | privateNetworkForbidden
  | redirectRefused | redirectLimitExceeded | httpsDowngrade | userinfoForbidden
  | crossOriginApiKeyRefused
  deriving DecidableEq, BEq, Repr

def checkAllAddrs (addrs : List IpAddr) : Except GuardError IpAddr :=
  match addrs with
  | [] => .error .emptyAddrs
  | head :: tail =>
    if (head :: tail).length > 128 then .error .tooManyAddrs
    else if (head :: tail).all isPublicIp then .ok head else .error .nonPublic

inductive BackendKind where
  | directHttp | localBrowser (guardedProxy : Bool) | hostedScraper
  deriving DecidableEq, BEq, Repr
inductive ExecContext where
  | workflowPlugin | standaloneCli (allowPrivate : Bool)
  deriving DecidableEq, BEq, Repr
inductive Scheme where
  | http | https
  deriving DecidableEq, BEq, Repr
structure Origin where
  scheme : Scheme
  host : String
  port : Nat
  deriving DecidableEq, BEq, Repr
structure RedirectHop where
  fromOrigin : Origin
  toOrigin : Origin
  hasUserinfo : Bool
  resolvedAddrs : List IpAddr
  deriving DecidableEq, BEq, Repr
structure SubresourceRequest where
  origin : Origin
  hasUserinfo : Bool
  resolvedAddrs : List IpAddr
  deriving DecidableEq, BEq, Repr
inductive WebMode where
  | strictPublicWeb | fetchHttp | fetchApiKeyed | rest
  deriving DecidableEq, BEq, Repr

def evalHop (mode : WebMode) (h : RedirectHop) : Except GuardError Unit := do
  if mode = .rest then throw .redirectRefused
  if mode = .fetchApiKeyed ∧ h.fromOrigin ≠ h.toOrigin then throw .crossOriginApiKeyRefused
  if h.fromOrigin.scheme = .https ∧ h.toOrigin.scheme = .http then throw .httpsDowngrade
  if h.hasUserinfo then throw .userinfoForbidden
  let _ ← checkAllAddrs h.resolvedAddrs
  pure ()

def evalRedirectChain (mode : WebMode) (maxHops : Nat) (hops : List RedirectHop) : Except GuardError Unit := do
  if mode = .rest ∧ hops ≠ [] then throw .redirectRefused
  if hops.length > maxHops then throw .redirectLimitExceeded
  let _ ← List.foldlM (fun (_ : Unit) h => evalHop mode h) () hops
  pure ()

def evalSubresource (s : SubresourceRequest) : Except GuardError Unit := do
  if s.hasUserinfo then throw .userinfoForbidden
  let _ ← checkAllAddrs s.resolvedAddrs
  pure ()

/-- The explicit standalone opt-in still bounds DNS results and rejects empty resolution. -/
def checkPrivateAddrs (addrs : List IpAddr) : Except GuardError IpAddr :=
  match addrs with
  | [] => .error .emptyAddrs
  | head :: tail =>
    if (head :: tail).length > 128 then .error .tooManyAddrs else .ok head

def evalPrivateHop (mode : WebMode) (h : RedirectHop) : Except GuardError Unit := do
  if mode = .rest then throw .redirectRefused
  if mode = .fetchApiKeyed ∧ h.fromOrigin ≠ h.toOrigin then throw .crossOriginApiKeyRefused
  if h.fromOrigin.scheme = .https ∧ h.toOrigin.scheme = .http then throw .httpsDowngrade
  if h.hasUserinfo then throw .userinfoForbidden
  let _ ← checkPrivateAddrs h.resolvedAddrs
  pure ()

def evalPrivateChain (mode : WebMode) (maxHops : Nat) (hops : List RedirectHop) : Except GuardError Unit := do
  if mode = .rest ∧ hops ≠ [] then throw .redirectRefused
  if hops.length > maxHops then throw .redirectLimitExceeded
  for h in hops do
    evalPrivateHop mode h

def evalPrivateSubresource (s : SubresourceRequest) : Except GuardError Unit := do
  if s.hasUserinfo then throw .userinfoForbidden
  let _ ← checkPrivateAddrs s.resolvedAddrs
  pure ()

def evalBackendRequest (ctx : ExecContext) (backend : BackendKind) (mode : WebMode)
    (maxHops : Nat) (initialAddrs : List IpAddr) (hops : List RedirectHop)
    (subresources : List SubresourceRequest) : Except GuardError IpAddr := do
  if ctx = .workflowPlugin ∧ (backend = .localBrowser false ∨ backend = .hostedScraper) then
    throw .unguardableBackend
  if ctx = .standaloneCli true ∧ backend = .directHttp then
    let pinned ← checkPrivateAddrs initialAddrs
    evalPrivateChain mode maxHops hops
    for s in subresources do
      evalPrivateSubresource s
    pure pinned
  else
    let pinned ← checkAllAddrs initialAddrs
    evalRedirectChain mode maxHops hops
    for s in subresources do
      evalSubresource s
    pure pinned

def sensitiveHeader (name : String) : Bool :=
  let n := name.toLower
  n == "authorization" || n == "proxy-authorization" || n == "cookie" ||
    n == "x-api-key" || n == "referer"

def stripCrossOriginHeaders (sameOrigin : Bool) (headers : List (String × String)) : List (String × String) :=
  if sameOrigin then headers else headers.filter (fun h => !sensitiveHeader h.1)

theorem allHops_ok (mode : WebMode) (hops : List RedirectHop)
    (ok : List.foldlM (fun (_ : Unit) h => evalHop mode h) () hops = .ok ()) :
    ∀ h ∈ hops, evalHop mode h = .ok () := by
  induction hops with
  | nil => simp
  | cons head tail ih =>
    simp only [List.foldlM_cons] at ok
    cases he : evalHop mode head with
    | error e => simp [he, Bind.bind, Except.bind] at ok
    | ok u =>
      cases u
      simp only [he, Bind.bind, Except.bind] at ok
      intro h hh
      simp only [List.mem_cons] at hh
      rcases hh with rfl | hh
      · exact he
      · exact ih ok h hh

theorem evalHop_sound (mode : WebMode) (h : RedirectHop)
    (ok : evalHop mode h = .ok ()) :
    ¬(h.fromOrigin.scheme = .https ∧ h.toOrigin.scheme = .http) ∧
    h.hasUserinfo = false ∧ ∃ p, checkAllAddrs h.resolvedAddrs = .ok p := by
  simp only [evalHop, throw, throwThe, MonadExceptOf.throw, Bind.bind, Except.bind] at ok
  split at ok <;> simp_all
  split at ok <;> simp_all
  split at ok <;> simp_all
  split at ok <;> simp_all
  cases hc : checkAllAddrs h.resolvedAddrs <;> simp_all

theorem redirect_chain_revalidates_every_hop (mode : WebMode) (maxHops : Nat)
    (hops : List RedirectHop) (ok : evalRedirectChain mode maxHops hops = .ok ()) :
    hops.length ≤ maxHops ∧ ∀ h ∈ hops,
      ¬(h.fromOrigin.scheme = .https ∧ h.toOrigin.scheme = .http) ∧
      h.hasUserinfo = false ∧ ∃ p, checkAllAddrs h.resolvedAddrs = .ok p := by
  simp only [evalRedirectChain, throw, throwThe, MonadExceptOf.throw, Bind.bind, Except.bind] at ok
  split at ok
  next => simp at ok
  next =>
    split at ok
    next => simp at ok
    next hlen =>
      constructor
      · exact Nat.le_of_not_gt hlen
      · cases hf : List.foldlM (fun (_ : Unit) h => evalHop mode h) () hops with
        | error e => simp [hf] at ok
        | ok u =>
          cases u
          intro h hh
          exact evalHop_sound mode h (allHops_ok mode hops hf h hh)

theorem subresource_sound (s : SubresourceRequest) (ok : evalSubresource s = .ok ()) :
    s.hasUserinfo = false ∧ ∃ p, checkAllAddrs s.resolvedAddrs = .ok p := by
  simp only [evalSubresource, throw, throwThe, MonadExceptOf.throw, Bind.bind, Except.bind] at ok
  split at ok <;> simp_all
  cases hc : checkAllAddrs s.resolvedAddrs <;> simp_all

theorem mapped_hi (x y : UInt8) : ((x.toUInt16 <<< 8 ||| y.toUInt16) >>> 8).toUInt8 = x := by
  apply UInt8.toNat_inj.mp
  simp only [UInt16.toNat_toUInt8, UInt16.toNat_shiftRight, UInt16.toNat_or,
    UInt16.toNat_shiftLeft, UInt8.toNat_toUInt16]
  have hx := UInt8.toNat_lt x
  have hy := UInt8.toNat_lt y
  simp only [UInt16.toNat_ofNat, Nat.reduceMod, Nat.reducePow]
  have hm : (x.toNat <<< 8) % 65536 = x.toNat <<< 8 := by
    rw [Nat.mod_eq_of_lt]
    simp only [Nat.shiftLeft_eq, Nat.reducePow]
    omega
  rw [hm, ← Nat.shiftLeft_add_eq_or_of_lt (i := 8) hy]
  simp only [Nat.shiftLeft_eq, Nat.shiftRight_eq_div_pow]
  omega

theorem mapped_lo (x y : UInt8) : (x.toUInt16 <<< 8 ||| y.toUInt16).toUInt8 = y := by
  apply UInt8.toNat_inj.mp
  simp only [UInt16.toNat_toUInt8, UInt16.toNat_or, UInt16.toNat_shiftLeft, UInt8.toNat_toUInt16]
  have hx := UInt8.toNat_lt x
  have hy := UInt8.toNat_lt y
  simp only [UInt16.toNat_ofNat, Nat.reduceMod, Nat.reducePow]
  have hm : (x.toNat <<< 8) % 65536 = x.toNat <<< 8 := by
    rw [Nat.mod_eq_of_lt]
    simp only [Nat.shiftLeft_eq, Nat.reducePow]
    omega
  rw [hm, ← Nat.shiftLeft_add_eq_or_of_lt (i := 8) hy]
  simp only [Nat.shiftLeft_eq]
  omega

theorem ipv4_mapped_ipv6_matches_ipv4 (v : IPv4) :
    isPublicIp (.v6 (mkIPv4Mapped v)) = isPublicIPv4 v := by
  cases v with
  | mk a b c d =>
    have h : extractMappedIPv4 (mkIPv4Mapped ⟨a, b, c, d⟩) = ⟨a, b, c, d⟩ := by
      simp only [extractMappedIPv4, mkIPv4Mapped, IPv4.mk.injEq]
      exact ⟨mapped_hi a b, mapped_lo a b, mapped_hi c d, mapped_lo c d⟩
    have mapped : isIPv4Mapped (mkIPv4Mapped ⟨a, b, c, d⟩) = true := rfl
    simp only [isPublicIp, isPublicIPv6, mapped, ite_true]
    exact congrArg isPublicIPv4 h

theorem ipv4_private_loopback_linklocal_cgnat_blocked (b c d e : UInt8) :
    isPublicIPv4 ⟨10, b, c, d⟩ = false ∧
    isPublicIPv4 ⟨127, b, c, d⟩ = false ∧
    isPublicIPv4 ⟨169, 254, c, d⟩ = false ∧
    (64 ≤ b → b ≤ 127 → isPublicIPv4 ⟨100, b, c, d⟩ = false) ∧
    (16 ≤ b → b ≤ 31 → isPublicIPv4 ⟨172, b, c, d⟩ = false) ∧
    isPublicIPv4 ⟨192, 168, c, d⟩ = false ∧
    isPublicIPv4 ⟨0, b, c, d⟩ = false ∧
    (224 ≤ b → isPublicIPv4 ⟨b, c, d, e⟩ = false) ∧
    isPublicIPv4 ⟨192, 0, 0, 9⟩ = true ∧
    isPublicIPv4 ⟨192, 0, 0, 10⟩ = true ∧
    (d ≠ 9 → d ≠ 10 → isPublicIPv4 ⟨192, 0, 0, d⟩ = false) := by
  simp [isPublicIPv4] <;> repeat' (constructor <;> intros) <;> simp_all

set_option maxRecDepth 4096 in
theorem ipv6_loopback_ula_linklocal_doc_blocked (v : IPv6) :
    isPublicIPv6 ⟨0, 0, 0, 0, 0, 0, 0, 1⟩ = false ∧
    ((v.h0 &&& 0xfe00) = 0xfc00 → isPublicIPv6 v = false) ∧
    ((v.h0 &&& 0xffc0) = 0xfe80 → isPublicIPv6 v = false) ∧
    (v.h0 = 0x2001 → v.h1 = 0x0db8 → isPublicIPv6 v = false) ∧
    (v.h0 = 0x2002 → isPublicIPv6 v = false) ∧
    (v.h0 = 0x3fff → v.h1 < 0x1000 → isPublicIPv6 v = false) := by
  cases v with
  | mk a b c d e f g h =>
    constructor
    · decide
    constructor
    · intro hv
      have hm : a &&& 0xe000 = (0xe000 : UInt16) := by
        calc
          a &&& 0xe000 = (a &&& 0xfe00) &&& 0xe000 := by
            rw [UInt16.and_assoc]
            rfl
          _ = 0xe000 := by rw [hv]; rfl
      have hn : a ≠ 0 := by intro he; subst a; contradiction
      simp [isPublicIPv6, isIPv4Mapped, hn, hm]
    constructor
    · intro hv
      have hm : a &&& 0xe000 = (0xe000 : UInt16) := by
        calc
          a &&& 0xe000 = (a &&& 0xffc0) &&& 0xe000 := by
            rw [UInt16.and_assoc]
            rfl
          _ = 0xe000 := by rw [hv]; rfl
      have hn : a ≠ 0 := by intro he; subst a; contradiction
      simp [isPublicIPv6, isIPv4Mapped, hn, hm]
    constructor
    · intro ha hb
      change a = 0x2001 at ha
      change b = 0x0db8 at hb
      subst a; subst b
      simp [isPublicIPv6, isIPv4Mapped]
    constructor
    · intro ha
      change a = 0x2002 at ha
      subst a
      simp [isPublicIPv6, isIPv4Mapped]
    · intro ha hb
      change a = 0x3fff at ha
      change b < 0x1000 at hb
      subst a
      simp [isPublicIPv6, isIPv4Mapped, hb]

theorem checkAllAddrs_sound (addrs : List IpAddr) (pinned : IpAddr)
    (h : checkAllAddrs addrs = .ok pinned) :
    pinned ∈ addrs ∧ addrs.length ≤ 128 ∧ isPublicIp pinned = true ∧
      ∀ a ∈ addrs, isPublicIp a = true := by
  cases addrs with
  | nil => simp [checkAllAddrs] at h
  | cons head tail =>
    simp only [checkAllAddrs] at h
    split at h
    next hlen => simp at h
    next hlen =>
      split at h
      next hall =>
        have heq : head = pinned := by simpa using h
        subst pinned
        have hp : ∀ a ∈ head :: tail, isPublicIp a = true := by
          simpa only [List.all_eq_true] using hall
        exact ⟨by simp, Nat.le_of_not_gt hlen, hp head (by simp), hp⟩
      next => simp at h

theorem checkAllAddrs_rejects_any_nonpublic (addrs : List IpAddr)
    (hne : addrs ≠ []) (hlen : addrs.length ≤ 128)
    (hbad : ∃ a ∈ addrs, isPublicIp a = false) :
    checkAllAddrs addrs = .error .nonPublic := by
  cases addrs with
  | nil => contradiction
  | cons head tail =>
    simp only [checkAllAddrs, Nat.not_lt_of_ge hlen, ↓reduceIte]
    have hall : (head :: tail).all isPublicIp = false := by
      cases heq : (head :: tail).all isPublicIp with
      | false => rfl
      | true =>
        have hp : ∀ a ∈ head :: tail, isPublicIp a = true := by
          simpa only [List.all_eq_true] using heq
        obtain ⟨a, ha, hb⟩ := hbad
        rw [hp a ha] at hb
        contradiction
    simp [hall]

theorem sub_fold_sound (subs : List SubresourceRequest) (u : PUnit)
    (h : subs.foldlM (fun _ s => evalSubresource s) u = .ok ()) :
    ∀ s ∈ subs, evalSubresource s = .ok () := by
  induction subs generalizing u with
  | nil => simp
  | cons s rest ih =>
    simp only [List.foldlM_cons] at h
    cases hs : evalSubresource s with
    | error e => simp [hs, Bind.bind, Except.bind] at h
    | ok v =>
      cases v
      simp [hs, Bind.bind, Except.bind] at h
      intro x hx
      simp only [List.mem_cons] at hx
      rcases hx with rfl | hx
      · exact hs
      · exact ih () h x hx

theorem sub_sound (s : SubresourceRequest) (h : evalSubresource s = .ok ()) :
    s.hasUserinfo = false ∧ ∃ p, checkAllAddrs s.resolvedAddrs = .ok p := by
  unfold evalSubresource at h
  split at h
  next he => simp [throw, throwThe, MonadExceptOf.throw, Bind.bind, Except.bind] at h
  next he =>
    cases ha : checkAllAddrs s.resolvedAddrs with
    | error e => simp [ha, Functor.map, Except.map] at h
    | ok p => exact ⟨by simpa using he, ⟨p, rfl⟩⟩

theorem guarded_sound (mode : WebMode) (maxHops : Nat) (initAddrs : List IpAddr)
    (hops : List RedirectHop) (subs : List SubresourceRequest) (pinned : IpAddr)
    (h : (do
      let p ← checkAllAddrs initAddrs
      evalRedirectChain mode maxHops hops
      let _ ← subs.foldlM (fun _ s => evalSubresource s) PUnit.unit
      pure p : Except GuardError IpAddr) = .ok pinned) :
    checkAllAddrs initAddrs = .ok pinned ∧ evalRedirectChain mode maxHops hops = .ok () ∧
    ∀ s ∈ subs, s.hasUserinfo = false ∧ ∃ p, checkAllAddrs s.resolvedAddrs = .ok p := by
  cases hi : checkAllAddrs initAddrs with
  | error e => simp [hi, Bind.bind, Except.bind] at h
  | ok p =>
    simp only [hi, Bind.bind, Except.bind] at h
    cases hc : evalRedirectChain mode maxHops hops with
    | error e => simp [hc] at h
    | ok u =>
      cases u
      simp only [hc] at h
      cases hf : subs.foldlM (fun _ s => evalSubresource s) PUnit.unit with
      | error e => simp [hf] at h
      | ok x =>
        cases x
        simp [hf] at h
        change Except.ok p = Except.ok pinned at h
        cases h
        exact ⟨rfl, rfl, fun s hs => sub_sound s (sub_fold_sound subs () hf s hs)⟩

theorem workflow_enforces_guard_on_every_destination (backend : BackendKind) (mode : WebMode)
    (maxHops : Nat) (initAddrs : List IpAddr) (hops : List RedirectHop)
    (subs : List SubresourceRequest) (pinned : IpAddr)
    (h : evalBackendRequest .workflowPlugin backend mode maxHops initAddrs hops subs = .ok pinned) :
    (backend = .directHttp ∨ backend = .localBrowser true) ∧
    checkAllAddrs initAddrs = .ok pinned ∧
    evalRedirectChain mode maxHops hops = .ok () ∧
    ∀ s ∈ subs, s.hasUserinfo = false ∧ ∃ p, checkAllAddrs s.resolvedAddrs = .ok p := by
  cases backend with
  | hostedScraper => simp [evalBackendRequest, throw, throwThe, MonadExceptOf.throw, Bind.bind, Except.bind] at h
  | localBrowser b =>
    cases b with
    | false => simp [evalBackendRequest, throw, throwThe, MonadExceptOf.throw, Bind.bind, Except.bind] at h
    | true =>
      refine ⟨Or.inr rfl, guarded_sound mode maxHops initAddrs hops subs pinned ?_⟩
      simpa [evalBackendRequest] using h
  | directHttp =>
    refine ⟨Or.inl rfl, guarded_sound mode maxHops initAddrs hops subs pinned ?_⟩
    simpa [evalBackendRequest] using h


theorem workflow_rejects_unguarded_delegated_backend (mode : WebMode) (maxHops : Nat)
    (initialAddrs : List IpAddr) (hops : List RedirectHop) (subs : List SubresourceRequest) :
    evalBackendRequest .workflowPlugin (.localBrowser false) mode maxHops initialAddrs hops subs =
      .error .unguardableBackend ∧
    evalBackendRequest .workflowPlugin .hostedScraper mode maxHops initialAddrs hops subs =
      .error .unguardableBackend := by
  simp [evalBackendRequest, throw, throwThe, MonadExceptOf.throw, Bind.bind, Except.bind]

theorem api_keyed_refuses_cross_origin (h : RedirectHop) (hne : h.fromOrigin ≠ h.toOrigin) :
    evalHop .fetchApiKeyed h = .error .crossOriginApiKeyRefused := by
  simp [evalHop, hne, throw, throwThe, MonadExceptOf.throw, Bind.bind, Except.bind]

theorem rest_refuses_nonempty_redirects (maxHops : Nat) (h : RedirectHop) (tail : List RedirectHop) :
    evalRedirectChain .rest maxHops (h :: tail) = .error .redirectRefused := by
  simp [evalRedirectChain, throw, throwThe, MonadExceptOf.throw, Bind.bind, Except.bind]

theorem cross_origin_strips_sensitive_headers (headers : List (String × String)) :
    ∀ h ∈ stripCrossOriginHeaders false headers, sensitiveHeader h.1 = false := by
  intro h hh
  simp [stripCrossOriginHeaders] at hh
  exact hh.2

#guard match evalBackendRequest (.standaloneCli true) .directHttp .fetchHttp 0 [.v4 ⟨127, 0, 0, 1⟩] [] [] with
  | .ok _ => true
  | _ => false
#guard match evalBackendRequest (.standaloneCli false) .directHttp .fetchHttp 0 [.v4 ⟨127, 0, 0, 1⟩] [] [] with
  | .error .nonPublic => true
  | _ => false

#guard isPublicIPv4 ⟨8, 8, 8, 8⟩
#guard !isPublicIPv4 ⟨127, 0, 0, 1⟩
#guard !isPublicIPv4 ⟨169, 254, 169, 254⟩
#guard isPublicIPv4 ⟨192, 0, 0, 9⟩
#guard !isPublicIPv4 ⟨192, 0, 0, 1⟩
#guard !isPublicIPv6 (mkIPv4Mapped ⟨127, 0, 0, 1⟩)
#guard isPublicIPv6 ⟨0x2606, 0x4700, 0x4700, 0, 0, 0, 0, 0x1111⟩
#guard match evalBackendRequest .workflowPlugin .hostedScraper .fetchHttp 0 [] [] [] with
  | .error .unguardableBackend => true
  | _ => false
#guard match evalHop .rest ⟨⟨.https, "a", 443⟩, ⟨.https, "a", 443⟩, false, []⟩ with
  | .error .redirectRefused => true
  | _ => false

end NokoSpec.Plugins.SocialWebApple.WebPublicIpGuard
