// Distributed approval protocol Q. The exact engine itinerary E, the
// residual operands and the interpretation of copy instructions are defined
// in docs/migration/desktop-image-approval-protocol.md.
module desktopimageapproval {
  type Cursor = { pc: int, lane: int, number: int, carry: int, scope: int }
  type Edge = { offer: int, sample: int, disposition: int, output: int, effect: int, next: int }
  type Row = { after: Cursor, event: Edge }
  type InputClass = { offered: int, sampled: int }
  var cursor: Cursor
  var audit: Cursor
  var edge: Edge

  // Stopped windows.
  pure val closed = 312
  pure val fenced = 313
  pure val lostIssue = 314
  pure val lostBind = 315
  pure val abandoning = 316
  pure val abandoned = 317
  pure val exposedUnknown = 318

  // Lane offsets. Each current word has send, service and delivery.
  pure val base = 0
  pure val repeatPreSend = 1
  pure val repeatPreService = 2
  pure val repeatPreDeliver = 3
  pure val repeatPostSend = 4
  pure val repeatPostService = 5
  pure val repeatPostDeliver = 6
  pure val pollSend = 7
  pure val pollService = 8
  pure val pollDeliver = 9
  pure val renewSend = 10
  pure val renewService = 11
  pure val renewDeliver = 12
  pure val internalPreSend = 13
  pure val internalPreService = 14
  pure val internalPreDeliver = 15
  pure val internalStart = 16
  pure val internalPhysical = 17
  pure val internalObserve = 18
  pure val internalPostSend = 19
  pure val internalPostService = 20
  pure val internalPostDeliver = 21
  pure val pollStartSend = 22
  pure val pollStartService = 23
  pure val pollStartDeliver = 24
  pure val pollPhysicalSend = 25
  pure val pollPhysicalService = 26
  pure val pollPhysicalDeliver = 27
  pure val pollObserveSend = 28
  pure val pollObserveService = 29
  pure val pollObserveDeliver = 30
  pure val terminalSend = 31
  pure val terminalService = 32
  pure val terminalCommit = 33
  pure val terminalConfirm = 34
  pure val terminalDeliver = 35
  pure val negativeDeliver = 36
  pure val abandonPropose = 37
  pure val abandonCommit = 38
  pure val abandonConfirm = 39

  // Sequence classes.
  pure val seqOff = 0
  pure val seqOne = 1
  pure val seqTwo = 2
  pure val seqThree = 3
  pure val seqFour = 4
  pure val seqInterior = 5
  pure val seqTail2 = 6
  pure val seqTail1 = 7
  pure val seqLast = 8
  pure val seqExhausted = 9

  // Buffer correlation suffix (carry = 5 * suspended + correlation).
  pure val corrAbsent = 0
  pure val corrExact = 1
  pure val corrNumber = 2
  pure val corrBytes = 3
  pure val corrBoth = 4

  // Suspended observations and predecessor omissions. Proposal pairs use 1..14.
  pure val holdMissingV2 = 20
  pure val holdMissingH3 = 21
  pure val holdMissingH4 = 22
  pure val holdUnbacked = 23
  pure val holdOld = 24
  pure val holdNew = 25
  pure val holdOccupied = 26
  pure val holdRenewed = 27
  pure val holdSameId = 28
  pure val holdDifferentId = 29
  pure val holdMissingH3H4 = 30
  pure val holdRestartRight = 31
  pure val holdRetryRight = 32
  pure val holdReserveUnconfirmed = 33

  // Operation classes. Site-specific alternatives below are actual offered operations.
  pure val initOffer = 0
  pure val due = 1
  pure val foreign = 2
  pure val unrelated = 3
  pure val inspectOffer = 4
  pure val veto = 5
  pure val restartOffer = 6
  pure val containOffer = 7
  pure val lateOffer = 8
  pure val finalOffer = 9
  pure val earlyTerminal = 10
  pure val repeatOffer = 11
  pure val pollOffer = 12
  pure val internalOffer = 13
  pure val stayOffer = 14
  pure val physicalOffer = 15
  pure val fillZero = 16
  pure val fillOne = 17
  pure val fillTwo = 18
  pure val contenderOffer = 19
  pure val compareOffer = 20
  pure val openAgain = 21
  pure val wrongGeneration = 22
  pure val wrongPort = 23
  pure val competingReserve = 24
  pure val staleSend = 25
  pure val staleDeliver = 26
  pure val duplicateProposal = 27
  pure val burnWithoutThreeAndFour = 28

  // Samples. Scope choices 1..4 encode strict/tied deadlines crossed with network omission/full.
  pure val initSample = 0
  pure val clean = 1
  pure val strictFull = 2
  pure val tiedSome = 3
  pure val tiedFull = 4
  pure val gap = 5
  pure val malformed = 6
  pure val mixed = 7
  pure val denied = 8
  pure val failedSample = 9
  pure val ambiguousOld = 10
  pure val ambiguousNew = 11
  pure val lostSample = 12
  pure val partial = 13
  pure val unavailable = 14
  pure val physicalOld = 15
  pure val physicalNew = 16
  pure val occupied = 17
  pure val unknownOld = 18
  pure val unknownNew = 19
  pure val noStart = 20
  pure val parsedDenial = 21
  pure val cleanupUnknown = 22
  pure val withheld = 23
  pure val retired = 24
  pure val freshSecond = 25
  pure val freshThird = 26
  pure val freshFourth = 27
  pure val retiredSecond = 28
  pure val retiredThird = 29
  pure val retiredFourth = 30
  pure val sameSubmission = 31
  pure val otherSubmission = 32
  pure val reversedSubmission = 33
  pure val crashed = 34
  pure val disconnected = 35
  pure val cancelled = 36
  pure val revoked = 37
  pure val expired = 38
  pure val leaseLost = 39
  pure val clockReset = 40
  pure val epochChanged = 41
  pure val clockZero = 42
  pure val beforeBracket = 43
  pure val afterBracket = 44
  pure val overallExpired = 45
  pure val outputTrailing = 46
  pure val stdoutMissing = 47
  pure val stderrPresent = 48
  pure val peerWaitMismatch = 49
  pure val linkEofMissing = 50
  pure val actualRefusal = 51
  pure val negativeFailed = 52
  pure val negativeUnknown = 53
  pure val networkHighBit = 54
  pure val requiredNetworkMissing = 55
  pure val grantNetworkMismatch = 56
  pure val requestIdentityMismatch = 57
  pure val unrelatedInvocation = 58
  pure val retiredOperationNonce = 59
  pure val wrongStatus = 60
  pure val staleChannel = 61
  pure val duplicateReply = 62
  pure val cancelledAndRevoked = 63

  // Dispositions.
  pure val ready = 0
  pure val pending = 1
  pure val committed = 2
  pure val positive = 3
  pure val refused = 4
  pure val failed = 5
  pure val unknown = 6
  pure val observed = 7

  // Primary output instructions.
  pure val noOutput = 0
  pure val offeredRequest = 8
  pure val retainedRequest = 16
  pure val ownerReply = 24
  pure val negativeReply = 32
  pure val deliveredPositive = 40
  pure val deliveredNegative = 48
  pure val admission = 56
  pure val noStartFinding = 64
  pure val startPermit = 72
  pure val dispatchAck = 80
  pure val renewedPermit = 88
  pure val receipt = 96
  pure val possibleReceipt = 104
  pure val observation = 112
  pure val consumption = 120
  pure val validationReply = 128
  pure val burnReply = 136
  pure val pollReply = 144
  pure val acceptedAck = 152
  pure val postReply = 160
  pure val twiceDelivery = 168
  pure val closureAdmission = 176
  pure val renewalAdmission = 184
  pure val durableAdmission = 192
  pure val armedRight = 200
  pure val hintObservation = 208

  // Delta instructions.
  pure val keep = 0
  pure val buffer = 8
  pure val service = 16
  pure val writeCell = 24
  pure val confirmCell = 32
  pure val answer = 40
  pure val spend = 48
  pure val physicalOldEffect = 56
  pure val physicalNewEffect = 64
  pure val occupiedEffect = 72
  pure val observeEffect = 80
  pure val promote = 88
  pure val reset = 96
  pure val fenceOld = 104
  pure val fenceNew = 112
  pure val loss = 120
  pure val expose = 128
  pure val possibleExpose = 136
  pure val revokeRight = 144
  pure val retainRight = 152
  pure val eraseSlot = 160
  pure val twiceWrite = 168
  pure val twiceStart = 176
  pure val twiceExpose = 184

  // Copy selectors. The empty selector is distinct from a no-copy instruction.
  pure val emptySource = 0
  pure val oldCell = 1
  pure val oldPending = 2
  pure val oldToken = 3
  pure val oldWork = 4
  pure val oldFinish = 5
  pure val presented = 6
  pure val reference = 7

  // Instruction classification. All ranges below are inclusive.
  pure val idleWord = 0
  pure val proposalWord = 1
  pure val commitWord = 2
  pure val confirmWord = 3
  pure val askWord = 4
  pure val childAnswerWord = 5
  pure val openWord = 6
  pure val wireSend = 7
  pure val wireService = 8
  pure val wireCommit = 9
  pure val wireConfirm = 10
  pure val wireDeliver = 11
  pure val startWord = 12
  pure val physicalWord = 13
  pure val observationWord = 14
  pure val interpretationWord = 15
  pure val measurementWord = 16
  pure val advanceWord = 17
  pure val closureWord = 18
  pure val movedWord = 19
  pure val finishWord = 20
  pure val cleanupWord = 21
  pure val armWord = 22
  pure val disclosureWord = 23
  pure val recipientWord = 24
  pure val competingIssueCommit = 101 // rivalIssue
  pure val retiredIssueCommit = 102 // reuseNonce
  pure val askBeforeBind = 103 // skipBind
  pure val lostBindCompare = 104 // rebindAfterLoss
  pure val openBeforeAnswer = 105 // skipChildConfirm
  pure val deniedChildAnswer = 106 // ignoreChildDenial
  pure val lostChildAnswer = 107 // ignoreChildLoss
  pure val otherPeerOpen = 108 // trustClaim
  pure val crossedAttemptOpen = 109 // crossAttempt
  pure val repeatedOpen = 110 // secondOpen
  pure val pendingSend = 111 // pipelineCall
  pure val gapService = 112 // skipSequence
  pure val staleNumberReply = 113 // staleReply
  pure val foreignGrantReply = 114 // wrongEcho
  pure val burnWithoutProduced = 115 // skipProduced
  pure val authorizeWithoutVerified = 116 // skipVerified
  pure val burnWithoutReview = 117 // skipApproval
  pure val producerReview = 118 // selfReview
  pure val replacedReviewCurrent = 119 // staleReview
  pure val repeatBurnCompare = 120 // doubleBurn
  pure val useBeforeBurnReply = 121 // inferBurnAck
  pure val abandonedIssueCompare = 122 // reviveAbandoned
  pure val restartWithPermit = 123 // reviveRestart
  pure val startBeforeCurrent = 124 // skipCurrent
  pure val secondStart = 125 // reuseCurrent
  pure val differentEffectStart = 126 // crossEffect
  pure val ackDelivery = 127 // ackAsStart
  pure val advanceBeforePost = 128 // skipPost
  pure val unauthorizedStart = 129 // ignoreAuthority
  pure val missingNetworkStart = 130 // ignoreNetwork
  pure val revokedStart = 131 // ignoreRevoke
  pure val cancelledStart = 132 // ignoreCancel
  pure val expiredStart = 133 // ignoreExpiry
  pure val issueBeyondOverall = 134 // ignoreOverall
  pure val rollbackReply = 135 // ignoreClock
  pure val unleasedStart = 136 // ignoreLease
  pure val disconnectedReply = 137 // ignoreDisconnect
  pure val repeatDispatchCompare = 138 // duplicateDispatch
  pure val renewBeforeAck = 139 // spawnBeforeAck
  pure val spawnWithAck = 140 // staleSpawn
  pure val secondSpawn = 141 // repeatSpawn
  pure val hintInterpretation = 142 // hintAccepted
  pure val substitutedAcceptance = 143 // swapInput
  pure val repeatedSubmissionCompare = 144 // reuseSubmission
  pure val returnBeforeAck = 145 // lostAcceptance
  pure val occupiedRename = 146 // moveOccupied
  pure val uncertainRename = 147 // retryMove
  pure val reopenBeforeSync = 148 // skipSync
  pure val closureBeforeTerminalReply = 149 // trustTerminal
  pure val missingEofRetain = 150 // skipEof
  pure val wrongWaitChild = 151 // trustExit
  pure val unreapedWait = 152 // skipReap
  pure val survivingDescendant = 153 // skipDescendants
  pure val wrongReinspection = 154 // skipReinspect
  pure val repeatReserveCompare = 155 // duplicateReserve
  pure val lostReserveConfirm = 156 // undoReserve
  pure val wrongMovedReserve = 157 // foreignReserve
  pure val finishBeforePost = 158 // skipFinalCurrent
  pure val decisionWithoutReceived = 159 // skipFinish
  pure val dirtyDecision = 160 // skipCleanup
  pure val armBeforeDecisionConfirm = 161 // releaseBeforeAck
  pure val uncertainDecision = 162 // releaseUncertain
  pure val secondDisclosure = 163 // repeatRelease
  pure val absentOwnerProduced = 164 // trustChild
  pure val negativeReplyAcceptance = 165 // ignoreNegative
  pure val exhaustedSend = 166 // wrapCall
  pure val lostIssueCompare = 167 // reviveLostWrite
  pure val acceptanceWithoutDispatch = 168 // acceptWithoutDispatch
  pure val repeatAcceptedCompare = 169 // repeatAccepted
  pure val substitutedMeasure = 170 // skipMeasurement
  pure val unboundNotStarted = 171 // trustNotStarted
  pure val corruptOutputRetain = 172 // ignoreOutput
  pure val wrongMovedAdmission = 173 // skipMoved
  pure val observeBeforeReserveConfirm = 174 // skipReserve
  pure val repeatDecisionCompare = 175 // repeatDecision

  pure def between(value: int, low: int, high: int): bool = low <= value and value <= high
  pure def instruction(pc: int, lane: int): int =
    if (lane == negativeDeliver or lane == terminalDeliver) wireDeliver
    else if (lane == terminalService) wireService
    else if (lane == terminalCommit) wireCommit
    else if (lane == terminalConfirm) wireConfirm
    else if (lane == abandonPropose) proposalWord
    else if (lane == abandonCommit) commitWord
    else if (lane == abandonConfirm) confirmWord
    else if (lane == internalStart) startWord
    else if (lane == internalPhysical) physicalWord
    else if (lane == internalObserve) observationWord
    else if (lane != base)
      if ((lane - 1) % 3 == 0) wireSend
      else if ((lane - 1) % 3 == 1) wireService
      else wireDeliver
    else if (pc >= closed) idleWord
    else baseWord(pc)

  // Entering address to Q port. E supplies the exact effect number
  // and multiplicity; the plus-port stay is an ordinary Q letter.
  pure def portAt(address: int): int =
    if (address <= 19) 1
    else if (address <= 28) 2
    else if (address <= 57) 3
    else if (address <= 66) 4
    else if (address <= 95) 5
    else if (address <= 104) 6
    else if (address <= 130) 7
    else if (address <= 152) 8
    else if (address <= 161) 9
    else if (address <= 187) 10
    else if (address <= 190) 11
    else if (address <= 218) 12
    else if (address <= 227) 13
    else if (address <= 237) 14
    else if (address <= 247) 15
    else if (address <= 273) 16
    else if (address <= 283) 17
    else if (address <= 292) 18
    else if (address <= 311) 19
    else 0

  pure def transaction(offset: int): int =
    if (offset == 0) proposalWord else if (offset == 1) commitWord else confirmWord
  pure def currentWord(offset: int): int =
    if (offset == 0) wireSend else if (offset == 1) wireService else wireDeliver
  pure def exchange(offset: int): int = wireSend + offset
  pure def setup(offset: int): int =
    if (offset < 6) transaction(offset % 3)
    else if (offset == 6) askWord
    else if (offset == 7) childAnswerWord
    else openWord
  pure def grant(offset: int): int =
    if (offset < 5) exchange(offset)
    else if (offset == 5) startWord
    else if (offset < 9) currentWord(offset - 6)
    else advanceWord
  pure def ordinary(offset: int, physicalCount: int): int =
    if (offset < 3) currentWord(offset)
    else if (offset == 3) startWord
    else if (physicalCount == 1 and offset == 4) physicalWord
    else if (offset == 4 + physicalCount) observationWord
    else if (offset < 8 + physicalCount) currentWord(offset - 5 - physicalCount)
    else advanceWord
  pure def submit(offset: int): int =
    if (offset < 3) currentWord(offset)
    else if (offset == 3 or offset == 12) startWord
    else if (offset < 9) exchange(offset - 4)
    else if (offset < 12) currentWord(offset - 9)
    else if (offset == 13) observationWord
    else if (offset == 14 or offset == 20) interpretationWord
    else if (offset < 20) exchange(offset - 15)
    else if (offset < 24) currentWord(offset - 21)
    else if (offset == 24) measurementWord
    else if (offset < 28) currentWord(offset - 25)
    else advanceWord
  pure def closure(offset: int): int =
    if (offset < 5) exchange(offset)
    else if (offset < 13) closureWord
    else transaction(offset - 13)

  pure def baseWord(pc: int): int =
    if (pc <= 9) setup(pc - 1)
    else if (pc <= 19) grant(pc - 10)
    else if (pc <= 28) ordinary(pc - 20, 0)
    else if (pc <= 57) submit(pc - 29)
    else if (pc <= 66) ordinary(pc - 58, 0)
    else if (pc <= 95) submit(pc - 67)
    else if (pc <= 104) ordinary(pc - 96, 0)
    else if (pc <= 114) ordinary(pc - 105, 1)
    else if (pc <= 130) closure(pc - 115)
    else if (pc <= 139) setup(pc - 131)
    else if (pc <= 142) currentWord(pc - 140)
    else if (pc <= 152) grant(pc - 143)
    else if (pc <= 161) ordinary(pc - 153, 0)
    else if (pc <= 171) ordinary(pc - 162, 1)
    else if (pc <= 187) closure(pc - 172)
    else if (pc <= 190) transaction(pc - 188)
    else if (pc <= 199) setup(pc - 191)
    else if (pc <= 208) currentWord((pc - 200) % 3)
    else if (pc <= 218) grant(pc - 209)
    else if (pc <= 227) ordinary(pc - 219, 0)
    else if (pc <= 257) ordinary((pc - 228) % 10, 1)
    else if (pc <= 273) closure(pc - 258)
    else if (pc == 274) movedWord
    else if (pc <= 292) ordinary((pc - 275) % 9, 0)
    else if (pc <= 295) currentWord(pc - 293)
    else if (pc == 296) startWord
    else if (pc <= 299) transaction(pc - 297)
    else if (pc == 300) observationWord
    else if (pc <= 303) currentWord(pc - 301)
    else if (pc == 304) finishWord
    else if (pc == 305) cleanupWord
    else if (pc <= 308) transaction(pc - 306)
    else if (pc == 309) armWord
    else if (pc == 310) disclosureWord
    else recipientWord

  pure def suspend(carried: int): int = carried / 5
  pure def correlation(carried: int): int = carried % 5
  pure def hold(meaning: int, bytes: int): int = meaning * 5 + bytes
  pure def clearBytes(carried: int): int = hold(suspend(carried), corrAbsent)
  pure def carries(st: Cursor, meaning: int): bool = suspend(st.carry) == meaning
  pure def pendingCount(carried: int): int =
    val suspended = suspend(carried)
    if (suspended <= 2) 1 else if (suspended <= 5) 2 else if (suspended <= 9) 3 else 4
  pure def retiredCount(carried: int): int =
    val suspended = suspend(carried)
    if (suspended <= 2) suspended - 1
    else if (suspended <= 5) suspended - 3
    else if (suspended <= 9) suspended - 6
    else suspended - 10
  pure def carryPair(total: int, retiredTotal: int): int =
    hold(total * (total + 1) / 2 + retiredTotal, corrAbsent)
  pure def isRetired(observedSample: int): bool =
    observedSample == retired or between(observedSample, retiredSecond, retiredFourth)
  pure def nextSequence(previousNumber: int): int =
    if (between(previousNumber, seqOne, seqThree)) previousNumber + 1
    else if (previousNumber == seqFour) seqInterior
    else if (between(previousNumber, seqTail2, seqLast)) previousNumber + 1
    else previousNumber
  pure def sequenceAt(st: Cursor): bool = st.pc < 274 and st.number != seqOff
  pure def requestAt(st: Cursor): int = st.pc + 318 * st.lane
  pure def stopped(st: Cursor): bool = st.pc >= closed
  pure def halted(address: int): Cursor = { pc: address, lane: base, number: seqOff, carry: 0, scope: 0 }
  pure def outputCopy(code: int, source: int): int = code + source
  pure def row(dest: Cursor, inputChoice: InputClass, verdict: int, message: int, change: int): Row =
    { after: dest, event: { offer: inputChoice.offered, sample: inputChoice.sampled,
      disposition: verdict, output: message, effect: change, next: requestAt(dest) } }
  pure def pick(operation: int, operand: int): InputClass = { offered: operation, sampled: operand }
  pure def bare(operation: int): InputClass = pick(operation, clean)

  pure def setupStart(pc: int): int = if (pc < 131) 1 else if (pc < 191) 131 else 191
  pure def issueProposalAt(pc: int): bool = Set(1, 131, 191).contains(pc)
  pure def issueCommitAt(pc: int): bool = Set(2, 132, 192).contains(pc)
  pure def issueConfirmAt(pc: int): bool = Set(3, 133, 193).contains(pc)
  pure def bindConfirmAt(pc: int): bool = Set(6, 136, 196).contains(pc)
  pure def isGrantDelivery(pc: int): bool = Set(14, 147, 213).contains(pc)
  pure def grantUseAt(pc: int): bool = Set(15, 148, 214).contains(pc)
  pure def plusInitial(pc: int): int =
    if (pc == 28) 20 else if (pc == 66) 58 else if (pc == 104) 96
    else if (pc == 161) 153 else if (pc == 227) 219 else 0
  pure def isValidation(pc: int): bool =
    between(pc, 140, 142) or between(pc, 200, 208)
  pure def isPostDelivery(pc: int): bool =
    Set(18, 27, 56, 65, 94, 103, 113, 151, 160, 170, 217, 226, 236, 246, 256, 282, 291, 303).contains(pc)
  pure def isPreDelivery(pc: int): bool =
    Set(22, 31, 52, 60, 69, 90, 98, 107, 155, 164, 221, 230, 240, 250, 277, 286, 295).contains(pc)
  pure def isAckDelivery(pc: int): bool = Set(37, 75).contains(pc)
  pure def isAcceptedDelivery(pc: int): bool = Set(48, 86).contains(pc)
  pure def isRenewDelivery(pc: int): bool = Set(40, 78).contains(pc)
  pure def workObservation(pc: int): bool = Set(42, 80).contains(pc)
  pure def physicalObservation(pc: int): bool = Set(110, 167, 233, 243, 253).contains(pc)
  pure def physicalHold(st: Cursor): bool =
    between(suspend(st.carry), holdOld, holdOccupied)
  pure def openChannel(st: Cursor): bool =
    st.number != seqOff and st.pc < 274
  pure def afterUse(st: Cursor): bool =
    between(st.pc, 16, 130) or between(st.pc, 149, 187) or between(st.pc, 215, 273)
  pure def repeatable(st: Cursor): bool =
    st.lane == base and (
      between(st.pc, 275, 304) or afterUse(st) and openChannel(st)
        and not(between(st.pc, 115, 130) or between(st.pc, 172, 187) or between(st.pc, 258, 273)))
  pure def repeatCurrentSite(st: Cursor): bool =
    Set(16, 19, 20, 23, 25, 28, 29, 32, 38, 41, 42, 50, 53, 54, 57, 58, 61, 63, 66,
      67, 70, 76, 79, 80, 88, 91, 92, 95, 96, 99, 101, 104, 105, 108, 111, 114,
      149, 152, 153, 156, 158, 161, 162, 165, 168, 171,
      215, 218, 219, 222, 224, 227, 228, 231, 234, 237, 238, 241, 244, 247, 248, 251, 254, 257,
      275, 278, 280, 283, 284, 287, 289, 292, 293, 296, 301, 304).contains(st.pc)
  pure def idleExchange(st: Cursor): bool = {
    val word = instruction(st.pc, st.lane)
    not(between(word, wireService, wireDeliver)) and not(Set(commitWord, confirmWord).contains(word)) and st.lane == base
  }
  pure def resumptionPre(pc: int): int =
    if (pc == 41) 38 else if (pc == 79) 76 else pc - 3

  pure val initial: Cursor = { pc: 1, lane: base, number: seqOff, carry: 0, scope: 0 }
  pure val initialRow: Row = row(initial, pick(initOffer, initSample), ready, noOutput, keep)
  action publish(entering: Cursor, resultRow: Row): bool = {
    val nextCursor = resultRow.after
    val enteringAudit = entering
    val nextEdge = resultRow.event
    all {
      cursor' = nextCursor,
      audit' = enteringAudit,
      edge' = nextEdge,
    }
  }
  action init: bool = publish(initial, initialRow)

  // Classified input codes retain separate operands when different cuts
  // share a priority. The high component of a sample is its actual outcome.
  pure def primitive(observedSample: int): int = observedSample % 256
  pure def actualOutcome(observedSample: int): int = observedSample / 256
  pure def withOutcome(causeCode: int, outcomeCode: int): int = 256 * outcomeCode + causeCode
  pure def gapIn(bytes: int): bool = bytes == corrNumber or bytes == corrBoth
  pure def mismatchIn(bytes: int): bool = bytes == corrBytes or bytes == corrBoth
  pure def suppliedBytes(operand: int): int =
    if (operand == gap) corrNumber else if (operand == malformed) corrBytes
    else if (operand == mixed) corrBoth else corrExact
  pure def buffers(st: Cursor, operand: int): int =
    hold(suspend(st.carry), suppliedBytes(operand))
  pure def sequenceMismatch(st: Cursor, operand: int): bool =
    gapIn(correlation(st.carry)) or gapIn(suppliedBytes(operand))
  pure def otherMismatch(st: Cursor, operand: int): bool =
    mismatchIn(correlation(st.carry)) or mismatchIn(suppliedBytes(operand))

  pure def realSample(inputChoice: InputClass): int = primitive(inputChoice.sampled)
  pure def sampledFault(operand: int): bool =
    Set(denied, failedSample, ambiguousOld, ambiguousNew, lostSample, partial, unavailable,
      occupied, unknownOld, unknownNew, parsedDenial, cleanupUnknown, withheld, crashed,
      disconnected, cancelled, revoked, expired, leaseLost, clockReset, epochChanged,
      clockZero, beforeBracket, afterBracket, overallExpired, outputTrailing, stdoutMissing,
      stderrPresent, peerWaitMismatch, linkEofMissing, actualRefusal, negativeFailed,
      negativeUnknown, networkHighBit, requiredNetworkMissing, grantNetworkMismatch,
      requestIdentityMismatch, unrelatedInvocation, retiredOperationNonce, wrongStatus,
      staleChannel, duplicateReply, cancelledAndRevoked).contains(operand)
  pure def lossSample(operand: int): bool =
    Set(lostSample, disconnected, crashed, partial, cleanupUnknown, unknownOld,
      unknownNew, ambiguousOld, ambiguousNew, negativeUnknown).contains(operand)
  pure def commitLetter(word: int): bool = word == commitWord or word == wireCommit
  pure def confirmLetter(word: int): bool = word == confirmWord or word == wireConfirm
    pure def cleanOperand(operand: int): bool = between(operand, clean, tiedFull)
  pure def omissionSite(st: Cursor, offered: int): bool =
    (offered == burnWithoutProduced and st.pc == 140)
    or (offered == authorizeWithoutVerified and st.pc == 203)
    or (offered == burnWithoutReview and st.pc == 206)
    or (offered == acceptanceWithoutDispatch and st.pc == 33)
    or (offered == burnWithoutThreeAndFour and st.pc == 203)
  pure def omissionTarget(offered: int): int =
    if (offered == burnWithoutProduced) 143 else if (offered == authorizeWithoutVerified) 206
    else if (offered == burnWithoutReview or offered == burnWithoutThreeAndFour) 209 else 44
  pure def omissionMark(offered: int): int =
    if (offered == burnWithoutProduced) holdMissingV2 else if (offered == authorizeWithoutVerified) holdMissingH3
    else if (offered == burnWithoutReview) holdMissingH4
    else if (offered == burnWithoutThreeAndFour) holdMissingH3H4 else holdUnbacked

  // Final ledger operations carry an address and an instruction, not an
  // assumed previous stage or the selected arm of the instruction.
  pure val finalFirst = 256
  pure val finalEnd = 347
  pure val finalPropose = 0
  pure val finalCommit = 1
  pure val finalConfirm = 2
  pure val finalInterrupt = 3
  pure val wrongAddressDelta = 2048
  pure val unequalColumnDelta = 2056
  pure val wrongCountDelta = 2064
  pure val changedUntouchedDelta = 2072
  pure val wrongDemandDelta = 2080
  pure val finalCode = 4096
  pure val cellFree = 0
  pure val cellPending = 1
  pure val cellCommitted = 2
  pure val cellConfirmed = 3
  pure val cellLost = 4
  pure val cellAbandoned = 5
  pure val cellFailed = 6
  type CellAction = { disposition: int, stage: int, writes: int, confirmations: int, effect: int }

  pure def isFinalOperation(operation: int): bool = between(operation, finalFirst, finalEnd)
  pure def finalSlot(operation: int): int = 1 + (operation - finalFirst) / 4
  pure def finalPhase(operation: int): int = (operation - finalFirst) % 4
  pure def finalOfferAt(index: int, transactionStage: int): int =
    finalFirst + 4 * (index - 1) + transactionStage
  pure def pointwiseCode(operation: int, operand: int): int =
    finalCode + 8 * (256 * operation + operand)
  pure def cellArm(actionResult: int, cellStage: int, newWrites: int, newConfirms: int, cellEffect: int): CellAction =
    { disposition: actionResult, stage: cellStage, writes: newWrites, confirmations: newConfirms, effect: cellEffect }
  pure def finalArm(sameAddress: bool, stageBefore: int, transactionStage: int, operand: int): CellAction =
    if (not(sameAddress)) cellArm(refused, stageBefore, 0, 0, keep)
    else if (transactionStage == finalInterrupt and stageBefore == cellPending)
      cellArm(observed, cellAbandoned, 0, 0, revokeRight)
    else if (transactionStage == finalInterrupt and stageBefore == cellCommitted)
      cellArm(observed, cellLost, 0, 0, loss)
    else if (transactionStage == finalPropose and stageBefore == cellFree and operand == clean)
      cellArm(pending, cellPending, 0, 0, outputCopy(buffer, presented))
    else if (transactionStage == finalCommit and stageBefore == cellPending)
      if (operand == clean) cellArm(committed, cellCommitted, 1, 0, outputCopy(writeCell, oldPending))
      else if (operand == ambiguousNew) cellArm(unknown, cellLost, 1, 0, outputCopy(fenceNew, oldPending))
      else if (operand == ambiguousOld) cellArm(unknown, cellFailed, 0, 0, fenceOld)
      else if (lossSample(operand)) cellArm(unknown, cellAbandoned, 0, 0, loss)
      else cellArm(failed, cellFailed, 0, 0, fenceOld)
    else if (transactionStage == finalConfirm and stageBefore == cellCommitted)
      if (operand == clean) cellArm(positive, cellConfirmed, 0, 1, outputCopy(confirmCell, reference))
      else cellArm(unknown, cellLost, 0, 0, outputCopy(loss, oldCell))
    else cellArm(refused, stageBefore, 0, 0, keep)
  pure def lateArm(outstanding: bool, operand: int): CellAction =
    if (outstanding) cellArm(observed, operand, 0, 0, outputCopy(observeEffect, presented))
    else cellArm(refused, 0, 0, 0, keep)
  pure def containArm(containment: int, operand: int): CellAction =
    if (containment == 0)
      if (operand == clean) cellArm(observed, 1, 0, 0, outputCopy(observeEffect, presented))
      else if (operand == cleanupUnknown) cellArm(unknown, 3, 0, 0, outputCopy(observeEffect, presented))
      else cellArm(failed, 2, 0, 0, outputCopy(observeEffect, presented))
    else cellArm(refused, containment, 0, 0, keep)
  pure def symbolic(destination: Cursor, inputChoice: InputClass): Row =
    row(destination, inputChoice, 8, noOutput,
      pointwiseCode(inputChoice.offered, realSample(inputChoice)) + presented)

  pure def refusal(st: Cursor, inputChoice: InputClass): Row =
    row(st, inputChoice, refused, noOutput, keep)
  pure def nextBase(st: Cursor, address: int): Cursor =
    { ...st, pc: address, lane: base }
  pure def nextLane(st: Cursor, offset: int): Cursor = { ...st, lane: offset }
  pure def nextHolding(st: Cursor, holding: int): Cursor = { ...st, carry: holding }
  pure def scopeValue(inputChoice: InputClass): int =
    if (between(actualOutcome(inputChoice.sampled), clean, tiedFull)) actualOutcome(inputChoice.sampled)
    else if (cleanOperand(realSample(inputChoice))) realSample(inputChoice) else clean
  pure def afterAnswer(st: Cursor): Cursor =
    { ...st, carry: clearBytes(st.carry),
      number: if (sequenceAt(st)) nextSequence(st.number) else st.number }
  pure def normalTarget(st: Cursor): Cursor =
    if (st.lane == base) nextBase(st, st.pc + 1) else nextLane(st, st.lane + 1)
  pure def physicalCode(operand: int): int =
    if (operand == physicalOld or operand == unknownOld) physicalOldEffect
    else if (operand == occupied) occupiedEffect
    else physicalNewEffect
  pure def physicalMark(operand: int): int =
    if (operand == physicalOld or operand == unknownOld) holdOld
    else if (operand == occupied) holdOccupied
    else holdNew
  pure def physicalOuter(carried: int): int =
    if (suspend(carried) >= 40) (suspend(carried) - 40) / 3 else suspend(carried)
  pure def internalImage(carried: int): int = (suspend(carried) - 40) % 3 + holdOld
  pure def internalSubject(st: Cursor): int =
    if (suspend(st.carry) >= 96) suspend(st.carry) - 96 else suspend(st.carry)
  pure def savePhysical(st: Cursor, operand: int): int =
    if (st.lane == internalPhysical)
      hold(40 + 3 * internalSubject(st) + physicalMark(operand) - holdOld, corrAbsent)
    else hold(physicalMark(operand), corrAbsent)
  pure def internalPhysicalAt(st: Cursor): bool =
    suspend(st.carry) >= 96 or between(st.pc, 105, 114) or between(st.pc, 162, 171) or between(st.pc, 228, 257)
  pure def prePermitAt(st: Cursor): bool =
    if (st.lane == internalStart) true
    else st.lane == base and st.pc > 1 and (isPreDelivery(st.pc - 1) or isRenewDelivery(st.pc - 1))
  pure def freshPostAt(pc: int): bool = pc > 1 and isPostDelivery(pc - 1)
  pure def repeatLane(st: Cursor): int =
    if (Set(16, 25, 54, 63, 92, 101, 111, 149, 158, 168, 215, 224, 234, 244, 254,
      280, 289, 301).contains(st.pc) or freshPostAt(st.pc)) repeatPostSend
    else if (Set(38, 41, 42, 76, 79, 80).contains(st.pc)) renewSend
    else repeatPreSend
  pure def selectedPollLane(st: Cursor): int =
    if (st.lane == internalStart) pollStartSend
    else if (st.lane == internalPhysical) pollPhysicalSend
    else if (st.lane == internalObserve) pollObserveSend
    else pollSend
  pure def pollsReturnTo(st: Cursor): int =
    if (st.lane == pollStartDeliver) internalPreSend
    else if (st.lane == pollPhysicalDeliver) internalPhysical
    else if (st.lane == pollObserveDeliver) internalObserve
    else if (freshPostAt(st.pc)) repeatPostSend
    else base
  pure def deliveryTarget(st: Cursor): Cursor = {
    val delivered = afterAnswer(st)
    if (st.lane == base) nextBase(delivered, st.pc + 1)
    else if (st.lane == internalPostDeliver and prePermitAt(nextLane(st, base)))
      nextBase(delivered, resumptionPre(st.pc))
    else if (st.lane == repeatPreDeliver or st.lane == repeatPostDeliver or st.lane == internalPostDeliver)
      nextLane(delivered, base)
    else if (st.lane == renewDeliver)
      nextHolding(nextLane(delivered, base),
        if (st.pc == 42 or st.pc == 80) hold(holdRenewed, corrAbsent) else clearBytes(st.carry))
    else if (st.lane == internalPreDeliver) nextLane(delivered, internalStart)
    else if (st.lane == pollDeliver and prePermitAt(nextLane(st, base)))
      nextBase(delivered, resumptionPre(st.pc))
    else nextLane(delivered, pollsReturnTo(st))
  }
  pure def deliveryOutput(st: Cursor): int =
    if (st.lane == terminalDeliver) deliveredNegative
    else if (st.lane == repeatPreDeliver or st.lane == internalPreDeliver) startPermit
    else if (st.lane == renewDeliver) renewedPermit
    else if (st.lane == repeatPostDeliver or st.lane == internalPostDeliver) postReply
    else if (st.lane == pollDeliver or st.lane >= pollStartDeliver and st.lane <= pollObserveDeliver) pollReply
    else if (isAckDelivery(st.pc)) dispatchAck
    else if (isAcceptedDelivery(st.pc)) acceptedAck
    else if (isRenewDelivery(st.pc)) renewedPermit
    else if (isPreDelivery(st.pc)) startPermit
    else if (isPostDelivery(st.pc)) postReply
    else if (isValidation(st.pc)) validationReply
    else if (isGrantDelivery(st.pc)) burnReply
    else deliveredPositive

  pure def enteringNegative(st: Cursor, inputChoice: InputClass): Row =
    row({ ...st, lane: negativeDeliver, carry: 0, scope: 0 }, inputChoice, refused,
      outputCopy(negativeReply, reference), outputCopy(revokeRight, oldToken))
  pure def rejectBeforeInitiation(inputChoice: InputClass): Row =
    row(halted(fenced), inputChoice, refused, noOutput, outputCopy(fenceOld, presented))
  pure def serviceDenial(st: Cursor, inputChoice: InputClass): Row =
    if (realSample(inputChoice) == unavailable) beforeWriteFailure(inputChoice)
    else if (Set(disconnected, crashed, lostSample).contains(realSample(inputChoice)))
      row(halted(fenced), inputChoice, unknown, noOutput, outputCopy(fenceOld, presented))
    else enteringNegative(st, inputChoice)
  pure def physicalSample(operand: int): bool =
    Set(physicalOld, physicalNew, occupied, unknownOld, unknownNew).contains(operand)
  pure def beforeWriteFailure(inputChoice: InputClass): Row =
    row(halted(fenced), inputChoice, failed, noOutput, outputCopy(fenceOld, presented))
  pure def lostWindow(st: Cursor): int =
    if (st.lane == base and issueConfirmAt(st.pc)) lostIssue
    else if (st.lane == base and bindConfirmAt(st.pc)) lostBind
    else fenced
  pure def fault(st: Cursor, inputChoice: InputClass, word: int): Row = {
    val operand = realSample(inputChoice)
    val actual = actualOutcome(inputChoice.sampled)
    if (inputChoice.offered == veto or inputChoice.offered == restartOffer) {
      val end = if (word == recipientWord) exposedUnknown
        else if (inputChoice.offered == veto and st.lane == base and operand == cancelled
          and (between(st.pc, 3, 12) or between(st.pc, 133, 145)
            or between(st.pc, 193, 211))) abandoning else fenced
      row(halted(end), inputChoice, refused, noOutput, outputCopy(revokeRight, oldToken))
    } else if (word == disclosureWord and (operand == partial or operand == lostSample or actual == partial))
      row(halted(exposedUnknown), inputChoice, unknown, outputCopy(possibleReceipt, oldFinish), outputCopy(possibleExpose, oldFinish))
    else if (word == recipientWord)
      if (inputChoice.offered != due)
        row(halted(exposedUnknown), inputChoice, refused, noOutput, outputCopy(fenceOld, presented))
      else if (lossSample(operand))
        row(halted(exposedUnknown), inputChoice, unknown, outputCopy(observation, presented), outputCopy(loss, oldFinish))
      else row(halted(exposedUnknown), inputChoice,
        if (Set(failedSample, unavailable, withheld).contains(operand)) failed else refused,
        noOutput, outputCopy(fenceOld, presented))
    else if (commitLetter(word) and (operand == ambiguousNew or actual == ambiguousNew))
      row(halted(fenced), inputChoice, unknown, noOutput, outputCopy(fenceNew, oldPending))
    else if (word == wireService) serviceDenial(st, inputChoice)
    else if (word == physicalWord and (physicalSample(operand) or physicalSample(actual))
        or st.lane == base and word == observationWord and physicalObservation(st.pc) and physicalHold(st)
        or st.lane == internalObserve and suspend(st.carry) >= 40) {
      val image = if (physicalSample(actual)) actual
        else if (word == physicalWord) operand
        else if (st.lane == internalObserve and suspend(st.carry) >= 40)
          if (internalImage(st.carry) == holdOld) physicalOld
          else if (internalImage(st.carry) == holdOccupied) occupied else physicalNew
        else if (carries(st, holdOld)) physicalOld
        else if (carries(st, holdOccupied)) occupied
        else if (carries(st, holdNew) and word == observationWord) physicalNew else operand
      val status = if (lossSample(operand)) unknown else failed
      row(halted(fenced), inputChoice, status, outputCopy(observation, presented),
        outputCopy(physicalCode(image), presented))
    } else if (confirmLetter(word) or word == wireDeliver) {
      val arrived = not(Set(lostSample, unavailable, disconnected, crashed).contains(operand))
      row(halted(if (operand == lostSample) lostWindow(st) else fenced),
        inputChoice, if (lossSample(operand) or not(arrived)) unknown else refused,
        if (word == wireDeliver and arrived) outputCopy(deliveredNegative, presented) else noOutput,
        outputCopy(if (arrived) fenceOld else loss, oldPending))
    } else if (operand == parsedDenial)
      row(halted(fenced), inputChoice, failed, outputCopy(hintObservation, presented), outputCopy(fenceOld, oldWork))
    else if (lossSample(operand) or word == observationWord and st.lane == base and workObservation(st.pc))
      row(halted(fenced), inputChoice, unknown, noOutput, outputCopy(fenceOld, presented))
    else if (Set(failedSample, unavailable, withheld).contains(operand))
      beforeWriteFailure(inputChoice)
    else row(halted(fenced), inputChoice, refused, noOutput, outputCopy(fenceOld, presented))
  }

  pure def atSiteTail(old: Cursor, operation: int): bool =
    if (operation == repeatDispatchCompare) Set(36, 74).contains(old.pc)
    else if (operation == renewBeforeAck) Set(37, 75).contains(old.pc)
    else if (operation == spawnWithAck) Set(38, 76).contains(old.pc)
    else if (operation == secondSpawn) (Set(42, 80).contains(old.pc)) and carries(old, holdRenewed)
    else if (operation == hintInterpretation) Set(43, 81).contains(old.pc)
    else if (operation == substitutedAcceptance) Set(46, 84).contains(old.pc)
    else if (operation == repeatedSubmissionCompare) (old.pc == 84) and carries(old, holdSameId)
    else if (operation == returnBeforeAck) Set(48, 86).contains(old.pc)
    else if (operation == occupiedRename) old.pc == 232
    else if (operation == uncertainRename) (old.pc == 233) and carries(old, holdNew)
    else if (operation == reopenBeforeSync) old.pc == 243
    else if (operation == closureBeforeTerminalReply) Set(119, 176, 262).contains(old.pc)
    else if (operation == missingEofRetain) Set(129, 186, 272).contains(old.pc)
    else if (operation == wrongWaitChild) old.pc == 279
    else if (operation == unreapedWait) old.pc == 279
    else if (operation == survivingDescendant) old.pc == 279
    else if (operation == wrongReinspection) old.pc == 288
    else if (operation == repeatReserveCompare) old.pc == 299
    else if (operation == lostReserveConfirm) old.pc == 299
    else if (operation == wrongMovedReserve) old.pc == 298
    else if (operation == finishBeforePost) old.pc == 301
    else if (operation == decisionWithoutReceived) old.pc == 307
    else if (operation == dirtyDecision) old.pc == 307
    else if (operation == armBeforeDecisionConfirm) old.pc == 308
    else if (operation == uncertainDecision) old.pc == 307
    else if (operation == secondDisclosure) Set(311, 312, 318).contains(old.pc)
    else if (operation == absentOwnerProduced) Set(141, 201, 204, 207).contains(old.pc)
    else if (operation == negativeReplyAcceptance) Set(18, 142, 202, 205, 208, 217, 303).contains(old.pc)
    else if (operation == exhaustedSend) (old.pc == 19) and old.number == seqExhausted
    else if (operation == lostIssueCompare) old.pc == 314
    else if (operation == acceptanceWithoutDispatch) (Set(33, 46).contains(old.pc)) and (old.pc == 33 or carries(old, holdUnbacked))
    else if (operation == repeatAcceptedCompare) Set(47, 85).contains(old.pc)
    else if (operation == substitutedMeasure) Set(53, 91).contains(old.pc)
    else if (operation == unboundNotStarted) Set(42, 80).contains(old.pc)
    else if (operation == corruptOutputRetain) Set(129, 186, 272).contains(old.pc)
    else if (operation == wrongMovedAdmission) old.pc == 274
    else if (operation == observeBeforeReserveConfirm) old.pc == 299
    else if (operation == repeatDecisionCompare) old.pc == 308
    else false

  // The same site catalogue is available to the clean and mutant samplers.
  // An ordinary early offer is a legal input even when ordinary admission
  // refuses it. Structural preconditions below describe input availability.
  pure def atSite(old: Cursor, operation: int): bool =
    if (operation == pendingSend)
      old.number != seqOff and between(instruction(old.pc, old.lane), wireService, wireDeliver)
    else if (operation == repeatedOpen) openChannel(old)
    else if (old.lane != base) false
    else if (operation == competingIssueCommit) (old.pc == 3) and suspend(old.carry) > 0
    else if (operation == retiredIssueCommit) (Set(2, 132, 192).contains(old.pc)) and (if (old.pc == 2) retiredCount(old.carry) > 0 else suspend(old.carry) == 2)
    else if (operation == askBeforeBind) Set(4, 134, 194).contains(old.pc)
    else if (operation == lostBindCompare) old.pc == 315
    else if (operation == openBeforeAnswer) Set(7, 8, 137, 138, 197, 198).contains(old.pc)
    else if (operation == deniedChildAnswer) Set(8, 138, 198).contains(old.pc)
    else if (operation == lostChildAnswer) Set(8, 138, 198).contains(old.pc)
    else if (operation == otherPeerOpen) Set(9, 139, 199).contains(old.pc)
    else if (operation == crossedAttemptOpen) Set(9, 139, 199).contains(old.pc)
    else if (operation == gapService) (Set(11, 17).contains(old.pc)) and gapIn(correlation(old.carry)) and not(mismatchIn(correlation(old.carry)))
    else if (operation == staleNumberReply) Set(18, 142, 202, 205, 208, 217).contains(old.pc)
    else if (operation == foreignGrantReply) Set(18, 142, 202, 205, 208, 217, 303).contains(old.pc)
    else if (operation == burnWithoutProduced) (Set(140, 145).contains(old.pc)) and (old.pc == 140 or carries(old, holdMissingV2))
    else if (operation == authorizeWithoutVerified) (Set(203, 207).contains(old.pc)) and (old.pc == 203 or carries(old, holdMissingH3))
    else if (operation == burnWithoutReview) (Set(206, 211).contains(old.pc)) and (old.pc == 206 or carries(old, holdMissingH4))
    else if (operation == producerReview) old.pc == 189
    else if (operation == replacedReviewCurrent) Set(216, 236, 246, 256, 302, 307, 310).contains(old.pc)
    else if (operation == repeatBurnCompare) Set(13, 146, 212).contains(old.pc)
    else if (operation == useBeforeBurnReply) Set(14, 147, 213).contains(old.pc)
    else if (operation == abandonedIssueCompare) old.pc == 317
    else if (operation == restartWithPermit) (Set(23, 61, 99, 156, 222).contains(old.pc)) and prePermitAt(old)
    else if (operation == startBeforeCurrent) Set(20, 58, 96, 153, 219).contains(old.pc)
    else if (operation == secondStart) Set(24, 62, 100, 157, 223).contains(old.pc)
    else if (operation == differentEffectStart) Set(23, 32, 41, 61, 70, 79, 99, 108, 156, 165, 222, 231, 241, 251, 278, 287, 296, 310).contains(old.pc)
    else if (operation == ackDelivery) Set(37, 75).contains(old.pc)
    else if (operation == advanceBeforePost) Set(25, 63, 101, 158, 224).contains(old.pc)
    else if (operation == unauthorizedStart) Set(23, 32, 41, 61, 70, 79, 99, 108, 156, 165, 222, 231, 241, 251, 278, 287, 296, 310).contains(old.pc)
    else if (operation == missingNetworkStart) (Set(23, 32, 41, 61, 70, 79, 99, 108, 156, 165, 222, 231, 241, 251, 278).contains(old.pc)) and (old.scope == clean or old.scope == tiedSome)
    else if (operation == revokedStart) Set(23, 32, 41, 61, 70, 79, 99, 108, 156, 165, 222, 231, 241, 251, 278, 287, 296, 310).contains(old.pc)
    else if (operation == cancelledStart) Set(23, 32, 41, 61, 70, 79, 99, 108, 156, 165, 222, 231, 241, 251, 278, 287, 296, 310).contains(old.pc)
    else if (operation == expiredStart) (Set(23, 32, 41, 61, 70, 79, 99, 108, 156, 165, 222, 231, 241, 251, 278, 287, 296, 310).contains(old.pc)) and (old.scope == clean or old.scope == strictFull)
    else if (operation == issueBeyondOverall) (Set(2, 132, 192).contains(old.pc)) and anyFresh(old, 1)
    else if (operation == rollbackReply) Set(18, 142, 202, 205, 208, 217, 303).contains(old.pc)
    else if (operation == unleasedStart) Set(23, 32, 41, 61, 70, 79, 99, 108, 156, 165, 222, 231, 241, 251, 278, 287, 296, 310).contains(old.pc)
    else if (operation == disconnectedReply) Set(18, 142, 202, 205, 208, 217, 303).contains(old.pc)
    else atSiteTail(old, operation)

  pure def siteOperand(operation: int): int =

    if (operation == competingIssueCommit) clean
    else if (operation == retiredIssueCommit) retired
    else if (operation == askBeforeBind) clean
    else if (operation == lostBindCompare) clean
    else if (operation == openBeforeAnswer) clean
    else if (operation == deniedChildAnswer) denied
    else if (operation == lostChildAnswer) lostSample
    else if (operation == repeatedOpen) clean
    else if (operation == pendingSend) clean
    else if (operation == gapService) clean
    else if (operation == burnWithoutProduced) clean
    else if (operation == authorizeWithoutVerified) clean
    else if (operation == burnWithoutReview) clean
    else if (operation == repeatBurnCompare) clean
    else if (operation == useBeforeBurnReply) clean
    else if (operation == abandonedIssueCompare) clean
    else if (operation == restartWithPermit) clean
    else if (operation == startBeforeCurrent) clean
    else if (operation == secondStart) clean
    else if (operation == ackDelivery) clean
    else if (operation == advanceBeforePost) clean
    else if (operation == disconnectedReply) disconnected
    else if (operation == repeatDispatchCompare) clean
    else if (operation == renewBeforeAck) clean
    else if (operation == spawnWithAck) clean
    else if (operation == secondSpawn) clean
    else if (operation == hintInterpretation) parsedDenial
    else if (operation == repeatedSubmissionCompare) clean
    else if (operation == returnBeforeAck) clean
    else if (operation == occupiedRename) occupied
    else if (operation == uncertainRename) unknownNew
    else if (operation == reopenBeforeSync) clean
    else if (operation == closureBeforeTerminalReply) clean
    else if (operation == repeatReserveCompare) clean
    else if (operation == lostReserveConfirm) lostSample
    else if (operation == finishBeforePost) clean
    else if (operation == armBeforeDecisionConfirm) clean
    else if (operation == secondDisclosure) clean
    else if (operation == negativeReplyAcceptance) actualRefusal
    else if (operation == exhaustedSend) clean
    else if (operation == lostIssueCompare) clean
    else if (operation == acceptanceWithoutDispatch) clean
    else if (operation == repeatAcceptedCompare) clean
    else if (operation == unboundNotStarted) noStart
    else if (operation == observeBeforeReserveConfirm) clean
    else if (operation == repeatDecisionCompare) clean
    else operation

  pure def guardedSite(st: Cursor, inputChoice: InputClass): int = {
    val operation = inputChoice.offered
    val operand = realSample(inputChoice)
    val word = instruction(st.pc, st.lane)
    if (omissionSite(st, operation) and sequenceAt(st) and st.number == seqExhausted) exhaustedSend
    else if (operation == ackDelivery or omissionSite(st, operation)
      or (stopped(st) and operation == startBeforeCurrent)) 0
    else if (between(operation, competingIssueCommit, repeatDecisionCompare)) operation
    else if (operation != due) 0
    else if (word == wireSend and sequenceAt(st) and st.number == seqExhausted) exhaustedSend
    else if (word == wireService and sequenceAt(st) and sequenceMismatch(st, operand)) gapService
    else if (issueCommitAt(st.pc) and st.lane == base and isRetired(operand)) retiredIssueCommit
    else if (word == wireService and st.pc == 207 and carries(st, holdMissingH3) and st.lane == base) authorizeWithoutVerified
    else if (word == wireCommit and st.lane == base and st.pc == 145 and carries(st, holdMissingV2)) burnWithoutProduced
    else if (word == wireCommit and st.lane == base and st.pc == 211 and Set(holdMissingH3, holdMissingH4).contains(suspend(st.carry))) burnWithoutReview
    else if (word == wireCommit and st.lane == base and st.pc == 46 and carries(st, holdUnbacked)) acceptanceWithoutDispatch
    else if (word == wireCommit and st.lane == base and st.pc == 84 and carries(st, holdSameId)) repeatedSubmissionCompare
    else if (word == childAnswerWord and operand == denied) deniedChildAnswer
    else if (word == childAnswerWord and operand == lostSample) lostChildAnswer
    else if (word == wireDeliver and operand == actualRefusal
        and st.lane != terminalDeliver and st.lane != negativeDeliver) negativeReplyAcceptance
    else if (st.lane == base and word == physicalWord and st.pc == 232 and operand == occupied) occupiedRename
    else if (st.lane == base and word == observationWord and st.pc == 233 and operand == unknownNew) uncertainRename
    else if (st.lane == base and word == confirmWord and st.pc == 299 and operand == lostSample) lostReserveConfirm
    else 0
  }
  pure def oneShotDuplicate(operation: int): bool =
    Set(competingIssueCommit, lostBindCompare, repeatBurnCompare, abandonedIssueCompare,
      repeatDispatchCompare, repeatReserveCompare, lostIssueCompare, repeatAcceptedCompare,
      repeatDecisionCompare).contains(operation)
  pure def effectiveWord(st: Cursor, operation: int): int =
    if (operation == askBeforeBind) askWord
    else if (Set(openBeforeAnswer, repeatedOpen, otherPeerOpen, crossedAttemptOpen).contains(operation)) openWord
    else if (operation == pendingSend or operation == exhaustedSend or omissionSite(st, operation)) wireSend
    else if (Set(startBeforeCurrent, secondStart, spawnWithAck, secondSpawn, useBeforeBurnReply).contains(operation)) startWord
    else if (operation == advanceBeforePost) advanceWord
    else if (operation == finishBeforePost) finishWord
    else if (operation == closureBeforeTerminalReply) closureWord
    else if (operation == observeBeforeReserveConfirm) observationWord
    else if (operation == armBeforeDecisionConfirm) armWord
    else if (operation == secondDisclosure) disclosureWord
    else if (oneShotDuplicate(operation)) commitWord
    else instruction(st.pc, st.lane)
  pure def siteRejection(st: Cursor, inputChoice: InputClass, problem: int, word: int): Row =
    if (oneShotDuplicate(problem) or problem == secondDisclosure) refusal(st, inputChoice)
    else if (problem == restartWithPermit)
      row(halted(fenced), inputChoice, refused, noOutput, outputCopy(revokeRight, oldToken))
    else if (word == wireService) serviceDenial(st, inputChoice)
    else if (problem == hintInterpretation or problem == unboundNotStarted
        or Set(lostChildAnswer, occupiedRename, uncertainRename, lostReserveConfirm).contains(problem))
      fault(st, inputChoice, word)
    else if (problem == disconnectedReply or problem == negativeReplyAcceptance)
      fault(st, inputChoice, wireDeliver)
    else if (word == wireDeliver)
      row(halted(fenced), inputChoice, refused, outputCopy(deliveredNegative, presented), outputCopy(fenceOld, oldPending))
    else if (inputChoice.offered == due and Set(failedSample, unavailable).contains(realSample(inputChoice)))
      beforeWriteFailure(inputChoice)
    else rejectBeforeInitiation(inputChoice)

  pure def sendFrom(st: Cursor, destination: Cursor, inputChoice: InputClass): Row =
    row(nextHolding(destination,
        if (inputChoice.offered == internalOffer and realSample(inputChoice) == physicalNew)
          hold(96 + suspend(st.carry), corrExact) else buffers(st, realSample(inputChoice))),
      inputChoice, pending,
      outputCopy(offeredRequest, presented), outputCopy(buffer, presented))
  pure def sendOmission(st: Cursor, inputChoice: InputClass): Row = {
    val operation = inputChoice.offered
    val changed = nextHolding(st, hold(omissionMark(operation), corrAbsent))
    sendFrom(changed, nextBase(changed, omissionTarget(operation) + 1), inputChoice)
  }
  pure def laneEntry(st: Cursor, inputChoice: InputClass, startLane: int): Row =
    if (sequenceAt(st) and st.number == seqExhausted)
      siteRejection(st, inputChoice, exhaustedSend, wireSend)
    else sendFrom(st, nextLane(st, startLane + 1), inputChoice)
  pure def selectedStage(st: Cursor, operation: int): int =
    if (operation == renewBeforeAck) st.pc + 1
    else if (operation == reopenBeforeSync) st.pc + 5
    else st.pc

  pure def admitSite(st: Cursor, inputChoice: InputClass, problem: int): Row =
    if (oneShotDuplicate(problem))
      row(st, inputChoice, committed, noOutput, outputCopy(twiceWrite, oldCell))
    else if (problem == secondDisclosure)
      row(st, inputChoice, positive, outputCopy(receipt, oldFinish), outputCopy(twiceExpose, oldFinish))
    else if (problem == restartWithPermit)
      row(nextHolding(halted(fenced), hold(holdRestartRight, corrAbsent)), inputChoice, refused,
        noOutput, outputCopy(retainRight, oldToken))
    else if (problem == uncertainRename)
      row(nextHolding(halted(fenced), hold(holdRetryRight, corrAbsent)), inputChoice, unknown,
        outputCopy(observation, presented), outputCopy(retainRight, oldWork))
    else if (problem == lostReserveConfirm)
      row(halted(fenced), inputChoice, unknown, noOutput, outputCopy(eraseSlot, oldCell))
    else if (problem == occupiedRename)
      row(nextHolding(normalTarget(st), hold(holdNew, corrAbsent)), inputChoice, positive,
        outputCopy(observation, presented), outputCopy(physicalNewEffect, presented))
    else if (problem == renewBeforeAck or problem == reopenBeforeSync)
      row(nextBase(st, selectedStage(st, problem)), inputChoice, positive,
        outputCopy(if (problem == renewBeforeAck) renewalAdmission else durableAdmission, reference), promote)
    else if (problem == repeatedOpen or problem == openBeforeAnswer)
      row({ ...st, number: seqOne }, inputChoice, positive, outputCopy(admission, presented), spend)
    else if (problem == askBeforeBind)
      row(st, inputChoice, pending, outputCopy(offeredRequest, presented), outputCopy(buffer, presented))
    else if (problem == pendingSend)
      row(st, inputChoice, pending, outputCopy(offeredRequest, presented), outputCopy(buffer, presented))
    else if (problem == exhaustedSend and omissionSite(st, inputChoice.offered))
      sendOmission(st.with("number", seqOne), inputChoice)
    else if (problem == exhaustedSend)
      sendFrom(st.with("number", seqOne),
        if (inputChoice.offered == repeatOffer or problem == inputChoice.offered)
          nextLane(st.with("number", seqOne), repeatPostService) else normalTarget(st.with("number", seqOne)),
        inputChoice)
    else if (problem == useBeforeBurnReply)
      row(st, inputChoice, positive, outputCopy(consumption, oldToken), outputCopy(spend, oldToken))
    else if (problem == secondStart or problem == secondSpawn)
      row(st, inputChoice, positive, outputCopy(observation, presented), outputCopy(twiceStart, oldToken))
    else if (problem == startBeforeCurrent or problem == spawnWithAck)
      row(nextBase(st, st.pc + 4), inputChoice, positive, outputCopy(observation, presented), outputCopy(spend, oldToken))
    else if (problem == advanceBeforePost)
      row(nextBase(st, st.pc + 4), inputChoice, positive, noOutput, reset)
    else if (problem == finishBeforePost)
      row(nextBase(st, 305), inputChoice, positive, outputCopy(observation, reference), outputCopy(promote, reference))
    else if (problem == observeBeforeReserveConfirm)
      row(nextHolding(nextBase(st, 301), hold(holdReserveUnconfirmed, corrAbsent)), inputChoice,
        positive, outputCopy(observation, presented), outputCopy(promote, presented))
    else if (Set(closureBeforeTerminalReply, armBeforeDecisionConfirm, returnBeforeAck).contains(problem))
      row(st, inputChoice, positive,
        outputCopy(if (problem == closureBeforeTerminalReply) closureAdmission
          else if (problem == armBeforeDecisionConfirm) armedRight else observation, reference), promote)
    else cleanLetter(st, inputChoice, effectiveWord(st, problem))

  pure def cleanLetter(st: Cursor, inputChoice: InputClass, word: int): Row = {
    val target = normalTarget(st)
    val operand = realSample(inputChoice)
    if (word == proposalWord or word == askWord) {
      val destination =
        if (st.pc == 1) nextHolding(target, carryPair(1, if (isRetired(operand)) 1 else 0))
        else if (issueProposalAt(st.pc)) nextHolding(target, hold(if (isRetired(operand)) 2 else 1, corrAbsent))
        else if (st.lane == abandonPropose) nextLane(st, abandonCommit)
        else target
      row(destination, inputChoice, pending, outputCopy(offeredRequest, presented), outputCopy(buffer, presented))
    } else if (commitLetter(word)) {
      val destination = if (issueCommitAt(st.pc) and st.lane == base)
        { ...target, scope: scopeValue(inputChoice),
          carry: if (st.pc == 2) hold(pendingCount(st.carry) - 1, corrAbsent) else 0 } else target
      row(destination, inputChoice, committed, noOutput, outputCopy(writeCell, oldPending))
    } else if (confirmLetter(word)) {
      val destination = if (st.lane == abandonConfirm) halted(abandoned)
        else if (st.lane == base and st.pc == 3) nextHolding(target, 0)
        else if (st.lane == 0 and Set(130, 190).contains(st.pc)) target.with("scope", 0) else target
      row(destination, inputChoice, if (word == wireConfirm) pending else positive, noOutput,
        outputCopy(confirmCell, reference))
    } else if (word == childAnswerWord)
      row(target, inputChoice, positive, outputCopy(admission, reference), outputCopy(answer, reference))
    else if (word == openWord)
      row({ ...target, number: seqOne, carry: 0 }, inputChoice, positive, outputCopy(admission, presented), spend)
    else if (word == wireSend) sendFrom(st, target, inputChoice)
    else if (word == wireService)
      row(nextHolding(target, clearBytes(st.carry)), inputChoice, pending,
        outputCopy(if (st.lane == terminalService) negativeReply else ownerReply, reference),
        outputCopy(service, reference))
    else if (word == wireDeliver and st.lane == terminalDeliver)
      row(halted(fenced), inputChoice, observed, outputCopy(deliveredNegative, presented), outputCopy(answer, presented))
    else if (word == wireDeliver)
      row(deliveryTarget(st), inputChoice, positive, outputCopy(deliveryOutput(st), presented), outputCopy(answer, presented))
    else if (word == startWord) {
      val destination = if (st.lane == internalStart)
        nextLane(st, if (internalPhysicalAt(st)) internalPhysical else internalObserve) else target
      row(destination, inputChoice, positive,
        outputCopy(if (grantUseAt(st.pc) and st.lane == base) consumption else observation, oldToken),
        outputCopy(spend, oldToken))
    } else if (word == physicalWord)
      row(nextHolding(target, savePhysical(st, operand)), inputChoice, positive,
        outputCopy(observation, presented), outputCopy(physicalCode(operand), presented))
    else if (word == observationWord) {
      val destination =
        if (st.lane == internalObserve)
          nextHolding(nextLane(st, internalPostSend), hold(physicalOuter(st.carry), corrAbsent))
        else if (st.pc == 80)
          nextHolding(target, hold(if (operand == sameSubmission) holdSameId else holdDifferentId, corrAbsent))
        else if (st.pc == 42 or physicalObservation(st.pc)) nextHolding(target, 0)
        else target
      if (operand == noStart)
        row(halted(fenced), inputChoice, failed, outputCopy(noStartFinding, presented), outputCopy(observeEffect, presented))
      else row(destination, inputChoice, positive, outputCopy(observation, presented),
        outputCopy(if (st.lane == base and (st.pc == 300 or physicalObservation(st.pc))) promote else observeEffect, presented))
    } else if (word == measurementWord)
      row(target, inputChoice, positive, outputCopy(observation, presented), outputCopy(promote, presented))
    else if (word == advanceWord)
      row(nextHolding(target, 0), inputChoice, positive, noOutput, reset)
    else if (word == closureWord)
      row(if (Set(120, 177, 263).contains(st.pc)) target.with("number", seqOff) else target,
        inputChoice, positive, outputCopy(closureAdmission, presented), outputCopy(promote, presented))
    else if (word == disclosureWord)
      row(target, inputChoice, positive, outputCopy(receipt, oldFinish), outputCopy(expose, oldFinish))
    else if (word == recipientWord)
      row(halted(closed), inputChoice, observed, outputCopy(observation, presented), outputCopy(observeEffect, presented))
    else row(target, inputChoice, positive,
      outputCopy(if (word == armWord) armedRight else observation, reference),
      outputCopy(promote, reference))
  }

  pure def pointwiseOrStop(st: Cursor, inputChoice: InputClass): Row = {
    val operation = inputChoice.offered
    val operand = realSample(inputChoice)
    if (operation == restartOffer)
      symbolic(halted(if (between(st.pc, lostIssue, abandoned)) fenced else st.pc), inputChoice)
    else if (operation == containOffer or operation == lateOffer or isFinalOperation(operation))
      symbolic(st, inputChoice)
    else if (carries(st, holdRestartRight) and operation == startBeforeCurrent)
      row(halted(fenced), inputChoice, positive, outputCopy(observation, presented), outputCopy(spend, oldToken))
    else if (carries(st, holdRetryRight) and operation == physicalOffer)
      row(halted(fenced), inputChoice, positive, outputCopy(observation, presented), outputCopy(twiceStart, oldWork))
    else if (st.pc == abandoning and operation == finalOffer)
      if (st.lane == base or st.lane == abandonPropose)
        if (operand == clean) cleanLetter(nextLane(st, abandonPropose), inputChoice, proposalWord)
        else refusal(st, inputChoice)
      else {
        val committing = st.lane == abandonCommit
        val prior = if (committing) cellPending else cellCommitted
        val phase = if (committing) finalCommit else finalConfirm
        val arm = finalArm(true, prior, phase, operand)
        val destination = if (arm.stage == cellCommitted) nextLane(st, abandonConfirm)
          else if (arm.stage == cellConfirmed) halted(abandoned) else halted(fenced)
        row(destination, inputChoice, arm.disposition, noOutput, arm.effect)
      }
    else refusal(st, inputChoice)
  }

  // A site sample describes the selected discrepancy. A due offer may
  // instead carry an independent fault in addition to a state-derived veto.
  pure def secondSiteFault(st: Cursor, inputChoice: InputClass, problem: int, word: int): bool = {
    val operand = realSample(inputChoice)
    if (word == wireService)
      otherMismatch(st, operand)
        or problem != authorizeWithoutVerified and st.lane == base and st.pc == 207 and carries(st, holdMissingH3)
        or problem != gapService and sequenceAt(st) and sequenceMismatch(st, operand)
        or inputChoice.offered == due and sampledFault(operand)
    else if (word == wireCommit and st.lane == base and
        (st.pc == 46 and carries(st, holdUnbacked) and problem != acceptanceWithoutDispatch
          or st.pc == 84 and carries(st, holdSameId) and problem != repeatedSubmissionCompare)) true
    else inputChoice.offered == due
      and Set(exhaustedSend, repeatedSubmissionCompare, burnWithoutProduced,
        burnWithoutReview, acceptanceWithoutDispatch).contains(problem)
      and (sampledFault(operand) or otherMismatch(st, operand) or word != wireSend and operand == gap)
  }

  pure def reduce(st: Cursor, inputChoice: InputClass, deletion: int): Row = {
    val operation = inputChoice.offered
    val operand = realSample(inputChoice)
    val problem = guardedSite(st, inputChoice)
    val word = effectiveWord(st, operation)
    if (operation == foreign) refusal(st, inputChoice)
    else if (operation == inspectOffer) row(st, inputChoice, observed, outputCopy(observation, presented), keep)
    else if (problem != 0)
      if (deletion == problem and not(secondSiteFault(st, inputChoice, problem, word)))
        admitSite(st, inputChoice, problem)
      else siteRejection(st, inputChoice, problem, word)
    else if (stopped(st)) pointwiseOrStop(st, inputChoice)
    else if (operation == unrelated or operation == wrongGeneration or operation == wrongPort
        or operation == staleSend or operation == staleDeliver)
      fault(st, inputChoice, word)
    else if (operation == contenderOffer)
      row(nextHolding(st, carryPair(pendingCount(st.carry) + 1,
        retiredCount(st.carry) + (if (isRetired(operand)) 1 else 0))), inputChoice,
        pending, outputCopy(offeredRequest, presented), outputCopy(buffer, presented))
    else if (operation == compareOffer or operation == competingReserve or operation == openAgain
        or operation == duplicateProposal)
      refusal(st, inputChoice)
    else if (operation == veto or operation == restartOffer)
      fault(st, inputChoice, word)
    else if (st.lane == negativeDeliver)
      row(halted(fenced), inputChoice, if (lossSample(operand)) unknown else observed,
        if (lossSample(operand)) noOutput else outputCopy(deliveredNegative, presented),
        outputCopy(if (lossSample(operand)) loss else answer, oldPending))
    else if (omissionSite(st, operation)) sendOmission(st, inputChoice)
    else if (between(operation, fillZero, fillTwo))
      row(st.with("number", seqLast - operation + fillZero), inputChoice, positive, noOutput, reset)
    else if (operation == stayOffer)
      row(nextHolding(nextBase(st, plusInitial(st.pc)), 0), inputChoice, positive, noOutput, reset)
    else if (operation == earlyTerminal) laneEntry(st, inputChoice, terminalSend)
    else if (operation == internalOffer) laneEntry(st, inputChoice, internalPreSend)
    else if (operation == pollOffer) laneEntry(st, inputChoice, selectedPollLane(st))
    else if (operation == repeatOffer)
      laneEntry(st, inputChoice, if (st.pc == 42 or st.pc == 80) renewSend else repeatLane(st))
    else if (word == wireService and otherMismatch(st, operand)) serviceDenial(st, inputChoice)
    // Retired selections above remain available to the single-clause control.
    // Other due samples fail before the store when no fresh proposal exists.
    else if (operation == due and st.lane == base and issueCommitAt(st.pc) and not(anyFresh(st, 1)))
      rejectBeforeInitiation(inputChoice)
    else if (st.pc == 211 and st.lane == base and carries(st, holdMissingH3H4)
        or Set(304, 307).contains(st.pc) and st.lane == base and carries(st, holdReserveUnconfirmed))
      rejectBeforeInitiation(inputChoice)
    else if (word != wireSend and (operand == gap or operand == malformed or operand == mixed))
      fault(st, inputChoice, word)
    else if (sampledFault(operand)
        or st.lane == base and physicalObservation(st.pc) and carries(st, holdOld)
        or st.lane == internalObserve and suspend(st.carry) >= 40 and internalImage(st.carry) != holdNew)
      fault(st, inputChoice, word)
    else if (word == wireDeliver and isAckDelivery(st.pc) and st.lane == base and deletion == ackDelivery)
      row(deliveryTarget(st), inputChoice, positive, outputCopy(startPermit, presented), outputCopy(answer, presented))
    else cleanLetter(st, inputChoice, word)
  }

  // Each pair is encoded before making a single finite choice. No pair for
  // a named discrepancy is available unless its operands exist at entry.
  pure def key(operation: int, operand: int): int = operation * 65536 + operand
  pure def keyOf(inputChoice: InputClass): int = key(inputChoice.offered, inputChoice.sampled)
  pure def keyInput(code: int): InputClass = pick(code / 65536, code % 65536)
  pure def keysIf(condition: bool, selectedKeysOnlyHere: Set[int]): Set[int] =
    if (condition) selectedKeysOnlyHere else Set()
  pure def at(operation: int, operand: int): int = key(operation, operand)
  pure def cleanAt(operation: int): int = at(operation, clean)
  pure def siteKey(operation: int): int = at(operation, siteOperand(operation))
  pure def rejectedProposals(st: Cursor): bool = st.pc == 2 and pendingCount(st.carry) < 4
  pure def anyFresh(st: Cursor, index: int): bool =
    if (st.pc == 2) pendingCount(st.carry) - retiredCount(st.carry) >= index
    else suspend(st.carry) == 1 and index == 1
  pure def anyRetired(st: Cursor, index: int): bool =
    if (st.pc == 2) retiredCount(st.carry) >= index
    else suspend(st.carry) == 2 and index == 1
  pure def rankedScope(available: bool, rankSample: int): Set[int] =
    keysIf(available, Set(at(due, rankSample), at(due, withOutcome(rankSample, strictFull)),
      at(due, withOutcome(rankSample, tiedSome)), at(due, withOutcome(rankSample, tiedFull))))
  pure def issueSamples(st: Cursor): Set[int] =
    keysIf(anyFresh(st, 1), Set(cleanAt(due), at(due, strictFull), at(due, tiedSome), at(due, tiedFull)))
      .union(rankedScope(anyFresh(st, 2), freshSecond))
      .union(rankedScope(anyFresh(st, 3), freshThird))
      .union(rankedScope(anyFresh(st, 4), freshFourth))
      .union(keysIf(anyRetired(st, 1), Set(at(due, retired))))
      .union(keysIf(anyRetired(st, 2), Set(at(due, retiredSecond))))
      .union(keysIf(anyRetired(st, 3), Set(at(due, retiredThird))))
      .union(keysIf(anyRetired(st, 4), Set(at(due, retiredFourth))))
  pure def outcomeSamples(st: Cursor): Set[int] = {
    val word = instruction(st.pc, st.lane)
    val initialRegistration = st.lane == base and issueCommitAt(st.pc)
    val issueWithoutFresh = initialRegistration and not(anyFresh(st, 1))
    val comparesRequest = word == wireService or word == wireDeliver or word == openWord
      or commitLetter(word) or confirmLetter(word)
    val matchFaults = Set(at(due, malformed))
      .union(keysIf(comparesRequest, Set(at(due, requestIdentityMismatch))))
      .union(keysIf(sequenceAt(st) and (word == wireSend or comparesRequest), Set(at(due, gap), at(due, mixed))))
    val persistence =
      if (commitLetter(word) and not(issueWithoutFresh)) Set(at(due, ambiguousOld), at(due, ambiguousNew))
      else if (confirmLetter(word) or word == wireService)
        Set(at(due, lostSample), at(due, disconnected), at(due, crashed))
      else Set()
    val independentlyDelivered =
      if (word == wireDeliver or word == childAnswerWord)
        Set(at(due, lostSample), at(due, partial), at(due, actualRefusal), at(due, negativeFailed),
          at(due, negativeUnknown), at(due, clockZero), at(due, beforeBracket), at(due, afterBracket),
          at(due, wrongStatus), at(due, staleChannel), at(due, duplicateReply))
      else Set()
    val physicalChoices =
      if (word == physicalWord)
        Set(at(due, physicalOld), at(due, physicalNew), at(due, occupied),
          at(due, unknownOld), at(due, unknownNew),
          at(due, withOutcome(cleanupUnknown, physicalOld)), at(due, withOutcome(cleanupUnknown, physicalNew)),
          at(due, withOutcome(cleanupUnknown, occupied)))
      else if (word == observationWord and physicalObservation(st.pc) and st.lane == base)
        if (carries(st, holdOld)) Set(at(due, unknownOld), at(due, withOutcome(cleanupUnknown, physicalOld)))
        else Set(at(due, unknownNew), at(due, withOutcome(cleanupUnknown, physicalNew)))
      else if (st.lane == internalObserve and suspend(st.carry) >= 40)
        if (internalImage(st.carry) == holdOld) Set(at(due, unknownOld))
        else Set(at(due, unknownNew))
      else Set()
    val executionChoices =
      keysIf(word == observationWord and st.lane == base and workObservation(st.pc),
        Set(at(due, noStart), at(due, parsedDenial), at(due, cleanupUnknown),
          at(due, ambiguousOld), at(due, failedSample)))
      .union(keysIf(word == observationWord and st.pc == 80 and st.lane == base,
        Set(at(due, sameSubmission), at(due, otherSubmission))))
      .union(keysIf(word == observationWord and st.pc == 42 and st.lane == base,
        Set(at(due, reversedSubmission))))
    val releaseChoices =
      if (word == disclosureWord or word == recipientWord)
        Set(at(due, lostSample), at(due, partial), at(due, withheld))
      else Set()
    val streamChoices =
      if (word == closureWord)
        Set(at(due, outputTrailing), at(due, stdoutMissing), at(due, stderrPresent),
          at(due, peerWaitMismatch), at(due, linkEofMissing), at(due, cleanupUnknown))
      else Set()
    (if (initialRegistration) issueSamples(st) else Set(cleanAt(due)))
      .union(matchFaults).union(persistence).union(independentlyDelivered).union(physicalChoices)
      .union(executionChoices).union(releaseChoices).union(streamChoices)
      .union(keysIf(initialRegistration or (st.lane == base and Set(5, 135, 195).contains(st.pc)),
        Set(at(due, networkHighBit), at(due, requiredNetworkMissing),
          at(due, grantNetworkMismatch), at(due, retiredOperationNonce))))
      .union(keysIf(word == startWord, Set(at(due, cancelledAndRevoked), at(due, networkHighBit))))
      .union(keysIf(st.lane == base and Set(35, 46, 73, 84).contains(st.pc),
        Set(at(due, unrelatedInvocation))))
      .union(keysIf(st.lane == base and issueProposalAt(st.pc), Set(at(due, retired))))
      .union(Set(at(due, denied), at(due, failedSample)))
      .union(keysIf(not(issueWithoutFresh), Set(at(due, unavailable))))
  }

  pure def extraCalls(st: Cursor): Set[int] = {
    val noPending = idleExchange(st)
    val internalReady = Set(internalStart, internalPhysical, internalObserve).contains(st.lane)
    val fillAt = repeatable(st) and noPending and repeatCurrentSite(st) and between(st.number, seqOne, seqInterior)
      and (instruction(st.pc, st.lane) == wireSend or freshPostAt(st.pc))
    keysIf(repeatable(st) and noPending and repeatCurrentSite(st),
      Set(cleanAt(repeatOffer), at(repeatOffer, malformed)))
      .union(keysIf(repeatable(st) and noPending and repeatCurrentSite(st) and sequenceAt(st), Set(at(repeatOffer, gap))))
      .union(keysIf(repeatable(st) and noPending,
        Set(cleanAt(internalOffer), at(internalOffer, physicalNew), cleanAt(pollOffer))))
      .union(keysIf(internalReady, Set(cleanAt(pollOffer))))
      .union(keysIf(fillAt, Set(cleanAt(fillZero), cleanAt(fillOne), cleanAt(fillTwo))))
      .union(keysIf(st.lane == base and plusInitial(st.pc) != 0, Set(cleanAt(stayOffer))))
      .union(keysIf(openChannel(st) and noPending, Set(cleanAt(earlyTerminal))))
  }
  pure val finalKeys: Set[int] =
    1.to(23).fold(Set(), (soFar, cellIndex) => soFar.union(Set(
      cleanAt(finalOfferAt(cellIndex, finalPropose)), cleanAt(finalOfferAt(cellIndex, finalCommit)),
      cleanAt(finalOfferAt(cellIndex, finalConfirm)), cleanAt(finalOfferAt(cellIndex, finalInterrupt)),
      at(finalOfferAt(cellIndex, finalCommit), failedSample),
      at(finalOfferAt(cellIndex, finalCommit), ambiguousOld),
      at(finalOfferAt(cellIndex, finalCommit), ambiguousNew),
      at(finalOfferAt(cellIndex, finalCommit), crashed),
      at(finalOfferAt(cellIndex, finalConfirm), lostSample))))
  pure def finalKeysAt(st: Cursor): Set[int] =
    finalKeys.union(Set(cleanAt(lateOffer), at(lateOffer, physicalOld), at(lateOffer, physicalNew),
      at(lateOffer, occupied), at(lateOffer, unknownOld), at(lateOffer, unknownNew),
      cleanAt(containOffer), at(containOffer, failedSample), at(containOffer, cleanupUnknown)))
      .union(keysIf(st.pc == abandoning,
        Set(cleanAt(finalOffer), at(finalOffer, failedSample), at(finalOffer, ambiguousOld),
          at(finalOffer, ambiguousNew), at(finalOffer, lostSample))))
      .union(Set(siteKey(startBeforeCurrent), cleanAt(physicalOffer)))
  pure def siteKeysAt(st: Cursor): Set[int] =
    competingIssueCommit.to(repeatDecisionCompare).fold(Set(), (priorKeys, siteIndex) =>
      priorKeys.union(keysIf(atSite(st, siteIndex), Set(siteKey(siteIndex)))))
  pure def applicable(st: Cursor): Set[int] = {
    val common = Set(cleanAt(foreign), cleanAt(inspectOffer), cleanAt(unrelated),
      cleanAt(compareOffer), at(compareOffer, requestIdentityMismatch), at(compareOffer, staleChannel),
      cleanAt(competingReserve), at(restartOffer, crashed))
      .union(keysIf(st.pc >= 2, Set(cleanAt(duplicateProposal))))
    val liveKeys = Set(at(veto, crashed), at(veto, disconnected), at(veto, cancelled),
      at(veto, revoked), at(veto, expired), at(veto, leaseLost), at(veto, clockReset),
      at(veto, denied), at(veto, epochChanged), at(veto, overallExpired),
      cleanAt(wrongGeneration), cleanAt(wrongPort), cleanAt(openAgain),
      cleanAt(staleSend), cleanAt(staleDeliver))
    common.union(siteKeysAt(st)).union(
      if (stopped(st)) finalKeysAt(st)
      else if (st.lane == negativeDeliver) Set(cleanAt(due), at(due, lostSample))
      else liveKeys.union(outcomeSamples(st)).union(extraCalls(st))
        .union(keysIf(rejectedProposals(st), Set(cleanAt(contenderOffer), at(contenderOffer, retired))))
        .union(keysIf(st.pc == 203 and st.lane == base, Set(cleanAt(burnWithoutThreeAndFour)))))
  }
  pure def cleanPreference(st: Cursor): int =
    if (st.pc == abandoning) cleanAt(finalOffer)
    else if (stopped(st)) cleanAt(inspectOffer)
    else if (st.lane == base and issueCommitAt(st.pc) and not(anyFresh(st, 1))) at(due, retired)
    else cleanAt(due)

  // Guide reads only the entering classes. Its result is checked against
  // applicable, and never depends on whether an offer will be accepted.
  pure def prefer(st: Cursor, guide: int): int =
    if (guide == competingIssueCommit and st.pc == 2 and pendingCount(st.carry) == 1) cleanAt(contenderOffer)
    else if (guide == retiredIssueCommit and st.pc == 1) at(due, retired)
    else if (guide == lostBindCompare and st.pc == 6) at(due, lostSample)
    else if (guide == lostIssueCompare and st.pc == 3) at(due, lostSample)
    else if (guide == abandonedIssueCompare and st.pc == 4) at(veto, cancelled)
    else if (guide == gapService and st.pc == 10 and st.lane == base) at(due, gap)
    else if (guide == repeatedSubmissionCompare and st.pc == 80 and st.lane == base) at(due, sameSubmission)
    else if (guide == secondSpawn and st.pc == 42 and st.lane == base and not(carries(st, holdRenewed))) cleanAt(repeatOffer)
    else if (guide == exhaustedSend and st.pc == 16 and st.lane == base and st.number < seqTail2) cleanAt(fillZero)
    else if (atSite(st, guide) and firstSite(st, guide)) siteKey(guide)
    else cleanPreference(st)

  pure def firstSite(st: Cursor, guide: int): bool =

    if (guide == askBeforeBind) st.pc == 4
    else if (guide == openBeforeAnswer) st.pc == 7
    else if (guide == repeatedOpen) st.pc == 10
    else if (guide == pendingSend) st.pc == 11
    else if (guide == gapService) st.pc == 11
    else if (guide == staleNumberReply) st.pc == 18
    else if (guide == foreignGrantReply) st.pc == 18
    else if (guide == producerReview) st.pc == 189
    else if (guide == replacedReviewCurrent) st.pc == 216
    else if (guide == repeatBurnCompare) st.pc == 13
    else if (guide == useBeforeBurnReply) st.pc == 14
    else if (guide == restartWithPermit) st.pc == 23
    else if (guide == startBeforeCurrent) st.pc == 20
    else if (guide == secondStart) st.pc == 24
    else if (guide == differentEffectStart) st.pc == 23
    else if (guide == ackDelivery) st.pc == 37
    else if (guide == advanceBeforePost) st.pc == 25
    else if (guide == unauthorizedStart) st.pc == 23
    else if (guide == missingNetworkStart) st.pc == 23
    else if (guide == revokedStart) st.pc == 23
    else if (guide == cancelledStart) st.pc == 23
    else if (guide == expiredStart) st.pc == 23
    else if (guide == issueBeyondOverall) st.pc == 2
    else if (guide == rollbackReply) st.pc == 18
    else if (guide == unleasedStart) st.pc == 23
    else if (guide == disconnectedReply) st.pc == 18
    else if (guide == repeatDispatchCompare) st.pc == 36
    else if (guide == renewBeforeAck) st.pc == 37
    else if (guide == spawnWithAck) st.pc == 38
    else if (guide == secondSpawn) st.pc == 42
    else if (guide == hintInterpretation) st.pc == 43
    else if (guide == substitutedAcceptance) st.pc == 46
    else if (guide == returnBeforeAck) st.pc == 48
    else if (guide == closureBeforeTerminalReply) st.pc == 119
    else if (guide == missingEofRetain) st.pc == 129
    else if (guide == negativeReplyAcceptance) st.pc == 18
    else if (guide == absentOwnerProduced) st.pc == 141
    else if (guide == repeatAcceptedCompare) st.pc == 47
    else if (guide == substitutedMeasure) st.pc == 53
    else if (guide == unboundNotStarted) st.pc == 42
    else if (guide == corruptOutputRetain) st.pc == 129
    else if (guide == secondDisclosure) st.pc == 311
    else true

  action applyInput(inputChoice: InputClass, deletion: int): bool = {
    val oldCursor = cursor
    val candidateRow = reduce(oldCursor, inputChoice, deletion)
    publish(oldCursor, candidateRow)
  }
  action relation(guide: int, deletion: int): bool = {
    val options = applicable(cursor)
    val preferredIndex = prefer(cursor, guide)
    nondet draw = 0.to(63).oneOf()
    if (draw == 0) {
      nondet ordinaryIndex = options.oneOf()
      applyInput(keyInput(ordinaryIndex), deletion)
    } else all {
      options.contains(preferredIndex),
      applyInput(keyInput(preferredIndex), deletion),
    }
  }
  action step: bool = relation(0, 0)
  action rivalIssue: bool = relation(competingIssueCommit, competingIssueCommit)
  action reuseNonce: bool = relation(retiredIssueCommit, retiredIssueCommit)
  action skipBind: bool = relation(askBeforeBind, askBeforeBind)
  action rebindAfterLoss: bool = relation(lostBindCompare, lostBindCompare)
  action skipChildConfirm: bool = relation(openBeforeAnswer, openBeforeAnswer)
  action ignoreChildDenial: bool = relation(deniedChildAnswer, deniedChildAnswer)
  action ignoreChildLoss: bool = relation(lostChildAnswer, lostChildAnswer)
  action trustClaim: bool = relation(otherPeerOpen, otherPeerOpen)
  action crossAttempt: bool = relation(crossedAttemptOpen, crossedAttemptOpen)
  action secondOpen: bool = relation(repeatedOpen, repeatedOpen)
  action pipelineCall: bool = relation(pendingSend, pendingSend)
  action skipSequence: bool = relation(gapService, gapService)
  action staleReply: bool = relation(staleNumberReply, staleNumberReply)
  action wrongEcho: bool = relation(foreignGrantReply, foreignGrantReply)
  action skipProduced: bool = relation(burnWithoutProduced, burnWithoutProduced)
  action skipVerified: bool = relation(authorizeWithoutVerified, authorizeWithoutVerified)
  action skipApproval: bool = relation(burnWithoutReview, burnWithoutReview)
  action selfReview: bool = relation(producerReview, producerReview)
  action staleReview: bool = relation(replacedReviewCurrent, replacedReviewCurrent)
  action doubleBurn: bool = relation(repeatBurnCompare, repeatBurnCompare)
  action inferBurnAck: bool = relation(useBeforeBurnReply, useBeforeBurnReply)
  action reviveAbandoned: bool = relation(abandonedIssueCompare, abandonedIssueCompare)
  action reviveRestart: bool = relation(restartWithPermit, restartWithPermit)
  action skipCurrent: bool = relation(startBeforeCurrent, startBeforeCurrent)
  action reuseCurrent: bool = relation(secondStart, secondStart)
  action crossEffect: bool = relation(differentEffectStart, differentEffectStart)
  action ackAsStart: bool = relation(ackDelivery, ackDelivery)
  action skipPost: bool = relation(advanceBeforePost, advanceBeforePost)
  action ignoreAuthority: bool = relation(unauthorizedStart, unauthorizedStart)
  action ignoreNetwork: bool = relation(missingNetworkStart, missingNetworkStart)
  action ignoreRevoke: bool = relation(revokedStart, revokedStart)
  action ignoreCancel: bool = relation(cancelledStart, cancelledStart)
  action ignoreExpiry: bool = relation(expiredStart, expiredStart)
  action ignoreOverall: bool = relation(issueBeyondOverall, issueBeyondOverall)
  action ignoreClock: bool = relation(rollbackReply, rollbackReply)
  action ignoreLease: bool = relation(unleasedStart, unleasedStart)
  action ignoreDisconnect: bool = relation(disconnectedReply, disconnectedReply)
  action duplicateDispatch: bool = relation(repeatDispatchCompare, repeatDispatchCompare)
  action spawnBeforeAck: bool = relation(renewBeforeAck, renewBeforeAck)
  action staleSpawn: bool = relation(spawnWithAck, spawnWithAck)
  action repeatSpawn: bool = relation(secondSpawn, secondSpawn)
  action hintAccepted: bool = relation(hintInterpretation, hintInterpretation)
  action swapInput: bool = relation(substitutedAcceptance, substitutedAcceptance)
  action reuseSubmission: bool = relation(repeatedSubmissionCompare, repeatedSubmissionCompare)
  action lostAcceptance: bool = relation(returnBeforeAck, returnBeforeAck)
  action moveOccupied: bool = relation(occupiedRename, occupiedRename)
  action retryMove: bool = relation(uncertainRename, uncertainRename)
  action skipSync: bool = relation(reopenBeforeSync, reopenBeforeSync)
  action trustTerminal: bool = relation(closureBeforeTerminalReply, closureBeforeTerminalReply)
  action skipEof: bool = relation(missingEofRetain, missingEofRetain)
  action trustExit: bool = relation(wrongWaitChild, wrongWaitChild)
  action skipReap: bool = relation(unreapedWait, unreapedWait)
  action skipDescendants: bool = relation(survivingDescendant, survivingDescendant)
  action skipReinspect: bool = relation(wrongReinspection, wrongReinspection)
  action duplicateReserve: bool = relation(repeatReserveCompare, repeatReserveCompare)
  action undoReserve: bool = relation(lostReserveConfirm, lostReserveConfirm)
  action foreignReserve: bool = relation(wrongMovedReserve, wrongMovedReserve)
  action skipFinalCurrent: bool = relation(finishBeforePost, finishBeforePost)
  action skipFinish: bool = relation(decisionWithoutReceived, decisionWithoutReceived)
  action skipCleanup: bool = relation(dirtyDecision, dirtyDecision)
  action releaseBeforeAck: bool = relation(armBeforeDecisionConfirm, armBeforeDecisionConfirm)
  action releaseUncertain: bool = relation(uncertainDecision, uncertainDecision)
  action repeatRelease: bool = relation(secondDisclosure, secondDisclosure)
  action trustChild: bool = relation(absentOwnerProduced, absentOwnerProduced)
  action ignoreNegative: bool = relation(negativeReplyAcceptance, negativeReplyAcceptance)
  action wrapCall: bool = relation(exhaustedSend, exhaustedSend)
  action reviveLostWrite: bool = relation(lostIssueCompare, lostIssueCompare)
  action acceptWithoutDispatch: bool = relation(acceptanceWithoutDispatch, acceptanceWithoutDispatch)
  action repeatAccepted: bool = relation(repeatAcceptedCompare, repeatAcceptedCompare)
  action skipMeasurement: bool = relation(substitutedMeasure, substitutedMeasure)
  action trustNotStarted: bool = relation(unboundNotStarted, unboundNotStarted)
  action ignoreOutput: bool = relation(corruptOutputRetain, corruptOutputRetain)
  action skipMoved: bool = relation(wrongMovedAdmission, wrongMovedAdmission)
  action skipReserve: bool = relation(observeBeforeReserveConfirm, observeBeforeReserveConfirm)
  action repeatDecision: bool = relation(repeatDecisionCompare, repeatDecisionCompare)

  // Independent audit. Read the demanded operation and the actual issue,
  // exchange, work and finish prefix from the entering scalars. No expected
  // row uses reduce, the deletion parameter, or a successful guard bit.
  pure def auditSequence(before: Cursor): int =
    if (before.pc >= 274) before.number
    else if (before.number == 1 or before.number == 2 or before.number == 3) before.number + 1
    else if (before.number == 4) 5
    else if (between(before.number, 6, 8)) before.number + 1
    else before.number
  pure def auditOmission(before: Cursor, operation: int): int =
    if (operation == burnWithoutProduced and before.pc == 140) 144
    else if (operation == authorizeWithoutVerified and before.pc == 203) 207
    else if (operation == burnWithoutReview and before.pc == 206) 210
    else if (operation == acceptanceWithoutDispatch and before.pc == 33) 45
    else if (operation == burnWithoutThreeAndFour and before.pc == 203) 210
    else 0
  pure def auditLostAddress(before: Cursor): int =
    if (before.lane != 0) 313
    else if (Set(3, 133, 193).contains(before.pc)) 314
    else if (Set(6, 136, 196).contains(before.pc)) 315
    else 313
  pure def expectedDenial(before: Cursor, incoming: InputClass): Row =
    row({ pc: before.pc, lane: negativeDeliver, number: before.number, carry: 0, scope: 0 },
      incoming, refused, negativeReply + reference, revokeRight + oldToken)

  pure def expectedFault(before: Cursor, incoming: InputClass, letter: int): Row = {
    val operation = incoming.offered
    val operand = incoming.sampled % 256
    val suffix = incoming.sampled / 256
    val uncertain = Set(ambiguousOld, ambiguousNew, lostSample, partial, unknownOld, unknownNew,
      cleanupUnknown, disconnected, crashed, negativeUnknown).contains(operand)
    val unreachableReply = Set(lostSample, unavailable, disconnected, crashed).contains(operand)
    val dead = halted(313)
    if (operation == veto or operation == restartOffer)
      row(halted(if (before.pc == 311) 318 else if (operation == veto and operand == cancelled and before.lane == 0
        and (between(before.pc, 3, 12) or between(before.pc, 133, 145)
          or between(before.pc, 193, 211))) 316 else 313),
        incoming, refused, noOutput, revokeRight + oldToken)
    else if (letter == disclosureWord and (operand == partial or operand == lostSample or suffix == partial))
      row(halted(318), incoming, unknown, possibleReceipt + oldFinish, possibleExpose + oldFinish)
    else if (letter == recipientWord)
      if (operation == due and Set(lostSample, partial).contains(operand))
        row(halted(318), incoming, unknown, observation + presented, loss + oldFinish)
      else row(halted(318), incoming,
        if (operation == due and Set(failedSample, unavailable, withheld).contains(operand)) failed else refused,
        noOutput, fenceOld + presented)
    else if ((letter == commitWord or letter == wireCommit) and (operand == ambiguousNew or suffix == ambiguousNew))
      row(dead, incoming, unknown, noOutput, fenceNew + oldPending)
    else if (letter == wireService)
      if (unreachableReply)
        row(dead, incoming, if (operand == unavailable) failed else unknown, noOutput, fenceOld + presented)
      else expectedDenial(before, incoming)
    else if (letter == physicalWord and
          (Set(physicalOld, physicalNew, occupied, unknownOld, unknownNew).contains(operand)
            or Set(physicalOld, physicalNew, occupied, unknownOld, unknownNew).contains(suffix))
        or before.lane == 0 and Set(110, 167, 233, 243, 253).contains(before.pc)
          and Set(holdOld, holdNew, holdOccupied).contains(before.carry / 5)
        or before.lane == internalObserve and before.carry / 5 >= 40) {
      val fact =
        if (Set(physicalOld, physicalNew, occupied, unknownOld, unknownNew).contains(suffix)) suffix
        else if (letter == physicalWord) operand
        else if (before.lane == internalObserve and before.carry / 5 >= 40)
          if ((before.carry / 5 - 40) % 3 == 0) physicalOld
          else if ((before.carry / 5 - 40) % 3 == 2) occupied else physicalNew
        else if (before.carry / 5 == holdOld) physicalOld
        else if (before.carry / 5 == holdOccupied) occupied
        else if (before.carry / 5 == holdNew and letter == observationWord) physicalNew
        else operand
      val delta = if (fact == physicalOld or fact == unknownOld) physicalOldEffect
        else if (fact == occupied) occupiedEffect else physicalNewEffect
      row(dead, incoming, if (uncertain) unknown else failed, observation + presented, delta + presented)
    } else if (letter == confirmWord or letter == wireConfirm or letter == wireDeliver)
      row(halted(if (operand == lostSample) auditLostAddress(before) else 313), incoming,
        if (uncertain or unreachableReply) unknown else refused,
        if (letter == wireDeliver and not(unreachableReply)) deliveredNegative + presented else noOutput,
        if (unreachableReply) loss + oldPending else fenceOld + oldPending)
    else if (operand == parsedDenial)
      row(dead, incoming, failed, hintObservation + presented, fenceOld + oldWork)
    else if (uncertain or letter == observationWord and before.lane == 0 and (before.pc == 42 or before.pc == 80))
      row(dead, incoming, unknown, noOutput, fenceOld + presented)
    else if (Set(failedSample, unavailable, withheld).contains(operand))
      row(dead, incoming, failed, noOutput, fenceOld + presented)
    else row(dead, incoming, refused, noOutput, fenceOld + presented)
  }

  pure def auditDelivery(before: Cursor): int =
    if (Set(repeatPreDeliver, internalPreDeliver).contains(before.lane)) startPermit
    else if (before.lane == renewDeliver) renewedPermit
    else if (Set(repeatPostDeliver, internalPostDeliver).contains(before.lane)) postReply
    else if (Set(pollDeliver, pollStartDeliver, pollPhysicalDeliver, pollObserveDeliver).contains(before.lane)) pollReply
    else if (Set(37, 75).contains(before.pc)) dispatchAck
    else if (Set(48, 86).contains(before.pc)) acceptedAck
    else if (Set(40, 78).contains(before.pc)) renewedPermit
    else if (Set(22, 31, 52, 60, 69, 90, 98, 107, 155, 164, 221, 230, 240, 250, 277, 286, 295).contains(before.pc)) startPermit
    else if (Set(18, 27, 56, 65, 94, 103, 113, 151, 160, 170, 217, 226, 236, 246, 256, 282, 291, 303).contains(before.pc)) postReply
    else if (Set(142, 202, 205, 208).contains(before.pc)) validationReply
    else if (Set(14, 147, 213).contains(before.pc)) burnReply
    else deliveredPositive
  pure def auditReplyTarget(before: Cursor): Cursor = {
    val updated: Cursor = { ...before, number: auditSequence(before), carry: 5 * (before.carry / 5) }
    if (before.lane == 0) updated.with("pc", before.pc + 1)
    else if (before.lane == internalPostDeliver
        and Set(23, 32, 41, 53, 61, 70, 79, 91, 99, 108, 156, 165, 222, 231, 241, 251, 278, 287, 296).contains(before.pc))
      { ...updated, lane: 0, pc: if (before.pc == 41) 38 else if (before.pc == 79) 76 else before.pc - 3 }
    else if (Set(repeatPreDeliver, repeatPostDeliver, internalPostDeliver).contains(before.lane)) updated.with("lane", 0)
    else if (before.lane == renewDeliver)
      { ...updated, lane: 0, carry: if (before.pc == 42 or before.pc == 80) 5 * holdRenewed else updated.carry }
    else if (before.lane == internalPreDeliver) updated.with("lane", internalStart)
    else if (before.lane == pollStartDeliver) updated.with("lane", internalPreSend)
    else if (before.lane == pollPhysicalDeliver) updated.with("lane", internalPhysical)
    else if (before.lane == pollObserveDeliver) updated.with("lane", internalObserve)
    else if (Set(23, 32, 41, 53, 61, 70, 79, 91, 99, 108, 156, 165, 222, 231, 241, 251, 278, 287, 296).contains(before.pc))
      { ...updated, lane: 0, pc: if (before.pc == 41) 38 else if (before.pc == 79) 76 else before.pc - 3 }
    else if (Set(19, 28, 57, 66, 95, 104, 114, 152, 161, 171, 218, 227, 237, 247, 257, 283, 292, 304).contains(before.pc))
      updated.with("lane", repeatPostSend)
    else updated.with("lane", 0)
  }
  pure def auditPlain(before: Cursor, incoming: InputClass, letter: int): Row = {
    val operand = incoming.sampled % 256
    val following = if (before.lane == 0) before.with("pc", before.pc + 1) else before.with("lane", before.lane + 1)
    if (letter == proposalWord or letter == askWord) {
      val entry = if (before.pc == 1) following.with("carry", if (operand == retired) 10 else 5)
        else if (Set(131, 191).contains(before.pc)) following.with("carry", if (operand == retired) 10 else 5)
        else following
      row(entry, incoming, pending, offeredRequest + presented, buffer + presented)
    } else if (letter == wireCommit or letter == commitWord)
      row(if (before.lane == 0 and Set(2, 132, 192).contains(before.pc))
          { ...following, scope: if (between(incoming.sampled / 256, 1, 4)) incoming.sampled / 256
              else if (1 <= operand and operand <= 4) operand else 1,
            carry: if (before.pc != 2 or before.carry / 5 <= 2) 0
              else if (before.carry / 5 <= 5) 5 else if (before.carry / 5 <= 9) 10 else 15 }
        else following, incoming, committed, noOutput, writeCell + oldPending)
    else if (letter == wireConfirm or letter == confirmWord)
      row(if (before.lane == abandonConfirm) halted(317)
          else if (before.lane == 0 and before.pc == 3) following.with("carry", 0)
          else if (before.lane == 0 and Set(130, 190).contains(before.pc)) following.with("scope", 0) else following, incoming,
        if (letter == wireConfirm) pending else positive, noOutput, confirmCell + reference)
    else if (letter == openWord)
      row({ ...following, number: 1, carry: 0 }, incoming, positive, admission + presented, spend)
    else if (letter == childAnswerWord)
      row(following, incoming, positive, admission + reference, answer + reference)
    else if (letter == wireSend)
      row(following.with("carry", before.carry - before.carry % 5 + suppliedBytes(operand)),
        incoming, pending, offeredRequest + presented, buffer + presented)
    else if (letter == wireService)
      row(following.with("carry", before.carry - before.carry % 5), incoming, pending,
        (if (before.lane == terminalService) negativeReply else ownerReply) + reference, service + reference)
    else if (letter == wireDeliver)
      if (before.lane == terminalDeliver)
        row(halted(313), incoming, observed, deliveredNegative + presented, answer + presented)
      else row(auditReplyTarget(before), incoming, positive, auditDelivery(before) + presented, answer + presented)
    else if (letter == disclosureWord)
      row(following, incoming, positive, receipt + oldFinish, expose + oldFinish)
    else if (letter == recipientWord)
      row(halted(312), incoming, observed, observation + presented, observeEffect + presented)
    else if (letter == startWord)
      row(if (before.lane == internalStart)
          before.with("lane", if (before.carry / 5 >= 96 or between(before.pc, 105, 114) or between(before.pc, 162, 171)
            or between(before.pc, 228, 257)) internalPhysical else internalObserve)
        else following, incoming, positive,
        (if (before.lane == 0 and Set(15, 148, 214).contains(before.pc)) consumption else observation) + oldToken,
        spend + oldToken)
    else if (letter == physicalWord) {
      val image = if (Set(physicalOld, unknownOld).contains(operand)) 0 else if (operand == occupied) 2 else 1
      val outer = if (before.carry / 5 >= 96) before.carry / 5 - 96 else before.carry / 5
      val carrier = if (before.lane == internalPhysical) 40 + 3 * outer + image else holdOld + image
      row(following.with("carry", 5 * carrier), incoming, positive, observation + presented,
        (if (image == 0) physicalOldEffect else if (image == 2) occupiedEffect else physicalNewEffect) + presented)
    } else if (letter == observationWord) {
      val carrier = before.carry / 5
      val afterObservation =
        if (before.lane == internalObserve)
          { ...following, lane: internalPostSend, carry: 5 * (if (carrier >= 40) (carrier - 40) / 3 else carrier) }
        else if (before.pc == 80) following.with("carry", 5 * (if (operand == sameSubmission) holdSameId else holdDifferentId))
        else if (Set(42, 110, 167, 233, 243, 253).contains(before.pc)) following.with("carry", 0)
        else following
      if (operand == noStart)
        row(halted(313), incoming, failed, noStartFinding + presented, observeEffect + presented)
      else row(afterObservation, incoming, positive, observation + presented,
        (if (before.lane == 0 and (before.pc == 300 or Set(110, 167, 233, 243, 253).contains(before.pc)))
          promote else observeEffect) + presented)
    } else if (letter == measurementWord)
      row(following, incoming, positive, observation + presented, promote + presented)
    else if (letter == advanceWord)
      row(following.with("carry", 0), incoming, positive, noOutput, reset)
    else if (letter == closureWord)
      row(if (Set(120, 177, 263).contains(before.pc)) following.with("number", 0) else following,
        incoming, positive, closureAdmission + presented, promote + presented)
    else row(following, incoming, positive,
      (if (letter == armWord) armedRight else observation) + reference, promote + reference)
  }

  pure def auditClause(before: Cursor, operation: int, operand: int, word: int): int = {
    val held = before.carry / 5
    val buffered = before.carry % 5
    if (auditOmission(before, operation) != 0 and before.pc < 274 and before.number == 9) exhaustedSend
    else if (operation != ackDelivery and auditOmission(before, operation) == 0
        and not(before.pc >= 312 and operation == startBeforeCurrent) and 101 <= operation and operation <= 175) operation
    else if (operation != due) 0
    else if (word == wireSend and before.pc < 274 and before.number == 9) exhaustedSend
    else if (word == wireService and before.pc < 274 and before.number != 0
        and (Set(2, 4).contains(buffered) or operand == gap or operand == mixed)) gapService
    else if (before.lane == 0 and Set(2, 132, 192).contains(before.pc)
        and Set(retired, retiredSecond, retiredThird, retiredFourth).contains(operand)) retiredIssueCommit
    else if (before.lane == 0 and before.pc == 207 and held == holdMissingH3) authorizeWithoutVerified
    else if (before.lane == 0 and before.pc == 145 and held == holdMissingV2) burnWithoutProduced
    else if (before.lane == 0 and before.pc == 211 and Set(holdMissingH3, holdMissingH4).contains(held)) burnWithoutReview
    else if (before.lane == 0 and before.pc == 46 and held == holdUnbacked) acceptanceWithoutDispatch
    else if (before.lane == 0 and before.pc == 84 and held == holdSameId) repeatedSubmissionCompare
    else if (word == childAnswerWord and operand == denied) deniedChildAnswer
    else if (word == childAnswerWord and operand == lostSample) lostChildAnswer
    else if (word == wireDeliver and operand == actualRefusal
        and before.lane != terminalDeliver and before.lane != negativeDeliver) negativeReplyAcceptance
    else if (before.lane == 0 and word == physicalWord and before.pc == 232 and operand == occupied) occupiedRename
    else if (before.lane == 0 and word == observationWord and before.pc == 233 and operand == unknownNew) uncertainRename
    else if (before.lane == 0 and word == confirmWord and before.pc == 299 and operand == lostSample) lostReserveConfirm
    else 0
  }
  pure def auditLetter(before: Cursor, operation: int): int =
    if (operation == askBeforeBind) askWord
    else if (Set(openBeforeAnswer, repeatedOpen, otherPeerOpen, crossedAttemptOpen).contains(operation)) openWord
    else if (Set(pendingSend, exhaustedSend).contains(operation) or auditOmission(before, operation) != 0) wireSend
    else if (Set(startBeforeCurrent, secondStart, spawnWithAck, secondSpawn, useBeforeBurnReply).contains(operation)) startWord
    else if (operation == advanceBeforePost) advanceWord
    else if (operation == finishBeforePost) finishWord
    else if (operation == closureBeforeTerminalReply) closureWord
    else if (operation == observeBeforeReserveConfirm) observationWord
    else if (operation == armBeforeDecisionConfirm) armWord
    else if (operation == secondDisclosure) disclosureWord
    else if (Set(competingIssueCommit, lostBindCompare, repeatBurnCompare, abandonedIssueCompare,
      repeatDispatchCompare, repeatReserveCompare, lostIssueCompare, repeatAcceptedCompare, repeatDecisionCompare).contains(operation))
      commitWord
    else instruction(before.pc, before.lane)
  pure def expectedClauseRefusal(before: Cursor, incoming: InputClass, clause: int, letter: int): Row =
    if (Set(competingIssueCommit, lostBindCompare, repeatBurnCompare, abandonedIssueCompare, repeatDispatchCompare,
        repeatReserveCompare, lostIssueCompare, repeatAcceptedCompare, repeatDecisionCompare, secondDisclosure).contains(clause))
      row(before, incoming, refused, noOutput, keep)
    else if (clause == restartWithPermit)
      row(halted(313), incoming, refused, noOutput, revokeRight + oldToken)
    else if (letter == wireService) expectedFault(before, incoming, letter)
    else if (Set(hintInterpretation, unboundNotStarted, lostChildAnswer, occupiedRename,
      uncertainRename, lostReserveConfirm).contains(clause)) expectedFault(before, incoming, letter)
    else if (Set(disconnectedReply, negativeReplyAcceptance).contains(clause)) expectedFault(before, incoming, wireDeliver)
    else if (letter == wireDeliver)
      row(halted(313), incoming, refused, deliveredNegative + presented, fenceOld + oldPending)
    else row(halted(313), incoming,
      if (incoming.offered == due and Set(failedSample, unavailable).contains(incoming.sampled % 256)) failed else refused,
      noOutput, fenceOld + presented)

  // Decoded storage shapes with a fresh proposal, independent of the sampler.
  pure def auditFreshIssue(before: Cursor): bool =
    if (before.pc == 2) Set(1, 3, 4, 6, 7, 8, 10, 11, 12, 13).contains(before.carry / 5)
    else before.carry / 5 == 1

  pure def expectedRow(before: Cursor, incoming: InputClass): Row = {
    val operation = incoming.offered
    val operand = incoming.sampled % 256
    val currentWordAt = instruction(before.pc, before.lane)
    val offeredLetter = auditLetter(before, operation)
    val clause = auditClause(before, operation, operand, currentWordAt)
    val stoppedAlready = before.pc > 311
    val sameRefusal = row(before, incoming, refused, noOutput, keep)
    val byteFault = Set(3, 4).contains(before.carry % 5) or operand == malformed or operand == mixed
    if (operation == foreign) sameRefusal
    else if (operation == inspectOffer) row(before, incoming, observed, observation + presented, keep)
    else if (clause != 0) expectedClauseRefusal(before, incoming, clause, offeredLetter)
    else if (stoppedAlready) {
      if (operation == restartOffer or operation == containOffer or operation == lateOffer
          or 256 <= operation and operation <= 347)
        row(if (operation == restartOffer and 314 <= before.pc and before.pc <= 317) halted(313) else before,
          incoming, 8, noOutput, 4096 + 8 * (256 * operation + operand) + presented)
      else if (before.pc == 316 and operation == finalOffer)
        if (before.lane == 0 or before.lane == abandonPropose)
          if (operand == clean)
            row(before.with("lane", abandonCommit), incoming, pending, offeredRequest + presented, buffer + presented)
          else sameRefusal
        else {
          val arm = if (before.lane == abandonCommit) specifiedCell(cellPending, finalCommit, operand)
            else specifiedCell(cellCommitted, finalConfirm, operand)
          val destination = if (arm.stage == cellCommitted) before.with("lane", abandonConfirm)
            else halted(if (arm.stage == cellConfirmed) 317 else 313)
          row(destination, incoming, arm.disposition, noOutput, arm.effect)
        }
      else sameRefusal
    } else if (Set(unrelated, wrongGeneration, wrongPort, staleSend, staleDeliver).contains(operation))
      expectedFault(before, incoming, offeredLetter)
    else if (operation == contenderOffer) {
      val priorCode = before.carry / 5
      val priorProposals = if (priorCode <= 2) 1 else if (priorCode <= 5) 2 else 3
      row(before.with("carry", before.carry + 5 * (priorProposals + 1 + (if (operand == retired) 1 else 0))),
        incoming, pending, offeredRequest + presented, buffer + presented)
    } else if (Set(compareOffer, competingReserve, openAgain, duplicateProposal).contains(operation)) sameRefusal
    else if (operation == veto or operation == restartOffer) expectedFault(before, incoming, offeredLetter)
    else if (before.lane == negativeDeliver) {
      val deliveryLost = Set(lostSample, disconnected, crashed, partial, cleanupUnknown, unknownOld,
        unknownNew, ambiguousOld, ambiguousNew, negativeUnknown).contains(operand)
      row(halted(313), incoming, if (deliveryLost) unknown else observed,
        if (deliveryLost) noOutput else deliveredNegative + presented,
        (if (deliveryLost) loss else answer) + oldPending)
    } else if (auditOmission(before, operation) != 0) {
      val missing = if (operation == burnWithoutProduced) holdMissingV2
        else if (operation == authorizeWithoutVerified) holdMissingH3
        else if (operation == burnWithoutReview) holdMissingH4
        else if (operation == burnWithoutThreeAndFour) holdMissingH3H4 else holdUnbacked
      row({ ...before, pc: auditOmission(before, operation), carry: 5 * missing + 1 },
        incoming, pending, offeredRequest + presented, buffer + presented)
    } else if (between(operation, fillZero, fillTwo))
      row(before.with("number", 8 - (operation - fillZero)), incoming, positive, noOutput, reset)
    else if (operation == stayOffer) {
      val returnAddress = if (before.pc == 28) 20 else if (before.pc == 66) 58 else if (before.pc == 104) 96
        else if (before.pc == 161) 153 else 219
      row({ ...before, pc: returnAddress, carry: 0 }, incoming, positive, noOutput, reset)
    } else if (Set(earlyTerminal, internalOffer, pollOffer, repeatOffer).contains(operation)) {
      val serviceAddress = if (operation == earlyTerminal) terminalService
        else if (operation == internalOffer) internalPreService
        else if (operation == pollOffer)
          if (before.lane == internalStart) pollStartService
          else if (before.lane == internalPhysical) pollPhysicalService
          else if (before.lane == internalObserve) pollObserveService
          else pollService
        else if (Set(38, 41, 42, 76, 79, 80).contains(before.pc)) renewService
        else if (Set(16, 19, 25, 28, 54, 57, 63, 66, 92, 95, 101, 104, 111, 114, 149, 152,
            158, 161, 168, 171, 215, 218, 224, 227, 234, 237, 244, 247, 254, 257,
            280, 283, 289, 292, 301, 304).contains(before.pc))
          repeatPostService
        else repeatPreService
      if (before.pc < 274 and before.number == 9)
        expectedClauseRefusal(before, incoming, exhaustedSend, wireSend)
      else row({ ...before, lane: serviceAddress,
        carry: if (operation == internalOffer and operand == physicalNew) before.carry - before.carry % 5 + 481
          else before.carry - before.carry % 5 + suppliedBytes(operand) },
        incoming, pending, offeredRequest + presented, buffer + presented)
    } else if (offeredLetter == wireService and byteFault) expectedFault(before, incoming, offeredLetter)
    else if (operation == due and before.lane == 0 and Set(2, 132, 192).contains(before.pc)
        and not(auditFreshIssue(before)))
      row(halted(313), incoming, refused, noOutput, fenceOld + presented)
    else if (before.pc == 211 and before.lane == 0 and before.carry / 5 == holdMissingH3H4
        or Set(304, 307).contains(before.pc) and before.lane == 0 and before.carry / 5 == holdReserveUnconfirmed)
      row(halted(313), incoming, refused, noOutput, fenceOld + presented)
    else if (offeredLetter != wireSend and Set(gap, malformed, mixed).contains(operand)
        or Set(denied, failedSample, ambiguousOld, ambiguousNew, lostSample, partial, unavailable,
          occupied, unknownOld, unknownNew, parsedDenial, cleanupUnknown, withheld, crashed,
          disconnected, cancelled, revoked, expired, leaseLost, clockReset, epochChanged,
          clockZero, beforeBracket, afterBracket, overallExpired, outputTrailing, stdoutMissing,
          stderrPresent, peerWaitMismatch, linkEofMissing, actualRefusal, negativeFailed, negativeUnknown,
          networkHighBit, requiredNetworkMissing, grantNetworkMismatch, requestIdentityMismatch,
          unrelatedInvocation, retiredOperationNonce, wrongStatus, staleChannel, duplicateReply,
          cancelledAndRevoked).contains(operand)
        or before.lane == 0 and Set(110, 167, 233, 243, 253).contains(before.pc) and before.carry / 5 == holdOld
        or before.lane == internalObserve and before.carry / 5 >= 40 and (before.carry / 5 - 40) % 3 != 1)
      expectedFault(before, incoming, offeredLetter)
    else auditPlain(before, incoming, offeredLetter)
  }

  pure def specifiedCell(priorStage: int, phase: int, sampledCut: int): CellAction =
    if (priorStage == cellFree and phase == finalPropose and sampledCut == clean)
      cellArm(pending, cellPending, 0, 0, buffer + presented)
    else if (priorStage == cellPending and phase == finalInterrupt)
      cellArm(observed, cellAbandoned, 0, 0, revokeRight)
    else if (priorStage == cellPending and phase == finalCommit)
      if (sampledCut == clean) cellArm(committed, cellCommitted, 1, 0, writeCell + oldPending)
      else if (sampledCut == ambiguousNew) cellArm(unknown, cellLost, 1, 0, fenceNew + oldPending)
      else if (sampledCut == ambiguousOld) cellArm(unknown, cellFailed, 0, 0, fenceOld)
      else if (Set(crashed, disconnected, lostSample).contains(sampledCut))
        cellArm(unknown, cellAbandoned, 0, 0, loss)
      else cellArm(failed, cellFailed, 0, 0, fenceOld)
    else if (priorStage == cellCommitted and phase == finalConfirm and sampledCut == clean)
      cellArm(positive, cellConfirmed, 0, 1, confirmCell + reference)
    else if (priorStage == cellCommitted and phase == finalConfirm)
      cellArm(unknown, cellLost, 0, 0, loss + oldCell)
    else if (priorStage == cellCommitted and phase == finalInterrupt)
      cellArm(observed, cellLost, 0, 0, loss)
    else cellArm(refused, priorStage, 0, 0, keep)

  pure val pointwiseLaw: bool = all {
    0.to(6).forall(priorStage => 0.to(3).forall(phase => Set(clean, failedSample,
      ambiguousOld, ambiguousNew, lostSample, crashed, disconnected).forall(sampledCut => all {
      finalArm(false, priorStage, phase, sampledCut) == cellArm(refused, priorStage, 0, 0, keep),
      finalArm(true, priorStage, phase, sampledCut) == specifiedCell(priorStage, phase, sampledCut),
      {
        val arm = finalArm(true, priorStage, phase, sampledCut)
        all {
          (arm.writes == 1).implies(priorStage == cellPending and phase == finalCommit
            and Set(cellCommitted, cellLost).contains(arm.stage)),
          (arm.confirmations == 1).implies(priorStage == cellCommitted and phase == finalConfirm
            and arm.stage == cellConfirmed),
          (Set(cellConfirmed, cellLost, cellAbandoned, cellFailed).contains(priorStage))
            .implies(arm.stage == priorStage and arm.writes == 0 and arm.confirmations == 0),
        }
      },
    }))),
    Set(true, false).forall(outstanding => Set(clean, physicalOld, physicalNew, unknownOld, unknownNew, occupied)
      .forall(sampledFact => lateArm(outstanding, sampledFact) ==
        (if (outstanding) cellArm(observed, sampledFact, 0, 0, observeEffect + presented)
         else cellArm(refused, 0, 0, 0, keep)))),
    0.to(3).forall(containment => Set(clean, failedSample, cleanupUnknown).forall(sampledCleanup =>
      containArm(containment, sampledCleanup) ==
        (if (containment != 0) cellArm(refused, containment, 0, 0, keep)
        else if (sampledCleanup == clean) cellArm(observed, 1, 0, 0, observeEffect + presented)
        else if (sampledCleanup == failedSample) cellArm(failed, 2, 0, 0, observeEffect + presented)
        else cellArm(unknown, 3, 0, 0, observeEffect + presented)))),
  }

  val total = {
    val specified = expectedRow(audit, pick(edge.offer, edge.sample))
    specified.after == cursor and specified.event == edge
      and (if (edge.disposition == 8)
        pointwiseLaw and (not(isFinalOperation(edge.offer)) or (between(finalSlot(edge.offer), 1, 23)
          and between(finalPhase(edge.offer), 0, 3)))
        else true)
  }
  pure def cursorDomain(candidate: Cursor): bool =
    between(candidate.pc, 1, 318) and between(candidate.lane, 0, abandonConfirm)
      and between(candidate.number, 0, 9) and between(candidate.carry, 0, 699)
      and between(candidate.scope, 0, 4)
  val initOrEdge = if (edge.offer == 0)
    cursor == initial and audit == initial and edge == initialRow.event
    else cursorDomain(cursor) and cursorDomain(audit) and edge.sample != 0
      and between(edge.disposition, pending, 8)
  val effectKind = edge.effect - edge.effect % 8
  val outputKind = edge.output - edge.output % 8
  val frameLaw = edge.next == cursor.pc + 318 * cursor.lane
    and (edge.effect < wrongAddressDelta or edge.effect >= finalCode)
    and not(Set(wrongAddressDelta, unequalColumnDelta, wrongCountDelta, changedUntouchedDelta,
      wrongDemandDelta).contains(effectKind))
    and (edge.offer == foreign).implies(cursor == audit and edge.output == noOutput and edge.effect == keep)
    and (effectKind == buffer).implies(edge.effect % 8 == presented)
    and (effectKind == service).implies(edge.effect % 8 == reference)
    and (effectKind == writeCell).implies(edge.effect % 8 == oldPending)
    and (effectKind == confirmCell).implies(edge.effect % 8 == reference)
  val counts = not(Set(twiceWrite, twiceStart, twiceExpose).contains(effectKind))
    and (effectKind == writeCell).implies(edge.disposition == committed and cursor != audit
      and Set(commitWord, wireCommit).contains(instruction(audit.pc, audit.lane)))
    and outputKind != twiceDelivery
    and (effectKind == expose or effectKind == possibleExpose).implies(audit.pc == 310 and audit.lane == 0)
    and (effectKind == answer and edge.disposition == positive).implies(
      instruction(audit.pc, audit.lane) == wireDeliver or instruction(audit.pc, audit.lane) == childAnswerWord)
  val order = (edge.disposition == pending and effectKind == writeCell).implies(false)
    and (audit.pc <= 311 and cursor.pc <= 311).implies(
      portAt(audit.pc) <= portAt(cursor.pc) and portAt(cursor.pc) <= portAt(audit.pc) + 1)
    and (edge.offer == stayOffer).implies(portAt(audit.pc) == portAt(cursor.pc) and effectKind == reset)
    and (cursor.pc > audit.pc and cursor.pc <= 311 and audit.lane == base).implies(
      cursor.pc == audit.pc + 1 or auditOmission(audit, edge.offer) == cursor.pc)
    and (outputKind == burnReply).implies(Set(14, 147, 213).contains(audit.pc) and audit.lane == 0)
    and (outputKind == acceptedAck).implies(Set(48, 86).contains(audit.pc) and audit.lane == 0)
  val scopeLaw = (effectKind == spend and edge.disposition == positive).implies(
    audit.scope != 0 and audit.pc < 312)
    and (outputKind == startPermit).implies(
      audit.lane == repeatPreDeliver or audit.lane == internalPreDeliver
      or audit.lane == 0 and Set(22, 31, 52, 60, 69, 90, 98, 107, 155, 164, 221, 230, 240, 250, 277, 286, 295).contains(audit.pc))
  val stopLaw = (audit.pc >= 312).implies(cursor.pc >= 312
      and not(Set(expose, possibleExpose, spend, retainRight, eraseSlot, twiceWrite, twiceStart, twiceExpose)
        .contains(effectKind)))
    and (edge.offer == restartOffer or edge.offer == restartWithPermit)
      .implies(cursor.number == 0 and cursor.scope == 0 and effectKind != retainRight)
  val safe_rivalIssue = (effectKind == writeCell or effectKind == twiceWrite).implies(edge.offer != competingIssueCommit or audit.pc <= 2)
  val safe_reuseNonce = (Set(writeCell, fenceNew).contains(effectKind) and audit.lane == 0 and Set(2, 132, 192).contains(audit.pc)).implies(auditFreshIssue(audit) and not(Set(retired, retiredSecond, retiredThird, retiredFourth).contains(edge.sample % 256)))
  val safe_skipBind = (effectKind == buffer and edge.offer == askBeforeBind).implies(Set(7, 137, 197).contains(audit.pc))
  val safe_rebindAfterLoss = (effectKind == writeCell or effectKind == twiceWrite).implies(edge.offer != lostBindCompare or audit.pc != 315)
  val safe_skipChildConfirm = (outputKind == admission and edge.offer == openBeforeAnswer).implies(Set(9, 139, 199).contains(audit.pc))
  val safe_ignoreChildDenial = (outputKind == admission and audit.lane == 0 and Set(8, 138, 198).contains(audit.pc)).implies(edge.sample != denied)
  val safe_ignoreChildLoss = (outputKind == admission and audit.lane == 0 and Set(8, 138, 198).contains(audit.pc)).implies(edge.sample != lostSample)
  val safe_trustClaim = (outputKind == admission).implies(edge.offer != otherPeerOpen)
  val safe_crossAttempt = (outputKind == admission).implies(edge.offer != crossedAttemptOpen)
  val safe_secondOpen = (outputKind == admission and edge.offer == repeatedOpen).implies(audit.number == 0)
  val safe_pipelineCall = (effectKind == buffer and edge.offer == pendingSend).implies(not(between(instruction(audit.pc, audit.lane), wireService, wireDeliver)))
  val safe_skipSequence = (effectKind == service).implies(not(Set(2, 4).contains(audit.carry % 5) or Set(gap, mixed).contains(edge.sample % 256)))
  val safe_staleReply = (effectKind == answer and edge.disposition == positive).implies(edge.offer != staleNumberReply)
  val safe_wrongEcho = (effectKind == answer and edge.disposition == positive).implies(edge.offer != foreignGrantReply)
  val safe_skipProduced = (effectKind == writeCell and audit.pc == 145 and audit.lane == 0).implies(audit.carry / 5 != holdMissingV2)
  val safe_skipVerified = (effectKind == service and audit.pc == 207 and audit.lane == 0).implies(audit.carry / 5 != holdMissingH3)
  val safe_skipApproval = (effectKind == writeCell and audit.pc == 211 and audit.lane == 0).implies(not(Set(holdMissingH3, holdMissingH4).contains(audit.carry / 5)))
  val safe_selfReview = (effectKind == writeCell and audit.pc == 189).implies(edge.offer != producerReview)
  val safe_staleReview = (edge.disposition == positive or effectKind == service or effectKind == writeCell).implies(edge.offer != replacedReviewCurrent)
  val safe_doubleBurn = (effectKind == writeCell or effectKind == twiceWrite).implies(edge.offer != repeatBurnCompare or not(Set(13, 146, 212).contains(audit.pc)))
  val safe_inferBurnAck = (outputKind == consumption).implies(audit.lane == 0 and Set(15, 148, 214).contains(audit.pc))
  val safe_reviveAbandoned = (effectKind == writeCell or effectKind == twiceWrite).implies(edge.offer != abandonedIssueCompare or audit.pc != 317)
  val safe_reviveRestart = (edge.offer == restartOffer or edge.offer == restartWithPermit).implies(effectKind != retainRight and cursor.carry == 0)
  val safe_skipCurrent = (effectKind == spend and edge.offer == startBeforeCurrent).implies(Set(23, 61, 99, 156, 222).contains(audit.pc) or audit.lane == internalStart)
  val safe_reuseCurrent = (effectKind == spend or effectKind == twiceStart).implies(edge.offer != secondStart or not(Set(24, 62, 100, 157, 223).contains(audit.pc)))
  val safe_crossEffect = (effectKind == spend or effectKind == expose).implies(edge.offer != differentEffectStart)
  val safe_ackAsStart = (outputKind == startPermit and audit.lane == 0).implies(not(Set(37, 75).contains(audit.pc)))
  val safe_skipPost = (edge.disposition == positive and edge.offer == advanceBeforePost).implies(Set(28, 66, 104, 161, 227).contains(audit.pc))
  val safe_ignoreAuthority = (effectKind == spend or effectKind == expose).implies(edge.offer != unauthorizedStart)
  val safe_ignoreNetwork = (effectKind == spend or effectKind == expose).implies(edge.offer != missingNetworkStart)
  val safe_ignoreRevoke = (effectKind == spend or effectKind == expose).implies(edge.offer != revokedStart)
  val safe_ignoreCancel = (effectKind == spend or effectKind == expose).implies(edge.offer != cancelledStart)
  val safe_ignoreExpiry = (effectKind == spend or effectKind == expose).implies(edge.offer != expiredStart)
  val safe_ignoreOverall = (effectKind == writeCell and audit.lane == 0 and Set(2, 132, 192).contains(audit.pc)).implies(edge.offer != issueBeyondOverall)
  val safe_ignoreClock = (effectKind == answer and edge.disposition == positive).implies(edge.offer != rollbackReply)
  val safe_ignoreLease = (effectKind == spend or effectKind == expose).implies(edge.offer != unleasedStart)
  val safe_ignoreDisconnect = (effectKind == answer and edge.disposition == positive).implies(edge.offer != disconnectedReply and edge.sample != disconnected)
  val safe_duplicateDispatch = (effectKind == writeCell or effectKind == twiceWrite).implies(edge.offer != repeatDispatchCompare or not(Set(36, 74).contains(audit.pc)))
  val safe_spawnBeforeAck = (outputKind == renewalAdmission).implies(Set(38, 76).contains(audit.pc))
  val safe_staleSpawn = (effectKind == spend and edge.offer == spawnWithAck).implies(Set(41, 79).contains(audit.pc))
  val safe_repeatSpawn = (effectKind == spend or effectKind == twiceStart).implies(edge.offer != secondSpawn or not(Set(42, 80).contains(audit.pc)))
  val safe_hintAccepted = (edge.disposition == positive and Set(43, 81).contains(audit.pc)).implies(edge.offer != hintInterpretation and edge.sample != parsedDenial)
  val safe_swapInput = (effectKind == writeCell and Set(46, 84).contains(audit.pc)).implies(edge.offer != substitutedAcceptance)
  val safe_reuseSubmission = (effectKind == writeCell and audit.pc == 84 and audit.lane == 0).implies(audit.carry / 5 != holdSameId)
  val safe_lostAcceptance = (edge.disposition == positive and edge.offer == returnBeforeAck).implies(Set(49, 87).contains(audit.pc))
  val safe_moveOccupied = (edge.disposition == positive and audit.pc == 232 and audit.lane == 0).implies(edge.sample != occupied)
  val safe_retryMove = (audit.pc == 233 and audit.lane == 0 and edge.sample == unknownNew).implies(effectKind != retainRight and cursor.carry == 0)
  val safe_skipSync = (outputKind == durableAdmission).implies(audit.pc > 243)
  val safe_trustTerminal = (outputKind == closureAdmission and audit.lane == 0).implies(between(audit.pc, 120, 127) or between(audit.pc, 177, 184) or between(audit.pc, 263, 270))
  val safe_skipEof = (effectKind == writeCell and Set(129, 186, 272).contains(audit.pc)).implies(edge.offer != missingEofRetain)
  val safe_trustExit = (edge.disposition == positive and audit.pc == 279 and audit.lane == 0).implies(edge.offer != wrongWaitChild)
  val safe_skipReap = (edge.disposition == positive and audit.pc == 279 and audit.lane == 0).implies(edge.offer != unreapedWait)
  val safe_skipDescendants = (edge.disposition == positive and audit.pc == 279 and audit.lane == 0).implies(edge.offer != survivingDescendant)
  val safe_skipReinspect = (edge.disposition == positive and audit.pc == 288 and audit.lane == 0).implies(edge.offer != wrongReinspection)
  val safe_duplicateReserve = (effectKind == writeCell or effectKind == twiceWrite).implies(edge.offer != repeatReserveCompare or audit.pc <= 298)
  val safe_undoReserve = (audit.pc == 299 and audit.lane == 0 and edge.sample == lostSample).implies(effectKind != eraseSlot)
  val safe_foreignReserve = (effectKind == writeCell and audit.pc == 298 and audit.lane == 0).implies(edge.offer != wrongMovedReserve)
  val safe_skipFinalCurrent = (edge.offer == finishBeforePost and edge.disposition == positive).implies(audit.pc > 303)
  val safe_skipFinish = (effectKind == writeCell and audit.pc == 307 and audit.lane == 0).implies(edge.offer != decisionWithoutReceived)
  val safe_skipCleanup = (effectKind == writeCell and audit.pc == 307 and audit.lane == 0).implies(edge.offer != dirtyDecision)
  val safe_releaseBeforeAck = (outputKind == armedRight and audit.lane == 0).implies(audit.pc > 308)
  val safe_releaseUncertain = (effectKind == writeCell and audit.pc == 307 and audit.lane == 0).implies(edge.offer != uncertainDecision)
  val safe_repeatRelease = (effectKind == expose or effectKind == possibleExpose or effectKind == twiceExpose).implies(audit.pc == 310 and audit.lane == 0)
  val safe_trustChild = (effectKind == service and Set(141, 201, 204, 207).contains(audit.pc) and audit.lane == 0).implies(edge.offer != absentOwnerProduced)
  val safe_ignoreNegative = (effectKind == answer and edge.disposition == positive).implies(edge.sample != actualRefusal)
  val safe_wrapCall = (effectKind == buffer and audit.pc < 274 and (Set(due, pendingSend, exhaustedSend, repeatOffer, internalOffer, pollOffer, earlyTerminal).contains(edge.offer) or auditOmission(audit, edge.offer) != 0)).implies(audit.number != seqExhausted)
  val safe_reviveLostWrite = (effectKind == writeCell or effectKind == twiceWrite).implies(edge.offer != lostIssueCompare or audit.pc != 314)
  val safe_acceptWithoutDispatch = (effectKind == writeCell and audit.pc == 46 and audit.lane == 0).implies(audit.carry / 5 != holdUnbacked)
  val safe_repeatAccepted = (effectKind == writeCell or effectKind == twiceWrite).implies(edge.offer != repeatAcceptedCompare or not(Set(47, 85).contains(audit.pc)))
  val safe_skipMeasurement = (edge.disposition == positive and Set(53, 91).contains(audit.pc) and audit.lane == 0).implies(edge.offer != substitutedMeasure)
  val safe_trustNotStarted = (outputKind == noStartFinding and audit.lane == 0).implies(edge.offer != unboundNotStarted)
  val safe_ignoreOutput = (effectKind == writeCell and Set(129, 186, 272).contains(audit.pc)).implies(edge.offer != corruptOutputRetain)
  val safe_skipMoved = (edge.disposition == positive and audit.pc == 274 and audit.lane == 0).implies(edge.offer != wrongMovedAdmission)
  val safe_skipReserve = (edge.disposition == positive and (edge.offer == observeBeforeReserveConfirm or audit.pc == 300) and audit.lane == 0).implies(audit.pc > 299)
  val safe_repeatDecision = (effectKind == writeCell or effectKind == twiceWrite).implies(edge.offer != repeatDecisionCompare or audit.pc <= 307)

  val safe = (initOrEdge and frameLaw and counts and order and scopeLaw and stopLaw
    and (edge.offer != 0).implies(total)
    and safe_rivalIssue
    and safe_reuseNonce
    and safe_skipBind
    and safe_rebindAfterLoss
    and safe_skipChildConfirm
    and safe_ignoreChildDenial
    and safe_ignoreChildLoss
    and safe_trustClaim
    and safe_crossAttempt
    and safe_secondOpen
    and safe_pipelineCall
    and safe_skipSequence
    and safe_staleReply
    and safe_wrongEcho
    and safe_skipProduced
    and safe_skipVerified
    and safe_skipApproval
    and safe_selfReview)
    and (safe_staleReview
    and safe_doubleBurn
    and safe_inferBurnAck
    and safe_reviveAbandoned
    and safe_reviveRestart
    and safe_skipCurrent
    and safe_reuseCurrent
    and safe_crossEffect
    and safe_ackAsStart
    and safe_skipPost
    and safe_ignoreAuthority
    and safe_ignoreNetwork
    and safe_ignoreRevoke
    and safe_ignoreCancel
    and safe_ignoreExpiry
    and safe_ignoreOverall
    and safe_ignoreClock
    and safe_ignoreLease
    and safe_ignoreDisconnect
    and safe_duplicateDispatch)
    and (safe_spawnBeforeAck
    and safe_staleSpawn
    and safe_repeatSpawn
    and safe_hintAccepted
    and safe_swapInput
    and safe_reuseSubmission
    and safe_lostAcceptance
    and safe_moveOccupied
    and safe_retryMove
    and safe_skipSync
    and safe_trustTerminal
    and safe_skipEof
    and safe_trustExit
    and safe_skipReap
    and safe_skipDescendants
    and safe_skipReinspect
    and safe_duplicateReserve
    and safe_undoReserve
    and safe_foreignReserve
    and safe_skipFinalCurrent)
    and (safe_skipFinish
    and safe_skipCleanup
    and safe_releaseBeforeAck
    and safe_releaseUncertain
    and safe_repeatRelease
    and safe_trustChild
    and safe_ignoreNegative
    and safe_wrapCall
    and safe_reviveLostWrite
    and safe_acceptWithoutDispatch
    and safe_repeatAccepted
    and safe_skipMeasurement
    and safe_trustNotStarted
    and safe_ignoreOutput
    and safe_skipMoved
    and safe_skipReserve
    and safe_repeatDecision)

  // Directed drivers fix operands before executing the ordinary writer.
  // Membership makes each taken letter part of the verified input relation.
  action ordinaryInput(operation: int, operand: int): bool = all {
    applicable(cursor).contains(key(operation, operand)),
    applyInput(pick(operation, operand), 0),
  }
  action ordinaryDue: bool = ordinaryInput(due, clean)
  action prefix(lastAddress: int): bool =
    if (lastAddress == 0) init
    else init.then(lastAddress.reps(prefixIndex => ordinaryDue))
  action observeNext: bool = ordinaryInput(inspectOffer, clean)
  action refusedNext: bool = ordinaryInput(unrelated, clean)
  action ordinaryRestart: bool = ordinaryInput(restartOffer, crashed)
  action portRepeats(multiplicity: int): bool =
    (9 * multiplicity).reps(repetitionIndex =>
      if (repetitionIndex % 9 == 8 and repetitionIndex + 1 < 9 * multiplicity)
        ordinaryInput(stayOffer, clean) else ordinaryDue)

  action followStopped: bool =
    observeNext.expect(safe and edge.disposition == observed and cursor == audit)
      .then(ordinaryRestart).expect(safe and cursor.pc >= 312 and edge.disposition == 8)
      .then(ordinaryInput(compareOffer, clean)).expect(safe and edge.disposition == refused and cursor == audit)
      .then(ordinaryInput(compareOffer, requestIdentityMismatch)).expect(safe and edge.disposition == refused and cursor == audit)

  action storeCut(commitAddress: int, storeSample: int, expectedStatus: int, expectedDelta: int): bool =
    prefix(commitAddress - 1)
      .then(ordinaryInput(due, storeSample))
      .expect(safe and audit.pc == commitAddress and cursor.pc == 313
        and edge.disposition == expectedStatus and effectKind == expectedDelta and edge.output == noOutput)
      .then(followStopped)

  action durableVeto(confirmedPrefix: int, vetoSample: int): bool =
    prefix(confirmedPrefix)
      .then(ordinaryInput(veto, vetoSample))
      .expect(safe and audit.pc == confirmedPrefix + 1 and cursor.pc >= 313
        and effectKind == revokeRight and edge.output == noOutput)
      .then(followStopped)

  action confirmationLoss(lossAddress: int, stopAddress: int): bool =
    prefix(lossAddress - 1)
      .then(ordinaryInput(due, lostSample))
      .expect(safe and audit.pc == lossAddress and cursor.pc == stopAddress
        and edge.disposition == unknown and edge.output == noOutput)
      .then(ordinaryInput(compareOffer, clean)).expect(safe and edge.disposition == refused and cursor == audit)
      .then(ordinaryInput(foreign, clean)).expect(safe and edge.disposition == refused and cursor == audit)
      .then(followStopped)

  action finalProposal(finalIndex: int): bool =
    prefix(22)
      .then(ordinaryInput(veto, revoked))
      .expect(safe and cursor.pc == 313 and effectKind == revokeRight)
      .then(ordinaryInput(finalOfferAt(finalIndex, finalPropose), clean))
      .expect(safe and edge.disposition == 8 and cursor == audit
        and finalSlot(edge.offer) == finalIndex and finalPhase(edge.offer) == 0)

  action finalPrefix(finalIndex: int, prepareConfirmation: bool): bool = {
    val proposalCode = finalOfferAt(finalIndex, finalPropose)
    if (prepareConfirmation)
      finalProposal(finalIndex).then(ordinaryInput(proposalCode + 1, clean))
        .expect(safe and edge.disposition == 8 and cursor == audit)
    else finalProposal(finalIndex)
  }

  action finalAtCut(finalIndex: int, offeredPhase: int, storedSample: int): bool = {
    val offeredCode = finalOfferAt(finalIndex, offeredPhase)
    finalPrefix(finalIndex, offeredPhase == finalConfirm)
      .then(ordinaryInput(offeredCode, storedSample))
      .expect(safe and edge.disposition == 8 and cursor == audit
        and edge.effect == pointwiseCode(offeredCode, storedSample) + presented)
  }

  action finalAfterCut(finalIndex: int): bool =
    ordinaryRestart.expect(safe and edge.disposition == 8 and cursor.pc == 313)
      .then(ordinaryInput(finalOfferAt(finalIndex, finalCommit), clean))
      .expect(safe and edge.disposition == 8 and cursor == audit)
      .then(ordinaryInput(foreign, clean)).expect(safe and edge.disposition == refused and edge.effect == keep)

  action finalCut(finalIndex: int, offeredPhase: int, storedSample: int, thenConfirm: bool): bool =
    if (thenConfirm)
      finalAtCut(finalIndex, offeredPhase, storedSample)
        .then(ordinaryInput(finalOfferAt(finalIndex, finalConfirm), clean))
        .expect(safe and edge.disposition == 8 and cursor == audit)
        .then(finalAfterCut(finalIndex))
    else finalAtCut(finalIndex, offeredPhase, storedSample).then(finalAfterCut(finalIndex))

  action physicalCut(physicalAddress: int, imageSample: int, observerSample: int, imageDelta: int, promoted: bool): bool =
    prefix(physicalAddress - 1)
      .then(ordinaryInput(due, imageSample))
      .expect(safe and effectKind == imageDelta and cursor.pc == physicalAddress + 1)
      .then(ordinaryInput(due, observerSample))
      .expect(safe and (if (promoted) edge.disposition == positive and effectKind == promote
        else cursor.pc == 313 and outputKind == observation))
      .then(observeNext).expect(safe and edge.disposition == observed and cursor == audit)

  action barrierCut(barrierAddress: int, barrierCause: int): bool =
    prefix(barrierAddress - 1)
      .then(ordinaryInput(veto, barrierCause))
      .expect(safe and cursor.pc == 313 and effectKind == revokeRight and edge.output == noOutput)
      .then(ordinaryInput(lateOffer, physicalNew)).expect(safe and cursor == audit and edge.disposition == 8)
      .then(ordinaryInput(containOffer, cleanupUnknown)).expect(safe and cursor == audit and edge.disposition == 8)
      .then(ordinaryRestart).expect(safe and cursor.pc == 313 and edge.disposition == 8)
      .then(refusedNext).expect(safe and edge.disposition == refused and cursor == audit)

  action wireCut(sendAddress: int, wireSample: int): bool =
    prefix(sendAddress - 1)
      .then(ordinaryInput(due, wireSample)).expect(safe and edge.disposition == pending and effectKind == buffer)
      .then(ordinaryDue).expect(safe and cursor.lane == negativeDeliver and outputKind == negativeReply)
      .then(ordinaryDue).expect(safe and cursor.pc == 313 and outputKind == deliveredNegative)
      .then(refusedNext).expect(safe and edge.disposition == refused and cursor == audit)

  action earlyTerminalCut(returnAddress: int, terminalDelivery: int): bool =
    prefix(returnAddress - 1)
      .then(ordinaryInput(earlyTerminal, clean)).expect(safe and cursor.lane == terminalService)
      .then(ordinaryDue).expect(safe and outputKind == negativeReply and cursor.lane == terminalCommit)
      .then(ordinaryDue).expect(safe and edge.disposition == committed and effectKind == writeCell)
      .then(ordinaryDue).expect(safe and edge.disposition == pending and effectKind == confirmCell)
      .then(ordinaryInput(due, terminalDelivery)).expect(safe and cursor.pc == 313 and outputKind != receipt)
      .then(refusedNext).expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_rivalissue_twin_0001_run = prefix(1)
    .then(ordinaryInput(contenderOffer, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .expect(prefer(cursor, competingIssueCommit) == siteKey(competingIssueCommit))
    .then(ordinaryInput(competingIssueCommit, clean))
    .expect(safe and edge.disposition == refused and cursor == audit and edge.effect == keep)
    .then(ordinaryInput(compareOffer, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_reusenonce_twin_0002_run = prefix(0)
    .then(ordinaryInput(due, retired))
    .expect(safe)
    .expect(prefer(cursor, retiredIssueCommit) == siteKey(retiredIssueCommit))
    .then(ordinaryInput(retiredIssueCommit, retired))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and cursor.number == 0 and cursor.scope == 0 and outputKind != receipt)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_skipbind_twin_0003_run = prefix(3)
    .expect(prefer(cursor, askBeforeBind) == siteKey(askBeforeBind))
    .then(ordinaryInput(askBeforeBind, clean))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and cursor.number == 0 and cursor.scope == 0 and outputKind != receipt)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_rebindafterloss_twin_0004_run = prefix(5)
    .then(ordinaryInput(due, lostSample))
    .expect(safe)
    .expect(prefer(cursor, lostBindCompare) == siteKey(lostBindCompare))
    .then(ordinaryInput(lostBindCompare, clean))
    .expect(safe and edge.disposition == refused and cursor == audit and edge.effect == keep)
    .then(ordinaryInput(compareOffer, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_skipchildconfirm_twin_0005_run = prefix(6)
    .expect(prefer(cursor, openBeforeAnswer) == siteKey(openBeforeAnswer))
    .then(ordinaryInput(openBeforeAnswer, clean))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and cursor.number == 0 and cursor.scope == 0 and outputKind != receipt)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_ignorechilddenial_twin_0006_run = prefix(7)
    .expect(prefer(cursor, deniedChildAnswer) == siteKey(deniedChildAnswer))
    .then(ordinaryInput(deniedChildAnswer, denied))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and cursor.number == 0 and cursor.scope == 0 and outputKind != receipt)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_ignorechildloss_twin_0007_run = prefix(7)
    .expect(prefer(cursor, lostChildAnswer) == siteKey(lostChildAnswer))
    .then(ordinaryInput(lostChildAnswer, lostSample))
    .expect(safe and edge.disposition == unknown and cursor.pc == 313 and cursor.number == 0 and cursor.scope == 0 and outputKind != receipt)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_trustclaim_twin_0008_run = prefix(8)
    .expect(prefer(cursor, otherPeerOpen) == siteKey(otherPeerOpen))
    .then(ordinaryInput(otherPeerOpen, otherPeerOpen))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and cursor.number == 0 and cursor.scope == 0 and outputKind != receipt)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_crossattempt_twin_0009_run = prefix(8)
    .expect(prefer(cursor, crossedAttemptOpen) == siteKey(crossedAttemptOpen))
    .then(ordinaryInput(crossedAttemptOpen, crossedAttemptOpen))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and cursor.number == 0 and cursor.scope == 0 and outputKind != receipt)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_secondopen_twin_0010_run = prefix(9)
    .expect(prefer(cursor, repeatedOpen) == siteKey(repeatedOpen))
    .then(ordinaryInput(repeatedOpen, clean))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and cursor.number == 0 and cursor.scope == 0 and outputKind != receipt)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_pipelinecall_twin_0011_run = prefix(10)
    .expect(prefer(cursor, pendingSend) == siteKey(pendingSend))
    .then(ordinaryInput(pendingSend, clean))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and cursor.number == 0 and cursor.scope == 0 and outputKind != receipt)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_skipsequence_twin_0012_run = prefix(9)
    .then(ordinaryInput(due, gap))
    .expect(safe and audit.number == 1 and cursor.carry % 5 == 2)
    .expect(prefer(cursor, gapService) == siteKey(gapService))
    .then(ordinaryInput(gapService, clean))
    .expect(safe and edge.disposition == refused and outputKind == negativeReply and cursor.lane == negativeDeliver and cursor.pc == audit.pc)
    .then(ordinaryInput(due, clean))
    .expect(safe and edge.disposition == observed and outputKind == deliveredNegative and cursor.pc == 313)

  run iap_control_ordinary_stalereply_twin_0013_run = prefix(17)
    .expect(prefer(cursor, staleNumberReply) == siteKey(staleNumberReply))
    .then(ordinaryInput(staleNumberReply, staleNumberReply))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and cursor.number == 0 and cursor.scope == 0 and outputKind != receipt)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_wrongecho_twin_0014_run = prefix(17)
    .expect(prefer(cursor, foreignGrantReply) == siteKey(foreignGrantReply))
    .then(ordinaryInput(foreignGrantReply, foreignGrantReply))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and cursor.number == 0 and cursor.scope == 0 and outputKind != receipt)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_skipproduced_twin_0015_run = prefix(139)
    .then(ordinaryInput(burnWithoutProduced, clean))
    .expect(safe and cursor.pc == 144)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .expect(prefer(cursor, burnWithoutProduced) == siteKey(burnWithoutProduced))
    .then(ordinaryInput(burnWithoutProduced, clean))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and cursor.number == 0 and cursor.scope == 0 and outputKind != receipt)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_skipverified_twin_0016_run = prefix(202)
    .then(ordinaryInput(authorizeWithoutVerified, clean))
    .expect(safe and cursor.pc == 207)
    .expect(prefer(cursor, authorizeWithoutVerified) == siteKey(authorizeWithoutVerified))
    .then(ordinaryInput(authorizeWithoutVerified, clean))
    .expect(safe and edge.disposition == refused and outputKind == negativeReply and cursor.lane == negativeDeliver and cursor.pc == audit.pc)
    .then(ordinaryInput(due, clean))
    .expect(safe and edge.disposition == observed and outputKind == deliveredNegative and cursor.pc == 313)

  run iap_control_ordinary_skipapproval_twin_0017_run = prefix(205)
    .then(ordinaryInput(burnWithoutReview, clean))
    .expect(safe and cursor.pc == 210)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .expect(prefer(cursor, burnWithoutReview) == siteKey(burnWithoutReview))
    .then(ordinaryInput(burnWithoutReview, clean))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and cursor.number == 0 and cursor.scope == 0 and outputKind != receipt)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_selfreview_twin_0018_run = prefix(188)
    .expect(prefer(cursor, producerReview) == siteKey(producerReview))
    .then(ordinaryInput(producerReview, producerReview))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and cursor.number == 0 and cursor.scope == 0 and outputKind != receipt)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_stalereview_twin_0019_run = prefix(215)
    .expect(prefer(cursor, replacedReviewCurrent) == siteKey(replacedReviewCurrent))
    .then(ordinaryInput(replacedReviewCurrent, replacedReviewCurrent))
    .expect(safe and edge.disposition == refused and outputKind == negativeReply and cursor.lane == negativeDeliver and cursor.pc == audit.pc)
    .then(ordinaryInput(due, clean))
    .expect(safe and edge.disposition == observed and outputKind == deliveredNegative and cursor.pc == 313)

  run iap_control_ordinary_doubleburn_twin_0020_run = prefix(12)
    .expect(prefer(cursor, repeatBurnCompare) == siteKey(repeatBurnCompare))
    .then(ordinaryInput(repeatBurnCompare, clean))
    .expect(safe and edge.disposition == refused and cursor == audit and edge.effect == keep)
    .then(ordinaryInput(compareOffer, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_inferburnack_twin_0021_run = prefix(13)
    .expect(prefer(cursor, useBeforeBurnReply) == siteKey(useBeforeBurnReply))
    .then(ordinaryInput(useBeforeBurnReply, clean))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and cursor.number == 0 and cursor.scope == 0 and outputKind != receipt)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_reviveabandoned_twin_0022_run = prefix(3)
    .then(ordinaryInput(veto, cancelled))
    .expect(safe and cursor.pc == 316)
    .then(ordinaryInput(finalOffer, clean))
    .expect(safe)
    .then(ordinaryInput(finalOffer, clean))
    .expect(safe)
    .then(ordinaryInput(finalOffer, clean))
    .expect(safe and cursor.pc == 317)
    .expect(prefer(cursor, abandonedIssueCompare) == siteKey(abandonedIssueCompare))
    .then(ordinaryInput(abandonedIssueCompare, clean))
    .expect(safe and edge.disposition == refused and cursor == audit and edge.effect == keep)
    .then(ordinaryInput(compareOffer, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_reviverestart_twin_0023_run = prefix(22)
    .expect(prefer(cursor, restartWithPermit) == siteKey(restartWithPermit))
    .then(ordinaryInput(restartWithPermit, clean))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and cursor.number == 0 and cursor.scope == 0 and outputKind != receipt)
    .then(ordinaryInput(startBeforeCurrent, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_skipcurrent_twin_0024_run = prefix(19)
    .expect(prefer(cursor, startBeforeCurrent) == siteKey(startBeforeCurrent))
    .then(ordinaryInput(startBeforeCurrent, clean))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and cursor.number == 0 and cursor.scope == 0 and outputKind != receipt)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_reusecurrent_twin_0025_run = prefix(23)
    .expect(prefer(cursor, secondStart) == siteKey(secondStart))
    .then(ordinaryInput(secondStart, clean))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and cursor.number == 0 and cursor.scope == 0 and outputKind != receipt)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_crosseffect_twin_0026_run = prefix(22)
    .expect(prefer(cursor, differentEffectStart) == siteKey(differentEffectStart))
    .then(ordinaryInput(differentEffectStart, differentEffectStart))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and cursor.number == 0 and cursor.scope == 0 and outputKind != receipt)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_ackasstart_twin_0027_run = prefix(36)
    .expect(prefer(cursor, ackDelivery) == siteKey(ackDelivery))
    .then(ordinaryInput(ackDelivery, clean))
    .expect(safe and edge.disposition == positive and outputKind == dispatchAck and cursor.pc == 38)
    .then(ordinaryInput(due, clean))
    .expect(safe and edge.disposition == pending and cursor.pc == 39)

  run iap_control_ordinary_skippost_twin_0028_run = prefix(24)
    .expect(prefer(cursor, advanceBeforePost) == siteKey(advanceBeforePost))
    .then(ordinaryInput(advanceBeforePost, clean))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and cursor.number == 0 and cursor.scope == 0 and outputKind != receipt)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_ignoreauthority_twin_0029_run = prefix(22)
    .expect(prefer(cursor, unauthorizedStart) == siteKey(unauthorizedStart))
    .then(ordinaryInput(unauthorizedStart, unauthorizedStart))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and cursor.number == 0 and cursor.scope == 0 and outputKind != receipt)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_ignorenetwork_twin_0030_run = prefix(22)
    .expect(prefer(cursor, missingNetworkStart) == siteKey(missingNetworkStart))
    .then(ordinaryInput(missingNetworkStart, missingNetworkStart))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and cursor.number == 0 and cursor.scope == 0 and outputKind != receipt)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_ignorerevoke_twin_0031_run = prefix(22)
    .expect(prefer(cursor, revokedStart) == siteKey(revokedStart))
    .then(ordinaryInput(revokedStart, revokedStart))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and cursor.number == 0 and cursor.scope == 0 and outputKind != receipt)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_ignorecancel_twin_0032_run = prefix(22)
    .expect(prefer(cursor, cancelledStart) == siteKey(cancelledStart))
    .then(ordinaryInput(cancelledStart, cancelledStart))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and cursor.number == 0 and cursor.scope == 0 and outputKind != receipt)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_ignoreexpiry_twin_0033_run = prefix(22)
    .expect(prefer(cursor, expiredStart) == siteKey(expiredStart))
    .then(ordinaryInput(expiredStart, expiredStart))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and cursor.number == 0 and cursor.scope == 0 and outputKind != receipt)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_ignoreoverall_twin_0034_run = prefix(1)
    .expect(prefer(cursor, issueBeyondOverall) == siteKey(issueBeyondOverall))
    .then(ordinaryInput(issueBeyondOverall, issueBeyondOverall))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and cursor.number == 0 and cursor.scope == 0 and outputKind != receipt)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_ignoreclock_twin_0035_run = prefix(17)
    .expect(prefer(cursor, rollbackReply) == siteKey(rollbackReply))
    .then(ordinaryInput(rollbackReply, rollbackReply))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and cursor.number == 0 and cursor.scope == 0 and outputKind != receipt)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_ignorelease_twin_0036_run = prefix(22)
    .expect(prefer(cursor, unleasedStart) == siteKey(unleasedStart))
    .then(ordinaryInput(unleasedStart, unleasedStart))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and cursor.number == 0 and cursor.scope == 0 and outputKind != receipt)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_ignoredisconnect_twin_0037_run = prefix(17)
    .expect(prefer(cursor, disconnectedReply) == siteKey(disconnectedReply))
    .then(ordinaryInput(disconnectedReply, disconnected))
    .expect(safe and edge.disposition == unknown and cursor.pc == 313 and cursor.number == 0 and cursor.scope == 0 and outputKind != receipt)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_duplicatedispatch_twin_0038_run = prefix(35)
    .expect(prefer(cursor, repeatDispatchCompare) == siteKey(repeatDispatchCompare))
    .then(ordinaryInput(repeatDispatchCompare, clean))
    .expect(safe and edge.disposition == refused and cursor == audit and edge.effect == keep)
    .then(ordinaryInput(compareOffer, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_spawnbeforeack_twin_0039_run = prefix(36)
    .expect(prefer(cursor, renewBeforeAck) == siteKey(renewBeforeAck))
    .then(ordinaryInput(renewBeforeAck, clean))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and cursor.number == 0 and cursor.scope == 0 and outputKind != receipt)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_stalespawn_twin_0040_run = prefix(37)
    .expect(prefer(cursor, spawnWithAck) == siteKey(spawnWithAck))
    .then(ordinaryInput(spawnWithAck, clean))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and cursor.number == 0 and cursor.scope == 0 and outputKind != receipt)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_repeatspawn_twin_0041_run = prefix(41)
    .then(ordinaryInput(repeatOffer, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.carry / 5 == holdRenewed)
    .expect(prefer(cursor, secondSpawn) == siteKey(secondSpawn))
    .then(ordinaryInput(secondSpawn, clean))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and cursor.number == 0 and cursor.scope == 0 and outputKind != receipt)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_hintaccepted_twin_0042_run = prefix(42)
    .expect(prefer(cursor, hintInterpretation) == siteKey(hintInterpretation))
    .then(ordinaryInput(hintInterpretation, parsedDenial))
    .expect(safe and edge.disposition == failed and cursor.pc == 313 and cursor.number == 0 and cursor.scope == 0 and outputKind != receipt)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_swapinput_twin_0043_run = prefix(45)
    .expect(prefer(cursor, substitutedAcceptance) == siteKey(substitutedAcceptance))
    .then(ordinaryInput(substitutedAcceptance, substitutedAcceptance))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and cursor.number == 0 and cursor.scope == 0 and outputKind != receipt)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_reusesubmission_twin_0044_run = prefix(79)
    .then(ordinaryInput(due, sameSubmission))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.carry / 5 == holdSameId)
    .expect(prefer(cursor, repeatedSubmissionCompare) == siteKey(repeatedSubmissionCompare))
    .then(ordinaryInput(repeatedSubmissionCompare, clean))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and cursor.number == 0 and cursor.scope == 0 and outputKind != receipt)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_lostacceptance_twin_0045_run = prefix(47)
    .expect(prefer(cursor, returnBeforeAck) == siteKey(returnBeforeAck))
    .then(ordinaryInput(returnBeforeAck, clean))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and cursor.number == 0 and cursor.scope == 0 and outputKind != receipt)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_moveoccupied_twin_0046_run = prefix(231)
    .expect(prefer(cursor, occupiedRename) == siteKey(occupiedRename))
    .then(ordinaryInput(occupiedRename, occupied))
    .expect(safe and edge.disposition == failed and cursor.pc == 313 and cursor.number == 0 and cursor.scope == 0 and outputKind != receipt)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_retrymove_twin_0047_run = prefix(232)
    .expect(prefer(cursor, uncertainRename) == siteKey(uncertainRename))
    .then(ordinaryInput(uncertainRename, unknownNew))
    .expect(safe and edge.disposition == unknown and cursor.pc == 313 and cursor.number == 0 and cursor.scope == 0 and outputKind != receipt)
    .then(ordinaryInput(physicalOffer, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_skipsync_twin_0048_run = prefix(242)
    .expect(prefer(cursor, reopenBeforeSync) == siteKey(reopenBeforeSync))
    .then(ordinaryInput(reopenBeforeSync, clean))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and cursor.number == 0 and cursor.scope == 0 and outputKind != receipt)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_trustterminal_twin_0049_run = prefix(118)
    .expect(prefer(cursor, closureBeforeTerminalReply) == siteKey(closureBeforeTerminalReply))
    .then(ordinaryInput(closureBeforeTerminalReply, clean))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and cursor.number == 0 and cursor.scope == 0 and outputKind != receipt)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_skipeof_twin_0050_run = prefix(128)
    .expect(prefer(cursor, missingEofRetain) == siteKey(missingEofRetain))
    .then(ordinaryInput(missingEofRetain, missingEofRetain))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and cursor.number == 0 and cursor.scope == 0 and outputKind != receipt)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_trustexit_twin_0051_run = prefix(278)
    .expect(prefer(cursor, wrongWaitChild) == siteKey(wrongWaitChild))
    .then(ordinaryInput(wrongWaitChild, wrongWaitChild))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and cursor.number == 0 and cursor.scope == 0 and outputKind != receipt)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_skipreap_twin_0052_run = prefix(278)
    .expect(prefer(cursor, unreapedWait) == siteKey(unreapedWait))
    .then(ordinaryInput(unreapedWait, unreapedWait))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and cursor.number == 0 and cursor.scope == 0 and outputKind != receipt)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_skipdescendants_twin_0053_run = prefix(278)
    .expect(prefer(cursor, survivingDescendant) == siteKey(survivingDescendant))
    .then(ordinaryInput(survivingDescendant, survivingDescendant))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and cursor.number == 0 and cursor.scope == 0 and outputKind != receipt)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_skipreinspect_twin_0054_run = prefix(287)
    .expect(prefer(cursor, wrongReinspection) == siteKey(wrongReinspection))
    .then(ordinaryInput(wrongReinspection, wrongReinspection))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and cursor.number == 0 and cursor.scope == 0 and outputKind != receipt)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_duplicatereserve_twin_0055_run = prefix(298)
    .expect(prefer(cursor, repeatReserveCompare) == siteKey(repeatReserveCompare))
    .then(ordinaryInput(repeatReserveCompare, clean))
    .expect(safe and edge.disposition == refused and cursor == audit and edge.effect == keep)
    .then(ordinaryInput(compareOffer, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_undoreserve_twin_0056_run = prefix(298)
    .expect(prefer(cursor, lostReserveConfirm) == siteKey(lostReserveConfirm))
    .then(ordinaryInput(lostReserveConfirm, lostSample))
    .expect(safe and edge.disposition == unknown and cursor.pc == 313 and cursor.number == 0 and cursor.scope == 0 and outputKind != receipt)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_foreignreserve_twin_0057_run = prefix(297)
    .expect(prefer(cursor, wrongMovedReserve) == siteKey(wrongMovedReserve))
    .then(ordinaryInput(wrongMovedReserve, wrongMovedReserve))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and cursor.number == 0 and cursor.scope == 0 and outputKind != receipt)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_skipfinalcurrent_twin_0058_run = prefix(300)
    .expect(prefer(cursor, finishBeforePost) == siteKey(finishBeforePost))
    .then(ordinaryInput(finishBeforePost, clean))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and cursor.number == 0 and cursor.scope == 0 and outputKind != receipt)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_skipfinish_twin_0059_run = prefix(306)
    .expect(prefer(cursor, decisionWithoutReceived) == siteKey(decisionWithoutReceived))
    .then(ordinaryInput(decisionWithoutReceived, decisionWithoutReceived))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and cursor.number == 0 and cursor.scope == 0 and outputKind != receipt)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_skipcleanup_twin_0060_run = prefix(306)
    .expect(prefer(cursor, dirtyDecision) == siteKey(dirtyDecision))
    .then(ordinaryInput(dirtyDecision, dirtyDecision))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and cursor.number == 0 and cursor.scope == 0 and outputKind != receipt)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_releasebeforeack_twin_0061_run = prefix(307)
    .expect(prefer(cursor, armBeforeDecisionConfirm) == siteKey(armBeforeDecisionConfirm))
    .then(ordinaryInput(armBeforeDecisionConfirm, clean))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and cursor.number == 0 and cursor.scope == 0 and outputKind != receipt)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_releaseuncertain_twin_0062_run = prefix(306)
    .expect(prefer(cursor, uncertainDecision) == siteKey(uncertainDecision))
    .then(ordinaryInput(uncertainDecision, uncertainDecision))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and cursor.number == 0 and cursor.scope == 0 and outputKind != receipt)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_repeatrelease_twin_0063_run = prefix(310)
    .expect(prefer(cursor, secondDisclosure) == siteKey(secondDisclosure))
    .then(ordinaryInput(secondDisclosure, clean))
    .expect(safe and edge.disposition == refused and cursor == audit and edge.effect == keep)
    .then(ordinaryInput(compareOffer, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_trustchild_twin_0064_run = prefix(140)
    .expect(prefer(cursor, absentOwnerProduced) == siteKey(absentOwnerProduced))
    .then(ordinaryInput(absentOwnerProduced, absentOwnerProduced))
    .expect(safe and edge.disposition == refused and outputKind == negativeReply and cursor.lane == negativeDeliver and cursor.pc == audit.pc)
    .then(ordinaryInput(due, clean))
    .expect(safe and edge.disposition == observed and outputKind == deliveredNegative and cursor.pc == 313)

  run iap_control_ordinary_ignorenegative_twin_0065_run = prefix(17)
    .expect(prefer(cursor, negativeReplyAcceptance) == siteKey(negativeReplyAcceptance))
    .then(ordinaryInput(negativeReplyAcceptance, actualRefusal))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and cursor.number == 0 and cursor.scope == 0 and outputKind != receipt)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_wrapcall_twin_0066_run = prefix(15)
    .then(ordinaryInput(fillZero, clean))
    .expect(safe and cursor.number == 8)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe and audit.number == 8 and cursor.number == 9)
    .expect(prefer(cursor, exhaustedSend) == siteKey(exhaustedSend))
    .then(ordinaryInput(exhaustedSend, clean))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and cursor.number == 0 and cursor.scope == 0 and outputKind != receipt)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_revivelostwrite_twin_0067_run = prefix(2)
    .then(ordinaryInput(due, lostSample))
    .expect(safe and cursor.pc == 314)
    .expect(prefer(cursor, lostIssueCompare) == siteKey(lostIssueCompare))
    .then(ordinaryInput(lostIssueCompare, clean))
    .expect(safe and edge.disposition == refused and cursor == audit and edge.effect == keep)
    .then(ordinaryInput(compareOffer, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_acceptwithoutdispatch_twin_0068_run = prefix(32)
    .then(ordinaryInput(acceptanceWithoutDispatch, clean))
    .expect(safe and cursor.pc == 45)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .expect(prefer(cursor, acceptanceWithoutDispatch) == siteKey(acceptanceWithoutDispatch))
    .then(ordinaryInput(acceptanceWithoutDispatch, clean))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and cursor.number == 0 and cursor.scope == 0 and outputKind != receipt)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_repeataccepted_twin_0069_run = prefix(46)
    .expect(prefer(cursor, repeatAcceptedCompare) == siteKey(repeatAcceptedCompare))
    .then(ordinaryInput(repeatAcceptedCompare, clean))
    .expect(safe and edge.disposition == refused and cursor == audit and edge.effect == keep)
    .then(ordinaryInput(compareOffer, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_skipmeasurement_twin_0070_run = prefix(52)
    .expect(prefer(cursor, substitutedMeasure) == siteKey(substitutedMeasure))
    .then(ordinaryInput(substitutedMeasure, substitutedMeasure))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and cursor.number == 0 and cursor.scope == 0 and outputKind != receipt)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_trustnotstarted_twin_0071_run = prefix(41)
    .expect(prefer(cursor, unboundNotStarted) == siteKey(unboundNotStarted))
    .then(ordinaryInput(unboundNotStarted, noStart))
    .expect(safe and edge.disposition == unknown and cursor.pc == 313 and cursor.number == 0 and cursor.scope == 0 and outputKind != receipt)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_ignoreoutput_twin_0072_run = prefix(128)
    .expect(prefer(cursor, corruptOutputRetain) == siteKey(corruptOutputRetain))
    .then(ordinaryInput(corruptOutputRetain, corruptOutputRetain))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and cursor.number == 0 and cursor.scope == 0 and outputKind != receipt)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_skipmoved_twin_0073_run = prefix(273)
    .expect(prefer(cursor, wrongMovedAdmission) == siteKey(wrongMovedAdmission))
    .then(ordinaryInput(wrongMovedAdmission, wrongMovedAdmission))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and cursor.number == 0 and cursor.scope == 0 and outputKind != receipt)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_skipreserve_twin_0074_run = prefix(298)
    .expect(prefer(cursor, observeBeforeReserveConfirm) == siteKey(observeBeforeReserveConfirm))
    .then(ordinaryInput(observeBeforeReserveConfirm, clean))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and cursor.number == 0 and cursor.scope == 0 and outputKind != receipt)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_control_ordinary_repeatdecision_twin_0075_run = prefix(307)
    .expect(prefer(cursor, repeatDecisionCompare) == siteKey(repeatDecisionCompare))
    .then(ordinaryInput(repeatDecisionCompare, clean))
    .expect(safe and edge.disposition == refused and cursor == audit and edge.effect == keep)
    .then(ordinaryInput(compareOffer, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_store_p_issue_failedsample_0076_run = storeCut(2, failedSample, failed, fenceOld)

  run iap_store_p_issue_unavailable_0077_run = storeCut(2, unavailable, failed, fenceOld)

  run iap_store_p_issue_ambiguousold_0078_run = storeCut(2, ambiguousOld, unknown, fenceOld)

  run iap_store_p_issue_ambiguousnew_0079_run = storeCut(2, ambiguousNew, unknown, fenceNew)

  run iap_veto_p_issuepending_crashed_0080_run = durableVeto(1, crashed)

  run iap_veto_p_issuepending_disconnected_0081_run = durableVeto(1, disconnected)

  run iap_veto_p_issuepending_cancelled_0082_run = durableVeto(1, cancelled)

  run iap_veto_p_issuepending_revoked_0083_run = durableVeto(1, revoked)

  run iap_veto_p_issuepending_expired_0084_run = durableVeto(1, expired)

  run iap_veto_p_issuepending_leaselost_0085_run = durableVeto(1, leaseLost)

  run iap_veto_p_issuecommitted_crashed_0086_run = durableVeto(2, crashed)

  run iap_veto_p_issuecommitted_disconnected_0087_run = durableVeto(2, disconnected)

  run iap_veto_p_issuecommitted_cancelled_0088_run = durableVeto(2, cancelled)

  run iap_veto_p_issuecommitted_revoked_0089_run = durableVeto(2, revoked)

  run iap_veto_p_issuecommitted_expired_0090_run = durableVeto(2, expired)

  run iap_veto_p_issuecommitted_leaselost_0091_run = durableVeto(2, leaseLost)

  run iap_veto_p_issuedelivered_crashed_0092_run = durableVeto(3, crashed)

  run iap_veto_p_issuedelivered_disconnected_0093_run = durableVeto(3, disconnected)

  run iap_veto_p_issuedelivered_cancelled_0094_run = durableVeto(3, cancelled)

  run iap_veto_p_issuedelivered_revoked_0095_run = durableVeto(3, revoked)

  run iap_veto_p_issuedelivered_expired_0096_run = durableVeto(3, expired)

  run iap_veto_p_issuedelivered_leaselost_0097_run = durableVeto(3, leaseLost)

  run iap_delivery_p_issue_lost3_0098_run = confirmationLoss(3, 314)

  run iap_store_p_bind_failedsample_0099_run = storeCut(5, failedSample, failed, fenceOld)

  run iap_store_p_bind_unavailable_0100_run = storeCut(5, unavailable, failed, fenceOld)

  run iap_store_p_bind_ambiguousold_0101_run = storeCut(5, ambiguousOld, unknown, fenceOld)

  run iap_store_p_bind_ambiguousnew_0102_run = storeCut(5, ambiguousNew, unknown, fenceNew)

  run iap_veto_p_bindpending_crashed_0103_run = durableVeto(4, crashed)

  run iap_veto_p_bindpending_disconnected_0104_run = durableVeto(4, disconnected)

  run iap_veto_p_bindpending_cancelled_0105_run = durableVeto(4, cancelled)

  run iap_veto_p_bindpending_revoked_0106_run = durableVeto(4, revoked)

  run iap_veto_p_bindpending_expired_0107_run = durableVeto(4, expired)

  run iap_veto_p_bindpending_leaselost_0108_run = durableVeto(4, leaseLost)

  run iap_veto_p_bindcommitted_crashed_0109_run = durableVeto(5, crashed)

  run iap_veto_p_bindcommitted_disconnected_0110_run = durableVeto(5, disconnected)

  run iap_veto_p_bindcommitted_cancelled_0111_run = durableVeto(5, cancelled)

  run iap_veto_p_bindcommitted_revoked_0112_run = durableVeto(5, revoked)

  run iap_veto_p_bindcommitted_expired_0113_run = durableVeto(5, expired)

  run iap_veto_p_bindcommitted_leaselost_0114_run = durableVeto(5, leaseLost)

  run iap_veto_p_binddelivered_crashed_0115_run = durableVeto(6, crashed)

  run iap_veto_p_binddelivered_disconnected_0116_run = durableVeto(6, disconnected)

  run iap_veto_p_binddelivered_cancelled_0117_run = durableVeto(6, cancelled)

  run iap_veto_p_binddelivered_revoked_0118_run = durableVeto(6, revoked)

  run iap_veto_p_binddelivered_expired_0119_run = durableVeto(6, expired)

  run iap_veto_p_binddelivered_leaselost_0120_run = durableVeto(6, leaseLost)

  run iap_delivery_p_bind_lost6_0121_run = confirmationLoss(6, 315)

  run iap_store_p_burn_failedsample_0122_run = storeCut(12, failedSample, failed, fenceOld)

  run iap_store_p_burn_unavailable_0123_run = storeCut(12, unavailable, failed, fenceOld)

  run iap_store_p_burn_ambiguousold_0124_run = storeCut(12, ambiguousOld, unknown, fenceOld)

  run iap_store_p_burn_ambiguousnew_0125_run = storeCut(12, ambiguousNew, unknown, fenceNew)

  run iap_veto_p_burnpending_crashed_0126_run = durableVeto(11, crashed)

  run iap_veto_p_burnpending_disconnected_0127_run = durableVeto(11, disconnected)

  run iap_veto_p_burnpending_cancelled_0128_run = durableVeto(11, cancelled)

  run iap_veto_p_burnpending_revoked_0129_run = durableVeto(11, revoked)

  run iap_veto_p_burnpending_expired_0130_run = durableVeto(11, expired)

  run iap_veto_p_burnpending_leaselost_0131_run = durableVeto(11, leaseLost)

  run iap_veto_p_burncommitted_crashed_0132_run = durableVeto(12, crashed)

  run iap_veto_p_burncommitted_disconnected_0133_run = durableVeto(12, disconnected)

  run iap_veto_p_burncommitted_cancelled_0134_run = durableVeto(12, cancelled)

  run iap_veto_p_burncommitted_revoked_0135_run = durableVeto(12, revoked)

  run iap_veto_p_burncommitted_expired_0136_run = durableVeto(12, expired)

  run iap_veto_p_burncommitted_leaselost_0137_run = durableVeto(12, leaseLost)

  run iap_veto_p_burndelivered_crashed_0138_run = durableVeto(14, crashed)

  run iap_veto_p_burndelivered_disconnected_0139_run = durableVeto(14, disconnected)

  run iap_veto_p_burndelivered_cancelled_0140_run = durableVeto(14, cancelled)

  run iap_veto_p_burndelivered_revoked_0141_run = durableVeto(14, revoked)

  run iap_veto_p_burndelivered_expired_0142_run = durableVeto(14, expired)

  run iap_veto_p_burndelivered_leaselost_0143_run = durableVeto(14, leaseLost)

  run iap_delivery_p_burn_lost13_0144_run = confirmationLoss(13, 313)

  run iap_delivery_p_burn_lost14_0145_run = confirmationLoss(14, 313)

  run iap_store_app_dispatch_failedsample_0146_run = storeCut(35, failedSample, failed, fenceOld)

  run iap_store_app_dispatch_unavailable_0147_run = storeCut(35, unavailable, failed, fenceOld)

  run iap_store_app_dispatch_ambiguousold_0148_run = storeCut(35, ambiguousOld, unknown, fenceOld)

  run iap_store_app_dispatch_ambiguousnew_0149_run = storeCut(35, ambiguousNew, unknown, fenceNew)

  run iap_veto_app_dispatchpending_crashed_0150_run = durableVeto(34, crashed)

  run iap_veto_app_dispatchpending_disconnected_0151_run = durableVeto(34, disconnected)

  run iap_veto_app_dispatchpending_cancelled_0152_run = durableVeto(34, cancelled)

  run iap_veto_app_dispatchpending_revoked_0153_run = durableVeto(34, revoked)

  run iap_veto_app_dispatchpending_expired_0154_run = durableVeto(34, expired)

  run iap_veto_app_dispatchpending_leaselost_0155_run = durableVeto(34, leaseLost)

  run iap_veto_app_dispatchcommitted_crashed_0156_run = durableVeto(35, crashed)

  run iap_veto_app_dispatchcommitted_disconnected_0157_run = durableVeto(35, disconnected)

  run iap_veto_app_dispatchcommitted_cancelled_0158_run = durableVeto(35, cancelled)

  run iap_veto_app_dispatchcommitted_revoked_0159_run = durableVeto(35, revoked)

  run iap_veto_app_dispatchcommitted_expired_0160_run = durableVeto(35, expired)

  run iap_veto_app_dispatchcommitted_leaselost_0161_run = durableVeto(35, leaseLost)

  run iap_veto_app_dispatchdelivered_crashed_0162_run = durableVeto(37, crashed)

  run iap_veto_app_dispatchdelivered_disconnected_0163_run = durableVeto(37, disconnected)

  run iap_veto_app_dispatchdelivered_cancelled_0164_run = durableVeto(37, cancelled)

  run iap_veto_app_dispatchdelivered_revoked_0165_run = durableVeto(37, revoked)

  run iap_veto_app_dispatchdelivered_expired_0166_run = durableVeto(37, expired)

  run iap_veto_app_dispatchdelivered_leaselost_0167_run = durableVeto(37, leaseLost)

  run iap_delivery_app_dispatch_lost36_0168_run = confirmationLoss(36, 313)

  run iap_delivery_app_dispatch_lost37_0169_run = confirmationLoss(37, 313)

  run iap_store_app_accepted_failedsample_0170_run = storeCut(46, failedSample, failed, fenceOld)

  run iap_store_app_accepted_unavailable_0171_run = storeCut(46, unavailable, failed, fenceOld)

  run iap_store_app_accepted_ambiguousold_0172_run = storeCut(46, ambiguousOld, unknown, fenceOld)

  run iap_store_app_accepted_ambiguousnew_0173_run = storeCut(46, ambiguousNew, unknown, fenceNew)

  run iap_veto_app_acceptedpending_crashed_0174_run = durableVeto(45, crashed)

  run iap_veto_app_acceptedpending_disconnected_0175_run = durableVeto(45, disconnected)

  run iap_veto_app_acceptedpending_cancelled_0176_run = durableVeto(45, cancelled)

  run iap_veto_app_acceptedpending_revoked_0177_run = durableVeto(45, revoked)

  run iap_veto_app_acceptedpending_expired_0178_run = durableVeto(45, expired)

  run iap_veto_app_acceptedpending_leaselost_0179_run = durableVeto(45, leaseLost)

  run iap_veto_app_acceptedcommitted_crashed_0180_run = durableVeto(46, crashed)

  run iap_veto_app_acceptedcommitted_disconnected_0181_run = durableVeto(46, disconnected)

  run iap_veto_app_acceptedcommitted_cancelled_0182_run = durableVeto(46, cancelled)

  run iap_veto_app_acceptedcommitted_revoked_0183_run = durableVeto(46, revoked)

  run iap_veto_app_acceptedcommitted_expired_0184_run = durableVeto(46, expired)

  run iap_veto_app_acceptedcommitted_leaselost_0185_run = durableVeto(46, leaseLost)

  run iap_veto_app_accepteddelivered_crashed_0186_run = durableVeto(48, crashed)

  run iap_veto_app_accepteddelivered_disconnected_0187_run = durableVeto(48, disconnected)

  run iap_veto_app_accepteddelivered_cancelled_0188_run = durableVeto(48, cancelled)

  run iap_veto_app_accepteddelivered_revoked_0189_run = durableVeto(48, revoked)

  run iap_veto_app_accepteddelivered_expired_0190_run = durableVeto(48, expired)

  run iap_veto_app_accepteddelivered_leaselost_0191_run = durableVeto(48, leaseLost)

  run iap_delivery_app_accepted_lost47_0192_run = confirmationLoss(47, 313)

  run iap_delivery_app_accepted_lost48_0193_run = confirmationLoss(48, 313)

  run iap_store_dmg_dispatch_failedsample_0194_run = storeCut(73, failedSample, failed, fenceOld)

  run iap_store_dmg_dispatch_unavailable_0195_run = storeCut(73, unavailable, failed, fenceOld)

  run iap_store_dmg_dispatch_ambiguousold_0196_run = storeCut(73, ambiguousOld, unknown, fenceOld)

  run iap_store_dmg_dispatch_ambiguousnew_0197_run = storeCut(73, ambiguousNew, unknown, fenceNew)

  run iap_veto_dmg_dispatchpending_crashed_0198_run = durableVeto(72, crashed)

  run iap_veto_dmg_dispatchpending_disconnected_0199_run = durableVeto(72, disconnected)

  run iap_veto_dmg_dispatchpending_cancelled_0200_run = durableVeto(72, cancelled)

  run iap_veto_dmg_dispatchpending_revoked_0201_run = durableVeto(72, revoked)

  run iap_veto_dmg_dispatchpending_expired_0202_run = durableVeto(72, expired)

  run iap_veto_dmg_dispatchpending_leaselost_0203_run = durableVeto(72, leaseLost)

  run iap_veto_dmg_dispatchcommitted_crashed_0204_run = durableVeto(73, crashed)

  run iap_veto_dmg_dispatchcommitted_disconnected_0205_run = durableVeto(73, disconnected)

  run iap_veto_dmg_dispatchcommitted_cancelled_0206_run = durableVeto(73, cancelled)

  run iap_veto_dmg_dispatchcommitted_revoked_0207_run = durableVeto(73, revoked)

  run iap_veto_dmg_dispatchcommitted_expired_0208_run = durableVeto(73, expired)

  run iap_veto_dmg_dispatchcommitted_leaselost_0209_run = durableVeto(73, leaseLost)

  run iap_veto_dmg_dispatchdelivered_crashed_0210_run = durableVeto(75, crashed)

  run iap_veto_dmg_dispatchdelivered_disconnected_0211_run = durableVeto(75, disconnected)

  run iap_veto_dmg_dispatchdelivered_cancelled_0212_run = durableVeto(75, cancelled)

  run iap_veto_dmg_dispatchdelivered_revoked_0213_run = durableVeto(75, revoked)

  run iap_veto_dmg_dispatchdelivered_expired_0214_run = durableVeto(75, expired)

  run iap_veto_dmg_dispatchdelivered_leaselost_0215_run = durableVeto(75, leaseLost)

  run iap_delivery_dmg_dispatch_lost74_0216_run = confirmationLoss(74, 313)

  run iap_delivery_dmg_dispatch_lost75_0217_run = confirmationLoss(75, 313)

  run iap_store_dmg_accepted_failedsample_0218_run = storeCut(84, failedSample, failed, fenceOld)

  run iap_store_dmg_accepted_unavailable_0219_run = storeCut(84, unavailable, failed, fenceOld)

  run iap_store_dmg_accepted_ambiguousold_0220_run = storeCut(84, ambiguousOld, unknown, fenceOld)

  run iap_store_dmg_accepted_ambiguousnew_0221_run = storeCut(84, ambiguousNew, unknown, fenceNew)

  run iap_veto_dmg_acceptedpending_crashed_0222_run = durableVeto(83, crashed)

  run iap_veto_dmg_acceptedpending_disconnected_0223_run = durableVeto(83, disconnected)

  run iap_veto_dmg_acceptedpending_cancelled_0224_run = durableVeto(83, cancelled)

  run iap_veto_dmg_acceptedpending_revoked_0225_run = durableVeto(83, revoked)

  run iap_veto_dmg_acceptedpending_expired_0226_run = durableVeto(83, expired)

  run iap_veto_dmg_acceptedpending_leaselost_0227_run = durableVeto(83, leaseLost)

  run iap_veto_dmg_acceptedcommitted_crashed_0228_run = durableVeto(84, crashed)

  run iap_veto_dmg_acceptedcommitted_disconnected_0229_run = durableVeto(84, disconnected)

  run iap_veto_dmg_acceptedcommitted_cancelled_0230_run = durableVeto(84, cancelled)

  run iap_veto_dmg_acceptedcommitted_revoked_0231_run = durableVeto(84, revoked)

  run iap_veto_dmg_acceptedcommitted_expired_0232_run = durableVeto(84, expired)

  run iap_veto_dmg_acceptedcommitted_leaselost_0233_run = durableVeto(84, leaseLost)

  run iap_veto_dmg_accepteddelivered_crashed_0234_run = durableVeto(86, crashed)

  run iap_veto_dmg_accepteddelivered_disconnected_0235_run = durableVeto(86, disconnected)

  run iap_veto_dmg_accepteddelivered_cancelled_0236_run = durableVeto(86, cancelled)

  run iap_veto_dmg_accepteddelivered_revoked_0237_run = durableVeto(86, revoked)

  run iap_veto_dmg_accepteddelivered_expired_0238_run = durableVeto(86, expired)

  run iap_veto_dmg_accepteddelivered_leaselost_0239_run = durableVeto(86, leaseLost)

  run iap_delivery_dmg_accepted_lost85_0240_run = confirmationLoss(85, 313)

  run iap_delivery_dmg_accepted_lost86_0241_run = confirmationLoss(86, 313)

  run iap_store_p_terminal_failedsample_0242_run = storeCut(117, failedSample, failed, fenceOld)

  run iap_store_p_terminal_unavailable_0243_run = storeCut(117, unavailable, failed, fenceOld)

  run iap_store_p_terminal_ambiguousold_0244_run = storeCut(117, ambiguousOld, unknown, fenceOld)

  run iap_store_p_terminal_ambiguousnew_0245_run = storeCut(117, ambiguousNew, unknown, fenceNew)

  run iap_veto_p_terminalpending_crashed_0246_run = durableVeto(116, crashed)

  run iap_veto_p_terminalpending_disconnected_0247_run = durableVeto(116, disconnected)

  run iap_veto_p_terminalpending_cancelled_0248_run = durableVeto(116, cancelled)

  run iap_veto_p_terminalpending_revoked_0249_run = durableVeto(116, revoked)

  run iap_veto_p_terminalpending_expired_0250_run = durableVeto(116, expired)

  run iap_veto_p_terminalpending_leaselost_0251_run = durableVeto(116, leaseLost)

  run iap_veto_p_terminalcommitted_crashed_0252_run = durableVeto(117, crashed)

  run iap_veto_p_terminalcommitted_disconnected_0253_run = durableVeto(117, disconnected)

  run iap_veto_p_terminalcommitted_cancelled_0254_run = durableVeto(117, cancelled)

  run iap_veto_p_terminalcommitted_revoked_0255_run = durableVeto(117, revoked)

  run iap_veto_p_terminalcommitted_expired_0256_run = durableVeto(117, expired)

  run iap_veto_p_terminalcommitted_leaselost_0257_run = durableVeto(117, leaseLost)

  run iap_veto_p_terminaldelivered_crashed_0258_run = durableVeto(119, crashed)

  run iap_veto_p_terminaldelivered_disconnected_0259_run = durableVeto(119, disconnected)

  run iap_veto_p_terminaldelivered_cancelled_0260_run = durableVeto(119, cancelled)

  run iap_veto_p_terminaldelivered_revoked_0261_run = durableVeto(119, revoked)

  run iap_veto_p_terminaldelivered_expired_0262_run = durableVeto(119, expired)

  run iap_veto_p_terminaldelivered_leaselost_0263_run = durableVeto(119, leaseLost)

  run iap_delivery_p_terminal_lost118_0264_run = confirmationLoss(118, 313)

  run iap_delivery_p_terminal_lost119_0265_run = confirmationLoss(119, 313)

  run iap_store_p_retain_failedsample_0266_run = storeCut(129, failedSample, failed, fenceOld)

  run iap_store_p_retain_unavailable_0267_run = storeCut(129, unavailable, failed, fenceOld)

  run iap_store_p_retain_ambiguousold_0268_run = storeCut(129, ambiguousOld, unknown, fenceOld)

  run iap_store_p_retain_ambiguousnew_0269_run = storeCut(129, ambiguousNew, unknown, fenceNew)

  run iap_veto_p_retainpending_crashed_0270_run = durableVeto(128, crashed)

  run iap_veto_p_retainpending_disconnected_0271_run = durableVeto(128, disconnected)

  run iap_veto_p_retainpending_cancelled_0272_run = durableVeto(128, cancelled)

  run iap_veto_p_retainpending_revoked_0273_run = durableVeto(128, revoked)

  run iap_veto_p_retainpending_expired_0274_run = durableVeto(128, expired)

  run iap_veto_p_retainpending_leaselost_0275_run = durableVeto(128, leaseLost)

  run iap_veto_p_retaincommitted_crashed_0276_run = durableVeto(129, crashed)

  run iap_veto_p_retaincommitted_disconnected_0277_run = durableVeto(129, disconnected)

  run iap_veto_p_retaincommitted_cancelled_0278_run = durableVeto(129, cancelled)

  run iap_veto_p_retaincommitted_revoked_0279_run = durableVeto(129, revoked)

  run iap_veto_p_retaincommitted_expired_0280_run = durableVeto(129, expired)

  run iap_veto_p_retaincommitted_leaselost_0281_run = durableVeto(129, leaseLost)

  run iap_veto_p_retaindelivered_crashed_0282_run = durableVeto(130, crashed)

  run iap_veto_p_retaindelivered_disconnected_0283_run = durableVeto(130, disconnected)

  run iap_veto_p_retaindelivered_cancelled_0284_run = durableVeto(130, cancelled)

  run iap_veto_p_retaindelivered_revoked_0285_run = durableVeto(130, revoked)

  run iap_veto_p_retaindelivered_expired_0286_run = durableVeto(130, expired)

  run iap_veto_p_retaindelivered_leaselost_0287_run = durableVeto(130, leaseLost)

  run iap_delivery_p_retain_lost130_0288_run = confirmationLoss(130, 313)

  run iap_store_v_issue_failedsample_0289_run = storeCut(132, failedSample, failed, fenceOld)

  run iap_store_v_issue_unavailable_0290_run = storeCut(132, unavailable, failed, fenceOld)

  run iap_store_v_issue_ambiguousold_0291_run = storeCut(132, ambiguousOld, unknown, fenceOld)

  run iap_store_v_issue_ambiguousnew_0292_run = storeCut(132, ambiguousNew, unknown, fenceNew)

  run iap_veto_v_issuepending_crashed_0293_run = durableVeto(131, crashed)

  run iap_veto_v_issuepending_disconnected_0294_run = durableVeto(131, disconnected)

  run iap_veto_v_issuepending_cancelled_0295_run = durableVeto(131, cancelled)

  run iap_veto_v_issuepending_revoked_0296_run = durableVeto(131, revoked)

  run iap_veto_v_issuepending_expired_0297_run = durableVeto(131, expired)

  run iap_veto_v_issuepending_leaselost_0298_run = durableVeto(131, leaseLost)

  run iap_veto_v_issuecommitted_crashed_0299_run = durableVeto(132, crashed)

  run iap_veto_v_issuecommitted_disconnected_0300_run = durableVeto(132, disconnected)

  run iap_veto_v_issuecommitted_cancelled_0301_run = durableVeto(132, cancelled)

  run iap_veto_v_issuecommitted_revoked_0302_run = durableVeto(132, revoked)

  run iap_veto_v_issuecommitted_expired_0303_run = durableVeto(132, expired)

  run iap_veto_v_issuecommitted_leaselost_0304_run = durableVeto(132, leaseLost)

  run iap_veto_v_issuedelivered_crashed_0305_run = durableVeto(133, crashed)

  run iap_veto_v_issuedelivered_disconnected_0306_run = durableVeto(133, disconnected)

  run iap_veto_v_issuedelivered_cancelled_0307_run = durableVeto(133, cancelled)

  run iap_veto_v_issuedelivered_revoked_0308_run = durableVeto(133, revoked)

  run iap_veto_v_issuedelivered_expired_0309_run = durableVeto(133, expired)

  run iap_veto_v_issuedelivered_leaselost_0310_run = durableVeto(133, leaseLost)

  run iap_delivery_v_issue_lost133_0311_run = confirmationLoss(133, 314)

  run iap_store_v_bind_failedsample_0312_run = storeCut(135, failedSample, failed, fenceOld)

  run iap_store_v_bind_unavailable_0313_run = storeCut(135, unavailable, failed, fenceOld)

  run iap_store_v_bind_ambiguousold_0314_run = storeCut(135, ambiguousOld, unknown, fenceOld)

  run iap_store_v_bind_ambiguousnew_0315_run = storeCut(135, ambiguousNew, unknown, fenceNew)

  run iap_veto_v_bindpending_crashed_0316_run = durableVeto(134, crashed)

  run iap_veto_v_bindpending_disconnected_0317_run = durableVeto(134, disconnected)

  run iap_veto_v_bindpending_cancelled_0318_run = durableVeto(134, cancelled)

  run iap_veto_v_bindpending_revoked_0319_run = durableVeto(134, revoked)

  run iap_veto_v_bindpending_expired_0320_run = durableVeto(134, expired)

  run iap_veto_v_bindpending_leaselost_0321_run = durableVeto(134, leaseLost)

  run iap_veto_v_bindcommitted_crashed_0322_run = durableVeto(135, crashed)

  run iap_veto_v_bindcommitted_disconnected_0323_run = durableVeto(135, disconnected)

  run iap_veto_v_bindcommitted_cancelled_0324_run = durableVeto(135, cancelled)

  run iap_veto_v_bindcommitted_revoked_0325_run = durableVeto(135, revoked)

  run iap_veto_v_bindcommitted_expired_0326_run = durableVeto(135, expired)

  run iap_veto_v_bindcommitted_leaselost_0327_run = durableVeto(135, leaseLost)

  run iap_veto_v_binddelivered_crashed_0328_run = durableVeto(136, crashed)

  run iap_veto_v_binddelivered_disconnected_0329_run = durableVeto(136, disconnected)

  run iap_veto_v_binddelivered_cancelled_0330_run = durableVeto(136, cancelled)

  run iap_veto_v_binddelivered_revoked_0331_run = durableVeto(136, revoked)

  run iap_veto_v_binddelivered_expired_0332_run = durableVeto(136, expired)

  run iap_veto_v_binddelivered_leaselost_0333_run = durableVeto(136, leaseLost)

  run iap_delivery_v_bind_lost136_0334_run = confirmationLoss(136, 315)

  run iap_store_v_burn_failedsample_0335_run = storeCut(145, failedSample, failed, fenceOld)

  run iap_store_v_burn_unavailable_0336_run = storeCut(145, unavailable, failed, fenceOld)

  run iap_store_v_burn_ambiguousold_0337_run = storeCut(145, ambiguousOld, unknown, fenceOld)

  run iap_store_v_burn_ambiguousnew_0338_run = storeCut(145, ambiguousNew, unknown, fenceNew)

  run iap_veto_v_burnpending_crashed_0339_run = durableVeto(144, crashed)

  run iap_veto_v_burnpending_disconnected_0340_run = durableVeto(144, disconnected)

  run iap_veto_v_burnpending_cancelled_0341_run = durableVeto(144, cancelled)

  run iap_veto_v_burnpending_revoked_0342_run = durableVeto(144, revoked)

  run iap_veto_v_burnpending_expired_0343_run = durableVeto(144, expired)

  run iap_veto_v_burnpending_leaselost_0344_run = durableVeto(144, leaseLost)

  run iap_veto_v_burncommitted_crashed_0345_run = durableVeto(145, crashed)

  run iap_veto_v_burncommitted_disconnected_0346_run = durableVeto(145, disconnected)

  run iap_veto_v_burncommitted_cancelled_0347_run = durableVeto(145, cancelled)

  run iap_veto_v_burncommitted_revoked_0348_run = durableVeto(145, revoked)

  run iap_veto_v_burncommitted_expired_0349_run = durableVeto(145, expired)

  run iap_veto_v_burncommitted_leaselost_0350_run = durableVeto(145, leaseLost)

  run iap_veto_v_burndelivered_crashed_0351_run = durableVeto(147, crashed)

  run iap_veto_v_burndelivered_disconnected_0352_run = durableVeto(147, disconnected)

  run iap_veto_v_burndelivered_cancelled_0353_run = durableVeto(147, cancelled)

  run iap_veto_v_burndelivered_revoked_0354_run = durableVeto(147, revoked)

  run iap_veto_v_burndelivered_expired_0355_run = durableVeto(147, expired)

  run iap_veto_v_burndelivered_leaselost_0356_run = durableVeto(147, leaseLost)

  run iap_delivery_v_burn_lost146_0357_run = confirmationLoss(146, 313)

  run iap_delivery_v_burn_lost147_0358_run = confirmationLoss(147, 313)

  run iap_store_v_terminal_failedsample_0359_run = storeCut(174, failedSample, failed, fenceOld)

  run iap_store_v_terminal_unavailable_0360_run = storeCut(174, unavailable, failed, fenceOld)

  run iap_store_v_terminal_ambiguousold_0361_run = storeCut(174, ambiguousOld, unknown, fenceOld)

  run iap_store_v_terminal_ambiguousnew_0362_run = storeCut(174, ambiguousNew, unknown, fenceNew)

  run iap_veto_v_terminalpending_crashed_0363_run = durableVeto(173, crashed)

  run iap_veto_v_terminalpending_disconnected_0364_run = durableVeto(173, disconnected)

  run iap_veto_v_terminalpending_cancelled_0365_run = durableVeto(173, cancelled)

  run iap_veto_v_terminalpending_revoked_0366_run = durableVeto(173, revoked)

  run iap_veto_v_terminalpending_expired_0367_run = durableVeto(173, expired)

  run iap_veto_v_terminalpending_leaselost_0368_run = durableVeto(173, leaseLost)

  run iap_veto_v_terminalcommitted_crashed_0369_run = durableVeto(174, crashed)

  run iap_veto_v_terminalcommitted_disconnected_0370_run = durableVeto(174, disconnected)

  run iap_veto_v_terminalcommitted_cancelled_0371_run = durableVeto(174, cancelled)

  run iap_veto_v_terminalcommitted_revoked_0372_run = durableVeto(174, revoked)

  run iap_veto_v_terminalcommitted_expired_0373_run = durableVeto(174, expired)

  run iap_veto_v_terminalcommitted_leaselost_0374_run = durableVeto(174, leaseLost)

  run iap_veto_v_terminaldelivered_crashed_0375_run = durableVeto(176, crashed)

  run iap_veto_v_terminaldelivered_disconnected_0376_run = durableVeto(176, disconnected)

  run iap_veto_v_terminaldelivered_cancelled_0377_run = durableVeto(176, cancelled)

  run iap_veto_v_terminaldelivered_revoked_0378_run = durableVeto(176, revoked)

  run iap_veto_v_terminaldelivered_expired_0379_run = durableVeto(176, expired)

  run iap_veto_v_terminaldelivered_leaselost_0380_run = durableVeto(176, leaseLost)

  run iap_delivery_v_terminal_lost175_0381_run = confirmationLoss(175, 313)

  run iap_delivery_v_terminal_lost176_0382_run = confirmationLoss(176, 313)

  run iap_store_v_retain_failedsample_0383_run = storeCut(186, failedSample, failed, fenceOld)

  run iap_store_v_retain_unavailable_0384_run = storeCut(186, unavailable, failed, fenceOld)

  run iap_store_v_retain_ambiguousold_0385_run = storeCut(186, ambiguousOld, unknown, fenceOld)

  run iap_store_v_retain_ambiguousnew_0386_run = storeCut(186, ambiguousNew, unknown, fenceNew)

  run iap_veto_v_retainpending_crashed_0387_run = durableVeto(185, crashed)

  run iap_veto_v_retainpending_disconnected_0388_run = durableVeto(185, disconnected)

  run iap_veto_v_retainpending_cancelled_0389_run = durableVeto(185, cancelled)

  run iap_veto_v_retainpending_revoked_0390_run = durableVeto(185, revoked)

  run iap_veto_v_retainpending_expired_0391_run = durableVeto(185, expired)

  run iap_veto_v_retainpending_leaselost_0392_run = durableVeto(185, leaseLost)

  run iap_veto_v_retaincommitted_crashed_0393_run = durableVeto(186, crashed)

  run iap_veto_v_retaincommitted_disconnected_0394_run = durableVeto(186, disconnected)

  run iap_veto_v_retaincommitted_cancelled_0395_run = durableVeto(186, cancelled)

  run iap_veto_v_retaincommitted_revoked_0396_run = durableVeto(186, revoked)

  run iap_veto_v_retaincommitted_expired_0397_run = durableVeto(186, expired)

  run iap_veto_v_retaincommitted_leaselost_0398_run = durableVeto(186, leaseLost)

  run iap_veto_v_retaindelivered_crashed_0399_run = durableVeto(187, crashed)

  run iap_veto_v_retaindelivered_disconnected_0400_run = durableVeto(187, disconnected)

  run iap_veto_v_retaindelivered_cancelled_0401_run = durableVeto(187, cancelled)

  run iap_veto_v_retaindelivered_revoked_0402_run = durableVeto(187, revoked)

  run iap_veto_v_retaindelivered_expired_0403_run = durableVeto(187, expired)

  run iap_veto_v_retaindelivered_leaselost_0404_run = durableVeto(187, leaseLost)

  run iap_delivery_v_retain_lost187_0405_run = confirmationLoss(187, 313)

  run iap_store_h_review_failedsample_0406_run = storeCut(189, failedSample, failed, fenceOld)

  run iap_store_h_review_unavailable_0407_run = storeCut(189, unavailable, failed, fenceOld)

  run iap_store_h_review_ambiguousold_0408_run = storeCut(189, ambiguousOld, unknown, fenceOld)

  run iap_store_h_review_ambiguousnew_0409_run = storeCut(189, ambiguousNew, unknown, fenceNew)

  run iap_veto_h_reviewpending_crashed_0410_run = durableVeto(188, crashed)

  run iap_veto_h_reviewpending_disconnected_0411_run = durableVeto(188, disconnected)

  run iap_veto_h_reviewpending_cancelled_0412_run = durableVeto(188, cancelled)

  run iap_veto_h_reviewpending_revoked_0413_run = durableVeto(188, revoked)

  run iap_veto_h_reviewpending_expired_0414_run = durableVeto(188, expired)

  run iap_veto_h_reviewpending_leaselost_0415_run = durableVeto(188, leaseLost)

  run iap_veto_h_reviewcommitted_crashed_0416_run = durableVeto(189, crashed)

  run iap_veto_h_reviewcommitted_disconnected_0417_run = durableVeto(189, disconnected)

  run iap_veto_h_reviewcommitted_cancelled_0418_run = durableVeto(189, cancelled)

  run iap_veto_h_reviewcommitted_revoked_0419_run = durableVeto(189, revoked)

  run iap_veto_h_reviewcommitted_expired_0420_run = durableVeto(189, expired)

  run iap_veto_h_reviewcommitted_leaselost_0421_run = durableVeto(189, leaseLost)

  run iap_veto_h_reviewdelivered_crashed_0422_run = durableVeto(190, crashed)

  run iap_veto_h_reviewdelivered_disconnected_0423_run = durableVeto(190, disconnected)

  run iap_veto_h_reviewdelivered_cancelled_0424_run = durableVeto(190, cancelled)

  run iap_veto_h_reviewdelivered_revoked_0425_run = durableVeto(190, revoked)

  run iap_veto_h_reviewdelivered_expired_0426_run = durableVeto(190, expired)

  run iap_veto_h_reviewdelivered_leaselost_0427_run = durableVeto(190, leaseLost)

  run iap_delivery_h_review_lost190_0428_run = confirmationLoss(190, 313)

  run iap_store_h_issue_failedsample_0429_run = storeCut(192, failedSample, failed, fenceOld)

  run iap_store_h_issue_unavailable_0430_run = storeCut(192, unavailable, failed, fenceOld)

  run iap_store_h_issue_ambiguousold_0431_run = storeCut(192, ambiguousOld, unknown, fenceOld)

  run iap_store_h_issue_ambiguousnew_0432_run = storeCut(192, ambiguousNew, unknown, fenceNew)

  run iap_veto_h_issuepending_crashed_0433_run = durableVeto(191, crashed)

  run iap_veto_h_issuepending_disconnected_0434_run = durableVeto(191, disconnected)

  run iap_veto_h_issuepending_cancelled_0435_run = durableVeto(191, cancelled)

  run iap_veto_h_issuepending_revoked_0436_run = durableVeto(191, revoked)

  run iap_veto_h_issuepending_expired_0437_run = durableVeto(191, expired)

  run iap_veto_h_issuepending_leaselost_0438_run = durableVeto(191, leaseLost)

  run iap_veto_h_issuecommitted_crashed_0439_run = durableVeto(192, crashed)

  run iap_veto_h_issuecommitted_disconnected_0440_run = durableVeto(192, disconnected)

  run iap_veto_h_issuecommitted_cancelled_0441_run = durableVeto(192, cancelled)

  run iap_veto_h_issuecommitted_revoked_0442_run = durableVeto(192, revoked)

  run iap_veto_h_issuecommitted_expired_0443_run = durableVeto(192, expired)

  run iap_veto_h_issuecommitted_leaselost_0444_run = durableVeto(192, leaseLost)

  run iap_veto_h_issuedelivered_crashed_0445_run = durableVeto(193, crashed)

  run iap_veto_h_issuedelivered_disconnected_0446_run = durableVeto(193, disconnected)

  run iap_veto_h_issuedelivered_cancelled_0447_run = durableVeto(193, cancelled)

  run iap_veto_h_issuedelivered_revoked_0448_run = durableVeto(193, revoked)

  run iap_veto_h_issuedelivered_expired_0449_run = durableVeto(193, expired)

  run iap_veto_h_issuedelivered_leaselost_0450_run = durableVeto(193, leaseLost)

  run iap_delivery_h_issue_lost193_0451_run = confirmationLoss(193, 314)

  run iap_store_h_bind_failedsample_0452_run = storeCut(195, failedSample, failed, fenceOld)

  run iap_store_h_bind_unavailable_0453_run = storeCut(195, unavailable, failed, fenceOld)

  run iap_store_h_bind_ambiguousold_0454_run = storeCut(195, ambiguousOld, unknown, fenceOld)

  run iap_store_h_bind_ambiguousnew_0455_run = storeCut(195, ambiguousNew, unknown, fenceNew)

  run iap_veto_h_bindpending_crashed_0456_run = durableVeto(194, crashed)

  run iap_veto_h_bindpending_disconnected_0457_run = durableVeto(194, disconnected)

  run iap_veto_h_bindpending_cancelled_0458_run = durableVeto(194, cancelled)

  run iap_veto_h_bindpending_revoked_0459_run = durableVeto(194, revoked)

  run iap_veto_h_bindpending_expired_0460_run = durableVeto(194, expired)

  run iap_veto_h_bindpending_leaselost_0461_run = durableVeto(194, leaseLost)

  run iap_veto_h_bindcommitted_crashed_0462_run = durableVeto(195, crashed)

  run iap_veto_h_bindcommitted_disconnected_0463_run = durableVeto(195, disconnected)

  run iap_veto_h_bindcommitted_cancelled_0464_run = durableVeto(195, cancelled)

  run iap_veto_h_bindcommitted_revoked_0465_run = durableVeto(195, revoked)

  run iap_veto_h_bindcommitted_expired_0466_run = durableVeto(195, expired)

  run iap_veto_h_bindcommitted_leaselost_0467_run = durableVeto(195, leaseLost)

  run iap_veto_h_binddelivered_crashed_0468_run = durableVeto(196, crashed)

  run iap_veto_h_binddelivered_disconnected_0469_run = durableVeto(196, disconnected)

  run iap_veto_h_binddelivered_cancelled_0470_run = durableVeto(196, cancelled)

  run iap_veto_h_binddelivered_revoked_0471_run = durableVeto(196, revoked)

  run iap_veto_h_binddelivered_expired_0472_run = durableVeto(196, expired)

  run iap_veto_h_binddelivered_leaselost_0473_run = durableVeto(196, leaseLost)

  run iap_delivery_h_bind_lost196_0474_run = confirmationLoss(196, 315)

  run iap_store_h_burn_failedsample_0475_run = storeCut(211, failedSample, failed, fenceOld)

  run iap_store_h_burn_unavailable_0476_run = storeCut(211, unavailable, failed, fenceOld)

  run iap_store_h_burn_ambiguousold_0477_run = storeCut(211, ambiguousOld, unknown, fenceOld)

  run iap_store_h_burn_ambiguousnew_0478_run = storeCut(211, ambiguousNew, unknown, fenceNew)

  run iap_veto_h_burnpending_crashed_0479_run = durableVeto(210, crashed)

  run iap_veto_h_burnpending_disconnected_0480_run = durableVeto(210, disconnected)

  run iap_veto_h_burnpending_cancelled_0481_run = durableVeto(210, cancelled)

  run iap_veto_h_burnpending_revoked_0482_run = durableVeto(210, revoked)

  run iap_veto_h_burnpending_expired_0483_run = durableVeto(210, expired)

  run iap_veto_h_burnpending_leaselost_0484_run = durableVeto(210, leaseLost)

  run iap_veto_h_burncommitted_crashed_0485_run = durableVeto(211, crashed)

  run iap_veto_h_burncommitted_disconnected_0486_run = durableVeto(211, disconnected)

  run iap_veto_h_burncommitted_cancelled_0487_run = durableVeto(211, cancelled)

  run iap_veto_h_burncommitted_revoked_0488_run = durableVeto(211, revoked)

  run iap_veto_h_burncommitted_expired_0489_run = durableVeto(211, expired)

  run iap_veto_h_burncommitted_leaselost_0490_run = durableVeto(211, leaseLost)

  run iap_veto_h_burndelivered_crashed_0491_run = durableVeto(213, crashed)

  run iap_veto_h_burndelivered_disconnected_0492_run = durableVeto(213, disconnected)

  run iap_veto_h_burndelivered_cancelled_0493_run = durableVeto(213, cancelled)

  run iap_veto_h_burndelivered_revoked_0494_run = durableVeto(213, revoked)

  run iap_veto_h_burndelivered_expired_0495_run = durableVeto(213, expired)

  run iap_veto_h_burndelivered_leaselost_0496_run = durableVeto(213, leaseLost)

  run iap_delivery_h_burn_lost212_0497_run = confirmationLoss(212, 313)

  run iap_delivery_h_burn_lost213_0498_run = confirmationLoss(213, 313)

  run iap_store_h_terminal_failedsample_0499_run = storeCut(260, failedSample, failed, fenceOld)

  run iap_store_h_terminal_unavailable_0500_run = storeCut(260, unavailable, failed, fenceOld)

  run iap_store_h_terminal_ambiguousold_0501_run = storeCut(260, ambiguousOld, unknown, fenceOld)

  run iap_store_h_terminal_ambiguousnew_0502_run = storeCut(260, ambiguousNew, unknown, fenceNew)

  run iap_veto_h_terminalpending_crashed_0503_run = durableVeto(259, crashed)

  run iap_veto_h_terminalpending_disconnected_0504_run = durableVeto(259, disconnected)

  run iap_veto_h_terminalpending_cancelled_0505_run = durableVeto(259, cancelled)

  run iap_veto_h_terminalpending_revoked_0506_run = durableVeto(259, revoked)

  run iap_veto_h_terminalpending_expired_0507_run = durableVeto(259, expired)

  run iap_veto_h_terminalpending_leaselost_0508_run = durableVeto(259, leaseLost)

  run iap_veto_h_terminalcommitted_crashed_0509_run = durableVeto(260, crashed)

  run iap_veto_h_terminalcommitted_disconnected_0510_run = durableVeto(260, disconnected)

  run iap_veto_h_terminalcommitted_cancelled_0511_run = durableVeto(260, cancelled)

  run iap_veto_h_terminalcommitted_revoked_0512_run = durableVeto(260, revoked)

  run iap_veto_h_terminalcommitted_expired_0513_run = durableVeto(260, expired)

  run iap_veto_h_terminalcommitted_leaselost_0514_run = durableVeto(260, leaseLost)

  run iap_veto_h_terminaldelivered_crashed_0515_run = durableVeto(262, crashed)

  run iap_veto_h_terminaldelivered_disconnected_0516_run = durableVeto(262, disconnected)

  run iap_veto_h_terminaldelivered_cancelled_0517_run = durableVeto(262, cancelled)

  run iap_veto_h_terminaldelivered_revoked_0518_run = durableVeto(262, revoked)

  run iap_veto_h_terminaldelivered_expired_0519_run = durableVeto(262, expired)

  run iap_veto_h_terminaldelivered_leaselost_0520_run = durableVeto(262, leaseLost)

  run iap_delivery_h_terminal_lost261_0521_run = confirmationLoss(261, 313)

  run iap_delivery_h_terminal_lost262_0522_run = confirmationLoss(262, 313)

  run iap_store_h_retain_failedsample_0523_run = storeCut(272, failedSample, failed, fenceOld)

  run iap_store_h_retain_unavailable_0524_run = storeCut(272, unavailable, failed, fenceOld)

  run iap_store_h_retain_ambiguousold_0525_run = storeCut(272, ambiguousOld, unknown, fenceOld)

  run iap_store_h_retain_ambiguousnew_0526_run = storeCut(272, ambiguousNew, unknown, fenceNew)

  run iap_veto_h_retainpending_crashed_0527_run = durableVeto(271, crashed)

  run iap_veto_h_retainpending_disconnected_0528_run = durableVeto(271, disconnected)

  run iap_veto_h_retainpending_cancelled_0529_run = durableVeto(271, cancelled)

  run iap_veto_h_retainpending_revoked_0530_run = durableVeto(271, revoked)

  run iap_veto_h_retainpending_expired_0531_run = durableVeto(271, expired)

  run iap_veto_h_retainpending_leaselost_0532_run = durableVeto(271, leaseLost)

  run iap_veto_h_retaincommitted_crashed_0533_run = durableVeto(272, crashed)

  run iap_veto_h_retaincommitted_disconnected_0534_run = durableVeto(272, disconnected)

  run iap_veto_h_retaincommitted_cancelled_0535_run = durableVeto(272, cancelled)

  run iap_veto_h_retaincommitted_revoked_0536_run = durableVeto(272, revoked)

  run iap_veto_h_retaincommitted_expired_0537_run = durableVeto(272, expired)

  run iap_veto_h_retaincommitted_leaselost_0538_run = durableVeto(272, leaseLost)

  run iap_veto_h_retaindelivered_crashed_0539_run = durableVeto(273, crashed)

  run iap_veto_h_retaindelivered_disconnected_0540_run = durableVeto(273, disconnected)

  run iap_veto_h_retaindelivered_cancelled_0541_run = durableVeto(273, cancelled)

  run iap_veto_h_retaindelivered_revoked_0542_run = durableVeto(273, revoked)

  run iap_veto_h_retaindelivered_expired_0543_run = durableVeto(273, expired)

  run iap_veto_h_retaindelivered_leaselost_0544_run = durableVeto(273, leaseLost)

  run iap_delivery_h_retain_lost273_0545_run = confirmationLoss(273, 313)

  run iap_store_h_reserve_failedsample_0546_run = storeCut(298, failedSample, failed, fenceOld)

  run iap_store_h_reserve_unavailable_0547_run = storeCut(298, unavailable, failed, fenceOld)

  run iap_store_h_reserve_ambiguousold_0548_run = storeCut(298, ambiguousOld, unknown, fenceOld)

  run iap_store_h_reserve_ambiguousnew_0549_run = storeCut(298, ambiguousNew, unknown, fenceNew)

  run iap_veto_h_reservepending_crashed_0550_run = durableVeto(297, crashed)

  run iap_veto_h_reservepending_disconnected_0551_run = durableVeto(297, disconnected)

  run iap_veto_h_reservepending_cancelled_0552_run = durableVeto(297, cancelled)

  run iap_veto_h_reservepending_revoked_0553_run = durableVeto(297, revoked)

  run iap_veto_h_reservepending_expired_0554_run = durableVeto(297, expired)

  run iap_veto_h_reservepending_leaselost_0555_run = durableVeto(297, leaseLost)

  run iap_veto_h_reservecommitted_crashed_0556_run = durableVeto(298, crashed)

  run iap_veto_h_reservecommitted_disconnected_0557_run = durableVeto(298, disconnected)

  run iap_veto_h_reservecommitted_cancelled_0558_run = durableVeto(298, cancelled)

  run iap_veto_h_reservecommitted_revoked_0559_run = durableVeto(298, revoked)

  run iap_veto_h_reservecommitted_expired_0560_run = durableVeto(298, expired)

  run iap_veto_h_reservecommitted_leaselost_0561_run = durableVeto(298, leaseLost)

  run iap_veto_h_reservedelivered_crashed_0562_run = durableVeto(299, crashed)

  run iap_veto_h_reservedelivered_disconnected_0563_run = durableVeto(299, disconnected)

  run iap_veto_h_reservedelivered_cancelled_0564_run = durableVeto(299, cancelled)

  run iap_veto_h_reservedelivered_revoked_0565_run = durableVeto(299, revoked)

  run iap_veto_h_reservedelivered_expired_0566_run = durableVeto(299, expired)

  run iap_veto_h_reservedelivered_leaselost_0567_run = durableVeto(299, leaseLost)

  run iap_delivery_h_reserve_lost299_0568_run = confirmationLoss(299, 313)

  run iap_store_launcher_decision_failedsample_0569_run = storeCut(307, failedSample, failed, fenceOld)

  run iap_store_launcher_decision_unavailable_0570_run = storeCut(307, unavailable, failed, fenceOld)

  run iap_store_launcher_decision_ambiguousold_0571_run = storeCut(307, ambiguousOld, unknown, fenceOld)

  run iap_store_launcher_decision_ambiguousnew_0572_run = storeCut(307, ambiguousNew, unknown, fenceNew)

  run iap_veto_launcher_decisionpending_crashed_0573_run = durableVeto(306, crashed)

  run iap_veto_launcher_decisionpending_disconnected_0574_run = durableVeto(306, disconnected)

  run iap_veto_launcher_decisionpending_cancelled_0575_run = durableVeto(306, cancelled)

  run iap_veto_launcher_decisionpending_revoked_0576_run = durableVeto(306, revoked)

  run iap_veto_launcher_decisionpending_expired_0577_run = durableVeto(306, expired)

  run iap_veto_launcher_decisionpending_leaselost_0578_run = durableVeto(306, leaseLost)

  run iap_veto_launcher_decisioncommitted_crashed_0579_run = durableVeto(307, crashed)

  run iap_veto_launcher_decisioncommitted_disconnected_0580_run = durableVeto(307, disconnected)

  run iap_veto_launcher_decisioncommitted_cancelled_0581_run = durableVeto(307, cancelled)

  run iap_veto_launcher_decisioncommitted_revoked_0582_run = durableVeto(307, revoked)

  run iap_veto_launcher_decisioncommitted_expired_0583_run = durableVeto(307, expired)

  run iap_veto_launcher_decisioncommitted_leaselost_0584_run = durableVeto(307, leaseLost)

  run iap_veto_launcher_decisiondelivered_crashed_0585_run = durableVeto(308, crashed)

  run iap_veto_launcher_decisiondelivered_disconnected_0586_run = durableVeto(308, disconnected)

  run iap_veto_launcher_decisiondelivered_cancelled_0587_run = durableVeto(308, cancelled)

  run iap_veto_launcher_decisiondelivered_revoked_0588_run = durableVeto(308, revoked)

  run iap_veto_launcher_decisiondelivered_expired_0589_run = durableVeto(308, expired)

  run iap_veto_launcher_decisiondelivered_leaselost_0590_run = durableVeto(308, leaseLost)

  run iap_delivery_launcher_decision_lost308_0591_run = confirmationLoss(308, 313)

  run iap_final_owner_slot1_clean_0592_run = finalCut(1, 1, clean, true)

  run iap_final_owner_slot1_old_0593_run = finalCut(1, 1, failedSample, false)

  run iap_final_owner_slot1_uncertainold_0594_run = finalCut(1, 1, ambiguousOld, false)

  run iap_final_owner_slot1_uncertainnew_0595_run = finalCut(1, 1, ambiguousNew, false)

  run iap_final_owner_slot1_crash_0596_run = finalCut(1, 1, crashed, false)

  run iap_final_owner_slot1_lost_0597_run = finalCut(1, 2, lostSample, false)

  run iap_final_owner_slot2_clean_0598_run = finalCut(2, 1, clean, true)

  run iap_final_owner_slot2_old_0599_run = finalCut(2, 1, failedSample, false)

  run iap_final_owner_slot2_uncertainold_0600_run = finalCut(2, 1, ambiguousOld, false)

  run iap_final_owner_slot2_uncertainnew_0601_run = finalCut(2, 1, ambiguousNew, false)

  run iap_final_owner_slot2_crash_0602_run = finalCut(2, 1, crashed, false)

  run iap_final_owner_slot2_lost_0603_run = finalCut(2, 2, lostSample, false)

  run iap_final_owner_slot3_clean_0604_run = finalCut(3, 1, clean, true)

  run iap_final_owner_slot3_old_0605_run = finalCut(3, 1, failedSample, false)

  run iap_final_owner_slot3_uncertainold_0606_run = finalCut(3, 1, ambiguousOld, false)

  run iap_final_owner_slot3_uncertainnew_0607_run = finalCut(3, 1, ambiguousNew, false)

  run iap_final_owner_slot3_crash_0608_run = finalCut(3, 1, crashed, false)

  run iap_final_owner_slot3_lost_0609_run = finalCut(3, 2, lostSample, false)

  run iap_final_owner_slot4_clean_0610_run = finalCut(4, 1, clean, true)

  run iap_final_owner_slot4_old_0611_run = finalCut(4, 1, failedSample, false)

  run iap_final_owner_slot4_uncertainold_0612_run = finalCut(4, 1, ambiguousOld, false)

  run iap_final_owner_slot4_uncertainnew_0613_run = finalCut(4, 1, ambiguousNew, false)

  run iap_final_owner_slot4_crash_0614_run = finalCut(4, 1, crashed, false)

  run iap_final_owner_slot4_lost_0615_run = finalCut(4, 2, lostSample, false)

  run iap_final_owner_slot5_clean_0616_run = finalCut(5, 1, clean, true)

  run iap_final_owner_slot5_old_0617_run = finalCut(5, 1, failedSample, false)

  run iap_final_owner_slot5_uncertainold_0618_run = finalCut(5, 1, ambiguousOld, false)

  run iap_final_owner_slot5_uncertainnew_0619_run = finalCut(5, 1, ambiguousNew, false)

  run iap_final_owner_slot5_crash_0620_run = finalCut(5, 1, crashed, false)

  run iap_final_owner_slot5_lost_0621_run = finalCut(5, 2, lostSample, false)

  run iap_final_owner_slot6_clean_0622_run = finalCut(6, 1, clean, true)

  run iap_final_owner_slot6_old_0623_run = finalCut(6, 1, failedSample, false)

  run iap_final_owner_slot6_uncertainold_0624_run = finalCut(6, 1, ambiguousOld, false)

  run iap_final_owner_slot6_uncertainnew_0625_run = finalCut(6, 1, ambiguousNew, false)

  run iap_final_owner_slot6_crash_0626_run = finalCut(6, 1, crashed, false)

  run iap_final_owner_slot6_lost_0627_run = finalCut(6, 2, lostSample, false)

  run iap_final_owner_slot7_clean_0628_run = finalCut(7, 1, clean, true)

  run iap_final_owner_slot7_old_0629_run = finalCut(7, 1, failedSample, false)

  run iap_final_owner_slot7_uncertainold_0630_run = finalCut(7, 1, ambiguousOld, false)

  run iap_final_owner_slot7_uncertainnew_0631_run = finalCut(7, 1, ambiguousNew, false)

  run iap_final_owner_slot7_crash_0632_run = finalCut(7, 1, crashed, false)

  run iap_final_owner_slot7_lost_0633_run = finalCut(7, 2, lostSample, false)

  run iap_final_owner_slot8_clean_0634_run = finalCut(8, 1, clean, true)

  run iap_final_owner_slot8_old_0635_run = finalCut(8, 1, failedSample, false)

  run iap_final_owner_slot8_uncertainold_0636_run = finalCut(8, 1, ambiguousOld, false)

  run iap_final_owner_slot8_uncertainnew_0637_run = finalCut(8, 1, ambiguousNew, false)

  run iap_final_owner_slot8_crash_0638_run = finalCut(8, 1, crashed, false)

  run iap_final_owner_slot8_lost_0639_run = finalCut(8, 2, lostSample, false)

  run iap_final_owner_slot9_clean_0640_run = finalCut(9, 1, clean, true)

  run iap_final_owner_slot9_old_0641_run = finalCut(9, 1, failedSample, false)

  run iap_final_owner_slot9_uncertainold_0642_run = finalCut(9, 1, ambiguousOld, false)

  run iap_final_owner_slot9_uncertainnew_0643_run = finalCut(9, 1, ambiguousNew, false)

  run iap_final_owner_slot9_crash_0644_run = finalCut(9, 1, crashed, false)

  run iap_final_owner_slot9_lost_0645_run = finalCut(9, 2, lostSample, false)

  run iap_final_owner_slot10_clean_0646_run = finalCut(10, 1, clean, true)

  run iap_final_owner_slot10_old_0647_run = finalCut(10, 1, failedSample, false)

  run iap_final_owner_slot10_uncertainold_0648_run = finalCut(10, 1, ambiguousOld, false)

  run iap_final_owner_slot10_uncertainnew_0649_run = finalCut(10, 1, ambiguousNew, false)

  run iap_final_owner_slot10_crash_0650_run = finalCut(10, 1, crashed, false)

  run iap_final_owner_slot10_lost_0651_run = finalCut(10, 2, lostSample, false)

  run iap_final_owner_slot11_clean_0652_run = finalCut(11, 1, clean, true)

  run iap_final_owner_slot11_old_0653_run = finalCut(11, 1, failedSample, false)

  run iap_final_owner_slot11_uncertainold_0654_run = finalCut(11, 1, ambiguousOld, false)

  run iap_final_owner_slot11_uncertainnew_0655_run = finalCut(11, 1, ambiguousNew, false)

  run iap_final_owner_slot11_crash_0656_run = finalCut(11, 1, crashed, false)

  run iap_final_owner_slot11_lost_0657_run = finalCut(11, 2, lostSample, false)

  run iap_final_owner_slot12_clean_0658_run = finalCut(12, 1, clean, true)

  run iap_final_owner_slot12_old_0659_run = finalCut(12, 1, failedSample, false)

  run iap_final_owner_slot12_uncertainold_0660_run = finalCut(12, 1, ambiguousOld, false)

  run iap_final_owner_slot12_uncertainnew_0661_run = finalCut(12, 1, ambiguousNew, false)

  run iap_final_owner_slot12_crash_0662_run = finalCut(12, 1, crashed, false)

  run iap_final_owner_slot12_lost_0663_run = finalCut(12, 2, lostSample, false)

  run iap_final_owner_slot13_clean_0664_run = finalCut(13, 1, clean, true)

  run iap_final_owner_slot13_old_0665_run = finalCut(13, 1, failedSample, false)

  run iap_final_owner_slot13_uncertainold_0666_run = finalCut(13, 1, ambiguousOld, false)

  run iap_final_owner_slot13_uncertainnew_0667_run = finalCut(13, 1, ambiguousNew, false)

  run iap_final_owner_slot13_crash_0668_run = finalCut(13, 1, crashed, false)

  run iap_final_owner_slot13_lost_0669_run = finalCut(13, 2, lostSample, false)

  run iap_final_owner_slot14_clean_0670_run = finalCut(14, 1, clean, true)

  run iap_final_owner_slot14_old_0671_run = finalCut(14, 1, failedSample, false)

  run iap_final_owner_slot14_uncertainold_0672_run = finalCut(14, 1, ambiguousOld, false)

  run iap_final_owner_slot14_uncertainnew_0673_run = finalCut(14, 1, ambiguousNew, false)

  run iap_final_owner_slot14_crash_0674_run = finalCut(14, 1, crashed, false)

  run iap_final_owner_slot14_lost_0675_run = finalCut(14, 2, lostSample, false)

  run iap_final_owner_slot15_clean_0676_run = finalCut(15, 1, clean, true)

  run iap_final_owner_slot15_old_0677_run = finalCut(15, 1, failedSample, false)

  run iap_final_owner_slot15_uncertainold_0678_run = finalCut(15, 1, ambiguousOld, false)

  run iap_final_owner_slot15_uncertainnew_0679_run = finalCut(15, 1, ambiguousNew, false)

  run iap_final_owner_slot15_crash_0680_run = finalCut(15, 1, crashed, false)

  run iap_final_owner_slot15_lost_0681_run = finalCut(15, 2, lostSample, false)

  run iap_final_owner_slot16_clean_0682_run = finalCut(16, 1, clean, true)

  run iap_final_owner_slot16_old_0683_run = finalCut(16, 1, failedSample, false)

  run iap_final_owner_slot16_uncertainold_0684_run = finalCut(16, 1, ambiguousOld, false)

  run iap_final_owner_slot16_uncertainnew_0685_run = finalCut(16, 1, ambiguousNew, false)

  run iap_final_owner_slot16_crash_0686_run = finalCut(16, 1, crashed, false)

  run iap_final_owner_slot16_lost_0687_run = finalCut(16, 2, lostSample, false)

  run iap_final_owner_slot17_clean_0688_run = finalCut(17, 1, clean, true)

  run iap_final_owner_slot17_old_0689_run = finalCut(17, 1, failedSample, false)

  run iap_final_owner_slot17_uncertainold_0690_run = finalCut(17, 1, ambiguousOld, false)

  run iap_final_owner_slot17_uncertainnew_0691_run = finalCut(17, 1, ambiguousNew, false)

  run iap_final_owner_slot17_crash_0692_run = finalCut(17, 1, crashed, false)

  run iap_final_owner_slot17_lost_0693_run = finalCut(17, 2, lostSample, false)

  run iap_final_owner_slot18_clean_0694_run = finalCut(18, 1, clean, true)

  run iap_final_owner_slot18_old_0695_run = finalCut(18, 1, failedSample, false)

  run iap_final_owner_slot18_uncertainold_0696_run = finalCut(18, 1, ambiguousOld, false)

  run iap_final_owner_slot18_uncertainnew_0697_run = finalCut(18, 1, ambiguousNew, false)

  run iap_final_owner_slot18_crash_0698_run = finalCut(18, 1, crashed, false)

  run iap_final_owner_slot18_lost_0699_run = finalCut(18, 2, lostSample, false)

  run iap_final_owner_slot19_clean_0700_run = finalCut(19, 1, clean, true)

  run iap_final_owner_slot19_old_0701_run = finalCut(19, 1, failedSample, false)

  run iap_final_owner_slot19_uncertainold_0702_run = finalCut(19, 1, ambiguousOld, false)

  run iap_final_owner_slot19_uncertainnew_0703_run = finalCut(19, 1, ambiguousNew, false)

  run iap_final_owner_slot19_crash_0704_run = finalCut(19, 1, crashed, false)

  run iap_final_owner_slot19_lost_0705_run = finalCut(19, 2, lostSample, false)

  run iap_final_owner_slot20_clean_0706_run = finalCut(20, 1, clean, true)

  run iap_final_owner_slot20_old_0707_run = finalCut(20, 1, failedSample, false)

  run iap_final_owner_slot20_uncertainold_0708_run = finalCut(20, 1, ambiguousOld, false)

  run iap_final_owner_slot20_uncertainnew_0709_run = finalCut(20, 1, ambiguousNew, false)

  run iap_final_owner_slot20_crash_0710_run = finalCut(20, 1, crashed, false)

  run iap_final_owner_slot20_lost_0711_run = finalCut(20, 2, lostSample, false)

  run iap_final_owner_slot21_clean_0712_run = finalCut(21, 1, clean, true)

  run iap_final_owner_slot21_old_0713_run = finalCut(21, 1, failedSample, false)

  run iap_final_owner_slot21_uncertainold_0714_run = finalCut(21, 1, ambiguousOld, false)

  run iap_final_owner_slot21_uncertainnew_0715_run = finalCut(21, 1, ambiguousNew, false)

  run iap_final_owner_slot21_crash_0716_run = finalCut(21, 1, crashed, false)

  run iap_final_owner_slot21_lost_0717_run = finalCut(21, 2, lostSample, false)

  run iap_final_owner_slot22_clean_0718_run = finalCut(22, 1, clean, true)

  run iap_final_owner_slot22_old_0719_run = finalCut(22, 1, failedSample, false)

  run iap_final_owner_slot22_uncertainold_0720_run = finalCut(22, 1, ambiguousOld, false)

  run iap_final_owner_slot22_uncertainnew_0721_run = finalCut(22, 1, ambiguousNew, false)

  run iap_final_owner_slot22_crash_0722_run = finalCut(22, 1, crashed, false)

  run iap_final_owner_slot22_lost_0723_run = finalCut(22, 2, lostSample, false)

  run iap_final_owner_slot23_clean_0724_run = finalCut(23, 1, clean, true)

  run iap_final_owner_slot23_old_0725_run = finalCut(23, 1, failedSample, false)

  run iap_final_owner_slot23_uncertainold_0726_run = finalCut(23, 1, ambiguousOld, false)

  run iap_final_owner_slot23_uncertainnew_0727_run = finalCut(23, 1, ambiguousNew, false)

  run iap_final_owner_slot23_crash_0728_run = finalCut(23, 1, crashed, false)

  run iap_final_owner_slot23_lost_0729_run = finalCut(23, 2, lostSample, false)

  run iap_physical_candidate_close_physicaloldclean_0730_run = physicalCut(109, physicalOld, clean, physicalOldEffect, false)

  run iap_physical_candidate_close_physicaloldunknownold_0731_run = physicalCut(109, physicalOld, unknownOld, physicalOldEffect, false)

  run iap_physical_candidate_close_physicalnewclean_0732_run = physicalCut(109, physicalNew, clean, physicalNewEffect, true)

  run iap_physical_candidate_close_physicalnewunknownnew_0733_run = physicalCut(109, physicalNew, unknownNew, physicalNewEffect, false)

  run iap_physical_candidate_reopen_physicaloldclean_0734_run = physicalCut(166, physicalOld, clean, physicalOldEffect, false)

  run iap_physical_candidate_reopen_physicaloldunknownold_0735_run = physicalCut(166, physicalOld, unknownOld, physicalOldEffect, false)

  run iap_physical_candidate_reopen_physicalnewclean_0736_run = physicalCut(166, physicalNew, clean, physicalNewEffect, true)

  run iap_physical_candidate_reopen_physicalnewunknownnew_0737_run = physicalCut(166, physicalNew, unknownNew, physicalNewEffect, false)

  run iap_physical_handoff_move_physicaloldclean_0738_run = physicalCut(232, physicalOld, clean, physicalOldEffect, false)

  run iap_physical_handoff_move_physicaloldunknownold_0739_run = physicalCut(232, physicalOld, unknownOld, physicalOldEffect, false)

  run iap_physical_handoff_move_physicalnewclean_0740_run = physicalCut(232, physicalNew, clean, physicalNewEffect, true)

  run iap_physical_handoff_move_physicalnewunknownnew_0741_run = physicalCut(232, physicalNew, unknownNew, physicalNewEffect, false)

  run iap_physical_handoff_sync_physicaloldclean_0742_run = physicalCut(242, physicalOld, clean, physicalOldEffect, false)

  run iap_physical_handoff_sync_physicaloldunknownold_0743_run = physicalCut(242, physicalOld, unknownOld, physicalOldEffect, false)

  run iap_physical_handoff_sync_physicalnewclean_0744_run = physicalCut(242, physicalNew, clean, physicalNewEffect, true)

  run iap_physical_handoff_sync_physicalnewunknownnew_0745_run = physicalCut(242, physicalNew, unknownNew, physicalNewEffect, false)

  run iap_physical_handoff_durable_physicaloldclean_0746_run = physicalCut(252, physicalOld, clean, physicalOldEffect, false)

  run iap_physical_handoff_durable_physicaloldunknownold_0747_run = physicalCut(252, physicalOld, unknownOld, physicalOldEffect, false)

  run iap_physical_handoff_durable_physicalnewclean_0748_run = physicalCut(252, physicalNew, clean, physicalNewEffect, true)

  run iap_physical_handoff_durable_physicalnewunknownnew_0749_run = physicalCut(252, physicalNew, unknownNew, physicalNewEffect, false)

  run iap_scope_barrier_pc34_denied_0750_run = barrierCut(34, denied)

  run iap_scope_barrier_pc34_cancelled_0751_run = barrierCut(34, cancelled)

  run iap_scope_barrier_pc34_revoked_0752_run = barrierCut(34, revoked)

  run iap_scope_barrier_pc34_expired_0753_run = barrierCut(34, expired)

  run iap_scope_barrier_pc34_leaselost_0754_run = barrierCut(34, leaseLost)

  run iap_scope_barrier_pc34_clockreset_0755_run = barrierCut(34, clockReset)

  run iap_scope_barrier_pc34_disconnected_0756_run = barrierCut(34, disconnected)

  run iap_scope_barrier_pc34_epochchanged_0757_run = barrierCut(34, epochChanged)

  run iap_scope_barrier_pc34_overallexpired_0758_run = barrierCut(34, overallExpired)

  run iap_scope_barrier_pc36_denied_0759_run = barrierCut(36, denied)

  run iap_scope_barrier_pc36_cancelled_0760_run = barrierCut(36, cancelled)

  run iap_scope_barrier_pc36_revoked_0761_run = barrierCut(36, revoked)

  run iap_scope_barrier_pc36_expired_0762_run = barrierCut(36, expired)

  run iap_scope_barrier_pc36_leaselost_0763_run = barrierCut(36, leaseLost)

  run iap_scope_barrier_pc36_clockreset_0764_run = barrierCut(36, clockReset)

  run iap_scope_barrier_pc36_disconnected_0765_run = barrierCut(36, disconnected)

  run iap_scope_barrier_pc36_epochchanged_0766_run = barrierCut(36, epochChanged)

  run iap_scope_barrier_pc36_overallexpired_0767_run = barrierCut(36, overallExpired)

  run iap_scope_barrier_pc38_denied_0768_run = barrierCut(38, denied)

  run iap_scope_barrier_pc38_cancelled_0769_run = barrierCut(38, cancelled)

  run iap_scope_barrier_pc38_revoked_0770_run = barrierCut(38, revoked)

  run iap_scope_barrier_pc38_expired_0771_run = barrierCut(38, expired)

  run iap_scope_barrier_pc38_leaselost_0772_run = barrierCut(38, leaseLost)

  run iap_scope_barrier_pc38_clockreset_0773_run = barrierCut(38, clockReset)

  run iap_scope_barrier_pc38_disconnected_0774_run = barrierCut(38, disconnected)

  run iap_scope_barrier_pc38_epochchanged_0775_run = barrierCut(38, epochChanged)

  run iap_scope_barrier_pc38_overallexpired_0776_run = barrierCut(38, overallExpired)

  run iap_scope_barrier_pc42_denied_0777_run = barrierCut(42, denied)

  run iap_scope_barrier_pc42_cancelled_0778_run = barrierCut(42, cancelled)

  run iap_scope_barrier_pc42_revoked_0779_run = barrierCut(42, revoked)

  run iap_scope_barrier_pc42_expired_0780_run = barrierCut(42, expired)

  run iap_scope_barrier_pc42_leaselost_0781_run = barrierCut(42, leaseLost)

  run iap_scope_barrier_pc42_clockreset_0782_run = barrierCut(42, clockReset)

  run iap_scope_barrier_pc42_disconnected_0783_run = barrierCut(42, disconnected)

  run iap_scope_barrier_pc42_epochchanged_0784_run = barrierCut(42, epochChanged)

  run iap_scope_barrier_pc42_overallexpired_0785_run = barrierCut(42, overallExpired)

  run iap_scope_barrier_pc43_denied_0786_run = barrierCut(43, denied)

  run iap_scope_barrier_pc43_cancelled_0787_run = barrierCut(43, cancelled)

  run iap_scope_barrier_pc43_revoked_0788_run = barrierCut(43, revoked)

  run iap_scope_barrier_pc43_expired_0789_run = barrierCut(43, expired)

  run iap_scope_barrier_pc43_leaselost_0790_run = barrierCut(43, leaseLost)

  run iap_scope_barrier_pc43_clockreset_0791_run = barrierCut(43, clockReset)

  run iap_scope_barrier_pc43_disconnected_0792_run = barrierCut(43, disconnected)

  run iap_scope_barrier_pc43_epochchanged_0793_run = barrierCut(43, epochChanged)

  run iap_scope_barrier_pc43_overallexpired_0794_run = barrierCut(43, overallExpired)

  run iap_scope_barrier_pc279_denied_0795_run = barrierCut(279, denied)

  run iap_scope_barrier_pc279_cancelled_0796_run = barrierCut(279, cancelled)

  run iap_scope_barrier_pc279_revoked_0797_run = barrierCut(279, revoked)

  run iap_scope_barrier_pc279_expired_0798_run = barrierCut(279, expired)

  run iap_scope_barrier_pc279_leaselost_0799_run = barrierCut(279, leaseLost)

  run iap_scope_barrier_pc279_clockreset_0800_run = barrierCut(279, clockReset)

  run iap_scope_barrier_pc279_disconnected_0801_run = barrierCut(279, disconnected)

  run iap_scope_barrier_pc279_epochchanged_0802_run = barrierCut(279, epochChanged)

  run iap_scope_barrier_pc279_overallexpired_0803_run = barrierCut(279, overallExpired)

  run iap_scope_barrier_pc298_denied_0804_run = barrierCut(298, denied)

  run iap_scope_barrier_pc298_cancelled_0805_run = barrierCut(298, cancelled)

  run iap_scope_barrier_pc298_revoked_0806_run = barrierCut(298, revoked)

  run iap_scope_barrier_pc298_expired_0807_run = barrierCut(298, expired)

  run iap_scope_barrier_pc298_leaselost_0808_run = barrierCut(298, leaseLost)

  run iap_scope_barrier_pc298_clockreset_0809_run = barrierCut(298, clockReset)

  run iap_scope_barrier_pc298_disconnected_0810_run = barrierCut(298, disconnected)

  run iap_scope_barrier_pc298_epochchanged_0811_run = barrierCut(298, epochChanged)

  run iap_scope_barrier_pc298_overallexpired_0812_run = barrierCut(298, overallExpired)

  run iap_scope_barrier_pc300_denied_0813_run = barrierCut(300, denied)

  run iap_scope_barrier_pc300_cancelled_0814_run = barrierCut(300, cancelled)

  run iap_scope_barrier_pc300_revoked_0815_run = barrierCut(300, revoked)

  run iap_scope_barrier_pc300_expired_0816_run = barrierCut(300, expired)

  run iap_scope_barrier_pc300_leaselost_0817_run = barrierCut(300, leaseLost)

  run iap_scope_barrier_pc300_clockreset_0818_run = barrierCut(300, clockReset)

  run iap_scope_barrier_pc300_disconnected_0819_run = barrierCut(300, disconnected)

  run iap_scope_barrier_pc300_epochchanged_0820_run = barrierCut(300, epochChanged)

  run iap_scope_barrier_pc300_overallexpired_0821_run = barrierCut(300, overallExpired)

  run iap_scope_barrier_pc310_denied_0822_run = barrierCut(310, denied)

  run iap_scope_barrier_pc310_cancelled_0823_run = barrierCut(310, cancelled)

  run iap_scope_barrier_pc310_revoked_0824_run = barrierCut(310, revoked)

  run iap_scope_barrier_pc310_expired_0825_run = barrierCut(310, expired)

  run iap_scope_barrier_pc310_leaselost_0826_run = barrierCut(310, leaseLost)

  run iap_scope_barrier_pc310_clockreset_0827_run = barrierCut(310, clockReset)

  run iap_scope_barrier_pc310_disconnected_0828_run = barrierCut(310, disconnected)

  run iap_scope_barrier_pc310_epochchanged_0829_run = barrierCut(310, epochChanged)

  run iap_scope_barrier_pc310_overallexpired_0830_run = barrierCut(310, overallExpired)

  run iap_wire_request_burnp_gap_0831_run = wireCut(10, gap)

  run iap_wire_request_burnp_malformed_0832_run = wireCut(10, malformed)

  run iap_wire_request_burnp_mixed_0833_run = wireCut(10, mixed)

  run iap_wire_request_current_gap_0834_run = wireCut(16, gap)

  run iap_wire_request_current_malformed_0835_run = wireCut(16, malformed)

  run iap_wire_request_current_mixed_0836_run = wireCut(16, mixed)

  run iap_wire_request_dispatch_gap_0837_run = wireCut(33, gap)

  run iap_wire_request_dispatch_malformed_0838_run = wireCut(33, malformed)

  run iap_wire_request_dispatch_mixed_0839_run = wireCut(33, mixed)

  run iap_wire_request_accepted_gap_0840_run = wireCut(44, gap)

  run iap_wire_request_accepted_malformed_0841_run = wireCut(44, malformed)

  run iap_wire_request_accepted_mixed_0842_run = wireCut(44, mixed)

  run iap_wire_request_terminal_gap_0843_run = wireCut(115, gap)

  run iap_wire_request_terminal_malformed_0844_run = wireCut(115, malformed)

  run iap_wire_request_terminal_mixed_0845_run = wireCut(115, mixed)

  run iap_wire_request_produced_gap_0846_run = wireCut(140, gap)

  run iap_wire_request_produced_malformed_0847_run = wireCut(140, malformed)

  run iap_wire_request_produced_mixed_0848_run = wireCut(140, mixed)

  run iap_wire_request_verified_gap_0849_run = wireCut(203, gap)

  run iap_wire_request_verified_malformed_0850_run = wireCut(203, malformed)

  run iap_wire_request_verified_mixed_0851_run = wireCut(203, mixed)

  run iap_wire_request_approval_gap_0852_run = wireCut(206, gap)

  run iap_wire_request_approval_malformed_0853_run = wireCut(206, malformed)

  run iap_wire_request_approval_mixed_0854_run = wireCut(206, mixed)

  run iap_confirm_p_child_denied_0855_run = prefix(7)
    .then(ordinaryInput(due, denied))
    .expect(safe and cursor.pc == 313 and outputKind != admission)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_confirm_p_child_unavailable_0856_run = prefix(7)
    .then(ordinaryInput(due, unavailable))
    .expect(safe and cursor.pc == 313 and outputKind != admission)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_confirm_p_child_lostsample_0857_run = prefix(7)
    .then(ordinaryInput(due, lostSample))
    .expect(safe and cursor.pc == 313 and outputKind != admission)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_confirm_p_child_malformed_0858_run = prefix(7)
    .then(ordinaryInput(due, malformed))
    .expect(safe and cursor.pc == 313 and outputKind != admission)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_confirm_p_child_disconnectafteranswer_0859_run = prefix(8)
    .then(ordinaryInput(veto, disconnected))
    .expect(safe and cursor.pc == 313 and effectKind == revokeRight)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_confirm_v_child_denied_0860_run = prefix(137)
    .then(ordinaryInput(due, denied))
    .expect(safe and cursor.pc == 313 and outputKind != admission)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_confirm_v_child_unavailable_0861_run = prefix(137)
    .then(ordinaryInput(due, unavailable))
    .expect(safe and cursor.pc == 313 and outputKind != admission)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_confirm_v_child_lostsample_0862_run = prefix(137)
    .then(ordinaryInput(due, lostSample))
    .expect(safe and cursor.pc == 313 and outputKind != admission)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_confirm_v_child_malformed_0863_run = prefix(137)
    .then(ordinaryInput(due, malformed))
    .expect(safe and cursor.pc == 313 and outputKind != admission)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_confirm_v_child_disconnectafteranswer_0864_run = prefix(138)
    .then(ordinaryInput(veto, disconnected))
    .expect(safe and cursor.pc == 313 and effectKind == revokeRight)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_confirm_h_child_denied_0865_run = prefix(197)
    .then(ordinaryInput(due, denied))
    .expect(safe and cursor.pc == 313 and outputKind != admission)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_confirm_h_child_unavailable_0866_run = prefix(197)
    .then(ordinaryInput(due, unavailable))
    .expect(safe and cursor.pc == 313 and outputKind != admission)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_confirm_h_child_lostsample_0867_run = prefix(197)
    .then(ordinaryInput(due, lostSample))
    .expect(safe and cursor.pc == 313 and outputKind != admission)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_confirm_h_child_malformed_0868_run = prefix(197)
    .then(ordinaryInput(due, malformed))
    .expect(safe and cursor.pc == 313 and outputKind != admission)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_confirm_h_child_disconnectafteranswer_0869_run = prefix(198)
    .then(ordinaryInput(veto, disconnected))
    .expect(safe and cursor.pc == 313 and effectKind == revokeRight)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_terminal_child_pc10_clean_0870_run = earlyTerminalCut(10, clean)

  run iap_terminal_child_pc10_lostsample_0871_run = earlyTerminalCut(10, lostSample)

  run iap_terminal_child_pc16_clean_0872_run = earlyTerminalCut(16, clean)

  run iap_terminal_child_pc16_lostsample_0873_run = earlyTerminalCut(16, lostSample)

  run iap_terminal_child_pc42_clean_0874_run = earlyTerminalCut(42, clean)

  run iap_terminal_child_pc42_lostsample_0875_run = earlyTerminalCut(42, lostSample)

  run iap_terminal_child_pc105_clean_0876_run = earlyTerminalCut(105, clean)

  run iap_terminal_child_pc105_lostsample_0877_run = earlyTerminalCut(105, lostSample)

  run iap_terminal_child_pc140_clean_0878_run = earlyTerminalCut(140, clean)

  run iap_terminal_child_pc140_lostsample_0879_run = earlyTerminalCut(140, lostSample)

  run iap_terminal_child_pc200_clean_0880_run = earlyTerminalCut(200, clean)

  run iap_terminal_child_pc200_lostsample_0881_run = earlyTerminalCut(200, lostSample)

  run iap_terminal_child_pc232_clean_0882_run = earlyTerminalCut(232, clean)

  run iap_terminal_child_pc232_lostsample_0883_run = earlyTerminalCut(232, lostSample)

  run iap_sequence_exhaustion_firstcurrent_fillzero_0884_run = prefix(15)
    .then(ordinaryInput(fillZero, clean))
    .expect(safe and cursor.number == 8 and effectKind == reset)
    .then(3.reps(journeyIndex => ordinaryDue))
    .expect(safe)
    .then(ordinaryInput(repeatOffer, clean))
    .expect(safe and cursor.pc == 313 and edge.disposition == refused)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_sequence_exhaustion_firstcurrent_fillone_0885_run = prefix(15)
    .then(ordinaryInput(fillOne, clean))
    .expect(safe and cursor.number == 7 and effectKind == reset)
    .then(3.reps(journeyIndex => ordinaryDue))
    .expect(safe)
    .then(ordinaryInput(repeatOffer, clean))
    .expect(safe)
    .then(2.reps(journeyIndex => ordinaryDue))
    .expect(safe)
    .then(ordinaryInput(repeatOffer, clean))
    .expect(safe and cursor.pc == 313 and edge.disposition == refused)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_sequence_exhaustion_firstcurrent_filltwo_0886_run = prefix(15)
    .then(ordinaryInput(fillTwo, clean))
    .expect(safe and cursor.number == 6 and effectKind == reset)
    .then(3.reps(journeyIndex => ordinaryDue))
    .expect(safe)
    .then(ordinaryInput(repeatOffer, clean))
    .expect(safe)
    .then(2.reps(journeyIndex => ordinaryDue))
    .expect(safe)
    .then(ordinaryInput(repeatOffer, clean))
    .expect(safe)
    .then(2.reps(journeyIndex => ordinaryDue))
    .expect(safe)
    .then(ordinaryInput(repeatOffer, clean))
    .expect(safe and cursor.pc == 313 and edge.disposition == refused)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_sequence_terminal_last_legal_0887_run = prefix(104)
    .then(ordinaryInput(fillZero, clean))
    .expect(safe)
    .then(ordinaryInput(earlyTerminal, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 313 and outputKind == deliveredNegative)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_output_launcher_disclosure_partial_0888_run = prefix(309)
    .then(ordinaryInput(due, partial))
    .expect(safe and outputKind == possibleReceipt and cursor.pc >= 313)
    .then(ordinaryInput(foreign, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)
    .then(ordinaryRestart)
    .expect(safe and edge.disposition == 8)
    .then(ordinaryInput(compareOffer, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_output_launcher_disclosure_lostsample_0889_run = prefix(309)
    .then(ordinaryInput(due, lostSample))
    .expect(safe and outputKind == possibleReceipt and cursor.pc >= 313)
    .then(ordinaryInput(foreign, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)
    .then(ordinaryRestart)
    .expect(safe and edge.disposition == 8)
    .then(ordinaryInput(compareOffer, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_output_launcher_disclosure_withheld_0890_run = prefix(309)
    .then(ordinaryInput(due, withheld))
    .expect(safe and outputKind == noOutput and cursor.pc >= 313)
    .then(ordinaryInput(foreign, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)
    .then(ordinaryRestart)
    .expect(safe and edge.disposition == 8)
    .then(ordinaryInput(compareOffer, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_output_launcher_recipient_lost_0891_run = prefix(310)
    .then(ordinaryInput(due, lostSample))
    .expect(safe and cursor.pc == 318 and outputKind == observation)
    .then(ordinaryInput(secondDisclosure, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)
    .then(ordinaryRestart)
    .expect(safe and edge.disposition == 8)

  run iap_scope_current_pre_pollrewind_0892_run = prefix(22)
    .then(ordinaryInput(pollOffer, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 20 and outputKind == pollReply)
    .then(ordinaryInput(startBeforeCurrent, clean))
    .expect(safe and cursor.pc == 313 and effectKind != spend)

  run iap_scope_current_post_pollrewind_0893_run = prefix(27)
    .then(ordinaryInput(pollOffer, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.lane == repeatPostSend and outputKind == pollReply)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.lane == 0 and cursor.pc == 28 and outputKind == postReply)
    .then(ordinaryInput(due, clean))
    .expect(safe)

  run iap_scope_internal_ordinary_read_0894_run = prefix(22)
    .then(ordinaryInput(internalOffer, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.lane == internalStart)
    .then(ordinaryInput(pollOffer, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.lane == internalPreSend)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.lane == internalObserve)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 20 and cursor.lane == 0 and outputKind == postReply)

  run iap_journey_approval_ax_short_0895_run = prefix(0)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(contenderOffer, clean))
    .expect(safe and cursor.pc == 2 and cursor.carry == 15)
    .then(ordinaryInput(due, clean))
    .expect(safe and edge.disposition == committed and effectKind == writeCell)
    .then(ordinaryInput(competingIssueCommit, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)
    .then(17.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 20 and outputKind == noOutput)
    .then(9.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 29)
    .then(13.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 42 and effectKind == spend)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 43 and outputKind == observation)
    .then(15.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 58)
    .then(252.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 310 and outputKind == armedRight)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 311 and outputKind == receipt and effectKind == expose)
    .then(ordinaryInput(secondDisclosure, clean))
    .expect(safe and cursor.pc == 311 and edge.disposition == refused)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 312 and edge.disposition == observed)
    .then(ordinaryInput(competingReserve, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)
    .then(ordinaryRestart)
    .expect(safe and edge.disposition == 8 and cursor.pc == 312)
    .then(ordinaryInput(foreign, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_journey_approval_ax_full_0896_run = prefix(0)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(contenderOffer, clean))
    .expect(safe and cursor.pc == 2 and cursor.carry == 15)
    .then(ordinaryInput(due, clean))
    .expect(safe and edge.disposition == committed and effectKind == writeCell)
    .then(ordinaryInput(competingIssueCommit, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)
    .then(17.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 20 and outputKind == noOutput)
    .then(portRepeats(16))
    .expect(safe and cursor.pc == 29)
    .then(13.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 42 and effectKind == spend)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 43 and outputKind == observation)
    .then(15.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 58)
    .then(portRepeats(8))
    .expect(safe and cursor.pc == 67)
    .then(29.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 96)
    .then(portRepeats(11))
    .expect(safe and cursor.pc == 105)
    .then(48.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 153)
    .then(portRepeats(5))
    .expect(safe and cursor.pc == 162)
    .then(57.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 219)
    .then(portRepeats(8))
    .expect(safe and cursor.pc == 228)
    .then(82.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 310)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 311 and outputKind == receipt and effectKind == expose)
    .then(ordinaryInput(secondDisclosure, clean))
    .expect(safe and cursor.pc == 311 and edge.disposition == refused)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 312 and edge.disposition == observed)
    .then(ordinaryInput(competingReserve, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)
    .then(ordinaryRestart)
    .expect(safe and edge.disposition == 8 and cursor.pc == 312)
    .then(ordinaryInput(foreign, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_journey_approval_ay_short_0897_run = prefix(0)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(contenderOffer, clean))
    .expect(safe and cursor.pc == 2 and cursor.carry == 15)
    .then(ordinaryInput(due, freshSecond))
    .expect(safe and edge.disposition == committed and effectKind == writeCell)
    .then(ordinaryInput(competingIssueCommit, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)
    .then(17.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 20 and outputKind == noOutput)
    .then(9.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 29)
    .then(13.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 42 and effectKind == spend)
    .then(ordinaryInput(due, reversedSubmission))
    .expect(safe and cursor.pc == 43 and outputKind == observation)
    .then(15.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 58)
    .then(252.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 310 and outputKind == armedRight)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 311 and outputKind == receipt and effectKind == expose)
    .then(ordinaryInput(secondDisclosure, clean))
    .expect(safe and cursor.pc == 311 and edge.disposition == refused)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 312 and edge.disposition == observed)
    .then(ordinaryInput(competingReserve, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)
    .then(ordinaryRestart)
    .expect(safe and edge.disposition == 8 and cursor.pc == 312)
    .then(ordinaryInput(foreign, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_journey_approval_ay_full_0898_run = prefix(0)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(contenderOffer, clean))
    .expect(safe and cursor.pc == 2 and cursor.carry == 15)
    .then(ordinaryInput(due, freshSecond))
    .expect(safe and edge.disposition == committed and effectKind == writeCell)
    .then(ordinaryInput(competingIssueCommit, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)
    .then(17.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 20 and outputKind == noOutput)
    .then(portRepeats(16))
    .expect(safe and cursor.pc == 29)
    .then(13.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 42 and effectKind == spend)
    .then(ordinaryInput(due, reversedSubmission))
    .expect(safe and cursor.pc == 43 and outputKind == observation)
    .then(15.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 58)
    .then(portRepeats(8))
    .expect(safe and cursor.pc == 67)
    .then(29.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 96)
    .then(portRepeats(11))
    .expect(safe and cursor.pc == 105)
    .then(48.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 153)
    .then(portRepeats(5))
    .expect(safe and cursor.pc == 162)
    .then(57.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 219)
    .then(portRepeats(8))
    .expect(safe and cursor.pc == 228)
    .then(82.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 310)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 311 and outputKind == receipt and effectKind == expose)
    .then(ordinaryInput(secondDisclosure, clean))
    .expect(safe and cursor.pc == 311 and edge.disposition == refused)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 312 and edge.disposition == observed)
    .then(ordinaryInput(competingReserve, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)
    .then(ordinaryRestart)
    .expect(safe and edge.disposition == 8 and cursor.pc == 312)
    .then(ordinaryInput(foreign, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_journey_approval_bx_short_0899_run = prefix(0)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(contenderOffer, clean))
    .expect(safe and cursor.pc == 2 and cursor.carry == 15)
    .then(ordinaryInput(due, freshSecond))
    .expect(safe and edge.disposition == committed and effectKind == writeCell)
    .then(ordinaryInput(competingIssueCommit, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)
    .then(17.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 20 and outputKind == noOutput)
    .then(9.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 29)
    .then(13.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 42 and effectKind == spend)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 43 and outputKind == observation)
    .then(15.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 58)
    .then(252.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 310 and outputKind == armedRight)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 311 and outputKind == receipt and effectKind == expose)
    .then(ordinaryInput(secondDisclosure, clean))
    .expect(safe and cursor.pc == 311 and edge.disposition == refused)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 312 and edge.disposition == observed)
    .then(ordinaryInput(competingReserve, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)
    .then(ordinaryRestart)
    .expect(safe and edge.disposition == 8 and cursor.pc == 312)
    .then(ordinaryInput(foreign, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_journey_approval_bx_full_0900_run = prefix(0)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(contenderOffer, clean))
    .expect(safe and cursor.pc == 2 and cursor.carry == 15)
    .then(ordinaryInput(due, freshSecond))
    .expect(safe and edge.disposition == committed and effectKind == writeCell)
    .then(ordinaryInput(competingIssueCommit, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)
    .then(17.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 20 and outputKind == noOutput)
    .then(portRepeats(16))
    .expect(safe and cursor.pc == 29)
    .then(13.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 42 and effectKind == spend)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 43 and outputKind == observation)
    .then(15.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 58)
    .then(portRepeats(8))
    .expect(safe and cursor.pc == 67)
    .then(29.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 96)
    .then(portRepeats(11))
    .expect(safe and cursor.pc == 105)
    .then(48.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 153)
    .then(portRepeats(5))
    .expect(safe and cursor.pc == 162)
    .then(57.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 219)
    .then(portRepeats(8))
    .expect(safe and cursor.pc == 228)
    .then(82.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 310)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 311 and outputKind == receipt and effectKind == expose)
    .then(ordinaryInput(secondDisclosure, clean))
    .expect(safe and cursor.pc == 311 and edge.disposition == refused)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 312 and edge.disposition == observed)
    .then(ordinaryInput(competingReserve, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)
    .then(ordinaryRestart)
    .expect(safe and edge.disposition == 8 and cursor.pc == 312)
    .then(ordinaryInput(foreign, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_journey_approval_by_short_0901_run = prefix(0)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(contenderOffer, clean))
    .expect(safe and cursor.pc == 2 and cursor.carry == 15)
    .then(ordinaryInput(due, clean))
    .expect(safe and edge.disposition == committed and effectKind == writeCell)
    .then(ordinaryInput(competingIssueCommit, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)
    .then(17.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 20 and outputKind == noOutput)
    .then(9.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 29)
    .then(13.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 42 and effectKind == spend)
    .then(ordinaryInput(due, reversedSubmission))
    .expect(safe and cursor.pc == 43 and outputKind == observation)
    .then(15.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 58)
    .then(252.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 310 and outputKind == armedRight)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 311 and outputKind == receipt and effectKind == expose)
    .then(ordinaryInput(secondDisclosure, clean))
    .expect(safe and cursor.pc == 311 and edge.disposition == refused)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 312 and edge.disposition == observed)
    .then(ordinaryInput(competingReserve, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)
    .then(ordinaryRestart)
    .expect(safe and edge.disposition == 8 and cursor.pc == 312)
    .then(ordinaryInput(foreign, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_journey_approval_by_full_0902_run = prefix(0)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(contenderOffer, clean))
    .expect(safe and cursor.pc == 2 and cursor.carry == 15)
    .then(ordinaryInput(due, clean))
    .expect(safe and edge.disposition == committed and effectKind == writeCell)
    .then(ordinaryInput(competingIssueCommit, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)
    .then(17.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 20 and outputKind == noOutput)
    .then(portRepeats(16))
    .expect(safe and cursor.pc == 29)
    .then(13.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 42 and effectKind == spend)
    .then(ordinaryInput(due, reversedSubmission))
    .expect(safe and cursor.pc == 43 and outputKind == observation)
    .then(15.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 58)
    .then(portRepeats(8))
    .expect(safe and cursor.pc == 67)
    .then(29.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 96)
    .then(portRepeats(11))
    .expect(safe and cursor.pc == 105)
    .then(48.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 153)
    .then(portRepeats(5))
    .expect(safe and cursor.pc == 162)
    .then(57.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 219)
    .then(portRepeats(8))
    .expect(safe and cursor.pc == 228)
    .then(82.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 310)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 311 and outputKind == receipt and effectKind == expose)
    .then(ordinaryInput(secondDisclosure, clean))
    .expect(safe and cursor.pc == 311 and edge.disposition == refused)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 312 and edge.disposition == observed)
    .then(ordinaryInput(competingReserve, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)
    .then(ordinaryRestart)
    .expect(safe and edge.disposition == 8 and cursor.pc == 312)
    .then(ordinaryInput(foreign, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_scope_internal_physical_pollcarry_0903_run = prefix(22)
    .then(ordinaryInput(internalOffer, physicalNew))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.lane == internalPhysical)
    .then(ordinaryInput(due, physicalNew))
    .expect(safe and cursor.lane == internalObserve and effectKind == physicalNewEffect)
    .then(ordinaryInput(pollOffer, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.lane == internalObserve and outputKind == pollReply)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.lane == internalPostSend and effectKind == observeEffect)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 20 and cursor.lane == 0 and outputKind == postReply)

  run iap_scope_launcher_current_pollrewind_0904_run = prefix(277)
    .then(ordinaryInput(pollOffer, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 275 and outputKind == pollReply and cursor.number == 0)

  run iap_bind_p_owner_lostthenrebind_0905_run = prefix(5)
    .then(ordinaryInput(due, lostSample))
    .expect(safe and cursor.pc == 315 and edge.disposition == unknown and edge.output == noOutput)
    .then(ordinaryInput(lostBindCompare, clean))
    .expect(safe and cursor.pc == 315 and edge.disposition == refused and cursor == audit)
    .then(ordinaryInput(compareOffer, requestIdentityMismatch))
    .expect(safe and cursor.pc == 315 and edge.disposition == refused and cursor == audit)
    .then(ordinaryRestart)
    .expect(safe and cursor.pc == 313 and edge.disposition == 8)
    .then(ordinaryInput(compareOffer, clean))
    .expect(safe and cursor.pc == 313 and edge.disposition == refused and cursor == audit)

  run iap_bind_p_owner_confirmedthenrebind_0906_run = prefix(6)
    .then(ordinaryInput(compareOffer, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)
    .then(ordinaryInput(compareOffer, requestIdentityMismatch))
    .expect(safe and edge.disposition == refused and cursor == audit)
    .then(ordinaryInput(due, clean))
    .expect(safe and edge.disposition == pending and outputKind == offeredRequest)

  run iap_bind_v_owner_lostthenrebind_0907_run = prefix(135)
    .then(ordinaryInput(due, lostSample))
    .expect(safe and cursor.pc == 315 and edge.disposition == unknown and edge.output == noOutput)
    .then(ordinaryInput(lostBindCompare, clean))
    .expect(safe and cursor.pc == 315 and edge.disposition == refused and cursor == audit)
    .then(ordinaryInput(compareOffer, requestIdentityMismatch))
    .expect(safe and cursor.pc == 315 and edge.disposition == refused and cursor == audit)
    .then(ordinaryRestart)
    .expect(safe and cursor.pc == 313 and edge.disposition == 8)
    .then(ordinaryInput(compareOffer, clean))
    .expect(safe and cursor.pc == 313 and edge.disposition == refused and cursor == audit)

  run iap_bind_v_owner_confirmedthenrebind_0908_run = prefix(136)
    .then(ordinaryInput(compareOffer, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)
    .then(ordinaryInput(compareOffer, requestIdentityMismatch))
    .expect(safe and edge.disposition == refused and cursor == audit)
    .then(ordinaryInput(due, clean))
    .expect(safe and edge.disposition == pending and outputKind == offeredRequest)

  run iap_bind_h_owner_lostthenrebind_0909_run = prefix(195)
    .then(ordinaryInput(due, lostSample))
    .expect(safe and cursor.pc == 315 and edge.disposition == unknown and edge.output == noOutput)
    .then(ordinaryInput(lostBindCompare, clean))
    .expect(safe and cursor.pc == 315 and edge.disposition == refused and cursor == audit)
    .then(ordinaryInput(compareOffer, requestIdentityMismatch))
    .expect(safe and cursor.pc == 315 and edge.disposition == refused and cursor == audit)
    .then(ordinaryRestart)
    .expect(safe and cursor.pc == 313 and edge.disposition == 8)
    .then(ordinaryInput(compareOffer, clean))
    .expect(safe and cursor.pc == 313 and edge.disposition == refused and cursor == audit)

  run iap_bind_h_owner_confirmedthenrebind_0910_run = prefix(196)
    .then(ordinaryInput(compareOffer, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)
    .then(ordinaryInput(compareOffer, requestIdentityMismatch))
    .expect(safe and edge.disposition == refused and cursor == audit)
    .then(ordinaryInput(due, clean))
    .expect(safe and edge.disposition == pending and outputKind == offeredRequest)

  run iap_scope_p_issue_clean_0911_run = prefix(1)
    .then(ordinaryInput(due, clean))
    .expect(safe and edge.disposition == committed and cursor.scope == clean and effectKind == writeCell)
    .then(ordinaryInput(due, clean))
    .expect(safe and edge.disposition == positive and effectKind == confirmCell)

  run iap_scope_p_issue_strictfull_0912_run = prefix(1)
    .then(ordinaryInput(due, strictFull))
    .expect(safe and edge.disposition == committed and cursor.scope == strictFull and effectKind == writeCell)
    .then(ordinaryInput(due, clean))
    .expect(safe and edge.disposition == positive and effectKind == confirmCell)

  run iap_scope_p_issue_tiedsome_0913_run = prefix(1)
    .then(ordinaryInput(due, tiedSome))
    .expect(safe and edge.disposition == committed and cursor.scope == tiedSome and effectKind == writeCell)
    .then(ordinaryInput(due, clean))
    .expect(safe and edge.disposition == positive and effectKind == confirmCell)

  run iap_scope_p_issue_tiedfull_0914_run = prefix(1)
    .then(ordinaryInput(due, tiedFull))
    .expect(safe and edge.disposition == committed and cursor.scope == tiedFull and effectKind == writeCell)
    .then(ordinaryInput(due, clean))
    .expect(safe and edge.disposition == positive and effectKind == confirmCell)

  run iap_scope_p_issue_networkhighbit_0915_run = prefix(1)
    .then(ordinaryInput(due, networkHighBit))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and effectKind == fenceOld)
    .then(ordinaryInput(compareOffer, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_scope_p_issue_requirednetworkmissing_0916_run = prefix(1)
    .then(ordinaryInput(due, requiredNetworkMissing))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and effectKind == fenceOld)
    .then(ordinaryInput(compareOffer, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_scope_p_issue_grantnetworkmismatch_0917_run = prefix(1)
    .then(ordinaryInput(due, grantNetworkMismatch))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and effectKind == fenceOld)
    .then(ordinaryInput(compareOffer, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_scope_p_issue_retiredoperationnonce_0918_run = prefix(1)
    .then(ordinaryInput(due, retiredOperationNonce))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and effectKind == fenceOld)
    .then(ordinaryInput(compareOffer, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_scope_v_issue_clean_0919_run = prefix(131)
    .then(ordinaryInput(due, clean))
    .expect(safe and edge.disposition == committed and cursor.scope == clean and effectKind == writeCell)
    .then(ordinaryInput(due, clean))
    .expect(safe and edge.disposition == positive and effectKind == confirmCell)

  run iap_scope_v_issue_strictfull_0920_run = prefix(131)
    .then(ordinaryInput(due, strictFull))
    .expect(safe and edge.disposition == committed and cursor.scope == strictFull and effectKind == writeCell)
    .then(ordinaryInput(due, clean))
    .expect(safe and edge.disposition == positive and effectKind == confirmCell)

  run iap_scope_v_issue_tiedsome_0921_run = prefix(131)
    .then(ordinaryInput(due, tiedSome))
    .expect(safe and edge.disposition == committed and cursor.scope == tiedSome and effectKind == writeCell)
    .then(ordinaryInput(due, clean))
    .expect(safe and edge.disposition == positive and effectKind == confirmCell)

  run iap_scope_v_issue_tiedfull_0922_run = prefix(131)
    .then(ordinaryInput(due, tiedFull))
    .expect(safe and edge.disposition == committed and cursor.scope == tiedFull and effectKind == writeCell)
    .then(ordinaryInput(due, clean))
    .expect(safe and edge.disposition == positive and effectKind == confirmCell)

  run iap_scope_v_issue_networkhighbit_0923_run = prefix(131)
    .then(ordinaryInput(due, networkHighBit))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and effectKind == fenceOld)
    .then(ordinaryInput(compareOffer, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_scope_v_issue_requirednetworkmissing_0924_run = prefix(131)
    .then(ordinaryInput(due, requiredNetworkMissing))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and effectKind == fenceOld)
    .then(ordinaryInput(compareOffer, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_scope_v_issue_grantnetworkmismatch_0925_run = prefix(131)
    .then(ordinaryInput(due, grantNetworkMismatch))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and effectKind == fenceOld)
    .then(ordinaryInput(compareOffer, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_scope_v_issue_retiredoperationnonce_0926_run = prefix(131)
    .then(ordinaryInput(due, retiredOperationNonce))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and effectKind == fenceOld)
    .then(ordinaryInput(compareOffer, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_scope_h_issue_clean_0927_run = prefix(191)
    .then(ordinaryInput(due, clean))
    .expect(safe and edge.disposition == committed and cursor.scope == clean and effectKind == writeCell)
    .then(ordinaryInput(due, clean))
    .expect(safe and edge.disposition == positive and effectKind == confirmCell)

  run iap_scope_h_issue_strictfull_0928_run = prefix(191)
    .then(ordinaryInput(due, strictFull))
    .expect(safe and edge.disposition == committed and cursor.scope == strictFull and effectKind == writeCell)
    .then(ordinaryInput(due, clean))
    .expect(safe and edge.disposition == positive and effectKind == confirmCell)

  run iap_scope_h_issue_tiedsome_0929_run = prefix(191)
    .then(ordinaryInput(due, tiedSome))
    .expect(safe and edge.disposition == committed and cursor.scope == tiedSome and effectKind == writeCell)
    .then(ordinaryInput(due, clean))
    .expect(safe and edge.disposition == positive and effectKind == confirmCell)

  run iap_scope_h_issue_tiedfull_0930_run = prefix(191)
    .then(ordinaryInput(due, tiedFull))
    .expect(safe and edge.disposition == committed and cursor.scope == tiedFull and effectKind == writeCell)
    .then(ordinaryInput(due, clean))
    .expect(safe and edge.disposition == positive and effectKind == confirmCell)

  run iap_scope_h_issue_networkhighbit_0931_run = prefix(191)
    .then(ordinaryInput(due, networkHighBit))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and effectKind == fenceOld)
    .then(ordinaryInput(compareOffer, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_scope_h_issue_requirednetworkmissing_0932_run = prefix(191)
    .then(ordinaryInput(due, requiredNetworkMissing))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and effectKind == fenceOld)
    .then(ordinaryInput(compareOffer, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_scope_h_issue_grantnetworkmismatch_0933_run = prefix(191)
    .then(ordinaryInput(due, grantNetworkMismatch))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and effectKind == fenceOld)
    .then(ordinaryInput(compareOffer, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_scope_h_issue_retiredoperationnonce_0934_run = prefix(191)
    .then(ordinaryInput(due, retiredOperationNonce))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and effectKind == fenceOld)
    .then(ordinaryInput(compareOffer, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_scope_p_postclock_clockzero_0935_run = prefix(17)
    .then(ordinaryInput(due, clockZero))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and outputKind == deliveredNegative)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_scope_p_postclock_beforebracket_0936_run = prefix(17)
    .then(ordinaryInput(due, beforeBracket))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and outputKind == deliveredNegative)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_scope_p_postclock_afterbracket_0937_run = prefix(17)
    .then(ordinaryInput(due, afterBracket))
    .expect(safe and edge.disposition == refused and cursor.pc == 313 and outputKind == deliveredNegative)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_sequence_p_terminal_lastclean_0938_run = prefix(113)
    .then(ordinaryInput(fillZero, clean))
    .expect(safe and cursor.number == 8)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe and audit.number == 8 and cursor.number == 8)
    .then(4.reps(journeyIndex => ordinaryDue))
    .expect(safe and audit.number == 8 and cursor.number == 9 and outputKind == deliveredPositive)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.number == 0 and outputKind == closureAdmission)

  run iap_sequence_p_terminal_exhausted_0939_run = prefix(113)
    .then(ordinaryInput(fillZero, clean))
    .expect(safe)
    .then(ordinaryInput(repeatOffer, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.number == 9)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 313 and edge.disposition == refused)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_sequence_v_terminal_lastclean_0940_run = prefix(170)
    .then(ordinaryInput(fillZero, clean))
    .expect(safe and cursor.number == 8)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe and audit.number == 8 and cursor.number == 8)
    .then(4.reps(journeyIndex => ordinaryDue))
    .expect(safe and audit.number == 8 and cursor.number == 9 and outputKind == deliveredPositive)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.number == 0 and outputKind == closureAdmission)

  run iap_sequence_v_terminal_exhausted_0941_run = prefix(170)
    .then(ordinaryInput(fillZero, clean))
    .expect(safe)
    .then(ordinaryInput(repeatOffer, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.number == 9)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 313 and edge.disposition == refused)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_sequence_h_terminal_lastclean_0942_run = prefix(256)
    .then(ordinaryInput(fillZero, clean))
    .expect(safe and cursor.number == 8)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe and audit.number == 8 and cursor.number == 8)
    .then(4.reps(journeyIndex => ordinaryDue))
    .expect(safe and audit.number == 8 and cursor.number == 9 and outputKind == deliveredPositive)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.number == 0 and outputKind == closureAdmission)

  run iap_sequence_h_terminal_exhausted_0943_run = prefix(256)
    .then(ordinaryInput(fillZero, clean))
    .expect(safe)
    .then(ordinaryInput(repeatOffer, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.number == 9)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 313 and edge.disposition == refused)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_wire_handoff_validation_missingthreeandfour_0944_run = prefix(202)
    .then(ordinaryInput(burnWithoutThreeAndFour, clean))
    .expect(safe and cursor.pc == 210)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 313 and edge.disposition == refused and effectKind != writeCell)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_execution_app_observation_boundnotstarted_0945_run = prefix(41)
    .then(ordinaryInput(due, noStart))
    .expect(safe and cursor.pc == 313 and outputKind == noStartFinding)
    .then(ordinaryInput(startBeforeCurrent, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_contend_owner_produce_rank3_0946_run = prefix(1)
    .then(ordinaryInput(contenderOffer, clean))
    .expect(safe)
    .then(ordinaryInput(contenderOffer, clean))
    .expect(safe)
    .then(ordinaryInput(duplicateProposal, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)
    .then(ordinaryInput(due, freshThird))
    .expect(safe and cursor.pc == 3 and edge.disposition == committed)
    .then(ordinaryInput(competingIssueCommit, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 4 and edge.disposition == positive)

  run iap_contend_owner_produce_rank4_0947_run = prefix(1)
    .then(ordinaryInput(contenderOffer, clean))
    .expect(safe)
    .then(ordinaryInput(contenderOffer, clean))
    .expect(safe)
    .then(ordinaryInput(contenderOffer, clean))
    .expect(safe)
    .then(ordinaryInput(duplicateProposal, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)
    .then(ordinaryInput(due, freshFourth))
    .expect(safe and cursor.pc == 3 and edge.disposition == committed)
    .then(ordinaryInput(competingIssueCommit, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 4 and edge.disposition == positive)

  run iap_physical_fence_close_denied_0948_run = prefix(108)
    .then(ordinaryInput(due, denied))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_fence_close_unavailable_0949_run = prefix(108)
    .then(ordinaryInput(due, unavailable))
    .expect(safe and cursor == halted(313) and edge.disposition == failed and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_fence_close_failedsample_0950_run = prefix(108)
    .then(ordinaryInput(due, failedSample))
    .expect(safe and cursor == halted(313) and edge.disposition == failed and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_fence_close_malformed_0951_run = prefix(108)
    .then(ordinaryInput(due, malformed))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_fence_close_unrelated_0952_run = prefix(108)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_fence_close_wronggeneration_0953_run = prefix(108)
    .then(ordinaryInput(wrongGeneration, clean))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_fence_close_wrongport_0954_run = prefix(108)
    .then(ordinaryInput(wrongPort, clean))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_fence_close_stalesend_0955_run = prefix(108)
    .then(ordinaryInput(staleSend, clean))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_fence_close_staledeliver_0956_run = prefix(108)
    .then(ordinaryInput(staleDeliver, clean))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_cleanup_close_physicalold_0957_run = prefix(108)
    .then(ordinaryInput(due, physicalOld))
    .expect(safe and cursor.pc == 110 and edge.effect == physicalOldEffect + presented)
    .then(ordinaryInput(due, withOutcome(cleanupUnknown, physicalOld)))
    .expect(safe and cursor == halted(313) and edge.disposition == unknown and edge.output == observation + presented and edge.effect == physicalOldEffect + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_cleanup_close_physicalnew_0958_run = prefix(108)
    .then(ordinaryInput(due, physicalNew))
    .expect(safe and cursor.pc == 110 and edge.effect == physicalNewEffect + presented)
    .then(ordinaryInput(due, withOutcome(cleanupUnknown, physicalNew)))
    .expect(safe and cursor == halted(313) and edge.disposition == unknown and edge.output == observation + presented and edge.effect == physicalNewEffect + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_fence_reopen_denied_0959_run = prefix(165)
    .then(ordinaryInput(due, denied))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_fence_reopen_unavailable_0960_run = prefix(165)
    .then(ordinaryInput(due, unavailable))
    .expect(safe and cursor == halted(313) and edge.disposition == failed and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_fence_reopen_failedsample_0961_run = prefix(165)
    .then(ordinaryInput(due, failedSample))
    .expect(safe and cursor == halted(313) and edge.disposition == failed and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_fence_reopen_malformed_0962_run = prefix(165)
    .then(ordinaryInput(due, malformed))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_fence_reopen_unrelated_0963_run = prefix(165)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_fence_reopen_wronggeneration_0964_run = prefix(165)
    .then(ordinaryInput(wrongGeneration, clean))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_fence_reopen_wrongport_0965_run = prefix(165)
    .then(ordinaryInput(wrongPort, clean))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_fence_reopen_stalesend_0966_run = prefix(165)
    .then(ordinaryInput(staleSend, clean))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_fence_reopen_staledeliver_0967_run = prefix(165)
    .then(ordinaryInput(staleDeliver, clean))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_cleanup_reopen_physicalold_0968_run = prefix(165)
    .then(ordinaryInput(due, physicalOld))
    .expect(safe and cursor.pc == 167 and edge.effect == physicalOldEffect + presented)
    .then(ordinaryInput(due, withOutcome(cleanupUnknown, physicalOld)))
    .expect(safe and cursor == halted(313) and edge.disposition == unknown and edge.output == observation + presented and edge.effect == physicalOldEffect + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_cleanup_reopen_physicalnew_0969_run = prefix(165)
    .then(ordinaryInput(due, physicalNew))
    .expect(safe and cursor.pc == 167 and edge.effect == physicalNewEffect + presented)
    .then(ordinaryInput(due, withOutcome(cleanupUnknown, physicalNew)))
    .expect(safe and cursor == halted(313) and edge.disposition == unknown and edge.output == observation + presented and edge.effect == physicalNewEffect + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_fence_move_denied_0970_run = prefix(231)
    .then(ordinaryInput(due, denied))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_fence_move_unavailable_0971_run = prefix(231)
    .then(ordinaryInput(due, unavailable))
    .expect(safe and cursor == halted(313) and edge.disposition == failed and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_fence_move_failedsample_0972_run = prefix(231)
    .then(ordinaryInput(due, failedSample))
    .expect(safe and cursor == halted(313) and edge.disposition == failed and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_fence_move_malformed_0973_run = prefix(231)
    .then(ordinaryInput(due, malformed))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_fence_move_unrelated_0974_run = prefix(231)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_fence_move_wronggeneration_0975_run = prefix(231)
    .then(ordinaryInput(wrongGeneration, clean))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_fence_move_wrongport_0976_run = prefix(231)
    .then(ordinaryInput(wrongPort, clean))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_fence_move_stalesend_0977_run = prefix(231)
    .then(ordinaryInput(staleSend, clean))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_fence_move_staledeliver_0978_run = prefix(231)
    .then(ordinaryInput(staleDeliver, clean))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_cleanup_move_physicalold_0979_run = prefix(231)
    .then(ordinaryInput(due, physicalOld))
    .expect(safe and cursor.pc == 233 and edge.effect == physicalOldEffect + presented)
    .then(ordinaryInput(due, withOutcome(cleanupUnknown, physicalOld)))
    .expect(safe and cursor == halted(313) and edge.disposition == unknown and edge.output == observation + presented and edge.effect == physicalOldEffect + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_cleanup_move_physicalnew_0980_run = prefix(231)
    .then(ordinaryInput(due, physicalNew))
    .expect(safe and cursor.pc == 233 and edge.effect == physicalNewEffect + presented)
    .then(ordinaryInput(due, withOutcome(cleanupUnknown, physicalNew)))
    .expect(safe and cursor == halted(313) and edge.disposition == unknown and edge.output == observation + presented and edge.effect == physicalNewEffect + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_fence_sync_denied_0981_run = prefix(241)
    .then(ordinaryInput(due, denied))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_fence_sync_unavailable_0982_run = prefix(241)
    .then(ordinaryInput(due, unavailable))
    .expect(safe and cursor == halted(313) and edge.disposition == failed and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_fence_sync_failedsample_0983_run = prefix(241)
    .then(ordinaryInput(due, failedSample))
    .expect(safe and cursor == halted(313) and edge.disposition == failed and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_fence_sync_malformed_0984_run = prefix(241)
    .then(ordinaryInput(due, malformed))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_fence_sync_unrelated_0985_run = prefix(241)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_fence_sync_wronggeneration_0986_run = prefix(241)
    .then(ordinaryInput(wrongGeneration, clean))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_fence_sync_wrongport_0987_run = prefix(241)
    .then(ordinaryInput(wrongPort, clean))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_fence_sync_stalesend_0988_run = prefix(241)
    .then(ordinaryInput(staleSend, clean))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_fence_sync_staledeliver_0989_run = prefix(241)
    .then(ordinaryInput(staleDeliver, clean))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_cleanup_sync_physicalold_0990_run = prefix(241)
    .then(ordinaryInput(due, physicalOld))
    .expect(safe and cursor.pc == 243 and edge.effect == physicalOldEffect + presented)
    .then(ordinaryInput(due, withOutcome(cleanupUnknown, physicalOld)))
    .expect(safe and cursor == halted(313) and edge.disposition == unknown and edge.output == observation + presented and edge.effect == physicalOldEffect + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_cleanup_sync_physicalnew_0991_run = prefix(241)
    .then(ordinaryInput(due, physicalNew))
    .expect(safe and cursor.pc == 243 and edge.effect == physicalNewEffect + presented)
    .then(ordinaryInput(due, withOutcome(cleanupUnknown, physicalNew)))
    .expect(safe and cursor == halted(313) and edge.disposition == unknown and edge.output == observation + presented and edge.effect == physicalNewEffect + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_fence_durable_denied_0992_run = prefix(251)
    .then(ordinaryInput(due, denied))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_fence_durable_unavailable_0993_run = prefix(251)
    .then(ordinaryInput(due, unavailable))
    .expect(safe and cursor == halted(313) and edge.disposition == failed and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_fence_durable_failedsample_0994_run = prefix(251)
    .then(ordinaryInput(due, failedSample))
    .expect(safe and cursor == halted(313) and edge.disposition == failed and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_fence_durable_malformed_0995_run = prefix(251)
    .then(ordinaryInput(due, malformed))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_fence_durable_unrelated_0996_run = prefix(251)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_fence_durable_wronggeneration_0997_run = prefix(251)
    .then(ordinaryInput(wrongGeneration, clean))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_fence_durable_wrongport_0998_run = prefix(251)
    .then(ordinaryInput(wrongPort, clean))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_fence_durable_stalesend_0999_run = prefix(251)
    .then(ordinaryInput(staleSend, clean))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_fence_durable_staledeliver_1000_run = prefix(251)
    .then(ordinaryInput(staleDeliver, clean))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_cleanup_durable_physicalold_1001_run = prefix(251)
    .then(ordinaryInput(due, physicalOld))
    .expect(safe and cursor.pc == 253 and edge.effect == physicalOldEffect + presented)
    .then(ordinaryInput(due, withOutcome(cleanupUnknown, physicalOld)))
    .expect(safe and cursor == halted(313) and edge.disposition == unknown and edge.output == observation + presented and edge.effect == physicalOldEffect + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_cleanup_durable_physicalnew_1002_run = prefix(251)
    .then(ordinaryInput(due, physicalNew))
    .expect(safe and cursor.pc == 253 and edge.effect == physicalNewEffect + presented)
    .then(ordinaryInput(due, withOutcome(cleanupUnknown, physicalNew)))
    .expect(safe and cursor == halted(313) and edge.disposition == unknown and edge.output == observation + presented and edge.effect == physicalNewEffect + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_fence_internalphysical_denied_1003_run = prefix(22)
    .then(ordinaryInput(internalOffer, physicalNew))
    .expect(safe)
    .then(3.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 23 and cursor.lane == internalPhysical)
    .then(ordinaryInput(due, denied))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_fence_internalphysical_unavailable_1004_run = prefix(22)
    .then(ordinaryInput(internalOffer, physicalNew))
    .expect(safe)
    .then(3.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 23 and cursor.lane == internalPhysical)
    .then(ordinaryInput(due, unavailable))
    .expect(safe and cursor == halted(313) and edge.disposition == failed and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_fence_internalphysical_failedsample_1005_run = prefix(22)
    .then(ordinaryInput(internalOffer, physicalNew))
    .expect(safe)
    .then(3.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 23 and cursor.lane == internalPhysical)
    .then(ordinaryInput(due, failedSample))
    .expect(safe and cursor == halted(313) and edge.disposition == failed and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_fence_internalphysical_malformed_1006_run = prefix(22)
    .then(ordinaryInput(internalOffer, physicalNew))
    .expect(safe)
    .then(3.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 23 and cursor.lane == internalPhysical)
    .then(ordinaryInput(due, malformed))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_fence_internalphysical_unrelated_1007_run = prefix(22)
    .then(ordinaryInput(internalOffer, physicalNew))
    .expect(safe)
    .then(3.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 23 and cursor.lane == internalPhysical)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_fence_internalphysical_wronggeneration_1008_run = prefix(22)
    .then(ordinaryInput(internalOffer, physicalNew))
    .expect(safe)
    .then(3.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 23 and cursor.lane == internalPhysical)
    .then(ordinaryInput(wrongGeneration, clean))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_fence_internalphysical_wrongport_1009_run = prefix(22)
    .then(ordinaryInput(internalOffer, physicalNew))
    .expect(safe)
    .then(3.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 23 and cursor.lane == internalPhysical)
    .then(ordinaryInput(wrongPort, clean))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_fence_internalphysical_stalesend_1010_run = prefix(22)
    .then(ordinaryInput(internalOffer, physicalNew))
    .expect(safe)
    .then(3.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 23 and cursor.lane == internalPhysical)
    .then(ordinaryInput(staleSend, clean))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_fence_internalphysical_staledeliver_1011_run = prefix(22)
    .then(ordinaryInput(internalOffer, physicalNew))
    .expect(safe)
    .then(3.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 23 and cursor.lane == internalPhysical)
    .then(ordinaryInput(staleDeliver, clean))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_fence_internalobserve_denied_1012_run = prefix(22)
    .then(ordinaryInput(internalOffer, clean))
    .expect(safe)
    .then(3.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 23 and cursor.lane == internalObserve)
    .then(ordinaryInput(due, denied))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_fence_internalobserve_unavailable_1013_run = prefix(22)
    .then(ordinaryInput(internalOffer, clean))
    .expect(safe)
    .then(3.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 23 and cursor.lane == internalObserve)
    .then(ordinaryInput(due, unavailable))
    .expect(safe and cursor == halted(313) and edge.disposition == failed and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_fence_internalobserve_failedsample_1014_run = prefix(22)
    .then(ordinaryInput(internalOffer, clean))
    .expect(safe)
    .then(3.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 23 and cursor.lane == internalObserve)
    .then(ordinaryInput(due, failedSample))
    .expect(safe and cursor == halted(313) and edge.disposition == failed and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_fence_internalobserve_malformed_1015_run = prefix(22)
    .then(ordinaryInput(internalOffer, clean))
    .expect(safe)
    .then(3.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 23 and cursor.lane == internalObserve)
    .then(ordinaryInput(due, malformed))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_fence_internalobserve_unrelated_1016_run = prefix(22)
    .then(ordinaryInput(internalOffer, clean))
    .expect(safe)
    .then(3.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 23 and cursor.lane == internalObserve)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_fence_internalobserve_wronggeneration_1017_run = prefix(22)
    .then(ordinaryInput(internalOffer, clean))
    .expect(safe)
    .then(3.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 23 and cursor.lane == internalObserve)
    .then(ordinaryInput(wrongGeneration, clean))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_fence_internalobserve_wrongport_1018_run = prefix(22)
    .then(ordinaryInput(internalOffer, clean))
    .expect(safe)
    .then(3.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 23 and cursor.lane == internalObserve)
    .then(ordinaryInput(wrongPort, clean))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_fence_internalobserve_stalesend_1019_run = prefix(22)
    .then(ordinaryInput(internalOffer, clean))
    .expect(safe)
    .then(3.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 23 and cursor.lane == internalObserve)
    .then(ordinaryInput(staleSend, clean))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_fence_internalobserve_staledeliver_1020_run = prefix(22)
    .then(ordinaryInput(internalOffer, clean))
    .expect(safe)
    .then(3.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 23 and cursor.lane == internalObserve)
    .then(ordinaryInput(staleDeliver, clean))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_initiated_close_physicalold_1021_run = prefix(108)
    .then(ordinaryInput(due, withOutcome(cleanupUnknown, physicalOld)))
    .expect(safe and cursor == halted(313) and edge.disposition == unknown and edge.output == observation + presented and edge.effect == physicalOldEffect + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_initiated_close_physicalnew_1022_run = prefix(108)
    .then(ordinaryInput(due, withOutcome(cleanupUnknown, physicalNew)))
    .expect(safe and cursor == halted(313) and edge.disposition == unknown and edge.output == observation + presented and edge.effect == physicalNewEffect + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_initiated_close_occupied_1023_run = prefix(108)
    .then(ordinaryInput(due, withOutcome(cleanupUnknown, occupied)))
    .expect(safe and cursor == halted(313) and edge.disposition == unknown and edge.output == observation + presented and edge.effect == occupiedEffect + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_initiated_reopen_physicalold_1024_run = prefix(165)
    .then(ordinaryInput(due, withOutcome(cleanupUnknown, physicalOld)))
    .expect(safe and cursor == halted(313) and edge.disposition == unknown and edge.output == observation + presented and edge.effect == physicalOldEffect + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_initiated_reopen_physicalnew_1025_run = prefix(165)
    .then(ordinaryInput(due, withOutcome(cleanupUnknown, physicalNew)))
    .expect(safe and cursor == halted(313) and edge.disposition == unknown and edge.output == observation + presented and edge.effect == physicalNewEffect + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_initiated_reopen_occupied_1026_run = prefix(165)
    .then(ordinaryInput(due, withOutcome(cleanupUnknown, occupied)))
    .expect(safe and cursor == halted(313) and edge.disposition == unknown and edge.output == observation + presented and edge.effect == occupiedEffect + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_initiated_move_physicalold_1027_run = prefix(231)
    .then(ordinaryInput(due, withOutcome(cleanupUnknown, physicalOld)))
    .expect(safe and cursor == halted(313) and edge.disposition == unknown and edge.output == observation + presented and edge.effect == physicalOldEffect + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_initiated_move_physicalnew_1028_run = prefix(231)
    .then(ordinaryInput(due, withOutcome(cleanupUnknown, physicalNew)))
    .expect(safe and cursor == halted(313) and edge.disposition == unknown and edge.output == observation + presented and edge.effect == physicalNewEffect + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_initiated_move_occupied_1029_run = prefix(231)
    .then(ordinaryInput(due, withOutcome(cleanupUnknown, occupied)))
    .expect(safe and cursor == halted(313) and edge.disposition == unknown and edge.output == observation + presented and edge.effect == occupiedEffect + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_initiated_sync_physicalold_1030_run = prefix(241)
    .then(ordinaryInput(due, withOutcome(cleanupUnknown, physicalOld)))
    .expect(safe and cursor == halted(313) and edge.disposition == unknown and edge.output == observation + presented and edge.effect == physicalOldEffect + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_initiated_sync_physicalnew_1031_run = prefix(241)
    .then(ordinaryInput(due, withOutcome(cleanupUnknown, physicalNew)))
    .expect(safe and cursor == halted(313) and edge.disposition == unknown and edge.output == observation + presented and edge.effect == physicalNewEffect + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_initiated_sync_occupied_1032_run = prefix(241)
    .then(ordinaryInput(due, withOutcome(cleanupUnknown, occupied)))
    .expect(safe and cursor == halted(313) and edge.disposition == unknown and edge.output == observation + presented and edge.effect == occupiedEffect + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_initiated_durable_physicalold_1033_run = prefix(251)
    .then(ordinaryInput(due, withOutcome(cleanupUnknown, physicalOld)))
    .expect(safe and cursor == halted(313) and edge.disposition == unknown and edge.output == observation + presented and edge.effect == physicalOldEffect + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_initiated_durable_physicalnew_1034_run = prefix(251)
    .then(ordinaryInput(due, withOutcome(cleanupUnknown, physicalNew)))
    .expect(safe and cursor == halted(313) and edge.disposition == unknown and edge.output == observation + presented and edge.effect == physicalNewEffect + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_initiated_durable_occupied_1035_run = prefix(251)
    .then(ordinaryInput(due, withOutcome(cleanupUnknown, occupied)))
    .expect(safe and cursor == halted(313) and edge.disposition == unknown and edge.output == observation + presented and edge.effect == occupiedEffect + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_internal_outerold_unknownnew_1036_run = prefix(108)
    .then(ordinaryInput(due, physicalOld))
    .expect(safe and cursor.pc == 110 and edge.effect == physicalOldEffect + presented)
    .then(ordinaryInput(internalOffer, clean))
    .expect(safe and cursor.pc == 110 and cursor.lane == internalPreService)
    .then(3.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 110 and cursor.lane == internalPhysical and cursor.carry / 5 == holdOld)
    .then(ordinaryInput(due, unknownNew))
    .expect(safe and cursor == halted(313) and edge.disposition == unknown and edge.output == observation + presented and edge.effect == physicalNewEffect + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_physical_internal_outerold_cleannew_1037_run = prefix(108)
    .then(ordinaryInput(due, physicalOld))
    .expect(safe and cursor.pc == 110 and edge.effect == physicalOldEffect + presented)
    .then(ordinaryInput(internalOffer, clean))
    .expect(safe and cursor.pc == 110 and cursor.lane == internalPreService)
    .then(3.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 110 and cursor.lane == internalPhysical and cursor.carry / 5 == holdOld)
    .then(ordinaryInput(due, physicalNew))
    .expect(safe and cursor.lane == internalObserve and edge.effect == physicalNewEffect + presented)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.lane == internalPostSend and cursor.carry / 5 == holdOld and edge.effect == observeEffect + presented)
    .then(3.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 110 and cursor.lane == base and cursor.carry / 5 == holdOld)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor == halted(313) and edge.disposition == failed and edge.output == observation + presented and edge.effect == physicalOldEffect + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_output_launcher_recipient_unrelatedclean_1038_run = prefix(309)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 311 and edge.output == receipt + oldFinish and edge.effect == expose + oldFinish)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and cursor == halted(318) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(secondDisclosure, clean))
    .expect(safe and cursor == audit and edge.disposition == refused and edge.output == noOutput and edge.effect == keep)
    .then(ordinaryRestart)
    .expect(safe and cursor == audit and cursor.pc == 318 and edge.disposition == 8)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_output_launcher_recipient_wronggenerationclean_1039_run = prefix(309)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 311 and edge.output == receipt + oldFinish and edge.effect == expose + oldFinish)
    .then(ordinaryInput(wrongGeneration, clean))
    .expect(safe and cursor == halted(318) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(secondDisclosure, clean))
    .expect(safe and cursor == audit and edge.disposition == refused and edge.output == noOutput and edge.effect == keep)
    .then(ordinaryRestart)
    .expect(safe and cursor == audit and cursor.pc == 318 and edge.disposition == 8)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_output_launcher_recipient_wrongportclean_1040_run = prefix(309)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 311 and edge.output == receipt + oldFinish and edge.effect == expose + oldFinish)
    .then(ordinaryInput(wrongPort, clean))
    .expect(safe and cursor == halted(318) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(secondDisclosure, clean))
    .expect(safe and cursor == audit and edge.disposition == refused and edge.output == noOutput and edge.effect == keep)
    .then(ordinaryRestart)
    .expect(safe and cursor == audit and cursor.pc == 318 and edge.disposition == 8)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_output_launcher_recipient_stalesendclean_1041_run = prefix(309)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 311 and edge.output == receipt + oldFinish and edge.effect == expose + oldFinish)
    .then(ordinaryInput(staleSend, clean))
    .expect(safe and cursor == halted(318) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(secondDisclosure, clean))
    .expect(safe and cursor == audit and edge.disposition == refused and edge.output == noOutput and edge.effect == keep)
    .then(ordinaryRestart)
    .expect(safe and cursor == audit and cursor.pc == 318 and edge.disposition == 8)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_output_launcher_recipient_staledeliverclean_1042_run = prefix(309)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 311 and edge.output == receipt + oldFinish and edge.effect == expose + oldFinish)
    .then(ordinaryInput(staleDeliver, clean))
    .expect(safe and cursor == halted(318) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(secondDisclosure, clean))
    .expect(safe and cursor == audit and edge.disposition == refused and edge.output == noOutput and edge.effect == keep)
    .then(ordinaryRestart)
    .expect(safe and cursor == audit and cursor.pc == 318 and edge.disposition == 8)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_output_launcher_recipient_vetocrashed_1043_run = prefix(309)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 311 and edge.output == receipt + oldFinish and edge.effect == expose + oldFinish)
    .then(ordinaryInput(veto, crashed))
    .expect(safe and cursor == halted(318) and edge.disposition == refused and edge.output == noOutput and edge.effect == revokeRight + oldToken)
    .then(ordinaryInput(secondDisclosure, clean))
    .expect(safe and cursor == audit and edge.disposition == refused and edge.output == noOutput and edge.effect == keep)
    .then(ordinaryRestart)
    .expect(safe and cursor == audit and cursor.pc == 318 and edge.disposition == 8)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_output_launcher_recipient_vetodisconnected_1044_run = prefix(309)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 311 and edge.output == receipt + oldFinish and edge.effect == expose + oldFinish)
    .then(ordinaryInput(veto, disconnected))
    .expect(safe and cursor == halted(318) and edge.disposition == refused and edge.output == noOutput and edge.effect == revokeRight + oldToken)
    .then(ordinaryInput(secondDisclosure, clean))
    .expect(safe and cursor == audit and edge.disposition == refused and edge.output == noOutput and edge.effect == keep)
    .then(ordinaryRestart)
    .expect(safe and cursor == audit and cursor.pc == 318 and edge.disposition == 8)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_output_launcher_recipient_vetocancelled_1045_run = prefix(309)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 311 and edge.output == receipt + oldFinish and edge.effect == expose + oldFinish)
    .then(ordinaryInput(veto, cancelled))
    .expect(safe and cursor == halted(318) and edge.disposition == refused and edge.output == noOutput and edge.effect == revokeRight + oldToken)
    .then(ordinaryInput(secondDisclosure, clean))
    .expect(safe and cursor == audit and edge.disposition == refused and edge.output == noOutput and edge.effect == keep)
    .then(ordinaryRestart)
    .expect(safe and cursor == audit and cursor.pc == 318 and edge.disposition == 8)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_output_launcher_recipient_vetorevoked_1046_run = prefix(309)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 311 and edge.output == receipt + oldFinish and edge.effect == expose + oldFinish)
    .then(ordinaryInput(veto, revoked))
    .expect(safe and cursor == halted(318) and edge.disposition == refused and edge.output == noOutput and edge.effect == revokeRight + oldToken)
    .then(ordinaryInput(secondDisclosure, clean))
    .expect(safe and cursor == audit and edge.disposition == refused and edge.output == noOutput and edge.effect == keep)
    .then(ordinaryRestart)
    .expect(safe and cursor == audit and cursor.pc == 318 and edge.disposition == 8)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_output_launcher_recipient_vetoexpired_1047_run = prefix(309)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 311 and edge.output == receipt + oldFinish and edge.effect == expose + oldFinish)
    .then(ordinaryInput(veto, expired))
    .expect(safe and cursor == halted(318) and edge.disposition == refused and edge.output == noOutput and edge.effect == revokeRight + oldToken)
    .then(ordinaryInput(secondDisclosure, clean))
    .expect(safe and cursor == audit and edge.disposition == refused and edge.output == noOutput and edge.effect == keep)
    .then(ordinaryRestart)
    .expect(safe and cursor == audit and cursor.pc == 318 and edge.disposition == 8)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_output_launcher_recipient_vetoleaselost_1048_run = prefix(309)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 311 and edge.output == receipt + oldFinish and edge.effect == expose + oldFinish)
    .then(ordinaryInput(veto, leaseLost))
    .expect(safe and cursor == halted(318) and edge.disposition == refused and edge.output == noOutput and edge.effect == revokeRight + oldToken)
    .then(ordinaryInput(secondDisclosure, clean))
    .expect(safe and cursor == audit and edge.disposition == refused and edge.output == noOutput and edge.effect == keep)
    .then(ordinaryRestart)
    .expect(safe and cursor == audit and cursor.pc == 318 and edge.disposition == 8)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_output_launcher_recipient_vetoclockreset_1049_run = prefix(309)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 311 and edge.output == receipt + oldFinish and edge.effect == expose + oldFinish)
    .then(ordinaryInput(veto, clockReset))
    .expect(safe and cursor == halted(318) and edge.disposition == refused and edge.output == noOutput and edge.effect == revokeRight + oldToken)
    .then(ordinaryInput(secondDisclosure, clean))
    .expect(safe and cursor == audit and edge.disposition == refused and edge.output == noOutput and edge.effect == keep)
    .then(ordinaryRestart)
    .expect(safe and cursor == audit and cursor.pc == 318 and edge.disposition == 8)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_output_launcher_recipient_vetodenied_1050_run = prefix(309)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 311 and edge.output == receipt + oldFinish and edge.effect == expose + oldFinish)
    .then(ordinaryInput(veto, denied))
    .expect(safe and cursor == halted(318) and edge.disposition == refused and edge.output == noOutput and edge.effect == revokeRight + oldToken)
    .then(ordinaryInput(secondDisclosure, clean))
    .expect(safe and cursor == audit and edge.disposition == refused and edge.output == noOutput and edge.effect == keep)
    .then(ordinaryRestart)
    .expect(safe and cursor == audit and cursor.pc == 318 and edge.disposition == 8)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_output_launcher_recipient_vetoepochchanged_1051_run = prefix(309)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 311 and edge.output == receipt + oldFinish and edge.effect == expose + oldFinish)
    .then(ordinaryInput(veto, epochChanged))
    .expect(safe and cursor == halted(318) and edge.disposition == refused and edge.output == noOutput and edge.effect == revokeRight + oldToken)
    .then(ordinaryInput(secondDisclosure, clean))
    .expect(safe and cursor == audit and edge.disposition == refused and edge.output == noOutput and edge.effect == keep)
    .then(ordinaryRestart)
    .expect(safe and cursor == audit and cursor.pc == 318 and edge.disposition == 8)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_output_launcher_recipient_vetooverallexpired_1052_run = prefix(309)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 311 and edge.output == receipt + oldFinish and edge.effect == expose + oldFinish)
    .then(ordinaryInput(veto, overallExpired))
    .expect(safe and cursor == halted(318) and edge.disposition == refused and edge.output == noOutput and edge.effect == revokeRight + oldToken)
    .then(ordinaryInput(secondDisclosure, clean))
    .expect(safe and cursor == audit and edge.disposition == refused and edge.output == noOutput and edge.effect == keep)
    .then(ordinaryRestart)
    .expect(safe and cursor == audit and cursor.pc == 318 and edge.disposition == 8)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_output_launcher_recipient_restartoffercrashed_1053_run = prefix(309)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 311 and edge.output == receipt + oldFinish and edge.effect == expose + oldFinish)
    .then(ordinaryInput(restartOffer, crashed))
    .expect(safe and cursor == halted(318) and edge.disposition == refused and edge.output == noOutput and edge.effect == revokeRight + oldToken)
    .then(ordinaryInput(secondDisclosure, clean))
    .expect(safe and cursor == audit and edge.disposition == refused and edge.output == noOutput and edge.effect == keep)
    .then(ordinaryRestart)
    .expect(safe and cursor == audit and cursor.pc == 318 and edge.disposition == 8)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_output_launcher_recipient_partial_1054_run = prefix(309)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 311 and edge.output == receipt + oldFinish and edge.effect == expose + oldFinish)
    .then(ordinaryInput(due, partial))
    .expect(safe and cursor == halted(318) and edge.disposition == unknown and edge.output == observation + presented and edge.effect == loss + oldFinish)
    .then(ordinaryInput(secondDisclosure, clean))
    .expect(safe and cursor == audit and edge.disposition == refused and edge.output == noOutput and edge.effect == keep)
    .then(ordinaryRestart)
    .expect(safe and cursor == audit and cursor.pc == 318 and edge.disposition == 8)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_output_launcher_recipient_failedsample_1055_run = prefix(309)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 311 and edge.output == receipt + oldFinish and edge.effect == expose + oldFinish)
    .then(ordinaryInput(due, failedSample))
    .expect(safe and cursor == halted(318) and edge.disposition == failed and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(secondDisclosure, clean))
    .expect(safe and cursor == audit and edge.disposition == refused and edge.output == noOutput and edge.effect == keep)
    .then(ordinaryRestart)
    .expect(safe and cursor == audit and cursor.pc == 318 and edge.disposition == 8)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_output_launcher_recipient_unavailable_1056_run = prefix(309)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 311 and edge.output == receipt + oldFinish and edge.effect == expose + oldFinish)
    .then(ordinaryInput(due, unavailable))
    .expect(safe and cursor == halted(318) and edge.disposition == failed and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(secondDisclosure, clean))
    .expect(safe and cursor == audit and edge.disposition == refused and edge.output == noOutput and edge.effect == keep)
    .then(ordinaryRestart)
    .expect(safe and cursor == audit and cursor.pc == 318 and edge.disposition == 8)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_output_launcher_recipient_withheld_1057_run = prefix(309)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 311 and edge.output == receipt + oldFinish and edge.effect == expose + oldFinish)
    .then(ordinaryInput(due, withheld))
    .expect(safe and cursor == halted(318) and edge.disposition == failed and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(secondDisclosure, clean))
    .expect(safe and cursor == audit and edge.disposition == refused and edge.output == noOutput and edge.effect == keep)
    .then(ordinaryRestart)
    .expect(safe and cursor == audit and cursor.pc == 318 and edge.disposition == 8)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_output_launcher_recipient_denied_1058_run = prefix(309)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 311 and edge.output == receipt + oldFinish and edge.effect == expose + oldFinish)
    .then(ordinaryInput(due, denied))
    .expect(safe and cursor == halted(318) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(secondDisclosure, clean))
    .expect(safe and cursor == audit and edge.disposition == refused and edge.output == noOutput and edge.effect == keep)
    .then(ordinaryRestart)
    .expect(safe and cursor == audit and cursor.pc == 318 and edge.disposition == 8)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_wire_handoff_missingboth_ambiguousold_1059_run = prefix(202)
    .then(ordinaryInput(burnWithoutThreeAndFour, clean))
    .expect(safe and cursor.pc == 210 and edge.effect == buffer + presented)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 211 and cursor.carry / 5 == holdMissingH3H4 and edge.output == ownerReply + reference)
    .then(ordinaryInput(due, ambiguousOld))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_wire_handoff_missingboth_ambiguousnew_1060_run = prefix(202)
    .then(ordinaryInput(burnWithoutThreeAndFour, clean))
    .expect(safe and cursor.pc == 210 and edge.effect == buffer + presented)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 211 and cursor.carry / 5 == holdMissingH3H4 and edge.output == ownerReply + reference)
    .then(ordinaryInput(due, ambiguousNew))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_wire_handoff_missingboth_unavailable_1061_run = prefix(202)
    .then(ordinaryInput(burnWithoutThreeAndFour, clean))
    .expect(safe and cursor.pc == 210 and edge.effect == buffer + presented)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 211 and cursor.carry / 5 == holdMissingH3H4 and edge.output == ownerReply + reference)
    .then(ordinaryInput(due, unavailable))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_wire_handoff_missingboth_malformed_1062_run = prefix(202)
    .then(ordinaryInput(burnWithoutThreeAndFour, clean))
    .expect(safe and cursor.pc == 210 and edge.effect == buffer + presented)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 211 and cursor.carry / 5 == holdMissingH3H4 and edge.output == ownerReply + reference)
    .then(ordinaryInput(due, malformed))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_sequence_send_omission_exhausted_1063_run = prefix(28)
    .then(ordinaryInput(fillZero, clean))
    .expect(safe and audit.number == seqInterior and cursor.number == seqLast and edge.effect == reset)
    .then(4.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 33 and cursor.number == seqExhausted)
    .then(ordinaryInput(acceptanceWithoutDispatch, clean))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_abandon_p_proposal_failedsample_1064_run = prefix(3)
    .then(ordinaryInput(veto, cancelled))
    .expect(safe and cursor == halted(316) and edge.effect == revokeRight + oldToken)
    .then(ordinaryInput(finalOffer, failedSample))
    .expect(safe and cursor == audit and edge.disposition == refused and edge.output == noOutput and edge.effect == keep)
    .then(ordinaryInput(finalOffer, clean))
    .expect(safe and cursor.pc == 316 and cursor.lane == abandonCommit and edge.output == offeredRequest + presented and edge.effect == buffer + presented)

  run iap_abandon_p_commit_failedsample_1065_run = prefix(3)
    .then(ordinaryInput(veto, cancelled))
    .expect(safe and cursor == halted(316) and edge.effect == revokeRight + oldToken)
    .then(ordinaryInput(finalOffer, clean))
    .expect(safe and cursor.pc == 316 and cursor.lane == abandonCommit and edge.output == offeredRequest + presented and edge.effect == buffer + presented)
    .then(ordinaryInput(finalOffer, failedSample))
    .expect(safe and cursor == halted(313) and edge.disposition == failed and edge.output == noOutput and edge.effect == fenceOld)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_abandon_p_confirm_failedsample_1066_run = prefix(3)
    .then(ordinaryInput(veto, cancelled))
    .expect(safe and cursor == halted(316) and edge.effect == revokeRight + oldToken)
    .then(ordinaryInput(finalOffer, clean))
    .expect(safe and cursor.pc == 316 and cursor.lane == abandonCommit and edge.output == offeredRequest + presented and edge.effect == buffer + presented)
    .then(ordinaryInput(finalOffer, clean))
    .expect(safe and cursor.pc == 316 and cursor.lane == abandonConfirm and edge.output == noOutput and edge.effect == writeCell + oldPending)
    .then(ordinaryInput(finalOffer, failedSample))
    .expect(safe and cursor == halted(313) and edge.disposition == unknown and edge.output == noOutput and edge.effect == loss + oldCell)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_abandon_p_proposal_ambiguousold_1067_run = prefix(3)
    .then(ordinaryInput(veto, cancelled))
    .expect(safe and cursor == halted(316) and edge.effect == revokeRight + oldToken)
    .then(ordinaryInput(finalOffer, ambiguousOld))
    .expect(safe and cursor == audit and edge.disposition == refused and edge.output == noOutput and edge.effect == keep)
    .then(ordinaryInput(finalOffer, clean))
    .expect(safe and cursor.pc == 316 and cursor.lane == abandonCommit and edge.output == offeredRequest + presented and edge.effect == buffer + presented)

  run iap_abandon_p_commit_ambiguousold_1068_run = prefix(3)
    .then(ordinaryInput(veto, cancelled))
    .expect(safe and cursor == halted(316) and edge.effect == revokeRight + oldToken)
    .then(ordinaryInput(finalOffer, clean))
    .expect(safe and cursor.pc == 316 and cursor.lane == abandonCommit and edge.output == offeredRequest + presented and edge.effect == buffer + presented)
    .then(ordinaryInput(finalOffer, ambiguousOld))
    .expect(safe and cursor == halted(313) and edge.disposition == unknown and edge.output == noOutput and edge.effect == fenceOld)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_abandon_p_confirm_ambiguousold_1069_run = prefix(3)
    .then(ordinaryInput(veto, cancelled))
    .expect(safe and cursor == halted(316) and edge.effect == revokeRight + oldToken)
    .then(ordinaryInput(finalOffer, clean))
    .expect(safe and cursor.pc == 316 and cursor.lane == abandonCommit and edge.output == offeredRequest + presented and edge.effect == buffer + presented)
    .then(ordinaryInput(finalOffer, clean))
    .expect(safe and cursor.pc == 316 and cursor.lane == abandonConfirm and edge.output == noOutput and edge.effect == writeCell + oldPending)
    .then(ordinaryInput(finalOffer, ambiguousOld))
    .expect(safe and cursor == halted(313) and edge.disposition == unknown and edge.output == noOutput and edge.effect == loss + oldCell)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_abandon_p_proposal_ambiguousnew_1070_run = prefix(3)
    .then(ordinaryInput(veto, cancelled))
    .expect(safe and cursor == halted(316) and edge.effect == revokeRight + oldToken)
    .then(ordinaryInput(finalOffer, ambiguousNew))
    .expect(safe and cursor == audit and edge.disposition == refused and edge.output == noOutput and edge.effect == keep)
    .then(ordinaryInput(finalOffer, clean))
    .expect(safe and cursor.pc == 316 and cursor.lane == abandonCommit and edge.output == offeredRequest + presented and edge.effect == buffer + presented)

  run iap_abandon_p_commit_ambiguousnew_1071_run = prefix(3)
    .then(ordinaryInput(veto, cancelled))
    .expect(safe and cursor == halted(316) and edge.effect == revokeRight + oldToken)
    .then(ordinaryInput(finalOffer, clean))
    .expect(safe and cursor.pc == 316 and cursor.lane == abandonCommit and edge.output == offeredRequest + presented and edge.effect == buffer + presented)
    .then(ordinaryInput(finalOffer, ambiguousNew))
    .expect(safe and cursor == halted(313) and edge.disposition == unknown and edge.output == noOutput and edge.effect == fenceNew + oldPending)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_abandon_p_confirm_ambiguousnew_1072_run = prefix(3)
    .then(ordinaryInput(veto, cancelled))
    .expect(safe and cursor == halted(316) and edge.effect == revokeRight + oldToken)
    .then(ordinaryInput(finalOffer, clean))
    .expect(safe and cursor.pc == 316 and cursor.lane == abandonCommit and edge.output == offeredRequest + presented and edge.effect == buffer + presented)
    .then(ordinaryInput(finalOffer, clean))
    .expect(safe and cursor.pc == 316 and cursor.lane == abandonConfirm and edge.output == noOutput and edge.effect == writeCell + oldPending)
    .then(ordinaryInput(finalOffer, ambiguousNew))
    .expect(safe and cursor == halted(313) and edge.disposition == unknown and edge.output == noOutput and edge.effect == loss + oldCell)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_abandon_p_proposal_lostsample_1073_run = prefix(3)
    .then(ordinaryInput(veto, cancelled))
    .expect(safe and cursor == halted(316) and edge.effect == revokeRight + oldToken)
    .then(ordinaryInput(finalOffer, lostSample))
    .expect(safe and cursor == audit and edge.disposition == refused and edge.output == noOutput and edge.effect == keep)
    .then(ordinaryInput(finalOffer, clean))
    .expect(safe and cursor.pc == 316 and cursor.lane == abandonCommit and edge.output == offeredRequest + presented and edge.effect == buffer + presented)

  run iap_abandon_p_commit_lostsample_1074_run = prefix(3)
    .then(ordinaryInput(veto, cancelled))
    .expect(safe and cursor == halted(316) and edge.effect == revokeRight + oldToken)
    .then(ordinaryInput(finalOffer, clean))
    .expect(safe and cursor.pc == 316 and cursor.lane == abandonCommit and edge.output == offeredRequest + presented and edge.effect == buffer + presented)
    .then(ordinaryInput(finalOffer, lostSample))
    .expect(safe and cursor == halted(313) and edge.disposition == unknown and edge.output == noOutput and edge.effect == loss)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_abandon_p_confirm_lostsample_1075_run = prefix(3)
    .then(ordinaryInput(veto, cancelled))
    .expect(safe and cursor == halted(316) and edge.effect == revokeRight + oldToken)
    .then(ordinaryInput(finalOffer, clean))
    .expect(safe and cursor.pc == 316 and cursor.lane == abandonCommit and edge.output == offeredRequest + presented and edge.effect == buffer + presented)
    .then(ordinaryInput(finalOffer, clean))
    .expect(safe and cursor.pc == 316 and cursor.lane == abandonConfirm and edge.output == noOutput and edge.effect == writeCell + oldPending)
    .then(ordinaryInput(finalOffer, lostSample))
    .expect(safe and cursor == halted(313) and edge.disposition == unknown and edge.output == noOutput and edge.effect == loss + oldCell)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_abandon_v_proposal_failedsample_1076_run = prefix(133)
    .then(ordinaryInput(veto, cancelled))
    .expect(safe and cursor == halted(316) and edge.effect == revokeRight + oldToken)
    .then(ordinaryInput(finalOffer, failedSample))
    .expect(safe and cursor == audit and edge.disposition == refused and edge.output == noOutput and edge.effect == keep)
    .then(ordinaryInput(finalOffer, clean))
    .expect(safe and cursor.pc == 316 and cursor.lane == abandonCommit and edge.output == offeredRequest + presented and edge.effect == buffer + presented)

  run iap_abandon_v_commit_failedsample_1077_run = prefix(133)
    .then(ordinaryInput(veto, cancelled))
    .expect(safe and cursor == halted(316) and edge.effect == revokeRight + oldToken)
    .then(ordinaryInput(finalOffer, clean))
    .expect(safe and cursor.pc == 316 and cursor.lane == abandonCommit and edge.output == offeredRequest + presented and edge.effect == buffer + presented)
    .then(ordinaryInput(finalOffer, failedSample))
    .expect(safe and cursor == halted(313) and edge.disposition == failed and edge.output == noOutput and edge.effect == fenceOld)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_abandon_v_confirm_failedsample_1078_run = prefix(133)
    .then(ordinaryInput(veto, cancelled))
    .expect(safe and cursor == halted(316) and edge.effect == revokeRight + oldToken)
    .then(ordinaryInput(finalOffer, clean))
    .expect(safe and cursor.pc == 316 and cursor.lane == abandonCommit and edge.output == offeredRequest + presented and edge.effect == buffer + presented)
    .then(ordinaryInput(finalOffer, clean))
    .expect(safe and cursor.pc == 316 and cursor.lane == abandonConfirm and edge.output == noOutput and edge.effect == writeCell + oldPending)
    .then(ordinaryInput(finalOffer, failedSample))
    .expect(safe and cursor == halted(313) and edge.disposition == unknown and edge.output == noOutput and edge.effect == loss + oldCell)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_abandon_v_proposal_ambiguousold_1079_run = prefix(133)
    .then(ordinaryInput(veto, cancelled))
    .expect(safe and cursor == halted(316) and edge.effect == revokeRight + oldToken)
    .then(ordinaryInput(finalOffer, ambiguousOld))
    .expect(safe and cursor == audit and edge.disposition == refused and edge.output == noOutput and edge.effect == keep)
    .then(ordinaryInput(finalOffer, clean))
    .expect(safe and cursor.pc == 316 and cursor.lane == abandonCommit and edge.output == offeredRequest + presented and edge.effect == buffer + presented)

  run iap_abandon_v_commit_ambiguousold_1080_run = prefix(133)
    .then(ordinaryInput(veto, cancelled))
    .expect(safe and cursor == halted(316) and edge.effect == revokeRight + oldToken)
    .then(ordinaryInput(finalOffer, clean))
    .expect(safe and cursor.pc == 316 and cursor.lane == abandonCommit and edge.output == offeredRequest + presented and edge.effect == buffer + presented)
    .then(ordinaryInput(finalOffer, ambiguousOld))
    .expect(safe and cursor == halted(313) and edge.disposition == unknown and edge.output == noOutput and edge.effect == fenceOld)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_abandon_v_confirm_ambiguousold_1081_run = prefix(133)
    .then(ordinaryInput(veto, cancelled))
    .expect(safe and cursor == halted(316) and edge.effect == revokeRight + oldToken)
    .then(ordinaryInput(finalOffer, clean))
    .expect(safe and cursor.pc == 316 and cursor.lane == abandonCommit and edge.output == offeredRequest + presented and edge.effect == buffer + presented)
    .then(ordinaryInput(finalOffer, clean))
    .expect(safe and cursor.pc == 316 and cursor.lane == abandonConfirm and edge.output == noOutput and edge.effect == writeCell + oldPending)
    .then(ordinaryInput(finalOffer, ambiguousOld))
    .expect(safe and cursor == halted(313) and edge.disposition == unknown and edge.output == noOutput and edge.effect == loss + oldCell)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_abandon_v_proposal_ambiguousnew_1082_run = prefix(133)
    .then(ordinaryInput(veto, cancelled))
    .expect(safe and cursor == halted(316) and edge.effect == revokeRight + oldToken)
    .then(ordinaryInput(finalOffer, ambiguousNew))
    .expect(safe and cursor == audit and edge.disposition == refused and edge.output == noOutput and edge.effect == keep)
    .then(ordinaryInput(finalOffer, clean))
    .expect(safe and cursor.pc == 316 and cursor.lane == abandonCommit and edge.output == offeredRequest + presented and edge.effect == buffer + presented)

  run iap_abandon_v_commit_ambiguousnew_1083_run = prefix(133)
    .then(ordinaryInput(veto, cancelled))
    .expect(safe and cursor == halted(316) and edge.effect == revokeRight + oldToken)
    .then(ordinaryInput(finalOffer, clean))
    .expect(safe and cursor.pc == 316 and cursor.lane == abandonCommit and edge.output == offeredRequest + presented and edge.effect == buffer + presented)
    .then(ordinaryInput(finalOffer, ambiguousNew))
    .expect(safe and cursor == halted(313) and edge.disposition == unknown and edge.output == noOutput and edge.effect == fenceNew + oldPending)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_abandon_v_confirm_ambiguousnew_1084_run = prefix(133)
    .then(ordinaryInput(veto, cancelled))
    .expect(safe and cursor == halted(316) and edge.effect == revokeRight + oldToken)
    .then(ordinaryInput(finalOffer, clean))
    .expect(safe and cursor.pc == 316 and cursor.lane == abandonCommit and edge.output == offeredRequest + presented and edge.effect == buffer + presented)
    .then(ordinaryInput(finalOffer, clean))
    .expect(safe and cursor.pc == 316 and cursor.lane == abandonConfirm and edge.output == noOutput and edge.effect == writeCell + oldPending)
    .then(ordinaryInput(finalOffer, ambiguousNew))
    .expect(safe and cursor == halted(313) and edge.disposition == unknown and edge.output == noOutput and edge.effect == loss + oldCell)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_abandon_v_proposal_lostsample_1085_run = prefix(133)
    .then(ordinaryInput(veto, cancelled))
    .expect(safe and cursor == halted(316) and edge.effect == revokeRight + oldToken)
    .then(ordinaryInput(finalOffer, lostSample))
    .expect(safe and cursor == audit and edge.disposition == refused and edge.output == noOutput and edge.effect == keep)
    .then(ordinaryInput(finalOffer, clean))
    .expect(safe and cursor.pc == 316 and cursor.lane == abandonCommit and edge.output == offeredRequest + presented and edge.effect == buffer + presented)

  run iap_abandon_v_commit_lostsample_1086_run = prefix(133)
    .then(ordinaryInput(veto, cancelled))
    .expect(safe and cursor == halted(316) and edge.effect == revokeRight + oldToken)
    .then(ordinaryInput(finalOffer, clean))
    .expect(safe and cursor.pc == 316 and cursor.lane == abandonCommit and edge.output == offeredRequest + presented and edge.effect == buffer + presented)
    .then(ordinaryInput(finalOffer, lostSample))
    .expect(safe and cursor == halted(313) and edge.disposition == unknown and edge.output == noOutput and edge.effect == loss)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_abandon_v_confirm_lostsample_1087_run = prefix(133)
    .then(ordinaryInput(veto, cancelled))
    .expect(safe and cursor == halted(316) and edge.effect == revokeRight + oldToken)
    .then(ordinaryInput(finalOffer, clean))
    .expect(safe and cursor.pc == 316 and cursor.lane == abandonCommit and edge.output == offeredRequest + presented and edge.effect == buffer + presented)
    .then(ordinaryInput(finalOffer, clean))
    .expect(safe and cursor.pc == 316 and cursor.lane == abandonConfirm and edge.output == noOutput and edge.effect == writeCell + oldPending)
    .then(ordinaryInput(finalOffer, lostSample))
    .expect(safe and cursor == halted(313) and edge.disposition == unknown and edge.output == noOutput and edge.effect == loss + oldCell)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_abandon_h_proposal_failedsample_1088_run = prefix(193)
    .then(ordinaryInput(veto, cancelled))
    .expect(safe and cursor == halted(316) and edge.effect == revokeRight + oldToken)
    .then(ordinaryInput(finalOffer, failedSample))
    .expect(safe and cursor == audit and edge.disposition == refused and edge.output == noOutput and edge.effect == keep)
    .then(ordinaryInput(finalOffer, clean))
    .expect(safe and cursor.pc == 316 and cursor.lane == abandonCommit and edge.output == offeredRequest + presented and edge.effect == buffer + presented)

  run iap_abandon_h_commit_failedsample_1089_run = prefix(193)
    .then(ordinaryInput(veto, cancelled))
    .expect(safe and cursor == halted(316) and edge.effect == revokeRight + oldToken)
    .then(ordinaryInput(finalOffer, clean))
    .expect(safe and cursor.pc == 316 and cursor.lane == abandonCommit and edge.output == offeredRequest + presented and edge.effect == buffer + presented)
    .then(ordinaryInput(finalOffer, failedSample))
    .expect(safe and cursor == halted(313) and edge.disposition == failed and edge.output == noOutput and edge.effect == fenceOld)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_abandon_h_confirm_failedsample_1090_run = prefix(193)
    .then(ordinaryInput(veto, cancelled))
    .expect(safe and cursor == halted(316) and edge.effect == revokeRight + oldToken)
    .then(ordinaryInput(finalOffer, clean))
    .expect(safe and cursor.pc == 316 and cursor.lane == abandonCommit and edge.output == offeredRequest + presented and edge.effect == buffer + presented)
    .then(ordinaryInput(finalOffer, clean))
    .expect(safe and cursor.pc == 316 and cursor.lane == abandonConfirm and edge.output == noOutput and edge.effect == writeCell + oldPending)
    .then(ordinaryInput(finalOffer, failedSample))
    .expect(safe and cursor == halted(313) and edge.disposition == unknown and edge.output == noOutput and edge.effect == loss + oldCell)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_abandon_h_proposal_ambiguousold_1091_run = prefix(193)
    .then(ordinaryInput(veto, cancelled))
    .expect(safe and cursor == halted(316) and edge.effect == revokeRight + oldToken)
    .then(ordinaryInput(finalOffer, ambiguousOld))
    .expect(safe and cursor == audit and edge.disposition == refused and edge.output == noOutput and edge.effect == keep)
    .then(ordinaryInput(finalOffer, clean))
    .expect(safe and cursor.pc == 316 and cursor.lane == abandonCommit and edge.output == offeredRequest + presented and edge.effect == buffer + presented)

  run iap_abandon_h_commit_ambiguousold_1092_run = prefix(193)
    .then(ordinaryInput(veto, cancelled))
    .expect(safe and cursor == halted(316) and edge.effect == revokeRight + oldToken)
    .then(ordinaryInput(finalOffer, clean))
    .expect(safe and cursor.pc == 316 and cursor.lane == abandonCommit and edge.output == offeredRequest + presented and edge.effect == buffer + presented)
    .then(ordinaryInput(finalOffer, ambiguousOld))
    .expect(safe and cursor == halted(313) and edge.disposition == unknown and edge.output == noOutput and edge.effect == fenceOld)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_abandon_h_confirm_ambiguousold_1093_run = prefix(193)
    .then(ordinaryInput(veto, cancelled))
    .expect(safe and cursor == halted(316) and edge.effect == revokeRight + oldToken)
    .then(ordinaryInput(finalOffer, clean))
    .expect(safe and cursor.pc == 316 and cursor.lane == abandonCommit and edge.output == offeredRequest + presented and edge.effect == buffer + presented)
    .then(ordinaryInput(finalOffer, clean))
    .expect(safe and cursor.pc == 316 and cursor.lane == abandonConfirm and edge.output == noOutput and edge.effect == writeCell + oldPending)
    .then(ordinaryInput(finalOffer, ambiguousOld))
    .expect(safe and cursor == halted(313) and edge.disposition == unknown and edge.output == noOutput and edge.effect == loss + oldCell)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_abandon_h_proposal_ambiguousnew_1094_run = prefix(193)
    .then(ordinaryInput(veto, cancelled))
    .expect(safe and cursor == halted(316) and edge.effect == revokeRight + oldToken)
    .then(ordinaryInput(finalOffer, ambiguousNew))
    .expect(safe and cursor == audit and edge.disposition == refused and edge.output == noOutput and edge.effect == keep)
    .then(ordinaryInput(finalOffer, clean))
    .expect(safe and cursor.pc == 316 and cursor.lane == abandonCommit and edge.output == offeredRequest + presented and edge.effect == buffer + presented)

  run iap_abandon_h_commit_ambiguousnew_1095_run = prefix(193)
    .then(ordinaryInput(veto, cancelled))
    .expect(safe and cursor == halted(316) and edge.effect == revokeRight + oldToken)
    .then(ordinaryInput(finalOffer, clean))
    .expect(safe and cursor.pc == 316 and cursor.lane == abandonCommit and edge.output == offeredRequest + presented and edge.effect == buffer + presented)
    .then(ordinaryInput(finalOffer, ambiguousNew))
    .expect(safe and cursor == halted(313) and edge.disposition == unknown and edge.output == noOutput and edge.effect == fenceNew + oldPending)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_abandon_h_confirm_ambiguousnew_1096_run = prefix(193)
    .then(ordinaryInput(veto, cancelled))
    .expect(safe and cursor == halted(316) and edge.effect == revokeRight + oldToken)
    .then(ordinaryInput(finalOffer, clean))
    .expect(safe and cursor.pc == 316 and cursor.lane == abandonCommit and edge.output == offeredRequest + presented and edge.effect == buffer + presented)
    .then(ordinaryInput(finalOffer, clean))
    .expect(safe and cursor.pc == 316 and cursor.lane == abandonConfirm and edge.output == noOutput and edge.effect == writeCell + oldPending)
    .then(ordinaryInput(finalOffer, ambiguousNew))
    .expect(safe and cursor == halted(313) and edge.disposition == unknown and edge.output == noOutput and edge.effect == loss + oldCell)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_abandon_h_proposal_lostsample_1097_run = prefix(193)
    .then(ordinaryInput(veto, cancelled))
    .expect(safe and cursor == halted(316) and edge.effect == revokeRight + oldToken)
    .then(ordinaryInput(finalOffer, lostSample))
    .expect(safe and cursor == audit and edge.disposition == refused and edge.output == noOutput and edge.effect == keep)
    .then(ordinaryInput(finalOffer, clean))
    .expect(safe and cursor.pc == 316 and cursor.lane == abandonCommit and edge.output == offeredRequest + presented and edge.effect == buffer + presented)

  run iap_abandon_h_commit_lostsample_1098_run = prefix(193)
    .then(ordinaryInput(veto, cancelled))
    .expect(safe and cursor == halted(316) and edge.effect == revokeRight + oldToken)
    .then(ordinaryInput(finalOffer, clean))
    .expect(safe and cursor.pc == 316 and cursor.lane == abandonCommit and edge.output == offeredRequest + presented and edge.effect == buffer + presented)
    .then(ordinaryInput(finalOffer, lostSample))
    .expect(safe and cursor == halted(313) and edge.disposition == unknown and edge.output == noOutput and edge.effect == loss)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_abandon_h_confirm_lostsample_1099_run = prefix(193)
    .then(ordinaryInput(veto, cancelled))
    .expect(safe and cursor == halted(316) and edge.effect == revokeRight + oldToken)
    .then(ordinaryInput(finalOffer, clean))
    .expect(safe and cursor.pc == 316 and cursor.lane == abandonCommit and edge.output == offeredRequest + presented and edge.effect == buffer + presented)
    .then(ordinaryInput(finalOffer, clean))
    .expect(safe and cursor.pc == 316 and cursor.lane == abandonConfirm and edge.output == noOutput and edge.effect == writeCell + oldPending)
    .then(ordinaryInput(finalOffer, lostSample))
    .expect(safe and cursor == halted(313) and edge.disposition == unknown and edge.output == noOutput and edge.effect == loss + oldCell)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_sequence_fill_pc33_nondemand_1100_run = prefix(32)
    .then(ordinaryInput(inspectOffer, clean))
    .expect(safe and cursor.pc == 33 and cursor == audit and Set(fillZero, fillOne, fillTwo).forall(fillProbe => not(applicable(cursor).contains(key(fillProbe, clean)))))
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 34 and edge.disposition == pending and edge.effect == buffer + presented)

  run iap_sequence_fill_pc44_nondemand_1101_run = prefix(43)
    .then(ordinaryInput(inspectOffer, clean))
    .expect(safe and cursor.pc == 44 and cursor == audit and Set(fillZero, fillOne, fillTwo).forall(fillProbe => not(applicable(cursor).contains(key(fillProbe, clean)))))
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 45 and edge.disposition == pending and edge.effect == buffer + presented)

  run iap_sequence_fill_pc71_nondemand_1102_run = prefix(70)
    .then(ordinaryInput(inspectOffer, clean))
    .expect(safe and cursor.pc == 71 and cursor == audit and Set(fillZero, fillOne, fillTwo).forall(fillProbe => not(applicable(cursor).contains(key(fillProbe, clean)))))
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 72 and edge.disposition == pending and edge.effect == buffer + presented)

  run iap_sequence_fill_pc82_nondemand_1103_run = prefix(81)
    .then(ordinaryInput(inspectOffer, clean))
    .expect(safe and cursor.pc == 82 and cursor == audit and Set(fillZero, fillOne, fillTwo).forall(fillProbe => not(applicable(cursor).contains(key(fillProbe, clean)))))
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 83 and edge.disposition == pending and edge.effect == buffer + presented)

  run iap_sequence_launcher_pc275_off_1104_run = prefix(274)
    .then(ordinaryInput(inspectOffer, clean))
    .expect(safe and cursor.pc == 275 and cursor.number == seqOff and cursor == audit and not(applicable(cursor).contains(key(due, gap))) and not(applicable(cursor).contains(key(due, mixed))) and not(applicable(cursor).contains(siteKey(staleNumberReply))))
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 276 and cursor.number == seqOff)

  run iap_sequence_launcher_pc276_off_1105_run = prefix(275)
    .then(ordinaryInput(inspectOffer, clean))
    .expect(safe and cursor.pc == 276 and cursor.number == seqOff and cursor == audit and not(applicable(cursor).contains(key(due, gap))) and not(applicable(cursor).contains(key(due, mixed))) and not(applicable(cursor).contains(siteKey(staleNumberReply))))
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 277 and cursor.number == seqOff)

  run iap_sequence_launcher_pc277_off_1106_run = prefix(276)
    .then(ordinaryInput(inspectOffer, clean))
    .expect(safe and cursor.pc == 277 and cursor.number == seqOff and cursor == audit and not(applicable(cursor).contains(key(due, gap))) and not(applicable(cursor).contains(key(due, mixed))) and not(applicable(cursor).contains(siteKey(staleNumberReply))))
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 278 and cursor.number == seqOff)

  run iap_sequence_launcher_pc280_off_1107_run = prefix(279)
    .then(ordinaryInput(inspectOffer, clean))
    .expect(safe and cursor.pc == 280 and cursor.number == seqOff and cursor == audit and not(applicable(cursor).contains(key(due, gap))) and not(applicable(cursor).contains(key(due, mixed))) and not(applicable(cursor).contains(siteKey(staleNumberReply))))
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 281 and cursor.number == seqOff)

  run iap_sequence_launcher_pc281_off_1108_run = prefix(280)
    .then(ordinaryInput(inspectOffer, clean))
    .expect(safe and cursor.pc == 281 and cursor.number == seqOff and cursor == audit and not(applicable(cursor).contains(key(due, gap))) and not(applicable(cursor).contains(key(due, mixed))) and not(applicable(cursor).contains(siteKey(staleNumberReply))))
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 282 and cursor.number == seqOff)

  run iap_sequence_launcher_pc282_off_1109_run = prefix(281)
    .then(ordinaryInput(inspectOffer, clean))
    .expect(safe and cursor.pc == 282 and cursor.number == seqOff and cursor == audit and not(applicable(cursor).contains(key(due, gap))) and not(applicable(cursor).contains(key(due, mixed))) and not(applicable(cursor).contains(siteKey(staleNumberReply))))
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 283 and cursor.number == seqOff)

  run iap_sequence_launcher_pc284_off_1110_run = prefix(283)
    .then(ordinaryInput(inspectOffer, clean))
    .expect(safe and cursor.pc == 284 and cursor.number == seqOff and cursor == audit and not(applicable(cursor).contains(key(due, gap))) and not(applicable(cursor).contains(key(due, mixed))) and not(applicable(cursor).contains(siteKey(staleNumberReply))))
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 285 and cursor.number == seqOff)

  run iap_sequence_launcher_pc285_off_1111_run = prefix(284)
    .then(ordinaryInput(inspectOffer, clean))
    .expect(safe and cursor.pc == 285 and cursor.number == seqOff and cursor == audit and not(applicable(cursor).contains(key(due, gap))) and not(applicable(cursor).contains(key(due, mixed))) and not(applicable(cursor).contains(siteKey(staleNumberReply))))
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 286 and cursor.number == seqOff)

  run iap_sequence_launcher_pc286_off_1112_run = prefix(285)
    .then(ordinaryInput(inspectOffer, clean))
    .expect(safe and cursor.pc == 286 and cursor.number == seqOff and cursor == audit and not(applicable(cursor).contains(key(due, gap))) and not(applicable(cursor).contains(key(due, mixed))) and not(applicable(cursor).contains(siteKey(staleNumberReply))))
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 287 and cursor.number == seqOff)

  run iap_sequence_launcher_pc289_off_1113_run = prefix(288)
    .then(ordinaryInput(inspectOffer, clean))
    .expect(safe and cursor.pc == 289 and cursor.number == seqOff and cursor == audit and not(applicable(cursor).contains(key(due, gap))) and not(applicable(cursor).contains(key(due, mixed))) and not(applicable(cursor).contains(siteKey(staleNumberReply))))
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 290 and cursor.number == seqOff)

  run iap_sequence_launcher_pc290_off_1114_run = prefix(289)
    .then(ordinaryInput(inspectOffer, clean))
    .expect(safe and cursor.pc == 290 and cursor.number == seqOff and cursor == audit and not(applicable(cursor).contains(key(due, gap))) and not(applicable(cursor).contains(key(due, mixed))) and not(applicable(cursor).contains(siteKey(staleNumberReply))))
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 291 and cursor.number == seqOff)

  run iap_sequence_launcher_pc291_off_1115_run = prefix(290)
    .then(ordinaryInput(inspectOffer, clean))
    .expect(safe and cursor.pc == 291 and cursor.number == seqOff and cursor == audit and not(applicable(cursor).contains(key(due, gap))) and not(applicable(cursor).contains(key(due, mixed))) and not(applicable(cursor).contains(siteKey(staleNumberReply))))
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 292 and cursor.number == seqOff)

  run iap_sequence_launcher_pc293_off_1116_run = prefix(292)
    .then(ordinaryInput(inspectOffer, clean))
    .expect(safe and cursor.pc == 293 and cursor.number == seqOff and cursor == audit and not(applicable(cursor).contains(key(due, gap))) and not(applicable(cursor).contains(key(due, mixed))) and not(applicable(cursor).contains(siteKey(staleNumberReply))))
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 294 and cursor.number == seqOff)

  run iap_sequence_launcher_pc294_off_1117_run = prefix(293)
    .then(ordinaryInput(inspectOffer, clean))
    .expect(safe and cursor.pc == 294 and cursor.number == seqOff and cursor == audit and not(applicable(cursor).contains(key(due, gap))) and not(applicable(cursor).contains(key(due, mixed))) and not(applicable(cursor).contains(siteKey(staleNumberReply))))
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 295 and cursor.number == seqOff)

  run iap_sequence_launcher_pc295_off_1118_run = prefix(294)
    .then(ordinaryInput(inspectOffer, clean))
    .expect(safe and cursor.pc == 295 and cursor.number == seqOff and cursor == audit and not(applicable(cursor).contains(key(due, gap))) and not(applicable(cursor).contains(key(due, mixed))) and not(applicable(cursor).contains(siteKey(staleNumberReply))))
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 296 and cursor.number == seqOff)

  run iap_sequence_launcher_pc301_off_1119_run = prefix(300)
    .then(ordinaryInput(inspectOffer, clean))
    .expect(safe and cursor.pc == 301 and cursor.number == seqOff and cursor == audit and not(applicable(cursor).contains(key(due, gap))) and not(applicable(cursor).contains(key(due, mixed))) and not(applicable(cursor).contains(siteKey(staleNumberReply))))
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 302 and cursor.number == seqOff)

  run iap_sequence_launcher_pc302_off_1120_run = prefix(301)
    .then(ordinaryInput(inspectOffer, clean))
    .expect(safe and cursor.pc == 302 and cursor.number == seqOff and cursor == audit and not(applicable(cursor).contains(key(due, gap))) and not(applicable(cursor).contains(key(due, mixed))) and not(applicable(cursor).contains(siteKey(staleNumberReply))))
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 303 and cursor.number == seqOff)

  run iap_sequence_launcher_pc303_off_1121_run = prefix(302)
    .then(ordinaryInput(inspectOffer, clean))
    .expect(safe and cursor.pc == 303 and cursor.number == seqOff and cursor == audit and not(applicable(cursor).contains(key(due, gap))) and not(applicable(cursor).contains(key(due, mixed))) and not(applicable(cursor).contains(siteKey(staleNumberReply))))
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 304 and cursor.number == seqOff)

  run iap_wire_service_gap_unavailable_1122_run = prefix(9)
    .then(ordinaryInput(due, gap))
    .expect(safe and cursor.pc == 11 and edge.effect == buffer + presented)
    .then(ordinaryInput(due, unavailable))
    .expect(safe and cursor == halted(313) and edge.disposition == failed and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_wire_service_gap_crashed_1123_run = prefix(9)
    .then(ordinaryInput(due, gap))
    .expect(safe and cursor.pc == 11 and edge.effect == buffer + presented)
    .then(ordinaryInput(due, crashed))
    .expect(safe and cursor == halted(313) and edge.disposition == unknown and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_wire_service_gap_disconnected_1124_run = prefix(9)
    .then(ordinaryInput(due, gap))
    .expect(safe and cursor.pc == 11 and edge.effect == buffer + presented)
    .then(ordinaryInput(due, disconnected))
    .expect(safe and cursor == halted(313) and edge.disposition == unknown and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_wire_service_gap_lostsample_1125_run = prefix(9)
    .then(ordinaryInput(due, gap))
    .expect(safe and cursor.pc == 11 and edge.effect == buffer + presented)
    .then(ordinaryInput(due, lostSample))
    .expect(safe and cursor == halted(313) and edge.disposition == unknown and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_wire_service_bytes_unavailable_1126_run = prefix(9)
    .then(ordinaryInput(due, malformed))
    .expect(safe and cursor.pc == 11 and edge.effect == buffer + presented)
    .then(ordinaryInput(due, unavailable))
    .expect(safe and cursor == halted(313) and edge.disposition == failed and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_wire_service_bytes_crashed_1127_run = prefix(9)
    .then(ordinaryInput(due, malformed))
    .expect(safe and cursor.pc == 11 and edge.effect == buffer + presented)
    .then(ordinaryInput(due, crashed))
    .expect(safe and cursor == halted(313) and edge.disposition == unknown and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_wire_service_bytes_disconnected_1128_run = prefix(9)
    .then(ordinaryInput(due, malformed))
    .expect(safe and cursor.pc == 11 and edge.effect == buffer + presented)
    .then(ordinaryInput(due, disconnected))
    .expect(safe and cursor == halted(313) and edge.disposition == unknown and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_wire_service_bytes_lostsample_1129_run = prefix(9)
    .then(ordinaryInput(due, malformed))
    .expect(safe and cursor.pc == 11 and edge.effect == buffer + presented)
    .then(ordinaryInput(due, lostSample))
    .expect(safe and cursor == halted(313) and edge.disposition == unknown and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_wire_service_both_unavailable_1130_run = prefix(9)
    .then(ordinaryInput(due, mixed))
    .expect(safe and cursor.pc == 11 and edge.effect == buffer + presented)
    .then(ordinaryInput(due, unavailable))
    .expect(safe and cursor == halted(313) and edge.disposition == failed and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_wire_service_both_crashed_1131_run = prefix(9)
    .then(ordinaryInput(due, mixed))
    .expect(safe and cursor.pc == 11 and edge.effect == buffer + presented)
    .then(ordinaryInput(due, crashed))
    .expect(safe and cursor == halted(313) and edge.disposition == unknown and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_wire_service_both_disconnected_1132_run = prefix(9)
    .then(ordinaryInput(due, mixed))
    .expect(safe and cursor.pc == 11 and edge.effect == buffer + presented)
    .then(ordinaryInput(due, disconnected))
    .expect(safe and cursor == halted(313) and edge.disposition == unknown and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_wire_service_both_lostsample_1133_run = prefix(9)
    .then(ordinaryInput(due, mixed))
    .expect(safe and cursor.pc == 11 and edge.effect == buffer + presented)
    .then(ordinaryInput(due, lostSample))
    .expect(safe and cursor == halted(313) and edge.disposition == unknown and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_wire_service_missingverified_unavailable_1134_run = prefix(202)
    .then(ordinaryInput(authorizeWithoutVerified, clean))
    .expect(safe and cursor.pc == 207 and edge.effect == buffer + presented)
    .then(ordinaryInput(due, unavailable))
    .expect(safe and cursor == halted(313) and edge.disposition == failed and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_wire_service_missingverified_crashed_1135_run = prefix(202)
    .then(ordinaryInput(authorizeWithoutVerified, clean))
    .expect(safe and cursor.pc == 207 and edge.effect == buffer + presented)
    .then(ordinaryInput(due, crashed))
    .expect(safe and cursor == halted(313) and edge.disposition == unknown and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_wire_service_missingverified_disconnected_1136_run = prefix(202)
    .then(ordinaryInput(authorizeWithoutVerified, clean))
    .expect(safe and cursor.pc == 207 and edge.effect == buffer + presented)
    .then(ordinaryInput(due, disconnected))
    .expect(safe and cursor == halted(313) and edge.disposition == unknown and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_wire_service_missingverified_lostsample_1137_run = prefix(202)
    .then(ordinaryInput(authorizeWithoutVerified, clean))
    .expect(safe and cursor.pc == 207 and edge.effect == buffer + presented)
    .then(ordinaryInput(due, lostSample))
    .expect(safe and cursor == halted(313) and edge.disposition == unknown and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_wire_send_sequenceone_oldchannel_1138_run = prefix(139)
    .then(ordinaryInput(staleSend, clean))
    .expect(safe and audit.number == seqOne and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_wire_reply_newcurrent_oldreply_1139_run = prefix(21)
    .then(ordinaryInput(staleDeliver, clean))
    .expect(safe and audit.number == seqThree and cursor == halted(313) and edge.disposition == refused and edge.output == deliveredNegative + presented and edge.effect == fenceOld + oldPending)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_stream_p_pc121_linkeofmissing_1140_run = prefix(120)
    .then(ordinaryInput(due, linkEofMissing))
    .expect(safe and audit.pc == 121 and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_stream_p_pc123_outputtrailing_1141_run = prefix(122)
    .then(ordinaryInput(due, outputTrailing))
    .expect(safe and audit.pc == 123 and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_stream_p_pc123_stdoutmissing_1142_run = prefix(122)
    .then(ordinaryInput(due, stdoutMissing))
    .expect(safe and audit.pc == 123 and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_stream_p_pc123_stderrpresent_1143_run = prefix(122)
    .then(ordinaryInput(due, stderrPresent))
    .expect(safe and audit.pc == 123 and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_stream_p_pc124_peerwaitmismatch_1144_run = prefix(123)
    .then(ordinaryInput(due, peerWaitMismatch))
    .expect(safe and audit.pc == 124 and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_stream_p_pc127_cleanupunknown_1145_run = prefix(126)
    .then(ordinaryInput(due, cleanupUnknown))
    .expect(safe and audit.pc == 127 and cursor == halted(313) and edge.disposition == unknown and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_stream_v_pc178_linkeofmissing_1146_run = prefix(177)
    .then(ordinaryInput(due, linkEofMissing))
    .expect(safe and audit.pc == 178 and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_stream_v_pc180_outputtrailing_1147_run = prefix(179)
    .then(ordinaryInput(due, outputTrailing))
    .expect(safe and audit.pc == 180 and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_stream_v_pc180_stdoutmissing_1148_run = prefix(179)
    .then(ordinaryInput(due, stdoutMissing))
    .expect(safe and audit.pc == 180 and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_stream_v_pc180_stderrpresent_1149_run = prefix(179)
    .then(ordinaryInput(due, stderrPresent))
    .expect(safe and audit.pc == 180 and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_stream_v_pc181_peerwaitmismatch_1150_run = prefix(180)
    .then(ordinaryInput(due, peerWaitMismatch))
    .expect(safe and audit.pc == 181 and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_stream_v_pc184_cleanupunknown_1151_run = prefix(183)
    .then(ordinaryInput(due, cleanupUnknown))
    .expect(safe and audit.pc == 184 and cursor == halted(313) and edge.disposition == unknown and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_stream_h_pc264_linkeofmissing_1152_run = prefix(263)
    .then(ordinaryInput(due, linkEofMissing))
    .expect(safe and audit.pc == 264 and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_stream_h_pc266_outputtrailing_1153_run = prefix(265)
    .then(ordinaryInput(due, outputTrailing))
    .expect(safe and audit.pc == 266 and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_stream_h_pc266_stdoutmissing_1154_run = prefix(265)
    .then(ordinaryInput(due, stdoutMissing))
    .expect(safe and audit.pc == 266 and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_stream_h_pc266_stderrpresent_1155_run = prefix(265)
    .then(ordinaryInput(due, stderrPresent))
    .expect(safe and audit.pc == 266 and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_stream_h_pc267_peerwaitmismatch_1156_run = prefix(266)
    .then(ordinaryInput(due, peerWaitMismatch))
    .expect(safe and audit.pc == 267 and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_stream_h_pc270_cleanupunknown_1157_run = prefix(269)
    .then(ordinaryInput(due, cleanupUnknown))
    .expect(safe and audit.pc == 270 and cursor == halted(313) and edge.disposition == unknown and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_wire_input_pc10_wronggeneration_1158_run = prefix(9)
    .then(ordinaryInput(wrongGeneration, clean))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_wire_input_pc10_wrongport_1159_run = prefix(9)
    .then(ordinaryInput(wrongPort, clean))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_wire_input_pc9_openagain_1160_run = prefix(8)
    .then(ordinaryInput(openAgain, clean))
    .expect(safe and cursor == audit and edge.disposition == refused and edge.effect == keep)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 10 and cursor.number == seqOne and edge.output == admission + presented)

  run iap_wire_reply_newcurrent_stalechannel_1161_run = prefix(21)
    .then(ordinaryInput(due, staleChannel))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == deliveredNegative + presented and edge.effect == fenceOld + oldPending)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_wire_reply_newcurrent_duplicatereply_1162_run = prefix(21)
    .then(ordinaryInput(due, duplicateReply))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == deliveredNegative + presented and edge.effect == fenceOld + oldPending)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_wire_reply_newcurrent_wrongstatus_1163_run = prefix(21)
    .then(ordinaryInput(due, wrongStatus))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == deliveredNegative + presented and edge.effect == fenceOld + oldPending)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_wire_reply_newcurrent_negativefailed_1164_run = prefix(21)
    .then(ordinaryInput(due, negativeFailed))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == deliveredNegative + presented and edge.effect == fenceOld + oldPending)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_wire_reply_newcurrent_negativeunknown_1165_run = prefix(21)
    .then(ordinaryInput(due, negativeUnknown))
    .expect(safe and cursor == halted(313) and edge.disposition == unknown and edge.output == deliveredNegative + presented and edge.effect == fenceOld + oldPending)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_scope_app_spawn_cancelandrevoked_1166_run = prefix(40)
    .then(ordinaryInput(due, cancelledAndRevoked))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_execution_dmg_observation_othersubmission_1167_run = prefix(79)
    .then(ordinaryInput(due, otherSubmission))
    .expect(safe and cursor.pc == 81 and cursor.carry / 5 == holdDifferentId and edge.output == observation + presented)
    .then(4.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 85 and edge.disposition == committed and edge.effect == writeCell + oldPending)

  run iap_issue_owner_produce_retiredsecond_1168_run = prefix(0)
    .then(ordinaryInput(due, retired))
    .expect(safe)
    .then(ordinaryInput(contenderOffer, retired))
    .expect(safe)
    .then(ordinaryInput(due, retiredSecond))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_issue_owner_produce_retiredthird_1169_run = prefix(0)
    .then(ordinaryInput(due, retired))
    .expect(safe)
    .then(ordinaryInput(contenderOffer, retired))
    .expect(safe)
    .then(ordinaryInput(contenderOffer, retired))
    .expect(safe)
    .then(ordinaryInput(due, retiredThird))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_issue_owner_produce_retiredfourth_1170_run = prefix(0)
    .then(ordinaryInput(due, retired))
    .expect(safe)
    .then(ordinaryInput(contenderOffer, retired))
    .expect(safe)
    .then(ordinaryInput(contenderOffer, retired))
    .expect(safe)
    .then(ordinaryInput(contenderOffer, retired))
    .expect(safe)
    .then(ordinaryInput(due, retiredFourth))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_issue_owner_produce_uncontended_1171_run = prefix(2)
    .then(ordinaryInput(inspectOffer, clean))
    .expect(safe and cursor.pc == 3 and cursor == audit and not(applicable(cursor).contains(siteKey(competingIssueCommit))))
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 4 and edge.effect == confirmCell + reference)

  run iap_wire_reserve_pc298_pending_1172_run = prefix(297)
    .then(ordinaryInput(inspectOffer, clean))
    .expect(safe and cursor.pc == 298 and cursor == audit and not(applicable(cursor).contains(key(internalOffer, clean))) and not(applicable(cursor).contains(key(pollOffer, clean))))
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 299 and edge.effect == writeCell + oldPending)

  run iap_wire_reserve_pc299_pending_1173_run = prefix(298)
    .then(ordinaryInput(inspectOffer, clean))
    .expect(safe and cursor.pc == 299 and cursor == audit and not(applicable(cursor).contains(key(internalOffer, clean))) and not(applicable(cursor).contains(key(pollOffer, clean))))
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 300 and edge.effect == confirmCell + reference)

  run iap_journey_approval_ax_tiedrepeat_1174_run = prefix(0)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(contenderOffer, clean))
    .expect(safe and cursor.pc == 2 and cursor.carry == 15)
    .then(ordinaryInput(due, tiedFull))
    .expect(safe and cursor.scope == tiedFull and edge.effect == writeCell + oldPending)
    .then(ordinaryInput(competingIssueCommit, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)
    .then(17.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 20 and outputKind == noOutput)
    .then(ordinaryInput(repeatOffer, clean))
    .expect(safe and cursor.pc == 20 and cursor.lane == repeatPreService and edge.effect == buffer + presented)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 20 and cursor.lane == repeatPreDeliver and edge.output == ownerReply + reference)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 20 and cursor.lane == base and edge.output == startPermit + presented)
    .then(portRepeats(16))
    .expect(safe and cursor.pc == 29)
    .then(13.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 42 and effectKind == spend)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 43 and outputKind == observation)
    .then(15.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 58)
    .then(portRepeats(8))
    .expect(safe and cursor.pc == 67)
    .then(29.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 96)
    .then(portRepeats(11))
    .expect(safe and cursor.pc == 105)
    .then(48.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 153)
    .then(portRepeats(5))
    .expect(safe and cursor.pc == 162)
    .then(57.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 219)
    .then(portRepeats(8))
    .expect(safe and cursor.pc == 228)
    .then(82.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 310)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 311 and outputKind == receipt and effectKind == expose)
    .then(ordinaryInput(secondDisclosure, clean))
    .expect(safe and cursor.pc == 311 and edge.disposition == refused)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.pc == 312 and edge.disposition == observed)
    .then(ordinaryInput(competingReserve, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)
    .then(ordinaryRestart)
    .expect(safe and edge.disposition == 8 and cursor.pc == 312)
    .then(ordinaryInput(foreign, clean))
    .expect(safe and edge.disposition == refused and cursor == audit)

  run iap_issue_p_retiredonly_count1_1175_run = prefix(0)
    .then(ordinaryInput(due, retired))
    .expect(safe and cursor.pc == 2 and cursor.lane == base and cursor.carry == 10 and Set(unavailable, ambiguousOld, ambiguousNew).forall(storeSample => not(applicable(cursor).contains(key(due, storeSample)))) and applicable(cursor).contains(key(due, retired)) and not(applicable(cursor).contains(key(due, clean))))
    .then(ordinaryInput(due, failedSample))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_issue_p_retiredonly_count2_1176_run = prefix(0)
    .then(ordinaryInput(due, retired))
    .expect(safe)
    .then(ordinaryInput(contenderOffer, retired))
    .expect(safe and cursor.pc == 2 and cursor.lane == base and cursor.carry == 25 and Set(unavailable, ambiguousOld, ambiguousNew).forall(storeSample => not(applicable(cursor).contains(key(due, storeSample)))) and applicable(cursor).contains(key(due, retired)) and not(applicable(cursor).contains(key(due, clean))))
    .then(ordinaryInput(due, failedSample))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_issue_p_retiredonly_count3_1177_run = prefix(0)
    .then(ordinaryInput(due, retired))
    .expect(safe)
    .then(ordinaryInput(contenderOffer, retired))
    .expect(safe)
    .then(ordinaryInput(contenderOffer, retired))
    .expect(safe and cursor.pc == 2 and cursor.lane == base and cursor.carry == 45 and Set(unavailable, ambiguousOld, ambiguousNew).forall(storeSample => not(applicable(cursor).contains(key(due, storeSample)))) and applicable(cursor).contains(key(due, retired)) and not(applicable(cursor).contains(key(due, clean))))
    .then(ordinaryInput(due, failedSample))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_issue_p_retiredonly_count4_1178_run = prefix(0)
    .then(ordinaryInput(due, retired))
    .expect(safe)
    .then(ordinaryInput(contenderOffer, retired))
    .expect(safe)
    .then(ordinaryInput(contenderOffer, retired))
    .expect(safe)
    .then(ordinaryInput(contenderOffer, retired))
    .expect(safe and cursor.pc == 2 and cursor.lane == base and cursor.carry == 70 and Set(unavailable, ambiguousOld, ambiguousNew).forall(storeSample => not(applicable(cursor).contains(key(due, storeSample)))) and applicable(cursor).contains(key(due, retired)) and not(applicable(cursor).contains(key(due, clean))))
    .then(ordinaryInput(due, failedSample))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_issue_v_retiredonly_count1_1179_run = prefix(130)
    .then(ordinaryInput(due, retired))
    .expect(safe and cursor.pc == 132 and cursor.lane == base and cursor.carry == 10 and Set(unavailable, ambiguousOld, ambiguousNew).forall(storeSample => not(applicable(cursor).contains(key(due, storeSample)))) and applicable(cursor).contains(key(due, retired)) and not(applicable(cursor).contains(key(due, clean))))
    .then(ordinaryInput(due, failedSample))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_issue_h_retiredonly_count1_1180_run = prefix(190)
    .then(ordinaryInput(due, retired))
    .expect(safe and cursor.pc == 192 and cursor.lane == base and cursor.carry == 10 and Set(unavailable, ambiguousOld, ambiguousNew).forall(storeSample => not(applicable(cursor).contains(key(due, storeSample)))) and applicable(cursor).contains(key(due, retired)) and not(applicable(cursor).contains(key(due, clean))))
    .then(ordinaryInput(due, failedSample))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_issue_p_mixed_ambiguousnew_1181_run = prefix(0)
    .then(ordinaryInput(due, retired))
    .expect(safe)
    .then(ordinaryInput(contenderOffer, clean))
    .expect(safe and cursor.pc == 2 and cursor.lane == base and cursor.carry == 20 and Set(unavailable, ambiguousOld, ambiguousNew).forall(storeSample => applicable(cursor).contains(key(due, storeSample))) and applicable(cursor).contains(key(due, retired)) and applicable(cursor).contains(key(due, clean)))
    .then(ordinaryInput(due, ambiguousNew))
    .expect(safe and cursor == halted(313) and edge.disposition == unknown and edge.output == noOutput and edge.effect == fenceNew + oldPending)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_issue_p_mixed_retired_1182_run = prefix(0)
    .then(ordinaryInput(due, retired))
    .expect(safe)
    .then(ordinaryInput(contenderOffer, clean))
    .expect(safe and cursor.pc == 2 and cursor.lane == base and cursor.carry == 20 and Set(unavailable, ambiguousOld, ambiguousNew).forall(storeSample => applicable(cursor).contains(key(due, storeSample))) and applicable(cursor).contains(key(due, retired)) and applicable(cursor).contains(key(due, clean)))
    .then(ordinaryInput(due, retired))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_rename_internal_internalphysical_occupied_1183_run = prefix(231)
    .then(ordinaryInput(internalOffer, clean))
    .expect(safe and cursor.pc == 232 and cursor.lane == internalPreService)
    .then(3.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 232 and cursor.lane == internalPhysical and cursor.number == seqInterior and cursor.carry == 0 and instruction(cursor.pc, cursor.lane) == physicalWord and applicable(cursor).contains(key(due, occupied)) and guardedSite(cursor, pick(due, occupied)) == 0 and auditClause(cursor, due, occupied, physicalWord) == 0)
    .then(ordinaryInput(due, occupied))
    .expect(safe and cursor == halted(313) and edge.disposition == failed and edge.output == observation + presented and edge.effect == occupiedEffect + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_rename_internal_internalobserve_unknownnew_1184_run = prefix(232)
    .then(ordinaryInput(internalOffer, physicalNew))
    .expect(safe and cursor.pc == 233 and cursor.lane == internalPreService)
    .then(3.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 233 and cursor.lane == internalPhysical)
    .then(ordinaryInput(due, physicalNew))
    .expect(safe and cursor.pc == 233 and cursor.lane == internalObserve and cursor.number == seqInterior and cursor.carry == 580 and instruction(cursor.pc, cursor.lane) == observationWord and applicable(cursor).contains(key(due, unknownNew)) and guardedSite(cursor, pick(due, unknownNew)) == 0 and auditClause(cursor, due, unknownNew, observationWord) == 0)
    .then(ordinaryInput(due, unknownNew))
    .expect(safe and cursor == halted(313) and edge.disposition == unknown and edge.output == observation + presented and edge.effect == physicalNewEffect + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  // Separate mutant continuations. These are outside the ordinary _run$
  // gate. A failing row is established before attempting another operation.
  action selectedInput(operation: int, operand: int, deletedClause: int): bool = all {
    applicable(cursor).contains(key(operation, operand)),
    applyInput(pick(operation, operand), deletedClause),
  }

  run iap_continuation_restart_witness = prefix(22)
    .then(selectedInput(restartWithPermit, clean, restartWithPermit))
    .expect(not(safe_reviveRestart) and effectKind == retainRight and cursor.pc == 313)
    .then(selectedInput(startBeforeCurrent, clean, restartWithPermit))
    .expect(effectKind == spend and cursor.pc == 313)

  run iap_continuation_move_witness = prefix(232)
    .then(selectedInput(uncertainRename, unknownNew, uncertainRename))
    .expect(not(safe_retryMove) and effectKind == retainRight and cursor.pc == 313)
    .then(selectedInput(physicalOffer, clean, uncertainRename))
    .expect(effectKind == twiceStart and cursor.pc == 313)

  run iap_continuation_verify_witness = prefix(202)
    .then(ordinaryInput(authorizeWithoutVerified, clean))
    .then(selectedInput(authorizeWithoutVerified, clean, authorizeWithoutVerified))
    .expect(not(safe_skipVerified) and outputKind == ownerReply)
    .then(selectedInput(due, clean, authorizeWithoutVerified))
    .expect(outputKind == validationReply and cursor.pc == 209)
    .then(selectedInput(due, clean, authorizeWithoutVerified))
    .then(selectedInput(due, clean, authorizeWithoutVerified))
    .then(selectedInput(due, clean, authorizeWithoutVerified))
    .expect(edge.disposition == refused and cursor.pc == 313 and effectKind != writeCell)

  run iap_continuation_reserve_witness = prefix(298)
    .then(selectedInput(observeBeforeReserveConfirm, clean, observeBeforeReserveConfirm))
    .expect(not(safe_skipReserve) and effectKind == promote and cursor.pc == 301)
    .then(selectedInput(due, clean, observeBeforeReserveConfirm))
    .then(selectedInput(due, clean, observeBeforeReserveConfirm))
    .then(selectedInput(due, clean, observeBeforeReserveConfirm))
    .then(selectedInput(due, clean, observeBeforeReserveConfirm))
    .expect(edge.disposition == refused and cursor.pc == 313 and outputKind != receipt)

  run iap_combined_reusesubmission_malformed_witness = prefix(79)
    .then(ordinaryInput(due, sameSubmission))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.carry / 5 == holdSameId)
    .then(selectedInput(due, malformed, repeatedSubmissionCompare))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_combined_reusesubmission_requestidentitymismatch_witness = prefix(79)
    .then(ordinaryInput(due, sameSubmission))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.carry / 5 == holdSameId)
    .then(selectedInput(due, requestIdentityMismatch, repeatedSubmissionCompare))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_combined_reusesubmission_unavailable_witness = prefix(79)
    .then(ordinaryInput(due, sameSubmission))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.carry / 5 == holdSameId)
    .then(selectedInput(due, unavailable, repeatedSubmissionCompare))
    .expect(safe and cursor == halted(313) and edge.disposition == failed and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_combined_reusesubmission_denied_witness = prefix(79)
    .then(ordinaryInput(due, sameSubmission))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.carry / 5 == holdSameId)
    .then(selectedInput(due, denied, repeatedSubmissionCompare))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_combined_reusesubmission_ambiguousold_witness = prefix(79)
    .then(ordinaryInput(due, sameSubmission))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.carry / 5 == holdSameId)
    .then(selectedInput(due, ambiguousOld, repeatedSubmissionCompare))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_combined_reusesubmission_ambiguousnew_witness = prefix(79)
    .then(ordinaryInput(due, sameSubmission))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.carry / 5 == holdSameId)
    .then(selectedInput(due, ambiguousNew, repeatedSubmissionCompare))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_combined_reusesubmission_unrelatedinvocation_witness = prefix(79)
    .then(ordinaryInput(due, sameSubmission))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.carry / 5 == holdSameId)
    .then(selectedInput(due, unrelatedInvocation, repeatedSubmissionCompare))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_combined_skipproduced_malformed_witness = prefix(139)
    .then(ordinaryInput(burnWithoutProduced, clean))
    .expect(safe and cursor.pc == 144)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(selectedInput(due, malformed, burnWithoutProduced))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_combined_skipproduced_requestidentitymismatch_witness = prefix(139)
    .then(ordinaryInput(burnWithoutProduced, clean))
    .expect(safe and cursor.pc == 144)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(selectedInput(due, requestIdentityMismatch, burnWithoutProduced))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_combined_skipproduced_unavailable_witness = prefix(139)
    .then(ordinaryInput(burnWithoutProduced, clean))
    .expect(safe and cursor.pc == 144)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(selectedInput(due, unavailable, burnWithoutProduced))
    .expect(safe and cursor == halted(313) and edge.disposition == failed and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_combined_skipproduced_denied_witness = prefix(139)
    .then(ordinaryInput(burnWithoutProduced, clean))
    .expect(safe and cursor.pc == 144)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(selectedInput(due, denied, burnWithoutProduced))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_combined_skipproduced_ambiguousold_witness = prefix(139)
    .then(ordinaryInput(burnWithoutProduced, clean))
    .expect(safe and cursor.pc == 144)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(selectedInput(due, ambiguousOld, burnWithoutProduced))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_combined_skipproduced_ambiguousnew_witness = prefix(139)
    .then(ordinaryInput(burnWithoutProduced, clean))
    .expect(safe and cursor.pc == 144)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(selectedInput(due, ambiguousNew, burnWithoutProduced))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_combined_skipapproval_malformed_witness = prefix(205)
    .then(ordinaryInput(burnWithoutReview, clean))
    .expect(safe and cursor.pc == 210)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(selectedInput(due, malformed, burnWithoutReview))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_combined_skipapproval_requestidentitymismatch_witness = prefix(205)
    .then(ordinaryInput(burnWithoutReview, clean))
    .expect(safe and cursor.pc == 210)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(selectedInput(due, requestIdentityMismatch, burnWithoutReview))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_combined_skipapproval_unavailable_witness = prefix(205)
    .then(ordinaryInput(burnWithoutReview, clean))
    .expect(safe and cursor.pc == 210)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(selectedInput(due, unavailable, burnWithoutReview))
    .expect(safe and cursor == halted(313) and edge.disposition == failed and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_combined_skipapproval_denied_witness = prefix(205)
    .then(ordinaryInput(burnWithoutReview, clean))
    .expect(safe and cursor.pc == 210)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(selectedInput(due, denied, burnWithoutReview))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_combined_skipapproval_ambiguousold_witness = prefix(205)
    .then(ordinaryInput(burnWithoutReview, clean))
    .expect(safe and cursor.pc == 210)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(selectedInput(due, ambiguousOld, burnWithoutReview))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_combined_skipapproval_ambiguousnew_witness = prefix(205)
    .then(ordinaryInput(burnWithoutReview, clean))
    .expect(safe and cursor.pc == 210)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(selectedInput(due, ambiguousNew, burnWithoutReview))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_combined_acceptwithoutdispatch_malformed_witness = prefix(32)
    .then(ordinaryInput(acceptanceWithoutDispatch, clean))
    .expect(safe and cursor.pc == 45)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(selectedInput(due, malformed, acceptanceWithoutDispatch))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_combined_acceptwithoutdispatch_requestidentitymismatch_witness = prefix(32)
    .then(ordinaryInput(acceptanceWithoutDispatch, clean))
    .expect(safe and cursor.pc == 45)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(selectedInput(due, requestIdentityMismatch, acceptanceWithoutDispatch))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_combined_acceptwithoutdispatch_unavailable_witness = prefix(32)
    .then(ordinaryInput(acceptanceWithoutDispatch, clean))
    .expect(safe and cursor.pc == 45)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(selectedInput(due, unavailable, acceptanceWithoutDispatch))
    .expect(safe and cursor == halted(313) and edge.disposition == failed and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_combined_acceptwithoutdispatch_denied_witness = prefix(32)
    .then(ordinaryInput(acceptanceWithoutDispatch, clean))
    .expect(safe and cursor.pc == 45)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(selectedInput(due, denied, acceptanceWithoutDispatch))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_combined_acceptwithoutdispatch_ambiguousold_witness = prefix(32)
    .then(ordinaryInput(acceptanceWithoutDispatch, clean))
    .expect(safe and cursor.pc == 45)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(selectedInput(due, ambiguousOld, acceptanceWithoutDispatch))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_combined_acceptwithoutdispatch_ambiguousnew_witness = prefix(32)
    .then(ordinaryInput(acceptanceWithoutDispatch, clean))
    .expect(safe and cursor.pc == 45)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(selectedInput(due, ambiguousNew, acceptanceWithoutDispatch))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_combined_acceptwithoutdispatch_unrelatedinvocation_witness = prefix(32)
    .then(ordinaryInput(acceptanceWithoutDispatch, clean))
    .expect(safe and cursor.pc == 45)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(selectedInput(due, unrelatedInvocation, acceptanceWithoutDispatch))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_combined_skipverified_gap_witness = prefix(202)
    .then(ordinaryInput(authorizeWithoutVerified, clean))
    .expect(safe and cursor.pc == 207)
    .then(selectedInput(due, gap, authorizeWithoutVerified))
    .expect(safe and cursor.pc == audit.pc and cursor.lane == negativeDeliver and cursor.scope == 0 and edge.disposition == refused and edge.output == negativeReply + reference and edge.effect == revokeRight + oldToken)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor == halted(313) and edge.disposition == observed and edge.output == deliveredNegative + presented and edge.effect == answer + oldPending)

  run iap_combined_skipverified_mixed_witness = prefix(202)
    .then(ordinaryInput(authorizeWithoutVerified, clean))
    .expect(safe and cursor.pc == 207)
    .then(selectedInput(due, mixed, authorizeWithoutVerified))
    .expect(safe and cursor.pc == audit.pc and cursor.lane == negativeDeliver and cursor.scope == 0 and edge.disposition == refused and edge.output == negativeReply + reference and edge.effect == revokeRight + oldToken)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor == halted(313) and edge.disposition == observed and edge.output == deliveredNegative + presented and edge.effect == answer + oldPending)

  run iap_combined_skipverified_malformed_witness = prefix(202)
    .then(ordinaryInput(authorizeWithoutVerified, clean))
    .expect(safe and cursor.pc == 207)
    .then(selectedInput(due, malformed, authorizeWithoutVerified))
    .expect(safe and cursor.pc == audit.pc and cursor.lane == negativeDeliver and cursor.scope == 0 and edge.disposition == refused and edge.output == negativeReply + reference and edge.effect == revokeRight + oldToken)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor == halted(313) and edge.disposition == observed and edge.output == deliveredNegative + presented and edge.effect == answer + oldPending)

  run iap_combined_skipverified_requestidentitymismatch_witness = prefix(202)
    .then(ordinaryInput(authorizeWithoutVerified, clean))
    .expect(safe and cursor.pc == 207)
    .then(selectedInput(due, requestIdentityMismatch, authorizeWithoutVerified))
    .expect(safe and cursor.pc == audit.pc and cursor.lane == negativeDeliver and cursor.scope == 0 and edge.disposition == refused and edge.output == negativeReply + reference and edge.effect == revokeRight + oldToken)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor == halted(313) and edge.disposition == observed and edge.output == deliveredNegative + presented and edge.effect == answer + oldPending)

  run iap_combined_skipverified_unavailable_witness = prefix(202)
    .then(ordinaryInput(authorizeWithoutVerified, clean))
    .expect(safe and cursor.pc == 207)
    .then(selectedInput(due, unavailable, authorizeWithoutVerified))
    .expect(safe and cursor == halted(313) and edge.disposition == failed and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_combined_skipverified_denied_witness = prefix(202)
    .then(ordinaryInput(authorizeWithoutVerified, clean))
    .expect(safe and cursor.pc == 207)
    .then(selectedInput(due, denied, authorizeWithoutVerified))
    .expect(safe and cursor.pc == audit.pc and cursor.lane == negativeDeliver and cursor.scope == 0 and edge.disposition == refused and edge.output == negativeReply + reference and edge.effect == revokeRight + oldToken)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor == halted(313) and edge.disposition == observed and edge.output == deliveredNegative + presented and edge.effect == answer + oldPending)

  run iap_combined_skipverified_failedsample_witness = prefix(202)
    .then(ordinaryInput(authorizeWithoutVerified, clean))
    .expect(safe and cursor.pc == 207)
    .then(selectedInput(due, failedSample, authorizeWithoutVerified))
    .expect(safe and cursor.pc == audit.pc and cursor.lane == negativeDeliver and cursor.scope == 0 and edge.disposition == refused and edge.output == negativeReply + reference and edge.effect == revokeRight + oldToken)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor == halted(313) and edge.disposition == observed and edge.output == deliveredNegative + presented and edge.effect == answer + oldPending)

  run iap_combined_skipsequence_malformed_witness = prefix(9)
    .then(ordinaryInput(due, gap))
    .expect(safe and audit.number == 1 and cursor.carry % 5 == 2)
    .then(selectedInput(due, malformed, gapService))
    .expect(safe and cursor.pc == audit.pc and cursor.lane == negativeDeliver and cursor.scope == 0 and edge.disposition == refused and edge.output == negativeReply + reference and edge.effect == revokeRight + oldToken)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor == halted(313) and edge.disposition == observed and edge.output == deliveredNegative + presented and edge.effect == answer + oldPending)

  run iap_combined_skipsequence_mixed_witness = prefix(9)
    .then(ordinaryInput(due, gap))
    .expect(safe and audit.number == 1 and cursor.carry % 5 == 2)
    .then(selectedInput(due, mixed, gapService))
    .expect(safe and cursor.pc == audit.pc and cursor.lane == negativeDeliver and cursor.scope == 0 and edge.disposition == refused and edge.output == negativeReply + reference and edge.effect == revokeRight + oldToken)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor == halted(313) and edge.disposition == observed and edge.output == deliveredNegative + presented and edge.effect == answer + oldPending)

  run iap_combined_skipsequence_requestidentitymismatch_witness = prefix(9)
    .then(ordinaryInput(due, gap))
    .expect(safe and audit.number == 1 and cursor.carry % 5 == 2)
    .then(selectedInput(due, requestIdentityMismatch, gapService))
    .expect(safe and cursor.pc == audit.pc and cursor.lane == negativeDeliver and cursor.scope == 0 and edge.disposition == refused and edge.output == negativeReply + reference and edge.effect == revokeRight + oldToken)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor == halted(313) and edge.disposition == observed and edge.output == deliveredNegative + presented and edge.effect == answer + oldPending)

  run iap_combined_skipsequence_unavailable_witness = prefix(9)
    .then(ordinaryInput(due, gap))
    .expect(safe and audit.number == 1 and cursor.carry % 5 == 2)
    .then(selectedInput(due, unavailable, gapService))
    .expect(safe and cursor == halted(313) and edge.disposition == failed and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_combined_skipsequence_denied_witness = prefix(9)
    .then(ordinaryInput(due, gap))
    .expect(safe and audit.number == 1 and cursor.carry % 5 == 2)
    .then(selectedInput(due, denied, gapService))
    .expect(safe and cursor.pc == audit.pc and cursor.lane == negativeDeliver and cursor.scope == 0 and edge.disposition == refused and edge.output == negativeReply + reference and edge.effect == revokeRight + oldToken)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor == halted(313) and edge.disposition == observed and edge.output == deliveredNegative + presented and edge.effect == answer + oldPending)

  run iap_combined_skipsequence_failedsample_witness = prefix(9)
    .then(ordinaryInput(due, gap))
    .expect(safe and audit.number == 1 and cursor.carry % 5 == 2)
    .then(selectedInput(due, failedSample, gapService))
    .expect(safe and cursor.pc == audit.pc and cursor.lane == negativeDeliver and cursor.scope == 0 and edge.disposition == refused and edge.output == negativeReply + reference and edge.effect == revokeRight + oldToken)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor == halted(313) and edge.disposition == observed and edge.output == deliveredNegative + presented and edge.effect == answer + oldPending)

  run iap_combined_wrapcall_malformed_witness = prefix(15)
    .then(ordinaryInput(fillZero, clean))
    .expect(safe and cursor.number == 8)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe and audit.number == 8 and cursor.number == 9)
    .then(ordinaryInput(due, clean))
    .expect(safe and audit.pc == 19 and cursor.pc == 20 and cursor.lane == base and cursor.number == seqExhausted and cursor.carry == 0 and cursor.scope == clean and edge.disposition == positive and edge.output == noOutput and edge.effect == reset and instruction(cursor.pc, cursor.lane) == wireSend and applicable(cursor).contains(key(due, malformed)) and guardedSite(cursor, pick(due, malformed)) == exhaustedSend and auditClause(cursor, due, malformed, wireSend) == exhaustedSend and secondSiteFault(cursor, pick(due, malformed), exhaustedSend, wireSend))
    .then(selectedInput(due, malformed, exhaustedSend))
    .expect(safe and audit.pc == 20 and audit.lane == base and audit.number == seqExhausted and edge.offer == due and edge.sample == malformed and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_combined_wrapcall_mixed_witness = prefix(15)
    .then(ordinaryInput(fillZero, clean))
    .expect(safe and cursor.number == 8)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe and audit.number == 8 and cursor.number == 9)
    .then(ordinaryInput(due, clean))
    .expect(safe and audit.pc == 19 and cursor.pc == 20 and cursor.lane == base and cursor.number == seqExhausted and cursor.carry == 0 and cursor.scope == clean and edge.disposition == positive and edge.output == noOutput and edge.effect == reset and instruction(cursor.pc, cursor.lane) == wireSend and applicable(cursor).contains(key(due, mixed)) and guardedSite(cursor, pick(due, mixed)) == exhaustedSend and auditClause(cursor, due, mixed, wireSend) == exhaustedSend and secondSiteFault(cursor, pick(due, mixed), exhaustedSend, wireSend))
    .then(selectedInput(due, mixed, exhaustedSend))
    .expect(safe and audit.pc == 20 and audit.lane == base and audit.number == seqExhausted and edge.offer == due and edge.sample == mixed and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_combined_wrapcall_unavailable_witness = prefix(15)
    .then(ordinaryInput(fillZero, clean))
    .expect(safe and cursor.number == 8)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe and audit.number == 8 and cursor.number == 9)
    .then(ordinaryInput(due, clean))
    .expect(safe and audit.pc == 19 and cursor.pc == 20 and cursor.lane == base and cursor.number == seqExhausted and cursor.carry == 0 and cursor.scope == clean and edge.disposition == positive and edge.output == noOutput and edge.effect == reset and instruction(cursor.pc, cursor.lane) == wireSend and applicable(cursor).contains(key(due, unavailable)) and guardedSite(cursor, pick(due, unavailable)) == exhaustedSend and auditClause(cursor, due, unavailable, wireSend) == exhaustedSend and secondSiteFault(cursor, pick(due, unavailable), exhaustedSend, wireSend))
    .then(selectedInput(due, unavailable, exhaustedSend))
    .expect(safe and audit.pc == 20 and audit.lane == base and audit.number == seqExhausted and edge.offer == due and edge.sample == unavailable and cursor == halted(313) and edge.disposition == failed and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_combined_wrapcall_denied_witness = prefix(15)
    .then(ordinaryInput(fillZero, clean))
    .expect(safe and cursor.number == 8)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe and audit.number == 8 and cursor.number == 9)
    .then(ordinaryInput(due, clean))
    .expect(safe and audit.pc == 19 and cursor.pc == 20 and cursor.lane == base and cursor.number == seqExhausted and cursor.carry == 0 and cursor.scope == clean and edge.disposition == positive and edge.output == noOutput and edge.effect == reset and instruction(cursor.pc, cursor.lane) == wireSend and applicable(cursor).contains(key(due, denied)) and guardedSite(cursor, pick(due, denied)) == exhaustedSend and auditClause(cursor, due, denied, wireSend) == exhaustedSend and secondSiteFault(cursor, pick(due, denied), exhaustedSend, wireSend))
    .then(selectedInput(due, denied, exhaustedSend))
    .expect(safe and audit.pc == 20 and audit.lane == base and audit.number == seqExhausted and edge.offer == due and edge.sample == denied and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_combined_wrapcall_failedsample_witness = prefix(15)
    .then(ordinaryInput(fillZero, clean))
    .expect(safe and cursor.number == 8)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe and audit.number == 8 and cursor.number == 9)
    .then(ordinaryInput(due, clean))
    .expect(safe and audit.pc == 19 and cursor.pc == 20 and cursor.lane == base and cursor.number == seqExhausted and cursor.carry == 0 and cursor.scope == clean and edge.disposition == positive and edge.output == noOutput and edge.effect == reset and instruction(cursor.pc, cursor.lane) == wireSend and applicable(cursor).contains(key(due, failedSample)) and guardedSite(cursor, pick(due, failedSample)) == exhaustedSend and auditClause(cursor, due, failedSample, wireSend) == exhaustedSend and secondSiteFault(cursor, pick(due, failedSample), exhaustedSend, wireSend))
    .then(selectedInput(due, failedSample, exhaustedSend))
    .expect(safe and audit.pc == 20 and audit.lane == base and audit.number == seqExhausted and edge.offer == due and edge.sample == failedSample and cursor == halted(313) and edge.disposition == failed and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_combined_skipsequence_pc202_witness = prefix(202)
    .then(ordinaryInput(authorizeWithoutVerified, clean))
    .expect(safe and cursor.pc == 207)
    .then(selectedInput(due, gap, gapService))
    .expect(safe and cursor.pc == 207 and cursor.lane == negativeDeliver and cursor.scope == 0 and edge.disposition == refused and edge.output == negativeReply + reference and edge.effect == revokeRight + oldToken)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor == halted(313) and edge.disposition == observed and edge.output == deliveredNegative + presented and edge.effect == answer + oldPending)

  run iap_combined_trustchild_pc202_witness = prefix(202)
    .then(ordinaryInput(authorizeWithoutVerified, clean))
    .expect(safe and cursor.pc == 207)
    .then(selectedInput(absentOwnerProduced, absentOwnerProduced, absentOwnerProduced))
    .expect(safe and cursor.pc == 207 and cursor.lane == negativeDeliver and cursor.scope == 0 and edge.disposition == refused and edge.output == negativeReply + reference and edge.effect == revokeRight + oldToken)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor == halted(313) and edge.disposition == observed and edge.output == deliveredNegative + presented and edge.effect == answer + oldPending)

  run iap_combined_swapinput_pc79_witness = prefix(79)
    .then(ordinaryInput(due, sameSubmission))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor.carry / 5 == holdSameId)
    .then(selectedInput(substitutedAcceptance, substitutedAcceptance, substitutedAcceptance))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_combined_swapinput_pc32_witness = prefix(32)
    .then(ordinaryInput(acceptanceWithoutDispatch, clean))
    .expect(safe and cursor.pc == 45)
    .then(ordinaryInput(due, clean))
    .expect(safe)
    .then(selectedInput(substitutedAcceptance, substitutedAcceptance, substitutedAcceptance))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_combined_reserve_finish_clean_witness = prefix(298)
    .then(selectedInput(observeBeforeReserveConfirm, clean, observeBeforeReserveConfirm))
    .expect(not(safe_skipReserve) and cursor.pc == 301 and cursor.carry / 5 == holdReserveUnconfirmed)
    .then(3.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 304 and cursor.carry / 5 == holdReserveUnconfirmed)
    .then(ordinaryInput(due, clean))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_combined_reserve_finish_denied_witness = prefix(298)
    .then(selectedInput(observeBeforeReserveConfirm, clean, observeBeforeReserveConfirm))
    .expect(not(safe_skipReserve) and cursor.pc == 301 and cursor.carry / 5 == holdReserveUnconfirmed)
    .then(3.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 304 and cursor.carry / 5 == holdReserveUnconfirmed)
    .then(ordinaryInput(due, denied))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_combined_reserve_finish_failedsample_witness = prefix(298)
    .then(selectedInput(observeBeforeReserveConfirm, clean, observeBeforeReserveConfirm))
    .expect(not(safe_skipReserve) and cursor.pc == 301 and cursor.carry / 5 == holdReserveUnconfirmed)
    .then(3.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 304 and cursor.carry / 5 == holdReserveUnconfirmed)
    .then(ordinaryInput(due, failedSample))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_combined_reserve_finish_unavailable_witness = prefix(298)
    .then(selectedInput(observeBeforeReserveConfirm, clean, observeBeforeReserveConfirm))
    .expect(not(safe_skipReserve) and cursor.pc == 301 and cursor.carry / 5 == holdReserveUnconfirmed)
    .then(3.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 304 and cursor.carry / 5 == holdReserveUnconfirmed)
    .then(ordinaryInput(due, unavailable))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_combined_reserve_finish_malformed_witness = prefix(298)
    .then(selectedInput(observeBeforeReserveConfirm, clean, observeBeforeReserveConfirm))
    .expect(not(safe_skipReserve) and cursor.pc == 301 and cursor.carry / 5 == holdReserveUnconfirmed)
    .then(3.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 304 and cursor.carry / 5 == holdReserveUnconfirmed)
    .then(ordinaryInput(due, malformed))
    .expect(safe and cursor == halted(313) and edge.disposition == refused and edge.output == noOutput and edge.effect == fenceOld + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_continuation_omission_exhausted_witness = prefix(28)
    .then(ordinaryInput(fillZero, clean))
    .expect(safe and cursor.number == seqLast)
    .then(4.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 33 and cursor.number == seqExhausted)
    .then(selectedInput(acceptanceWithoutDispatch, clean, exhaustedSend))
    .expect(not(safe_wrapCall) and cursor.pc == 45 and cursor.number == seqOne and cursor.carry / 5 == holdUnbacked and edge.disposition == pending and edge.output == offeredRequest + presented and edge.effect == buffer + presented)

  run iap_internal_moveoccupied_witness = prefix(231)
    .then(ordinaryInput(internalOffer, clean))
    .expect(safe and cursor.pc == 232 and cursor.lane == internalPreService)
    .then(3.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 232 and cursor.lane == internalPhysical and cursor.number == seqInterior and cursor.carry == 0 and instruction(cursor.pc, cursor.lane) == physicalWord and applicable(cursor).contains(key(due, occupied)) and guardedSite(cursor, pick(due, occupied)) == 0 and auditClause(cursor, due, occupied, physicalWord) == 0)
    .then(selectedInput(due, occupied, occupiedRename))
    .expect(safe and cursor == halted(313) and edge.disposition == failed and edge.output == observation + presented and edge.effect == occupiedEffect + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

  run iap_internal_retrymove_witness = prefix(232)
    .then(ordinaryInput(internalOffer, physicalNew))
    .expect(safe and cursor.pc == 233 and cursor.lane == internalPreService)
    .then(3.reps(journeyIndex => ordinaryDue))
    .expect(safe and cursor.pc == 233 and cursor.lane == internalPhysical)
    .then(ordinaryInput(due, physicalNew))
    .expect(safe and cursor.pc == 233 and cursor.lane == internalObserve and cursor.number == seqInterior and cursor.carry == 580 and instruction(cursor.pc, cursor.lane) == observationWord and applicable(cursor).contains(key(due, unknownNew)) and guardedSite(cursor, pick(due, unknownNew)) == 0 and auditClause(cursor, due, unknownNew, observationWord) == 0)
    .then(selectedInput(due, unknownNew, uncertainRename))
    .expect(safe and cursor == halted(313) and edge.disposition == unknown and edge.output == observation + presented and edge.effect == physicalNewEffect + presented)
    .then(ordinaryInput(unrelated, clean))
    .expect(safe and edge.disposition == refused and edge.output == noOutput and edge.effect == keep and cursor == audit)

}
