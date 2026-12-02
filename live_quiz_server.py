#!/usr/bin/env python3
"""勉強会用リアルタイム回答ツールの中継サーバー（Python版）。

Windows のノートPCでは live_quiz_server.ps1（PowerShell版、導入不要）を使う。
この Python 版は Mac での練習・確認用で、通信の仕様は PowerShell 版と同じ。

中継サーバーは出題や集計の判断をしない。講師画面（/host）が送った表示内容を
参加者に配り、参加者の回答を受け取って講師画面へ渡すだけである。
回答や表示内容はメモリー上にだけ置き、外部のサービスへは送らない。

使い方:
    python3 live_quiz_server.py              # 8000番（使用中なら8001〜8010）で起動
    python3 live_quiz_server.py --port 8080
    python3 live_quiz_server.py --no-browser # 講師画面を自動で開かない
"""
import argparse
import base64
import json
import os
import re
import secrets
import socket
import sys
import threading
import time
import webbrowser
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlsplit

VERSION = "1.0"
ROOT = Path(__file__).resolve().parent
WEB = ROOT / "web"
SETS = ROOT / "sets"

PID_RE = re.compile(r"^[A-Za-z0-9_-]{8,40}$")
MAX_ANSWER_BYTES = 4096
MAX_STATE_BYTES = 1_000_000
MAX_EVENTS = 100_000
MAX_EVENTS_PER_RESPONSE = 2000
MAX_SET_FILES = 50
MAX_SET_BYTES = 1_000_000
ONLINE_SECONDS = 15
RATE_WINDOW = 10.0
RATE_LIMIT = 20  # 1人あたり10秒に20回まで回答を受け付ける
HOST_NAMES = {"localhost", "127.0.0.1", "[::1]"}
CSP = ("default-src 'self'; script-src 'self' 'unsafe-inline'; style-src 'self' 'unsafe-inline'; "
       "img-src 'self' data:; connect-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'")


class Relay:
    """講師画面と参加者のあいだで、表示内容と回答を受け渡す。"""

    def __init__(self):
        self.lock = threading.Lock()
        self.boot = secrets.token_hex(4)
        self.state = None  # 講師画面が送った表示内容（JSON文字列のまま保持）
        self.version = 0
        self.events = []  # (seq, pid, t_ms, base64本文)
        self.seq = 0
        self.seen = {}  # pid -> 最後に表示内容を取りに来た時刻
        self.rate = {}  # pid -> [時間枠の開始, 回数]

    def touch(self, pid):
        now = time.monotonic()
        with self.lock:
            if pid in self.seen or len(self.seen) < 5000:
                self.seen[pid] = now

    def online(self):
        now = time.monotonic()
        with self.lock:
            return sum(1 for t in self.seen.values() if now - t < ONLINE_SECONDS)

    def add_answer(self, pid, body):
        now = time.monotonic()
        with self.lock:
            window = self.rate.get(pid)
            if window is None or now - window[0] > RATE_WINDOW:
                window = [now, 0]
                self.rate[pid] = window
            if window[1] >= RATE_LIMIT:
                return None, "too_many"
            if len(self.events) >= MAX_EVENTS:
                return None, "full"
            window[1] += 1
            self.seq += 1
            self.events.append((self.seq, pid, int(time.time() * 1000), base64.b64encode(body).decode("ascii")))
            return self.seq, None

    def events_since(self, since):
        with self.lock:
            # seq は 1 から連番なので、位置で切り出せる
            start = max(0, since - (self.events[0][0] - 1)) if self.events else 0
            chunk = self.events[start:start + MAX_EVENTS_PER_RESPONSE]
            more = start + len(chunk) < len(self.events)
            return chunk, self.seq, more

    def set_state(self, text):
        with self.lock:
            self.state = text
            self.version += 1
            return self.version

    def get_state(self):
        with self.lock:
            return self.version, self.state


RELAY = Relay()
INFO = {"port": 0, "addrs": []}


def lan_addresses():
    """参加者に案内するIPv4アドレスの候補を返す。"""
    found = []
    for target in ("8.8.8.8", "10.255.255.255"):
        try:
            with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
                s.connect((target, 80))  # UDPのconnectはパケットを送らない
                found.append(s.getsockname()[0])
        except OSError:
            pass
    try:
        for info in socket.getaddrinfo(socket.gethostname(), None, socket.AF_INET):
            found.append(info[4][0])
    except OSError:
        pass
    result = []
    for ip in found:
        if ip.startswith(("127.", "169.254.", "0.")) or ip in result:
            continue
        result.append(ip)
    return result


