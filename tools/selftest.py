#!/usr/bin/env python3
"""中継サーバーの自己テスト（Python版・PowerShell版のどちらにも使える）。

参加者が接続する前に実行すること。テスト用の表示内容を一時的に送るため、
勉強会の最中に実行すると参加者の画面が一瞬切り替わる（終了時に元へ戻す）。

    python3 tools/selftest.py              # 起動中のサーバー（ポート8000）を調べる
    python3 tools/selftest.py --port 8001
    python3 tools/selftest.py --spawn      # Python版を空いているポートで起動して調べる
"""
import argparse
import base64
import json
import secrets
import socket
import subprocess
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

TOOL = Path(__file__).resolve().parent.parent
RESULTS = []


def check(name, ok, detail=""):
    RESULTS.append(ok)
    print(f"[{'OK' if ok else 'NG'}] {name}{('：' + detail) if detail else ''}")


def request(base, method, path, body=None, headers=None, host_header=None):
    data = body if isinstance(body, (bytes, type(None))) else body.encode("utf-8")
    req = urllib.request.Request(base + path, data=data, method=method)
    for k, v in (headers or {}).items():
        req.add_header(k, v)
    if host_header:
        req.add_header("Host", host_header)
    try:
        with urllib.request.urlopen(req, timeout=5) as r:
            return r.status, r.read(), dict(r.headers)
    except urllib.error.HTTPError as e:
        return e.code, e.read(), dict(e.headers)


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def run(base):
    H = {"X-LQ": "1", "Content-Type": "application/json"}
    code, body, headers = request(base, "GET", "/")
    check("参加者画面（/）", code == 200 and "リアルタイム回答".encode() in body, f"HTTP {code}")
    check("参加者画面のセキュリティ用ヘッダー", "default-src 'self'" in headers.get("Content-Security-Policy", ""))
    code, body, _ = request(base, "GET", "/host")
    check("講師画面（/host、このPCから）", code == 200 and b"QR-BEGIN" in body, f"HTTP {code}")
    code, body, _ = request(base, "GET", "/api/info")
    info = json.loads(body) if code == 200 else {}
    check("サーバー情報（/api/info）", code == 200 and info.get("server") in ("python", "powershell"),
          f"{info.get('server')} {info.get('version')}・ポート {info.get('port')}・アドレス {', '.join(info.get('addrs') or []) or 'なし'}")
    code, body, _ = request(base, "GET", "/api/sets")
    sets = json.loads(body).get("sets", []) if code == 200 else []
    names = []
    for s in sets:
        try:
            names.append(json.loads(base64.b64decode(s["b"]).decode("utf-8"))["title"])
        except Exception:  # noqa: BLE001 - 壊れたファイルは名前だけ示す
            names.append(f"{s.get('file')}（読み込めない）")
    check("問題セット（/api/sets）", code == 200 and len(names) > 0, "、".join(names))

    # 表示内容の受け渡し（終わったら元に戻す）
    code, body, _ = request(base, "GET", "/api/state?pid=selftest0000&v=-1")
    before = json.loads(body)
    original = before.get("state")
    code, _, _ = request(base, "POST", "/api/state", json.dumps({"app": "selftest"}), {"Content-Type": "application/json"})
    check("合図のヘッダーがない送信を断る", code == 403, f"HTTP {code}")
    probe = {"app": "selftest", "text": "日本語の確認", "n": secrets.token_hex(4)}
    code, body, _ = request(base, "POST", "/api/state", json.dumps(probe, ensure_ascii=False), H)
    check("表示内容を受け取る（講師画面→サーバー）", code == 200, f"HTTP {code}")
    code, body, _ = request(base, "GET", "/api/state?pid=selftest0000&v=-1")
    got = json.loads(body)
    check("表示内容を配る（サーバー→参加者）", got.get("state") == probe)
    code, body, _ = request(base, "GET", f"/api/state?pid=selftest0000&v={got['v']}&b={got['boot']}")
    check("変化がないときは短い応答を返す", json.loads(body).get("same") == 1)

    # 回答の受け渡し
    code, body, _ = request(base, "GET", "/api/events?since=0")
    start = json.loads(body)["last"]
    pid = "selftest" + secrets.token_hex(6)
    answer = {"sid": "selftest", "qid": "Q1", "c": "A", "f": 3, "x": "記入の確認 <b>&\"'"}
    code, _, _ = request(base, "POST", "/api/answer?pid=bad!", json.dumps(answer), H)
    check("形式の違う端末IDを断る", code == 400, f"HTTP {code}")
    code, body, _ = request(base, "POST", f"/api/answer?pid={pid}", json.dumps(answer, ensure_ascii=False), H)
    check("回答を受け取る（参加者→サーバー）", code == 200 and json.loads(body).get("ok") == 1, f"HTTP {code}")
    code, body, _ = request(base, "GET", f"/api/events?since={start}")
    ev = json.loads(body)
    mine = [e for e in ev["events"] if e["p"] == pid]
    decoded = json.loads(base64.b64decode(mine[0]["b"]).decode("utf-8")) if mine else None
    check("回答を渡す（サーバー→講師画面）", decoded == answer)
    check("接続人数を数える", ev.get("online", 0) >= 1, f"{ev.get('online')}人")
    code, _, _ = request(base, "GET", "/api/events?since=0", host_header="example.com")
    check("別の名前で来た講師用の問い合わせを断る", code == 403, f"HTTP {code}")
    code, _, _ = request(base, "POST", f"/api/answer?pid={pid}", "x" * 5000, H)
    check("大きすぎる回答を断る", code == 413, f"HTTP {code}")
    flood = "flood" + secrets.token_hex(6)
    codes = [request(base, "POST", f"/api/answer?pid={flood}", "{}", H)[0] for _ in range(25)]
    check("短時間の連続送信を制限する", codes.count(429) > 0, f"25回中 {codes.count(429)}回を制限")
    code, _, _ = request(base, "OPTIONS", "/api/answer")
    check("他サイトからの事前確認（OPTIONS）に応じない", code == 405, f"HTTP {code}")
    code, _, _ = request(base, "GET", "/nothing")
    check("存在しない場所は404", code == 404, f"HTTP {code}")

    # 元の表示内容に戻す
    if original is not None:
        request(base, "POST", "/api/state", json.dumps(original, ensure_ascii=False), H)


def main():
    ap = argparse.ArgumentParser(description="中継サーバーの自己テスト")
    ap.add_argument("--port", type=int, default=8000)
    ap.add_argument("--spawn", action="store_true", help="Python版のサーバーを起動して調べる")
    args = ap.parse_args()
    proc = None
    port = args.port
    if args.spawn:
        port = free_port()
        proc = subprocess.Popen([sys.executable, str(TOOL / "live_quiz_server.py"), "--port", str(port), "--no-browser"],
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        for _ in range(50):
            try:
                urllib.request.urlopen(f"http://localhost:{port}/", timeout=1)
                break
            except OSError:
                time.sleep(0.1)
    base = f"http://localhost:{port}"
    print(f"調べるサーバー：{base}")
    try:
        run(base)
    except OSError as e:
        check("サーバーに接続する", False, str(e))
    finally:
        if proc:
            proc.terminate()
            proc.wait(timeout=5)
    ok = all(RESULTS)
    print(f"\n{sum(RESULTS)}/{len(RESULTS)} 項目が合格{'' if ok else '（不合格あり）'}")
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()
