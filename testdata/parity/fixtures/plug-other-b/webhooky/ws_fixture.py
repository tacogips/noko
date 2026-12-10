#!/usr/bin/env python3
"""One-connection loopback WebSocket fixture for webhooky parity scenarios."""
import argparse
import base64
import hashlib
import json
import socket

parser = argparse.ArgumentParser()
parser.add_argument('--port', type=int, required=True)
parser.add_argument('--trace', required=True)
args = parser.parse_args()
with socket.socket() as listener:
    listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    listener.bind(('127.0.0.1', args.port))
    listener.listen(1)
    listener.settimeout(30)
    with listener.accept()[0] as client:
        client.settimeout(10)
        request = b''
        while b'\r\n\r\n' not in request and len(request) < 16384:
            chunk = client.recv(4096)
            if not chunk:
                raise RuntimeError('client closed before WebSocket handshake')
            request += chunk
        lines = request.split(b'\r\n')
        headers = {}
        for line in lines[1:]:
            if b':' in line:
                key, value = line.split(b':', 1)
                headers[key.strip().lower()] = value.strip()
        key = headers[b'sec-websocket-key']
        accept = base64.b64encode(hashlib.sha1(key + b'258EAFA5-E914-47DA-95CA-C5AB0DC85B11').digest())
        with open(args.trace, 'w', encoding='utf-8') as trace:
            json.dump({'request_line': lines[0].decode('ascii')}, trace)
        client.sendall(b'HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ' + accept + b'\r\n\r\n')
        payload = b'{"type":"event","id":"synthetic-1"}'
        client.sendall(bytes([0x81, len(payload)]) + payload)
        client.sendall(b'\x88\x02\x03\xe8')
