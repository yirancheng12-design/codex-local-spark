#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""qwen-gate —— 本机千问 vLLM 的公平闸门（主人优先，访客受限）。

需求（用户原话）：「别人在使用的时候不能影响我这边本地的使用」。
vLLM 只有一个引擎、--max-num-seqs=4，任何人都能把它占满，所以必须在
所有模型请求的必经之路上做准入控制。本进程就是那条必经之路：

    webui / switchyard  ->  qwen-gate:8200(公平道) | :8201(主人道)  ->  vllm:8100

两条道
  8200 公平道：按身份分类。主人（admin 或 GATE_OWNER_EMAILS）不限并发、
       并且**优先于访客**取得执行权；访客最多 GATE_GUEST_MAX_CONCURRENT 个
       在跑，超出的排队等待，等不到就 429（中文提示，让位给主人）。
  8201 主人道：默认主人（供 Codex 的 /codex/v1 走），但若带来已签名的访客
       令牌（X-Qwen-Gate-Token 且 class=guest），照样降级按访客处理。

身份怎么来（可验证，不靠自觉）
  · Open WebUI 开了 ENABLE_FORWARD_USER_INFO_HEADERS + JWT 密钥后，会给每次
    上游调用带上 X-OpenWebUI-User-Jwt（HS256，含 sub/email/role）。本进程用
    同一密钥验签，验不过一律按访客（fail-closed），访客伪造不了自己是管理员。
  · Codex 侧可用 X-Qwen-Gate-Token 带同样格式的签名令牌。

