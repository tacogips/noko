import Std

namespace NokoSpec.Services.PublicWebPolicy

structure Ipv4Addr where
  a : UInt8
  b : UInt8
  c : UInt8
  d : UInt8
  deriving DecidableEq, Repr

structure Ipv6Addr where
  a : UInt16
  b : UInt16
  c : UInt16
  d : UInt16
  e : UInt16
  f : UInt16
  g : UInt16
  h : UInt16
  deriving DecidableEq, Repr

inductive IpAddr where
  | v4 (addr : Ipv4Addr)
  | v6 (addr : Ipv6Addr)
  deriving DecidableEq, Repr

/-- The globally reachable exceptions are carved out of the IETF assignments block. -/
def isPublicIpv4 (ip : Ipv4Addr) : Bool :=
  let a := ip.a.toNat
  let b := ip.b.toNat
  let c := ip.c.toNat
  let d := ip.d.toNat
  !(a == 0 || a == 10 || (a == 100 && 64 ≤ b && b < 128) || a == 127 ||
    (a == 169 && b == 254) || (a == 172 && 16 ≤ b && b < 32) ||
    (a == 192 && b == 0 && c == 0 && d != 9 && d != 10) ||
    (a == 192 && b == 0 && c == 2) || (a == 192 && b == 88 && c == 99) ||
    (a == 192 && b == 168) || (a == 198 && 18 ≤ b && b < 20) ||
    (a == 198 && b == 51 && c == 100) || (a == 203 && b == 0 && c == 113) ||
    224 ≤ a)

def isMapped (ip : Ipv6Addr) : Bool :=
  ip.a == 0 && ip.b == 0 && ip.c == 0 && ip.d == 0 && ip.e == 0 && ip.f == 65535

def mappedIpv4 (ip : Ipv6Addr) : Ipv4Addr :=
  ⟨UInt8.ofNat (ip.g.toNat / 256), UInt8.ofNat (ip.g.toNat % 256),
   UInt8.ofNat (ip.h.toNat / 256), UInt8.ofNat (ip.h.toNat % 256)⟩

def ipv4Mapped (ip : Ipv4Addr) : Ipv6Addr :=
  ⟨0, 0, 0, 0, 0, 65535, UInt16.ofNat (ip.a.toNat * 256 + ip.b.toNat),
    UInt16.ofNat (ip.c.toNat * 256 + ip.d.toNat)⟩

def isPublicIpv6 (ip : Ipv6Addr) : Bool :=
  if isMapped ip then isPublicIpv4 (mappedIpv4 ip)
  else
    let a := ip.a.toNat
    let b := ip.b.toNat
    decide (8192 ≤ a ∧ a < 16384 ∧
      ¬ (a == 8193 && b < 512) ∧ ¬ (a == 8193 && b == 3512) ∧
      a ≠ 8194 ∧ ¬ (16368 ≤ a ∧ a < 16384))

def isPublicIp : IpAddr → Bool
  | .v4 ip => isPublicIpv4 ip
  | .v6 ip => isPublicIpv6 ip

def checkResolvedAddrs (addrs : List IpAddr) : Except String IpAddr :=
  match addrs with
  | [] => .error "empty DNS answer"
  | ip :: rest =>
      if (ip :: rest).length ≤ 128 && (ip :: rest).all isPublicIp then .ok ip
      else .error "unsafe DNS answer"

structure RedirectState where
  hops : Nat
  deriving DecidableEq, Repr

def stepRedirect (st : RedirectState) (scheme : String) (port : Nat)
    (allowedPattern : Bool) (addrs : List IpAddr) : Except String (RedirectState × IpAddr) := do
  if st.hops < 3 && scheme == "https" && port == 443 && allowedPattern then
    let pinned ← checkResolvedAddrs addrs
    pure (⟨st.hops + 1⟩, pinned)
  else .error "invalid redirect"

/-- A single reservation after URL and peer admission. The mediator's
    outstanding map is indexed by the browser target and predecessor ID. -/
structure RedirectContinuation where
  target : String
  frame : String
  predecessor : String
  networkUrl : String
  verb : String
  resource : String
  peer : IpAddr

structure SuccessorPause where
  target : String
  frame : String
  predecessor : String
  request : String
  networkUrl : String
  verb : String
  resource : String

/-- Consumption removes the reservation and returns only its pinned peer.
    The request charge was taken when the reservation was created. -/
