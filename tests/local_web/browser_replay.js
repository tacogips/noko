// Executed only in the generated replay program. The production reducer is
// passed in from its own lexical scope.
function freezeRecord(value) {
  if (value !== null && typeof value === "object") {
    for (const item of Object.values(value)) freezeRecord(item);
    Object.freeze(value);
  }
  return value;
}

function difference(expected, actual, field) {
  if (Object.is(expected, actual)) return null;
  if (expected === null || typeof expected !== "object" ||
      actual === null || typeof actual !== "object" || Array.isArray(actual)) {
    return {field, expected, actual};
  }
  for (const key of Object.keys(expected)) {
    const path = field ? field + "." + key : key;
    if (!Object.hasOwn(actual, key)) return {field: path, expected: expected[key], actual: undefined};
    const delta = difference(expected[key], actual[key], path);
    if (delta) return delta;
  }
  for (const key of Reflect.ownKeys(actual)) {
    if (!Object.hasOwn(expected, key)) {
      const path = field ? field + "." + String(key) : String(key);
      return {field: path, expected: undefined, actual: actual[key]};
    }
  }
  return null;
}

const initInput = freezeRecord({
  op: "init", ticket: "none", target: 0, result: "none",
  seen: {host: 0, profile: 0, port: 0, workflows: false, workers: false},
});

function replay(reducer, trace) {
  let current = null;
  let cold = null;
  for (const [index, row] of trace.rows.entries()) {
    const label = trace.name + ":" + index + " " + row.inp.op + "/" + row.inp.ticket;
    const previous = current;
    const input = index === 0 ? null : freezeRecord({...row.inp, seen: {...row.inp.seen}});
    try {
      const output = reducer(previous, input);
      // The reducer owns exactly these three outputs. The other two ITF
      // observables are recorded by the driver using what it actually passed.
      if (output === null || typeof output !== "object" || Array.isArray(output)) {
        throw new Error("reduce must return a record");
      }
      const keys = ["s", "accepted", "read"];
      for (const key of Reflect.ownKeys(output)) {
        if (!keys.includes(key)) throw new Error("unexpected reducer key " + String(key));
      }
      for (const key of keys) {
        if (!Object.hasOwn(output, key)) throw new Error("missing reducer key " + key);
      }
      if (index === 0) cold = output.s;
      const actual = {
        inp: input || initInput,
        handled: output.accepted,
        dispatch: output.read,
        s: output.s,
        previousOnObsolete: input?.ticket === "obsolete" ? previous : cold,
      };
      const delta = difference(row, actual, "");
      if (delta) return {index, label, ...delta};
      current = freezeRecord(output.s);
    } catch (error) {
      throw new Error(label + " reducer error: " + error.message);
    }
  }
  return null;
}

function renderValue(value) {
  return value === undefined ? "<missing>" : JSON.stringify(value);
}

function describe(delta) {
  return delta.label + " diverged at " + delta.field + ", expected " +
    renderValue(delta.expected) + ", got " + renderValue(delta.actual);
}

function mustReplay(reducer, trace) {
  const delta = replay(reducer, trace);
  if (delta) throw new Error(describe(delta));
}

function mustDiverge(reducer, trace, index, field) {
  const delta = replay(reducer, trace);
  if (!delta) throw new Error(trace.name + " unexpectedly matched every row");
  if (delta.index !== index || (delta.field !== field && !delta.field.startsWith(field + "."))) {
    throw new Error("unexpected first divergence: " + describe(delta));
  }
  return describe(delta);
}

function checkMutation(clean, mutant, pair) {
  const rejected = mustDiverge(clean, pair.negative, pair.index, pair.field);
  mustReplay(mutant, pair.negative);
  const killed = mustDiverge(mutant, pair.safe, pair.index, pair.field);
  return [rejected, pair.name + " mutant killed: " + killed];
}

function checkComparator(reducer, trace) {
  // Corrupt expectations, then demand an actual first mismatch. Use init for
  // inp since all other inp rows are stimuli, and a real obsolete delivery for
  // the prior-state check. No expectation is copied into actual reducer state.
  const edits = [
    [0, "inp.op", row => row.inp.op = "connect"],
    [0, "handled", row => row.handled = false],
    [0, "dispatch", row => row.dispatch = "detail"],
    [0, "s.detail.binding.port", row => row.s.detail.binding.port = 4200],
    [7, "previousOnObsolete.stage", row => row.previousOnObsolete.stage = "none"],
  ];
  for (const [index, field, change] of edits) {
    const corrupted = JSON.parse(JSON.stringify(trace));
    change(corrupted.rows[index]);
    mustDiverge(reducer, corrupted, index, field);
  }
}