只做准入与必要的收紧，不改写模型输出；除 chat/completions 外的路径原样透传。
"""
import base64
import hashlib
import hmac
import json
import logging
import os
import socket
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse

UPSTREAM_HOST = os.environ.get("GATE_UPSTREAM_HOST", "vllm")
UPSTREAM_PORT = int(os.environ.get("GATE_UPSTREAM_PORT", "8100"))
FAIR_PORT = int(os.environ.get("GATE_FAIR_PORT", "8200"))
OWNER_PORT = int(os.environ.get("GATE_OWNER_PORT", "8201"))
CODEX_PORT = int(os.environ.get("GATE_CODEX_PORT", "8202"))
JWT_SECRET = (os.environ.get("GATE_JWT_SECRET") or "").strip()
OWNER_EMAILS = {x.strip().lower() for x in
                (os.environ.get("GATE_OWNER_EMAILS") or "").replace(";", ",").split(",") if x.strip()}
OWNER_ROLES = {x.strip().lower() for x in
               (os.environ.get("GATE_OWNER_ROLES") or "admin").replace(";", ",").split(",") if x.strip()}
GUEST_MAX_CONCURRENT = int(os.environ.get("GATE_GUEST_MAX_CONCURRENT", "2"))
GUEST_QUEUE_TIMEOUT = float(os.environ.get("GATE_GUEST_QUEUE_TIMEOUT", "120"))
GUEST_MAX_TOKENS = int(os.environ.get("GATE_GUEST_MAX_TOKENS", "4096"))
GUEST_MAX_BODY_BYTES = int(os.environ.get("GATE_GUEST_MAX_BODY_BYTES", "400000"))
# Codex 访客专用道（:8202）：提示词里带工具定义，正文上限放宽，但仍然是访客配额内
CODEX_GUEST_MAX_TOKENS = int(os.environ.get("GATE_CODEX_GUEST_MAX_TOKENS", "8192"))
CODEX_GUEST_MAX_BODY_BYTES = int(os.environ.get("GATE_CODEX_GUEST_MAX_BODY_BYTES", "3000000"))
OWNER_MAX_CONCURRENT = int(os.environ.get("GATE_OWNER_MAX_CONCURRENT", "8"))
UPSTREAM_CONNECT_TIMEOUT = 10
UPSTREAM_TIMEOUT = float(os.environ.get("GATE_UPSTREAM_TIMEOUT", "900"))
BUSY_PATHS = ("/v1/chat/completions", "/v1/completions")

log = logging.getLogger("qwen-gate")


# ---------------------------------------------------------------- identity
def _b64url_decode(data):
    pad = "=" * (-len(data) % 4)
    return base64.urlsafe_b64decode(data + pad)


def _verify_jwt(token):
    """校验 Open WebUI 转发过来的 HS256 JWT；任何异常都当没有身份。"""
    if not JWT_SECRET or not token or token.count(".") != 2:
        return None
    try:
        head_b, body_b, sig_b = token.split(".")
        head = json.loads(_b64url_decode(head_b))
        if str(head.get("alg", "")).upper() != "HS256":
            return None
        want = hmac.new(JWT_SECRET.encode(), (head_b + "." + body_b).encode(),
                        hashlib.sha256).digest()
        got = _b64url_decode(sig_b)
        if not hmac.compare_digest(want, got):
            return None
        claims = json.loads(_b64url_decode(body_b))
        exp = claims.get("exp")
        if exp is not None and float(exp) < time.time():
            return None
        return claims
    except Exception:
        return None


def classify(headers, lane, peer):
    """返回 (kind, who, why)。kind 只有 'owner' / 'guest' 两种，默认访客。"""
    claims = _verify_jwt(headers.get("X-OpenWebUI-User-Jwt") or "")
    src = "owui-jwt"
    if claims is None:
        claims = _verify_jwt(headers.get("X-Qwen-Gate-Token") or "")
        src = "run-token"
    if lane == "codex":
        # Codex 访客专用道：无论令牌声称什么，一律按访客限流（fail-closed）。
        if claims is None:
            return "guest", "codex:anonymous", "Codex 访客专用道：一律按访客限流"
        codex_email = str(claims.get("email") or "").strip().lower()
        codex_who = (codex_email or str(claims.get("sub") or "unknown"))[:80]
        return "guest", "codex:" + codex_who, "Codex 访客专用道：一律按访客限流"
    if claims is None:
        if lane == "owner":
            return "owner", "lane:owner", "主人道且无可验证身份，按主人处理"
        return "guest", "anonymous", "无可验证身份，按访客处理"
    email = str(claims.get("email") or "").strip().lower()
    role = str(claims.get("role") or "").strip().lower()
    who = (email or str(claims.get("sub") or "unknown"))[:80]
    forced = str(claims.get("class") or "").strip().lower()
    if forced == "guest":
        return "guest", src + ":" + who, "令牌显式标记为访客"
    if email and email in OWNER_EMAILS:
        return "owner", src + ":" + who, "主人在白名单"
    if role and role in OWNER_ROLES:
        return "owner", src + ":" + who, "管理员角色"
    if lane == "owner" and forced != "guest":
        return "owner", src + ":" + who, "主人道内的已签名身份"
    return "guest", src + ":" + who, "普通登录用户"


# ---------------------------------------------------------------- admission
class Admission(object):
    """访客限额 + 主人优先。主人永不等访客；访客在主人排队时不开新请求。"""

    def __init__(self):
        self.cv = threading.Condition()
        self.guest_busy = 0
        self.owner_busy = 0
        self.guest_wait = 0
        self.owner_wait = 0
        self.guest_peak = 0
        self.owner_peak = 0
        self.stat = {
            "owner_admitted": 0, "guest_admitted": 0, "guest_rejected": 0,
            "guest_wait_ms_total": 0, "guest_wait_ms_max": 0,
            "owner_wait_ms_total": 0, "owner_wait_ms_max": 0,
            "owner_peak": 0, "guest_peak": 0, "clamped_max_tokens": 0,
            "rejected_too_large": 0,
        }

    def acquire(self, kind, timeout):
        t0 = time.time()
        with self.cv:
            if kind == "owner":
                while self.owner_busy >= OWNER_MAX_CONCURRENT:
                    self.owner_wait += 1
                    try:
                        self.cv.wait(5.0)
                    finally:
                        self.owner_wait -= 1
                self.owner_busy += 1
                self.owner_peak = max(self.owner_peak, self.owner_busy)
                self.stat["owner_admitted"] += 1
                wait_ms = int((time.time() - t0) * 1000)
                self.stat["owner_wait_ms_total"] += wait_ms
                self.stat["owner_wait_ms_max"] = max(self.stat["owner_wait_ms_max"], wait_ms)
                return True, wait_ms
            self.guest_wait += 1
            try:
                deadline = t0 + timeout
                while self.guest_busy >= GUEST_MAX_CONCURRENT or self.owner_wait > 0:
                    left = deadline - time.time()
                    if left <= 0:
                        self.stat["guest_rejected"] += 1
                        return False, int((time.time() - t0) * 1000)
                    try:
                        self.cv.wait(min(2.0, left))
                    except RuntimeError:
                        pass
                self.guest_busy += 1
                self.guest_peak = max(self.guest_peak, self.guest_busy)
                self.stat["guest_admitted"] += 1
                wait_ms = int((time.time() - t0) * 1000)
                self.stat["guest_wait_ms_total"] += wait_ms
                self.stat["guest_wait_ms_max"] = max(self.stat["guest_wait_ms_max"], wait_ms)
                return True, wait_ms
            finally:
                self.guest_wait -= 1

    def release(self, kind):
        with self.cv:
            if kind == "owner":
                self.owner_busy = max(0, self.owner_busy - 1)
            else:
                self.guest_busy = max(0, self.guest_busy - 1)
            self.cv.notify_all()

    def snapshot(self):
        with self.cv:
            st = dict(self.stat)
            st.update({"guest_busy": self.guest_busy, "owner_busy": self.owner_busy,
                       "guest_waiting": self.guest_wait, "owner_waiting": self.owner_wait,
                       "guest_cap": GUEST_MAX_CONCURRENT, "owner_cap": OWNER_MAX_CONCURRENT,
                       "guest_peak": self.guest_peak, "owner_peak": self.owner_peak,
                       "guest_queue_timeout": GUEST_QUEUE_TIMEOUT,
                       "guest_max_tokens": GUEST_MAX_TOKENS,
                       "guest_max_body_bytes": GUEST_MAX_BODY_BYTES,
                       "codex_port": CODEX_PORT,
                       "codex_max_tokens": CODEX_GUEST_MAX_TOKENS,
                       "codex_max_body_bytes": CODEX_GUEST_MAX_BODY_BYTES,
                       "upstream": "%s:%d" % (UPSTREAM_HOST, UPSTREAM_PORT),
                       "owner_emails": sorted(OWNER_EMAILS), "jwt": bool(JWT_SECRET)})
            n = st["guest_admitted"] or 1
            m = st["owner_admitted"] or 1
            st["guest_wait_ms_avg"] = round(st["guest_wait_ms_total"] / n, 1)
            st["owner_wait_ms_avg"] = round(st["owner_wait_ms_total"] / m, 1)
            return st


ADM = Admission()


# -------------------------------------------------------------------- proxy
HOP_BY_HOP = {"connection", "keep-alive", "proxy-authenticate", "proxy-authorization",
              "te", "trailer", "transfer-encoding", "upgrade", "content-length", "host"}
DROP_REQ = HOP_BY_HOP | {"authorization", "x-openwebui-user-jwt", "x-openwebui-user-id",
                         "x-openwebui-user-email", "x-openwebui-user-name",
                         "x-openwebui-user-role", "x-openwebui-auth-type",
                         "x-qwen-gate-token"}
DROP_RESP = HOP_BY_HOP | {"set-cookie"}
DISABLED = os.environ.get("GATE_DISABLE", "0") == "1"
START = time.time()


def _json_bytes(obj):
    return json.dumps(obj, ensure_ascii=False).encode("utf-8")


def _clamp_guest_body(raw, token_cap=None):
    """访客收紧：限制单次输出长度、n 必须为 1，避免一个人把引擎长期占死。"""
    cap = GUEST_MAX_TOKENS if token_cap is None else int(token_cap)
    try:
        obj = json.loads(raw.decode("utf-8"))
    except Exception:
        return raw, False
    if not isinstance(obj, dict):
        return raw, False
    changed = False
    if obj.get("max_completion_tokens") is not None:
        cur = obj.get("max_completion_tokens")
        if not isinstance(cur, int) or cur > cap:
            obj["max_completion_tokens"] = cap
            changed = True
    else:
        mt = obj.get("max_tokens")
        if not isinstance(mt, int) or mt > cap:
            obj["max_tokens"] = cap
            changed = True
    if obj.get("n") not in (None, 1):
        obj["n"] = 1
        changed = True
    if "user" in obj:
        del obj["user"]
        changed = True
    return (_json_bytes(obj) if changed else raw), changed


class GateHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "qwen-gate/1.0"
    lane = "fair"

    def log_message(self, fmt, *args):
        log.info("%s [%s] %s", self.address_string(), self.lane, fmt % args)

    def _send(self, code, payload, extra=None):
        body = payload if isinstance(payload, bytes) else _json_bytes(payload)
        try:
            self.send_response(code)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            for k, v in (extra or {}).items():
                self.send_header(k, str(v))
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            pass
        self.close_connection = True

    def _busy_post(self):
        if self.command != "POST":
            return False
        path = urlparse(self.path).path.rstrip("/")
        return path in BUSY_PATHS or path.endswith("/chat/completions") \
            or path.endswith("/completions")

    def do_GET(self):
        path = urlparse(self.path).path
        if path in ("/health", "/healthz"):
            return self._send(200, {"ok": True, "lane": self.lane,
                                    "upstream": "%s:%d" % (UPSTREAM_HOST, UPSTREAM_PORT)})
        if path in ("/gate/stats", "/stats", "/metrics.json"):
            st = ADM.snapshot()
            st.update({"lane": self.lane, "disabled": DISABLED,
                       "uptime_s": int(time.time() - START)})
            return self._send(200, st)
        return self._forward(None)

    def do_HEAD(self):
        return self._forward(None)

    def do_DELETE(self):
        return self._forward(None)

    def do_POST(self):
        if not self._busy_post():
            return self._forward(None)
        if "chunked" in (self.headers.get("Transfer-Encoding") or "").lower():
            return self._send(411, {"error": "闸门不支持分块请求体，请使用 Content-Length"})
        try:
            length = int(self.headers.get("Content-Length") or 0)
        except ValueError:
            return self._send(400, {"error": "Content-Length 非法"})
        if length <= 0:
            return self._send(400, {"error": "请求体为空"})
        if length > 64 * 1024 * 1024:
            return self._send(413, {"error": "请求体过大"})
        raw = self.rfile.read(length)

        kind, who, _why = classify(self.headers, self.lane, self.client_address[0])
        body_cap = CODEX_GUEST_MAX_BODY_BYTES if self.lane == "codex" else GUEST_MAX_BODY_BYTES
        token_cap = CODEX_GUEST_MAX_TOKENS if self.lane == "codex" else GUEST_MAX_TOKENS
        if kind == "guest":
            if len(raw) > body_cap:
                ADM.stat["rejected_too_large"] += 1
                return self._send(413, {"error": "提问过长：访客单次最多 %d 字节，"
                                                 "请精简后再发（本机主人不受此限制）"
                                         % body_cap},
                                  extra={"X-Gate-Class": "guest", "X-Gate-Who": who})
            raw, changed = _clamp_guest_body(raw, token_cap)
            if changed:
                ADM.stat["clamped_max_tokens"] += 1

        if DISABLED:
            return self._forward(raw, kind, who, 0, False)
        ok, wait_ms = ADM.acquire(kind, GUEST_QUEUE_TIMEOUT)
        if not ok:
            return self._send(429, {"error": "本机主人正在使用千问本地模型，访客通道已排满，"
                                             "请稍后再试（单次最多等待 %d 秒）"
                                     % int(GUEST_QUEUE_TIMEOUT), "retry_after": 15},
                              extra={"X-Gate-Class": kind, "X-Gate-Who": who,
                                     "X-Gate-Wait-Ms": wait_ms, "Retry-After": "15"})
        return self._forward(raw, kind, who, wait_ms, True)

    def _forward(self, body, kind=None, who="", wait_ms=0, holding=False):
        import http.client
        if kind is None:
            kind, who, _ = classify(self.headers, self.lane, self.client_address[0])
        conn = None
        response_started = False
        timeout = UPSTREAM_CONNECT_TIMEOUT
        try:
            headers = {}
            for k, v in self.headers.items():
                if k.lower() in DROP_REQ:
                    continue
                headers[k] = v
            headers["Host"] = "%s:%d" % (UPSTREAM_HOST, UPSTREAM_PORT)
            headers["Accept-Encoding"] = "identity"
            if body is not None:
                headers["Content-Length"] = str(len(body))
            else:
                headers.pop("Content-Length", None)
            conn = http.client.HTTPConnection(UPSTREAM_HOST, UPSTREAM_PORT, timeout=timeout)
            conn.connect()
            # Large requests may wait in the vLLM queue before sending any headers.
            timeout = UPSTREAM_TIMEOUT
            conn.sock.settimeout(timeout)
            conn.request(self.command, self.path, body=body, headers=headers)
            resp = conn.getresponse()
            chunked = resp.chunked and self.command != "HEAD"
            self.send_response(resp.status, resp.reason)
            for k, v in resp.getheaders():
                if k.lower() in DROP_RESP:
                    continue
                self.send_header(k, v)
            self.send_header("X-Gate-Class", kind)
            self.send_header("X-Gate-Wait-Ms", str(wait_ms))
            self.send_header("X-Gate-Lane", self.lane)
            self.send_header("Connection", "close")
            if chunked:
                self.send_header("Transfer-Encoding", "chunked")
            response_started = True
            self.end_headers()
            while True:
                chunk = resp.read1(65536)
                if not chunk:
                    break
                if chunked:
                    chunk = b"%x\r\n%s\r\n" % (len(chunk), chunk)
                self.wfile.write(chunk)
            if chunked:
                self.wfile.write(b"0\r\n\r\n")
        except (BrokenPipeError, ConnectionResetError):
            log.info("client gone mid-stream lane=%s class=%s", self.lane, kind)
        except socket.timeout:
            log.warning("upstream timeout after %g s lane=%s class=%s response_started=%s",
                        timeout, self.lane, kind, response_started)
            if not response_started:
                self._send(504, {"error": "本地模型响应超时（%g 秒），请重试" % timeout})
        except Exception as exc:
            log.exception("forward failed lane=%s", self.lane)
            if not response_started:
                self._send(502, {"error": "本地模型不可达：%s" % exc.__class__.__name__})
        finally:
            if holding:
                ADM.release(kind)
            if conn is not None:
                try:
                    conn.close()
                except Exception:
                    pass
            self.close_connection = True


def _serve(port, lane):
    class Lane(GateHandler):
        pass
    Lane.lane = lane
    httpd = ThreadingHTTPServer(("0.0.0.0", port), Lane)
    httpd.daemon_threads = True
    httpd.request_queue_size = 128
    log.info("listening :%d lane=%s -> %s:%d", port, lane, UPSTREAM_HOST, UPSTREAM_PORT)
    httpd.serve_forever()


def main():
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s gate %(message)s")
    if not JWT_SECRET:
        log.warning("GATE_JWT_SECRET not set: every fair-lane request is treated as guest")
    for port, lane in ((FAIR_PORT, "fair"), (OWNER_PORT, "owner"), (CODEX_PORT, "codex")):
        threading.Thread(target=_serve, args=(port, lane), daemon=True).start()
    log.info("ready fair=%d owner=%d guest_cap=%d owner_emails=%d jwt=%s",
             FAIR_PORT, OWNER_PORT, GUEST_MAX_CONCURRENT, len(OWNER_EMAILS), bool(JWT_SECRET))
    while True:
        time.sleep(3600)


if __name__ == "__main__":
    main()