def consumeContinuation (pending : Option RedirectContinuation) (pause : SuccessorPause) :
    Option (IpAddr × Option RedirectContinuation) :=
  pending.bind fun reserved =>
    if reserved.target = pause.target ∧ reserved.frame = pause.frame ∧
        reserved.predecessor = pause.predecessor ∧ pause.request ≠ pause.predecessor ∧
        reserved.networkUrl = pause.networkUrl ∧ reserved.verb = pause.verb ∧
        reserved.resource = pause.resource
    then some (reserved.peer, none)
    else none

theorem consumeContinuation_has_exact_owner (pending : RedirectContinuation)
    (pause : SuccessorPause) (peer : IpAddr) (left : Option RedirectContinuation)
    (h : consumeContinuation (some pending) pause = some (peer, left)) :
    pending.target = pause.target ∧ pending.predecessor = pause.predecessor ∧
      pending.networkUrl = pause.networkUrl ∧ peer = pending.peer ∧ left = none := by
  simp only [consumeContinuation, Option.bind_some] at h
  split at h
  · rename_i bound
    cases h
    exact ⟨bound.1, bound.2.2.1, bound.2.2.2.2.1, rfl, rfl⟩
  · simp at h

theorem consumed_continuation_cannot_replay (pending : RedirectContinuation)
    (pause next : SuccessorPause) (peer : IpAddr) (left : Option RedirectContinuation)
    (h : consumeContinuation (some pending) pause = some (peer, left)) :
    consumeContinuation left next = none := by
  rw [(consumeContinuation_has_exact_owner pending pause peer left h).2.2.2.2]
  rfl

inductive BrowserChannel where
  | guardedRoute | directSocket | webSocket | webRtc | webTransport | serviceWorker
  deriving DecidableEq, Repr
inductive BrowserResource where
  | document | script | xhr | fetch | image | media | font
  deriving DecidableEq, Repr
inductive BrowserMethod where
  | get | head | post | other
  deriving DecidableEq, Repr

def allowBrowserEgress (ch : BrowserChannel) (res : BrowserResource) (meth : BrowserMethod)
    (addrs : List IpAddr) (hops : Nat) : Except String IpAddr :=
  if ch == .guardedRoute && res != .image && res != .media && res != .font &&
      (meth == .get || meth == .head) && hops ≤ 3 then
    checkResolvedAddrs addrs
  else .error "browser egress denied"

def hasDtdMarker (token : String) : Bool :=
  let upper := token.toUpper
  token == "<!DOCTYPE" || token == "DTD" || upper.contains "<!DOCTYPE" ||
    upper.contains "<!ENTITY" || upper.contains "<!ELEMENT" ||
    upper.contains "<!ATTLIST" || upper.contains "<!NOTATION"

def validateXmlHasNoDtd (tokens : List String) : Bool :=
  !(tokens.any hasDtdMarker)

theorem c1_exceptions : isPublicIpv4 ⟨192, 0, 0, 9⟩ = true ∧
    isPublicIpv4 ⟨192, 0, 0, 10⟩ = true := by decide

theorem empty_dns_rejected : checkResolvedAddrs [] = .error "empty DNS answer" := rfl

theorem browser_direct_rejected (res : BrowserResource) (meth : BrowserMethod)
    (ips : List IpAddr) (hops : Nat) :
    allowBrowserEgress .directSocket res meth ips hops = .error "browser egress denied" := by
  simp [allowBrowserEgress]

theorem redirect_limit_rejected (st : RedirectState) (scheme : String) (port : Nat)
    (pattern : Bool) (ips : List IpAddr) (h : 3 ≤ st.hops) :
    stepRedirect st scheme port pattern ips = .error "invalid redirect" := by
  simp [stepRedirect, Nat.not_lt_of_ge h]

theorem xml_marker_rejected (tokens : List String) (h : "<!DOCTYPE" ∈ tokens) :
    validateXmlHasNoDtd tokens = false := by
  simp only [validateXmlHasNoDtd, Bool.not_eq, Bool.not_eq_false, List.any_eq_true]
  exact ⟨"<!DOCTYPE", h, by simp [hasDtdMarker]⟩

theorem checkResolvedAddrs_sound (addrs : List IpAddr) (pinned : IpAddr)
    (h : checkResolvedAddrs addrs = .ok pinned) :
    isPublicIp pinned = true ∧ pinned ∈ addrs := by
  cases addrs with
  | nil => simp [checkResolvedAddrs] at h
  | cons ip rest =>
    simp only [checkResolvedAddrs] at h
    split at h
    next good =>
      simp only [Bool.and_eq_true, List.all_cons] at good
      simp only [Except.ok.injEq] at h
      subst pinned
      exact ⟨good.2.1, List.Mem.head _⟩
    next _ => simp at h

