// Single resolution of local Drone proposals and admission of Sub node serving.
// `decidedAs` is history kept only by the model so that a second resolution
// with another result is visible.
module meshserve {
  type Proposal = { present: bool, status: str, created: int, continuations: int, tokens: int }
  type Facts = {
    configured: bool, role: str, hasListen: bool, listenValidTailnet: bool,
    socketValid: bool, hasLocalBind: bool, localBindLoopback: bool, tailscaleLive: bool
  }
  type Inp = { op: str, id: str, decision: str, at: int, facts: Facts }

  pure val IDS = Set("p", "q")
  pure val EXPIRY = 86400
  pure val ABSENT: Proposal = { present: false, status: "Pending", created: 0, continuations: 0, tokens: 0 }
  pure val NO_FACTS: Facts = {
    configured: false, role: "main", hasListen: false, listenValidTailnet: false,
    socketValid: false, hasLocalBind: false, localBindLoopback: false, tailscaleLive: false
  }
  pure val SUB_LOOPBACK: Facts = {
    configured: true, role: "sub", hasListen: true, listenValidTailnet: true,
    socketValid: true, hasLocalBind: true, localBindLoopback: true, tailscaleLive: false
  }
  pure val BLANK: Inp = { op: "start", id: "", decision: "", at: 0, facts: NO_FACTS }

  var proposals: str -> Proposal
  var decidedAs: str -> str
  var reply: str
  var serveAdmitted: bool
  var inp: Inp

  pure def decideReply(proposal: Proposal, at: int): str =
    if (not(proposal.present)) "Not_Found"
    else if (proposal.status != "Pending") "Already_Decided"
    else if (at >= proposal.created and at - proposal.created >= EXPIRY) "Expired"
    else "None"

  pure def resolved(proposal: Proposal, decision: str, outcome: str): Proposal =
    if (outcome == "Expired") { ...proposal, status: "Expired" }
    else if (outcome != "None") proposal
    else if (decision == "approve")
      { ...proposal, status: "Approved", continuations: proposal.continuations + 1, tokens: proposal.tokens + 1 }
    else { ...proposal, status: "Rejected" }

  pure def admitReply(facts: Facts): str =
    if (not(facts.configured)) "Not_Configured"
    else if (facts.role != "sub") "Role_Not_Sub"
    else if (not(facts.hasListen)) "Missing_Listen"
    else if (not(facts.listenValidTailnet)) "Invalid_Listen"
    else if (not(facts.socketValid)) "Invalid_Socket"
    else if (facts.hasLocalBind and not(facts.localBindLoopback)) "Invalid_Local_Bind"
    else if (not(facts.hasLocalBind) and not(facts.tailscaleLive)) "Tailscale_Unavailable"
    else "None"

  action recordStep(newProposals: str -> Proposal, newDecided: str -> str, outcome: str, admitted: bool, input: Inp): bool = all {
    proposals' = newProposals,
    decidedAs' = newDecided,
    reply' = outcome,
    serveAdmitted' = admitted,
    inp' = input,
  }

  action init = recordStep(IDS.mapBy(id => ABSENT), IDS.mapBy(id => ""), "None", false, BLANK)

  action doSeed(id: str, at: int): bool = all {
    not(proposals.get(id).present),
    recordStep(proposals.set(id, { ...ABSENT, present: true, created: at }), decidedAs, "None", false,
      { ...BLANK, op: "seed", id: id, at: at }),
  }

  action doDecide(id: str, decision: str, at: int): bool =
    val outcome = decideReply(proposals.get(id), at)
    val changed = resolved(proposals.get(id), decision, outcome)
    val history = if (decidedAs.get(id) == "" and changed.status != "Pending") changed.status else decidedAs.get(id)
    recordStep(proposals.set(id, changed), decidedAs.set(id, history), outcome, false,
      { ...BLANK, op: "decide", id: id, decision: decision, at: at })

