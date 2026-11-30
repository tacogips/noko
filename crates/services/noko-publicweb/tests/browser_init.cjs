const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

test('Playwright initialization disables real-time transports', () => {
  const bridge = fs.readFileSync(path.join(__dirname, '../../noko-sandbox/src/browser.py'), 'utf8');
  const match = bridge.match(/add_init_script\("""([\s\S]*?)"""\)/);
  assert.ok(match, 'the embedded initialization script exists');
  const window = { RTCPeerConnection: 1, webkitRTCPeerConnection: 2, WebTransport: 3 };
  vm.runInNewContext(match[1], { window });
  assert.equal(window.RTCPeerConnection, undefined);
  assert.equal(window.webkitRTCPeerConnection, undefined);
  assert.equal(window.WebTransport, undefined);
});