theorem oversized_dns_rejected (addrs : List IpAddr) (h : 128 < addrs.length) :
    ∃ error, checkResolvedAddrs addrs = .error error := by
  cases addrs with
  | nil => exact ⟨_, rfl⟩
  | cons ip rest =>
    have hn : ¬ rest.length ≤ 127 := by simp only [List.length_cons] at h; omega
    simp [checkResolvedAddrs, hn]

theorem xml_dtd_rejected (tokens : List String) (h : "DTD" ∈ tokens) :
    validateXmlHasNoDtd tokens = false := by
  simp only [validateXmlHasNoDtd, Bool.not_eq, Bool.not_eq_false, List.any_eq_true]
  exact ⟨"DTD", h, by simp [hasDtdMarker]⟩

theorem allowBrowserEgress_mediated_only (ch : BrowserChannel) (res : BrowserResource)
    (meth : BrowserMethod) (ips : List IpAddr) (hops : Nat) (pinned : IpAddr)
    (h : allowBrowserEgress ch res meth ips hops = .ok pinned) :
    ch = .guardedRoute ∧ (meth = .get ∨ meth = .head) ∧ hops ≤ 3 ∧
      isPublicIp pinned = true := by
  unfold allowBrowserEgress at h
  split at h
  next good =>
    simp only [Bool.and_eq_true, Bool.or_eq_true, beq_iff_eq, decide_eq_true_eq] at good
    exact ⟨good.1.1.1.1.1, good.1.2, good.2, (checkResolvedAddrs_sound ips pinned h).1⟩
  next _ => simp at h

theorem stepRedirect_bounded_and_validated (st next : RedirectState) (scheme : String)
    (port : Nat) (pattern : Bool) (ips : List IpAddr) (pinned : IpAddr)
    (h : stepRedirect st scheme port pattern ips = .ok (next, pinned)) :
    next.hops = st.hops + 1 ∧ next.hops ≤ 3 ∧ scheme = "https" ∧ port = 443 ∧
      pattern = true ∧ isPublicIp pinned = true := by
  unfold stepRedirect at h
  split at h
  next good =>
    simp only [Bool.and_eq_true, beq_iff_eq, decide_eq_true_eq] at good
    cases hdns : checkResolvedAddrs ips with
    | error err => simp [hdns, Functor.map, Except.map] at h
    | ok ip =>
      have hp := (checkResolvedAddrs_sound ips ip hdns).1
      simp [hdns, Functor.map, Except.map] at h
      rcases h with ⟨rfl, rfl⟩
      exact ⟨rfl, by simp; omega, good.1.1.2, good.1.2, good.2, hp⟩
  next _ => simp at h

theorem isPublicIpv4_blocks_all_15_cidrs_with_c1_exceptions (ip : Ipv4Addr)
    (h : ip.a.toNat = 0 ∨ ip.a.toNat = 10 ∨
      (ip.a.toNat = 100 ∧ 64 ≤ ip.b.toNat ∧ ip.b.toNat < 128) ∨
      ip.a.toNat = 127 ∨ (ip.a.toNat = 169 ∧ ip.b.toNat = 254) ∨
      (ip.a.toNat = 172 ∧ 16 ≤ ip.b.toNat ∧ ip.b.toNat < 32) ∨
      (ip.a.toNat = 192 ∧ ip.b.toNat = 0 ∧ ip.c.toNat = 0 ∧
        ip.d.toNat ≠ 9 ∧ ip.d.toNat ≠ 10) ∨
      (ip.a.toNat = 192 ∧ ip.b.toNat = 0 ∧ ip.c.toNat = 2) ∨
      (ip.a.toNat = 192 ∧ ip.b.toNat = 88 ∧ ip.c.toNat = 99) ∨
      (ip.a.toNat = 192 ∧ ip.b.toNat = 168) ∨
      (ip.a.toNat = 198 ∧ 18 ≤ ip.b.toNat ∧ ip.b.toNat < 20) ∨
      (ip.a.toNat = 198 ∧ ip.b.toNat = 51 ∧ ip.c.toNat = 100) ∨
      (ip.a.toNat = 203 ∧ ip.b.toNat = 0 ∧ ip.c.toNat = 113) ∨
      224 ≤ ip.a.toNat) : isPublicIpv4 ip = false := by
  simp only [isPublicIpv4, Bool.not_eq, Bool.not_eq_false, Bool.or_eq_true, Bool.and_eq_true,
    beq_iff_eq, bne_iff_ne, decide_eq_true_eq, or_assoc, and_assoc]
  exact h

