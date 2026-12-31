// Models the exclusive durable marker and a single send permit. Observed
// effects and transport replies are deliberately independent.
module intent {
  type Action = { name: str, contender: int, allowed: bool, delivered: bool, observed: bool }
  var owner: int
  var consumed: bool
  var sends: int
  var effects: int
  var receipt: bool
  var lastAction: Action

  action init = all {
    owner' = -1, consumed' = false, sends' = 0, effects' = 0, receipt' = false,
    lastAction' = { name: "init", contender: -1, allowed: false, delivered: false, observed: false },
  }

  action consume(contender: int, durable: bool): bool = all {
    owner' = if (and { not(consumed), durable }) contender else owner,
    consumed' = (consumed or durable),
    sends' = sends, effects' = effects, receipt' = receipt,
    lastAction' = { name: "consume", contender: contender, allowed: durable, delivered: false, observed: false },
  }

  action dispatch(contender: int, allowed: bool, delivered: bool, observed: bool): bool = {
    val winner = contender == owner
    val send = winner and allowed
    all {
      owner' = if (winner) -1 else owner,
      consumed' = consumed,
      sends' = sends + (if (send) 1 else 0),
      effects' = effects + (if (send and delivered) 1 else 0),
      receipt' = (receipt or (send and delivered and observed)),
      lastAction' = { name: "dispatch", contender: contender, allowed: allowed, delivered: delivered, observed: observed },
    }
  }

  action restart = all {
    owner' = -1, consumed' = consumed, sends' = sends, effects' = effects, receipt' = receipt,
    lastAction' = { name: "restart", contender: -1, allowed: false, delivered: false, observed: false },
  }

  action step = {
    nondet contender = Set(0, 1).oneOf()
    nondet allowed = Bool.oneOf()
    nondet delivered = Bool.oneOf()
    nondet observed = Bool.oneOf()
    any {
      consume(contender, allowed),
      dispatch(contender, allowed, delivered, observed),
      restart,
    }
  }

  val safety = sends <= 1 and effects <= sends and
    (sends > 0 implies consumed) and (receipt implies effects == 1) and
    (owner >= 0 implies consumed and sends == 0)
}
