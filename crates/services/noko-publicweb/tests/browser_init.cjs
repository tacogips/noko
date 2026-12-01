const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

test('Playwright initialization disables real-time transports', () => {
  const bridge = fs.readFileSync(path.join(__dirname, '../../noko-sandbox/src/browser.py'), 'utf8');
  const match = bridge.match(/INIT = """([\s\S]*?)"""/);
  assert.ok(match, 'the embedded initialization script exists');
  const context = { RTCPeerConnection: 1, webkitRTCPeerConnection: 2, WebTransport: 3, WebSocket: 4 };
  vm.runInNewContext(match[1], context);
  assert.equal(context.RTCPeerConnection, undefined);
  assert.equal(context.webkitRTCPeerConnection, undefined);
  assert.equal(context.WebTransport, undefined);
  assert.equal(context.WebSocket, undefined);
});