def json_bytes(obj):
    return json.dumps(obj, ensure_ascii=False, separators=(",", ":")).encode("utf-8")


class Handler(BaseHTTPRequestHandler):
    server_version = "LiveQuiz/" + VERSION
    sys_version = ""
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):  # 定期的な問い合わせが多いので記録しない
        pass

    # ---- 共通 ----
    def send_body(self, code, body, ctype):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Referrer-Policy", "no-referrer")
        if ctype.startswith("text/html"):
            self.send_header("Content-Security-Policy", CSP)
        self.send_header("Connection", "close")
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)
        self.close_connection = True

    def send_json(self, code, obj):
        self.send_body(code, json_bytes(obj), "application/json; charset=utf-8")

    def send_raw_json(self, text):
        self.send_body(200, text.encode("utf-8"), "application/json; charset=utf-8")

    def send_file(self, path):
        try:
            data = path.read_bytes()
        except OSError:
            self.send_json(500, {"error": "file_missing", "file": path.name})
            return
        self.send_body(200, data, "text/html; charset=utf-8")

    def is_host(self):
        """講師用の操作は、サーバーを起動したPC自身からの接続だけに許す。"""
        if self.client_address[0] not in ("127.0.0.1", "::1", "::ffff:127.0.0.1"):
            return False
        host = (self.headers.get("Host") or "").strip().lower()
        if host.startswith("["):
            name = host.split("]")[0] + "]"
        else:
            name = host.split(":")[0]
        return name in HOST_NAMES

    def read_body(self, limit):
        try:
            length = int(self.headers.get("Content-Length") or "0")
        except ValueError:
            return None, 400
        if length < 0:
            return None, 400
        if length > limit:
            return None, 413
        return self.rfile.read(length) if length else b"", None

    def query(self):
        parts = urlsplit(self.path)
        q = parse_qs(parts.query)
        return parts.path, {k: v[0] for k, v in q.items()}

    # ---- GET ----
    def do_HEAD(self):
        self.do_GET()

    def do_GET(self):
        path, q = self.query()
        if path in ("/", "/join", "/index.html"):
            self.send_file(WEB / "join.html")
        elif path == "/host":
            if self.is_host():
                self.send_file(WEB / "host.html")
            else:
                self.send_body(403, FORBIDDEN_HTML, "text/html; charset=utf-8")
        elif path == "/api/state":
            pid = q.get("pid", "")
            if PID_RE.match(pid):
                RELAY.touch(pid)
            version, state = RELAY.get_state()
            if q.get("v") == str(version) and q.get("b") == RELAY.boot:
                self.send_raw_json('{"v":%d,"boot":"%s","same":1}' % (version, RELAY.boot))
            else:
                self.send_raw_json('{"v":%d,"boot":"%s","state":%s}' % (version, RELAY.boot, state or "null"))
        elif path == "/api/events":
            if not self.is_host():
                self.send_json(403, {"error": "host_only"})
                return
            try:
                since = max(0, int(q.get("since", "0")))
            except ValueError:
                since = 0
            chunk, last, more = RELAY.events_since(since)
            self.send_json(200, {
                "boot": RELAY.boot, "last": last, "more": more, "online": RELAY.online(),
                "events": [{"s": s, "p": p, "t": t, "b": b} for s, p, t, b in chunk],
            })
        elif path == "/api/info":
            if not self.is_host():
                self.send_json(403, {"error": "host_only"})
                return
            self.send_json(200, {"boot": RELAY.boot, "port": INFO["port"], "addrs": lan_addresses() or INFO["addrs"],
                                 "server": "python", "version": VERSION})
        elif path == "/api/sets":
            if not self.is_host():
                self.send_json(403, {"error": "host_only"})
                return
            items = []
            files = sorted(SETS.glob("*.json"))[:MAX_SET_FILES] if SETS.is_dir() else []
            for f in files:
                try:
                    data = f.read_bytes()
                except OSError:
                    continue
                if len(data) > MAX_SET_BYTES:
                    items.append({"file": f.name, "error": "too_large"})
                    continue
                items.append({"file": f.name, "b": base64.b64encode(data).decode("ascii")})
            self.send_json(200, {"sets": items})
        elif path == "/favicon.ico":
            self.send_body(204, b"", "text/plain")
        else:
            self.send_json(404, {"error": "not_found"})

    # ---- POST ----
    def do_POST(self):
        path, q = self.query()
        if self.headers.get("X-LQ") != "1":
            self.send_json(403, {"error": "missing_header"})
            return
        if path == "/api/answer":
            pid = q.get("pid", "")
            if not PID_RE.match(pid):
                self.send_json(400, {"error": "bad_pid"})
                return
            body, err = self.read_body(MAX_ANSWER_BYTES)
            if err:
                self.send_json(err, {"error": "bad_body"})
                return
            seq, problem = RELAY.add_answer(pid, body)
            if problem == "too_many":
                self.send_json(429, {"error": "too_many"})
            elif problem:
                self.send_json(503, {"error": problem})
            else:
                RELAY.touch(pid)
                self.send_json(200, {"ok": 1, "seq": seq})
        elif path == "/api/state":
            if not self.is_host():
                self.send_json(403, {"error": "host_only"})
                return
            body, err = self.read_body(MAX_STATE_BYTES)
            if err:
                self.send_json(err, {"error": "bad_body"})
                return
            try:
                text = body.decode("utf-8")
                json.loads(text)
            except (UnicodeDecodeError, ValueError):
                self.send_json(400, {"error": "bad_json"})
                return
            self.send_json(200, {"ok": 1, "v": RELAY.set_state(text)})
        else:
            self.send_json(404, {"error": "not_found"})

    def do_OPTIONS(self):  # 他のサイトからの呼び出し（CORS）には応じない
        self.send_json(405, {"error": "method_not_allowed"})


