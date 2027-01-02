"""Verify the pinned local Codex follow-up through the existing progress gate."""


import check_modes


def verify_miko(root, scratch, run, note):
    repo = root / 'vendor' / 'miko'
    codex = repo / 'codex'
    work = scratch / 'watch-miko'
    work.mkdir()
    home = work / 'home'
    home.mkdir(mode=0o700)
    env = dict(HOME=str(home), TMPDIR=str(work), TMP=str(work), TEMP=str(work),
               RAVEN_RUN_DIR=str(work))
    pin = run('watch-miko-pin', ['git', 'ls-tree', 'HEAD', '--', 'vendor/miko'], env)
    head = run('watch-miko-head', ['git', '-C', str(repo), 'rev-parse', 'HEAD'], env)
    entry = pin.stdout.split()
    if not note(pin.returncode == head.returncode == 0 and len(entry) == 4 and
                entry[0] == '160000' and entry[2] == head.stdout.strip(),
                'Miko tested revision matches the selected gitlink'):
        return

    def checked(name, argv):
        r = run('watch-miko-' + name, list(map(str, argv)), env)
        note(r.returncode == 0, 'watch Miko ' + name)
        return r

    raven = root / '.raven' / 'raven'
    proof = checked('lean', [raven, 'lean', 'prove', codex / 'proofs' / 'Codex.lean'])
    note('axiom audit ok:' in proof.stdout, 'watch Miko proof audit')
    checked('quint-types', [raven, 'quint', 'check', codex / 'driver.qnt'])

    fixture = work / 'codex-fixture'
    consumer = work / 'consumer'
    mode = check_modes.tool()
    if checked('fixture', ['odin', 'build', codex / 'tests' / 'fixture', mode, '-vet',
                           f'-out:{fixture}']).returncode == 0:
        native = checked('native', ['odin', 'test', codex, mode, '-vet',
                                    '-define:ODIN_TEST_THREADS=1', '-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true',
                                    f'-out:{work / "test-codex"}'])
        note('were successful' in native.stdout, 'watch Miko native test summary')
        if checked('consumer-build', ['odin', 'build', codex / 'tests' / 'consumer', mode,
                                      '-vet', f'-out:{consumer}']).returncode == 0:
            peer = work / 'peer'
            peer.mkdir(mode=0o700)
            checked('consumer', [consumer, fixture, peer])

    for module, minimum, source in (('driver', 24, codex / 'replay'),
                                    ('steer', 5, codex / 'replay' / 'steer')):
        model = codex / f'{module}.qnt'
        traces = work / module
        traces.mkdir()
        tools = ['quint', 'test', model, '--main', module, '--backend', 'typescript',
                 '--match', '_run$', '--seed=12345', '--out-itf', traces / '{test}.itf.json']
        if checked(module + '-directed', tools).returncode != 0:
            continue
        witnessed = sorted(traces.glob('*_run.itf.json'))
        if not note(len(witnessed) >= minimum, f'watch Miko {module} traces'):
            continue
        replay = work / (module + '-replay')
        if checked(module + '-build', ['odin', 'build', source, mode, '-vet',
                                       f'-out:{replay}']).returncode != 0:
            continue
        checked(module + '-replay', [replay, *witnessed])
        if module == 'driver':
            for mutant in ('--mutate-reaps', '--mutate-correlation'):
                r = run('watch-miko-' + mutant[2:], list(map(str, [replay, mutant, *witnessed])), env)
                note(r.returncode == 1 and 'mismatch' in r.stdout, 'watch Miko ' + mutant[2:])
        checked(module + '-seeded', ['quint', 'run', model, '--main', module, '--backend', 'typescript',
                                    '--invariant=safe', '--max-samples=100', '--max-steps=60',
                                    '--seed=12345', '--verbosity=1'])
