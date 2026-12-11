#!/usr/bin/env bash
set -euo pipefail
# Captures use only a bundled deterministic workflow and an isolated session store.
mkdir -p "$work/output/a-session" "$work/output/b-resume" "$work/session-workflows"
cp -R "$riela_checkout/examples/scheduled-sleep" "$work/session-workflows/"
cp -R "$riela_checkout/examples/task-handover-answer" "$work/session-workflows/"
python3 - "$work/session-workflows/scheduled-sleep/nodes/node-wait.json" <<'PY'
import json, pathlib, sys
p = pathlib.Path(sys.argv[1]); x = json.loads(p.read_text()); x['sleep']['durationMs'] = 30000; p.write_text(json.dumps(x))
PY
python3 - "$riela_bin" "$work" <<'PY'
import hashlib, json, os, pathlib, signal, sqlite3, subprocess, sys, time
riela, work = sys.argv[1], pathlib.Path(sys.argv[2])
wf = work/'session-workflows'; example = wf/'scheduled-sleep'; artifact = work/'session-artifacts'
def command(store, workflow):
    return [riela, 'workflow', 'run', workflow, '--workflow-definition-dir', str(wf), '--mock-scenario', str(wf/workflow/'mock-scenario.json'), '--session-store', str(store), '--artifact-root', str(artifact), '--working-dir', str(work/'workspace'), '--output', 'jsonl']
def capture(label, mode):
    store = work/('session-'+label); db = store/'runtime-records/runtime-message-log.sqlite'
    workflow = 'task-handover-answer' if mode == 'suspend' else 'scheduled-sleep'
    cmd = command(store, workflow)
    with (work/(label+'.jsonl')).open('wb') as out, (work/(label+'.err')).open('wb') as err:
        p = subprocess.Popen(cmd, stdout=out, stderr=err)
        if mode == 'kill':
            deadline = time.monotonic()+20
            marker = False
            while time.monotonic() < deadline and p.poll() is None:
                if db.exists():
                    try:
                        with sqlite3.connect(f'file:{db}?mode=ro', uri=True, timeout=.05) as con:
                            marker = con.execute("SELECT EXISTS(SELECT 1 FROM activity_events WHERE kind='stepStarted')").fetchone()[0] == 1
                    except sqlite3.Error: pass
                if marker:
                    p.send_signal(signal.SIGKILL); break
                time.sleep(.01)
            p.wait(timeout=10)
            if not marker or p.returncode != -signal.SIGKILL: raise RuntimeError('step-started SIGKILL capture failed')
        else:
            p.wait(timeout=45)
    if not db.exists(): raise RuntimeError(f'{label}: no database')
    sid = workflow+'-session-1'
    status = subprocess.run([riela,'session','status',sid,'--session-store',str(store),'--output','json'],capture_output=True,text=True,check=True)
    progress = subprocess.run([riela,'session','progress',sid,'--session-store',str(store),'--output','json'],capture_output=True,text=True,check=True)
    wal = pathlib.Path(str(db)+'-wal'); shm = pathlib.Path(str(db)+'-shm')
    presence = {'wal_present':wal.exists(), 'wal_bytes':wal.stat().st_size if wal.exists() else 0, 'shm_present':shm.exists(), 'shm_bytes':shm.stat().st_size if shm.exists() else 0}
    # The CLI holds a consistent read snapshot and incorporates committed WAL frames in the dump.
    version = int(subprocess.check_output(['sqlite3',str(db),'PRAGMA user_version;'],text=True).strip())
    outdir = work/'output'/('a-session' if label == 'completed' else 'b-resume')
    name = 'gen'+str(version) if label == 'completed' else label
    dump = subprocess.check_output(['sqlite3',str(db),'.dump'],text=True)
    (outdir/(name+'.sql')).write_text(dump+'\nPRAGMA user_version = '+str(version)+';\n')
    metadata = {'session_id':sid,'generation':version,'capture':mode,'exit_status':p.returncode,'presence':presence,'status':json.loads(status.stdout),'progress':json.loads(progress.stdout)}
    metadata_json = json.dumps(metadata,indent=2,sort_keys=True)
    for temp in (str(work), str(work.resolve())): metadata_json = metadata_json.replace(temp, '<TEMP>')
    (outdir/(name+'.json')).write_text(metadata_json+'\n')
    return version
# A completed store uses a short sleep so capture stays bounded.
p = example/'nodes/node-wait.json'; node = json.loads(p.read_text()); node['sleep']['durationMs'] = 50; p.write_text(json.dumps(node))
version = capture('completed','complete')
node['sleep']['durationMs'] = 100; p.write_text(json.dumps(node))
capture('suspended','suspend')
node['sleep']['durationMs'] = 30000; p.write_text(json.dumps(node))
capture('killed','kill')
provenance = {'riela_binary_sha256':hashlib.sha256(pathlib.Path(riela).read_bytes()).hexdigest(), 'riela_commit':subprocess.check_output(['git','-C',os.environ['riela_checkout'],'rev-parse','HEAD'],text=True).strip(), 'capture_script_sha256':hashlib.sha256((pathlib.Path(os.environ['root'])/'scripts/interop/scenarios/session.sh').read_bytes()).hexdigest(), 'fixtures':{str(p.relative_to(work/'output')):hashlib.sha256(p.read_bytes()).hexdigest() for p in sorted((work/'output').glob('*/*.sql'))}, 'riela_version':subprocess.check_output([riela,'--version'],text=True).strip(), 'produced_generation':version, 'generation_12':'not produced by installed Riela; no generation override available', 'sql_dump':'SQLite SQL dump preserves the committed logical state including WAL frames and is reviewable; binary database and transient WAL/SHM are not portable immutable fixtures.', 'wal_shm':'presence and byte sizes recorded before dump', 'suspended':'bundled task-handover-answer mock suspends at the plan step', 'killed':'SIGKILL after persisted stepStarted marker', 'riela_resumes_noko':'superseded by D25: Riela cannot read generation 14'}
for d in ['a-session','b-resume']:
    (work/'output'/d/'provenance.json').write_text(json.dumps(provenance,indent=2,sort_keys=True)+'\n')
PY