FORBIDDEN_HTML = """<!DOCTYPE html><html lang="ja"><head><meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1"><title>講師画面</title></head>
<body style="font-family:sans-serif;max-width:40em;margin:3em auto;padding:0 16px;line-height:1.8">
<h1 style="font-size:1.3em">講師画面は、サーバーを起動したPCでだけ開けます</h1>
<p>サーバーを起動したPCのブラウザーで <code>http://localhost:ポート番号/host</code> を開いてください。</p>
<p>参加する方は、このアドレスの末尾の <code>/host</code> を消して開き直してください。</p>
</body></html>""".encode("utf-8")


class Server(ThreadingHTTPServer):
    daemon_threads = True
    # Mac・Linux では再起動直後も同じポートで起動できるようにする。
    # Windows では別のプログラムとポートを共有してしまうため使わない。
    allow_reuse_address = os.name != "nt"
    request_queue_size = 64


def start_server(port, tries=11):
    last = None
    for p in range(port, port + tries):
        try:
            return Server(("0.0.0.0", p), Handler), p
        except OSError as e:
            last = e
    raise SystemExit(f"ポート {port}〜{port + tries - 1} がすべて使用中のため起動できません（{last}）")


def main():
    ap = argparse.ArgumentParser(description="勉強会用リアルタイム回答ツール（中継サーバー・Python版）")
    ap.add_argument("--port", type=int, default=8000)
    ap.add_argument("--no-browser", action="store_true", help="講師画面を自動で開かない")
    args = ap.parse_args()

    for f in (WEB / "host.html", WEB / "join.html"):
        if not f.exists():
            raise SystemExit(f"{f} が見つかりません。フォルダーの構成を確かめてください。")

    httpd, port = start_server(args.port)
    INFO["port"] = port
    INFO["addrs"] = lan_addresses()
    host_url = f"http://localhost:{port}/host"
    print("=" * 62)
    print(" リアルタイム回答ツール（Python版）を起動しました")
    print("=" * 62)
    print(f" 講師画面（このPCで開く）: {host_url}")
    if INFO["addrs"]:
        for ip in INFO["addrs"]:
            print(f" 参加用アドレス           : http://{ip}:{port}/")
    else:
        print(" 参加用アドレス: ネットワークに接続していないため表示できません")
    print(" 終了するには、この画面で Ctrl+C を押してください。")
    print("-" * 62)
    sys.stdout.flush()
    if not args.no_browser:
        threading.Timer(0.6, lambda: webbrowser.open(host_url)).start()
    try:
        httpd.serve_forever(poll_interval=0.5)
    except KeyboardInterrupt:
        pass
    finally:
        httpd.server_close()
        print("\n終了しました。")


if __name__ == "__main__":
    main()
