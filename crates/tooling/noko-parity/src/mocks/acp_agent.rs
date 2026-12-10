//! Generated, deterministic ACP-over-stdio test agents.
use std::{fs, io, path::Path};

use serde::{Deserialize, Serialize};

/// The agent identity advertised during initialization.
#[derive(Clone, Copy, Debug)]
pub enum AcpShape {
    Cursor,
    Kiro,
    OpenCode,
}

/// Behavior for each prompt in a synthetic agent process.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct AcpScript {
    pub text: String,
    #[serde(default)]
    pub model: Option<String>,
    pub request_permission: bool,
    pub wait_for_cancel: bool,
}

/// Install an executable ACP JSON-RPC fixture at `path`.
#[cfg(unix)]
pub fn install_agent(path: &Path, shape: AcpShape, script: &AcpScript) -> io::Result<()> {
    use std::os::unix::fs::PermissionsExt;
    let config = serde_json::json!({
        "shape": match shape { AcpShape::Cursor => "cursor", AcpShape::Kiro => "kiro", AcpShape::OpenCode => "opencode" },
        "script": script,
        "ready": path.parent().map(|root| root.join("project/agent-ready")),
    });
    // Serialize twice so the configuration is a string literal, never executable Python.
    let literal = serde_json::to_string(&config.to_string())?;
    let source = format!(
        "#!/usr/bin/env python3\nimport json, sys\nconfig = json.loads({literal})\n{AGENT_SOURCE}"
    );
    fs::write(path, source)?;
    fs::set_permissions(path, fs::Permissions::from_mode(0o755))
}

#[cfg(not(unix))]
pub fn install_agent(_path: &Path, _shape: AcpShape, _script: &AcpScript) -> io::Result<()> {
    Err(io::Error::new(
        io::ErrorKind::Unsupported,
        "ACP fixture requires Unix",
    ))
}

const AGENT_SOURCE: &str = r#"
import os
script = config['script']
if '--print' in sys.argv:
    if script['wait_for_cancel']:
        import time
        open(config['ready'], 'w', encoding='utf-8').close()
        while True:
            time.sleep(1)
    print(json.dumps({'type': 'result', 'result': script['text']}), flush=True)
    sys.exit(0)
if 'app-server' in sys.argv:
    for line in sys.stdin:
        message = json.loads(line)
        method, request_id = message.get('method'), message.get('id')
        if method == 'initialize':
            print(json.dumps({'id': request_id, 'result': {}}), flush=True)
        elif method == 'thread/start':
            print(json.dumps({'id': request_id, 'result': {'thread': {'id': 'synthetic-thread'}}}), flush=True)
        elif method == 'turn/start':
            print(json.dumps({'id': request_id, 'result': {'turn': {'id': 'synthetic-turn'}}}), flush=True)
            if script['wait_for_cancel']:
                open(config['ready'], 'w', encoding='utf-8').close()
            else:
                print(json.dumps({'method':'turn/completed','params':{'threadId':'synthetic-thread','turn':{'id':'synthetic-turn','status':'completed'}}}), flush=True)
    sys.exit(0)
if 'exec' in sys.argv:
    if script['wait_for_cancel']:
        import time
        open(config['ready'], 'w', encoding='utf-8').close()
        while True:
            time.sleep(1)
    print(json.dumps({'type':'thread.started','thread_id':'synthetic-thread'}), flush=True)
    print(json.dumps({'type':'item.completed','item':{'id':'item-1','type':'agent_message','text':script['text']}}), flush=True)
    print(json.dumps({'type':'turn.completed','usage':{'input_tokens':0,'cached_input_tokens':0,'output_tokens':0}}), flush=True)
    sys.exit(0)
pending = None
permission_id = 71001

def send(message):
    print(json.dumps(message, separators=(',', ':')), flush=True)

def reply(request_id, result):
    send({'jsonrpc': '2.0', 'id': request_id, 'result': result})

def finish(request_id):
    if script['text']:
        send({'jsonrpc': '2.0', 'method': 'session/update', 'params': {'sessionId': 'synthetic-session', 'update': {'sessionUpdate': 'agent_message_chunk', 'content': {'type': 'text', 'text': script['text']}}}})
    reply(request_id, {'stopReason': 'end_turn'})

for line in sys.stdin:
    try:
        message = json.loads(line)
    except (ValueError, TypeError):
        continue
    method = message.get('method')
    request_id = message.get('id')
    if method == 'initialize':
        reply(request_id, {'protocolVersion': 1, 'agentCapabilities': {}, 'agentInfo': {'name': 'synthetic-' + config['shape'], 'version': '1.0'}})
    elif method == 'session/new':
        model = script['model']
        result = {'sessionId': 'synthetic-session'}
        if model is not None:
            result['models'] = {'currentModelId': model, 'availableModels': [{'modelId': model, 'name': model}]}
        reply(request_id, result)
    elif method == 'session/set_model':
        reply(request_id, {})
    elif method == 'session/prompt':
        if os.environ.get('PARITY_AGENT_READY_FILE'):
            with open(os.environ['PARITY_AGENT_READY_FILE'], 'w', encoding='utf-8') as ready:
                ready.write('prompt received\n')
        if pending is not None:
            send({'jsonrpc': '2.0', 'id': request_id, 'error': {'code': -32000, 'message': 'prompt already pending'}})
        elif script['request_permission']:
            pending = request_id
            send({'jsonrpc': '2.0', 'id': permission_id, 'method': 'session/request_permission', 'params': {'sessionId': 'synthetic-session', 'toolCall': {'toolCallId': 'synthetic-tool', 'title': 'Synthetic action', 'kind': 'execute'}, 'options': [{'optionId': 'deny', 'name': 'Deny', 'kind': 'reject_once'}, {'optionId': 'allow', 'name': 'Allow', 'kind': 'allow_once'}]}})
        elif script['wait_for_cancel']:
            if os.path.isdir(os.path.dirname(config['ready'])):
                open(config['ready'], 'w', encoding='utf-8').close()
            pending = request_id
        else:
            finish(request_id)
    elif method == 'session/cancel':
        if pending is not None:
            reply(pending, {'stopReason': 'cancelled'})
            pending = None
        if request_id is not None:
            reply(request_id, {})
    elif method is None and request_id == permission_id and pending is not None:
        outcome = message.get('result', {}).get('outcome', {})
        denied = outcome.get('outcome') != 'selected' or outcome.get('optionId') != 'allow'
        if denied:
            reply(pending, {'stopReason': 'refusal'})
            pending = None
        elif not script['wait_for_cancel']:
            finish(pending)
            pending = None
    elif method is not None and request_id is not None:
        send({'jsonrpc': '2.0', 'id': request_id, 'error': {'code': -32601, 'message': 'method not found'}})
"#;
