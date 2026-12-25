"""Compare consecutive production deadline samples to the reviewed Lean decision."""
import os
from pathlib import Path
import subprocess
import sys
sys.path.append(str(Path(__file__).resolve().parents[4] / "scripts"))
import check_modes  # noqa: E402

out = Path(sys.argv[1]).resolve()
out.mkdir(parents=True, exist_ok=True)
env = dict(os.environ, LEAN_PATH=str(out))
def run(name, args):
    args = [str(x) for x in args]
    args[0] = subprocess.check_output(['mise', 'which', args[0]], text=True).strip()
    with (out / name).open('w') as log, (out / (name + '.stderr')).open('w') as errors:
        subprocess.run(args, stdout=log, stderr=errors, env=env, check=True)

run('compile.log', ['lean', '-R', 'odin/agentpolicy/proofs', '-o', out / 'Agentpolicy.olean', 'odin/agentpolicy/proofs/Agentpolicy.lean'])
run('lean.txt', ['lean', '--run', 'odin/agentpolicy/tests/clock_sequence/Vectors.lean'])
expected = (out / 'lean.txt').read_text().splitlines()
if len(expected) != 16807 or len(set(expected)) != len(expected):
    raise ValueError(f'incomplete Lean vector set: {len(expected)}')
for mode in check_modes.select(('none', 'speed')):
    run(mode + '.txt', ['odin', 'run', 'odin/agentpolicy/tests/clock_sequence', '-vet', '-o:' + mode, '-out:' + str(out / mode)])
    actual = (out / (mode + '.txt')).read_text().splitlines()
    if actual != expected:
        for index, (left, right) in enumerate(zip(expected, actual)):
            if left != right:
                raise ValueError(f'{mode} row {index}: Lean {left!r}, Odin {right!r}')
        raise ValueError(f'{mode}: expected {len(expected)} rows, got {len(actual)}')
    print(f'{mode}: matched {len(expected)} three-sample sequences', flush=True)