  action doServe(facts: Facts): bool =
    val outcome = admitReply(facts)
    recordStep(proposals, decidedAs, outcome, outcome == "None", { ...BLANK, op: "serve", facts: facts })

  action step = {
    nondet id = oneOf(IDS)
    nondet decision = oneOf(Set("approve", "reject"))
    nondet at = oneOf(Set(1000, 1001, 87399, 87400, 87401))
    nondet configured = oneOf(Set(true, false))
    nondet role = oneOf(Set("main", "sub"))
    nondet hasListen = oneOf(Set(true, false))
    nondet listenValidTailnet = oneOf(Set(true, false))
    nondet socketValid = oneOf(Set(true, false))
    nondet hasLocalBind = oneOf(Set(true, false))
    nondet localBindLoopback = oneOf(Set(true, false))
    nondet tailscaleLive = oneOf(Set(true, false))
    any {
      doSeed(id, at),
      doDecide(id, decision, at),
      doServe({
        configured: configured, role: role, hasListen: hasListen, listenValidTailnet: listenValidTailnet,
        socketValid: socketValid, hasLocalBind: hasLocalBind, localBindLoopback: localBindLoopback,
        tailscaleLive: tailscaleLive
      }),
    }
  }

  val proposalFinalityInv = IDS.forall(id => and {
    decidedAs.get(id) == "" or proposals.get(id).status == decidedAs.get(id),
    proposals.get(id).continuations <= 1,
    proposals.get(id).tokens <= 1,
  })

  val continuationSoundnessInv = IDS.forall(id =>
    proposals.get(id).continuations > 0 implies proposals.get(id).status == "Approved")

  val serveAdmissionInv = serveAdmitted implies and {
    inp.facts.configured, inp.facts.role == "sub", inp.facts.hasListen,
    inp.facts.listenValidTailnet, inp.facts.socketValid,
    inp.facts.localBindLoopback or inp.facts.tailscaleLive,
  }

  val safe = and { proposalFinalityInv, continuationSoundnessInv, serveAdmissionInv }

  run approveOnceTest =
    init
      .then(doSeed("p", 1000))
      .then(doDecide("p", "approve", 1001))
      .expect(and {
        reply == "None", proposals.get("p").status == "Approved",
        proposals.get("p").continuations == 1, proposals.get("p").tokens == 1,
      })

  run doubleApproveFailTest =
    init
      .then(doSeed("p", 1000))
      .then(doDecide("p", "approve", 1001))
      .then(doDecide("p", "approve", 1001))
      .expect(and { reply == "Already_Decided", proposals.get("p").continuations == 1 })

  run rejectNoContinuationTest =
    init
      .then(doSeed("p", 1000))
      .then(doDecide("p", "reject", 1001))
      .then(doDecide("p", "approve", 1001))
      .expect(and {
        reply == "Already_Decided", proposals.get("p").status == "Rejected",
        proposals.get("p").continuations == 0, proposals.get("p").tokens == 0,
      })

  run unknownAndExpiredTest =
    init
      .then(doDecide("q", "approve", 1001))
      .expect(reply == "Not_Found")
      .then(doSeed("p", 1000))
      .then(doDecide("p", "approve", 87400))
      .expect(and {
        reply == "Expired", proposals.get("p").status == "Expired",
        proposals.get("p").continuations == 0,
      })

  run serveUninitializedAndMainFailTest =
    init
      .then(doServe(NO_FACTS))
      .expect(reply == "Not_Configured")
      .then(doServe({ ...SUB_LOOPBACK, role: "main" }))
      .expect(and { reply == "Role_Not_Sub", not(serveAdmitted) })

  run serveSubLoopbackAndTailscaleTest =
    init
      .then(doServe(SUB_LOOPBACK))
      .expect(and { reply == "None", serveAdmitted })
      .then(doServe({ ...SUB_LOOPBACK, hasLocalBind: false, localBindLoopback: false }))
      .expect(and { reply == "Tailscale_Unavailable", not(serveAdmitted) })
}
