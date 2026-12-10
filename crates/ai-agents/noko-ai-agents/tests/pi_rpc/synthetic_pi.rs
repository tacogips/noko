use std::{
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
};

pub fn install(dir: &Path, scenario: &str) -> PathBuf {
    let executable = dir.join("synthetic-pi");
    // JSON string escaping also produces a valid Python string literal for these names.
    let scenario = serde_json::to_string(scenario).unwrap();
    let script = format!(
        r##"#!/usr/bin/python3
import json, os, signal, sys, time
scenario = {scenario}
with open('launch.json', 'w') as f:
    json.dump({{'argv':sys.argv[1:], 'env':sorted(os.environ.keys()), 'pid':os.getpid()}}, f)
def send(value):
    print(json.dumps(value, ensure_ascii=False), flush=True)
for line in sys.stdin:
    msg = json.loads(line)
    with open('commands.jsonl','a') as f:
        f.write(json.dumps(msg) + '\n')
    command = msg['type']
    if command == 'extension_ui_response':
        continue
    if command == 'abort':
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        time.sleep(30)
        continue
    if command == 'prompt':
        if scenario == 'malformed':
            print('{{bad', flush=True); continue
        if scenario == 'oversized':
            print('x' * (1024 * 1024 + 1), flush=True); continue
        if scenario == 'exit':
            sys.exit(4)
        send({{'type':'response', 'id':msg['id'], 'command':command, 'success':True, 'data':{{'disposition':'handled' if scenario == 'handled' else 'started'}}}})
        if scenario == 'handled': continue
        if scenario in ('dialog', 'unknown_dialog'):
            method = 'confirm' if scenario == 'dialog' else 'unrecognized_method'
            send({{'type':'extension_ui_request','id':'dialog-1','method':method}})
            continue
        if scenario in ('retry_success', 'retry_failure', 'error'):
            error = {{'role':'assistant','stopReason':'error','errorMessage':'429: raw secret-token provider_error_code tpm_rate_limit_exceeded'}}
            send({{'type':'message_update','assistantMessageEvent':{{'type':'error'}}}})
            send({{'type':'message_end','message':error}})
            send({{'type':'agent_end','messages':[error]}})
            if scenario != 'error':
                send({{'type':'auto_retry_start'}})
                if scenario == 'retry_failure':
                    send({{'type':'auto_retry_end','success':False}})
                    send({{'type':'agent_settled'}})
                    continue
                message = {{'role':'assistant','stopReason':'stop','usage':{{'input':456,'output':4,'cost':{{'total':0.125,'totalFromProvider':True}}}}}}
                send({{'type':'message_update','assistantMessageEvent':{{'type':'text_delta','delta':'pong'}}}})
                send({{'type':'message_end','message':{{'role':'assistant','stopReason':'stop'}}}})
                send({{'type':'auto_retry_end','success':True}})
                send({{'type':'agent_end','messages':[message]}})
            send({{'type':'agent_settled'}})
            continue
        send({{'type':'message_update','assistantMessageEvent':{{'type':'text_delta','delta':'hello\u2028world'}}}})
        if scenario != 'cancel': send({{'type':'agent_settled'}})
    else:
        send({{'type':'response','id':msg['id'],'command':command,'success':True,'data':{{}}}})
"##
    );
    std::fs::write(&executable, script).unwrap();
    std::fs::set_permissions(&executable, std::fs::Permissions::from_mode(0o700)).unwrap();
    executable
}
