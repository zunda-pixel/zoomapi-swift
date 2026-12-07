"""Synthetic HTTP/WebSocket echo fixture. Never connects to Zoom."""

import base64
import hashlib
import json
import struct
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit


class LoopbackServer(ThreadingHTTPServer):
    request_queue_size = 128


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def do_POST(self):
        assert self.path == "/api/v1/wc/info"
        assert self.headers["Content-Type"] == "application/x-www-form-urlencoded"
        body = self.rfile.read(int(self.headers["Content-Length"]))
        fields = {k: v[0] for k, v in parse_qs(body.decode(), keep_blank_values=True).items()}
        data = json.dumps({"status": True, "result": fields}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def read_exact(self, size):
        data = self.rfile.read(size)
        if len(data) != size:
            raise EOFError("WebSocket disconnected")
        return data

    def send_frame(self, opcode, data):
        size = len(data)
        header = bytes([0x80 | opcode])
        if size < 126:
            header += bytes([size])
        elif size < 65536:
            header += bytes([126]) + struct.pack("!H", size)
        else:
            header += bytes([127]) + struct.pack("!Q", size)
        self.wfile.write(header + data)
        self.wfile.flush()

    def do_GET(self):
        path = urlsplit(self.path).path
        query = parse_qs(urlsplit(self.path).query)
        assert path in ["/rwg", "/malformed", "/session", "/reject", "/timeout", "/leave-ack", "/leave-close", "/kicked", "/binary-heartbeat", "/waiting", "/admitted", "/inplace", "/roster", "/unsupported-media", "/handshake-delay", "/upgrade-eof", "/upgrade-response-eof"]
        if path == "/upgrade-eof":
            self.close_connection = True
            return
        if path == "/handshake-delay":
            time.sleep(2)
            self.close_connection = True
            return
        key = self.headers["Sec-WebSocket-Key"]
        accept = base64.b64encode(
            hashlib.sha1((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode()).digest()
        ).decode()
        self.send_response(101)
        self.send_header("Upgrade", "websocket")
        self.send_header("Connection", "Upgrade")
        self.send_header("Sec-WebSocket-Accept", accept)
        self.end_headers()
        self.connection.settimeout(10)
        if path == "/upgrade-response-eof":
            self.close_connection = True
            return
        if path == "/malformed":
            self.send_frame(1, b"not JSON")
        if path not in ["/rwg", "/timeout", "/malformed"]:
            self.send_frame(1, b'{"evt":0,"seq":0}')
            self.send_frame(1, b'{"evt":0,"body":{"status":"READY"}}')
        try:
            while True:
                first, second = self.read_exact(2)
                opcode = first & 15
                assert first & 0x80, "Fixture expects complete frames"
                assert second & 0x80, "Clients must mask frames"
                size = second & 127
                if size == 126:
                    size = struct.unpack("!H", self.read_exact(2))[0]
                elif size == 127:
                    size = struct.unpack("!Q", self.read_exact(8))[0]
                assert size <= 65536
                mask = self.read_exact(4)
                data = bytes(b ^ mask[i % 4] for i, b in enumerate(self.read_exact(size)))
                if opcode == 8:
                    self.send_frame(8, data)
                    break
                if opcode == 9:
                    self.send_frame(10, data)
                    continue
                if opcode == 2 and path == "/binary-heartbeat":
                    assert data == bytes([0, 0, 0, 0, 14, 33, 22, 11])
                    self.send_frame(1, b'{"evt":4098,"body":{"res":0}}')
                    continue
                assert opcode == 1
                message = json.loads(data)
                if message.get("evt") == 12303 and path == "/roster":
                    assert message["body"] in [
                        {"subInfoList": [{"id": 2048, "size": 2, "bOn": False}]},
                        {"subInfoList": [{"id": 2048, "size": 2, "bOn": False}, {"id": 4096, "size": 2, "bOn": False}]},
                    ]
                    continue
                if message.get("evt") == 12305 and path == "/roster":
                    assert message["body"] == {"subIDList": [{"id": 2048}]}
                    continue
                if message.get("evt") == 4370 and path == "/inplace":
                    assert message == {"evt": 4370, "seq": 3}
                    self.send_frame(1, b'{"evt":4098,"body":{"res":0,"userID":2048,"conID":"admitted-connection"}}')
                    self.send_frame(1, b'{"evt":7942,"body":{"bHold":false}}')
                    continue
                if message.get("evt") == 4301:
                    assert message["body"] == {"sign": "synthetic-token"}
                    if path == "/unsupported-media":
                        self.send_frame(1, b'{"evt":4098,"body":{"res":0,"useWBVideo":false,"useWBAudio":false}}')
                        continue
                    if path == "/roster":
                        name = base64.urlsafe_b64encode("ロボット🧪".encode()).decode().rstrip("=")
                        self.send_frame(1, b'{"evt":4098,"body":{"res":0,"userID":1024}}')
                        self.send_frame(1, json.dumps({"evt": 7937, "body": {"add": [{"id": 1024}, {"id": 2048, "dn2": name, "bVideoOn": True}, {"id": 3072}]}}).encode())
                        self.send_frame(1, b'{"evt":7937,"body":{"update":[{"id":2048,"muted":true}]}}')
                        self.send_frame(1, b'{"evt":7937,"body":{"remove":[{"id":3072}]}}')
                        self.send_frame(1, b'{"evt":16129,"body":{"id":2048,"bVideoOn":false}}')
                        self.send_frame(1, b'{"evt":16129,"body":{"id":4097,"bVideoOn":true}}')
                        self.send_frame(1, b'{"evt":7942,"body":{"bHold":false}}')
                        continue
                    if path == "/inplace":
                        assert query == {"clientCapsEx": ["2"]}
                        self.send_frame(1, b'{"evt":4098,"body":{"res":0,"userID":1024,"conID":"waiting-connection"}}')
                        self.send_frame(1, b'{"evt":7937,"body":{"add":[{"id":1024,"bHold":true}]}}')
                        self.send_frame(1, b'{"evt":7942,"body":{"bHold":false}}')
                        self.send_frame(1, b'{"evt":7939,"body":{"reason":5,"subReason":1}}')
                        continue
                    if path in ["/waiting", "/admitted"]:
                        self.send_frame(1, json.dumps({"evt": 4098, "body": {"res": 0, "userID": 1024, "conID": "synthetic-media-token", "mn": "123456789", "svcUrl": "rwg.zoom.us"}}).encode())
                        self.send_frame(1, json.dumps({"evt": 7937, "body": {"add": [{"id": 1024, "bHold": path == "/waiting"}]}}).encode())
                        continue
                    if path == "/binary-heartbeat":
                        self.send_frame(2, bytes([0, 0, 0, 0, 14, 33, 22, 11]))
                        continue
                    self.send_frame(1, json.dumps({"evt":4098,"body":{"res": 103003 if path == "/reject" else 0}}).encode())
                    continue
                if message.get("evt") == 4103 and path in ["/session", "/kicked", "/binary-heartbeat", "/waiting", "/admitted", "/inplace", "/roster", "/unsupported-media"]:
                    self.send_frame(1, json.dumps({"evt":7939,"body":{"reason":7 if path == "/kicked" else 1,"subReason":0}}).encode())
                    continue
                if message.get("evt") == 4103 and path == "/leave-ack":
                    self.send_frame(1, b'{"evt":4104,"body":{"res":0}}')
                    continue
                if message.get("evt") == 4103 and path == "/leave-close":
                    self.send_frame(8, struct.pack("!H", 1000))
                    break
                self.send_frame(1, data)
                if message.get("evt") == 4103:
                    self.send_frame(2, bytes([0, 1, 255]))
        except (EOFError, ConnectionError, TimeoutError):
            pass
        self.close_connection = True


if __name__ == "__main__":
    server = LoopbackServer(("127.0.0.1", 0), Handler)
    print(server.server_port, flush=True)
    server.serve_forever()