theorem nonpublic_dns_rejected (ips : List IpAddr) (ip : IpAddr)
    (member : ip ∈ ips) (privateIp : isPublicIp ip = false) :
    ∃ error, checkResolvedAddrs ips = .error error := by
  cases ips with
  | nil => simp at member
  | cons head rest =>
    have notAll : (head :: rest).all isPublicIp = false := by
      simp only [List.all_eq_false]
      exact ⟨ip, member, by simp [privateIp]⟩
    simp [checkResolvedAddrs, notAll]

theorem browser_channel_rejected (ch : BrowserChannel) (res : BrowserResource)
    (meth : BrowserMethod) (ips : List IpAddr) (hops : Nat) (h : ch ≠ .guardedRoute) :
    allowBrowserEgress ch res meth ips hops = .error "browser egress denied" := by
  cases ch <;> simp_all [allowBrowserEgress]

theorem browser_resource_rejected (ch : BrowserChannel) (res : BrowserResource)
    (meth : BrowserMethod) (ips : List IpAddr) (hops : Nat)
    (h : res = .image ∨ res = .media ∨ res = .font) :
    allowBrowserEgress ch res meth ips hops = .error "browser egress denied" := by
  rcases h with rfl | rfl | rfl <;> simp [allowBrowserEgress]

theorem browser_method_rejected (ch : BrowserChannel) (res : BrowserResource)
    (meth : BrowserMethod) (ips : List IpAddr) (hops : Nat)
    (h : meth ≠ .get ∧ meth ≠ .head) :
    allowBrowserEgress ch res meth ips hops = .error "browser egress denied" := by
  cases meth <;> simp_all [allowBrowserEgress]

theorem ipv4_mapped_roundtrip (ip : Ipv4Addr) : mappedIpv4 (ipv4Mapped ip) = ip := by
  cases ip with
  | mk a b c d =>
    have ha := UInt8.toNat_lt a
    have hb := UInt8.toNat_lt b
    have hc := UInt8.toNat_lt c
    have hd := UInt8.toNat_lt d
    simp only [mappedIpv4, ipv4Mapped]
    congr 1 <;> apply UInt8.toNat_inj.mp <;>
      simp only [UInt8.toNat_ofNat', UInt16.toNat_ofNat'] <;> omega

theorem mapped_classification (ip : Ipv4Addr) :
    isPublicIpv6 (ipv4Mapped ip) = isPublicIpv4 ip := by
  have hm : isMapped (ipv4Mapped ip) = true := by rfl
  simp only [isPublicIpv6, hm, ite_true, ipv4_mapped_roundtrip]

theorem ipv6_reserved_rejected (ip : Ipv6Addr) (hm : isMapped ip = false)
    (h : ip.a.toNat < 8192 ∨ 16384 ≤ ip.a.toNat ∨
      (ip.a.toNat = 8193 ∧ ip.b.toNat < 512) ∨
      (ip.a.toNat = 8193 ∧ ip.b.toNat = 3512) ∨
      ip.a.toNat = 8194 ∨ (16368 ≤ ip.a.toNat ∧ ip.a.toNat < 16384)) :
    isPublicIpv6 ip = false := by
  simp [isPublicIpv6, hm]
  omega

theorem ipv6_unspecified_rejected : isPublicIpv6 ⟨0, 0, 0, 0, 0, 0, 0, 0⟩ = false := by decide

theorem ipv6_loopback_rejected : isPublicIpv6 ⟨0, 0, 0, 0, 0, 0, 0, 1⟩ = false := by decide

theorem ipv6_nonzero_reserved_rejected (ip : Ipv6Addr)
    (ha : 0 < ip.a.toNat)
    (h : ip.a.toNat < 8192 ∨ 16384 ≤ ip.a.toNat ∨
      (ip.a.toNat = 8193 ∧ ip.b.toNat < 512) ∨
      (ip.a.toNat = 8193 ∧ ip.b.toNat = 3512) ∨
      ip.a.toNat = 8194 ∨ (16368 ≤ ip.a.toNat ∧ ip.a.toNat < 16384)) :
    isPublicIpv6 ip = false := by
  have hn : ip.a ≠ 0 := by
    intro he
    simp [he] at ha
  have hm : isMapped ip = false := by simp [isMapped, hn]
  exact ipv6_reserved_rejected ip hm h

theorem validateXmlHasNoDtd_rejects_doctype (tokens : List String) (token : String)
    (member : token ∈ tokens) (marker : hasDtdMarker token = true) :
    validateXmlHasNoDtd tokens = false := by
  simp only [validateXmlHasNoDtd, Bool.not_eq, Bool.not_eq_false, List.any_eq_true]
  exact ⟨token, member, marker⟩

end NokoSpec.Services.PublicWebPolicy
