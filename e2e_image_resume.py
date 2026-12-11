#!/usr/bin/env python3
"""E2E: resume replay restores images read BEFORE the restart.

Round 1: mock LLM makes zpi read slide-09 + slide-12 in one round (both
with kitty sequences in the live TUI). Then /quit.
Round 2: relaunch with -c (continue last session) — the transcript is
rebuilt via replaySession; BOTH images must be re-encoded (kitty a=T
again), proving the replay path restores images.
"""
import os, pty, time, select, struct, fcntl, termios, threading, re, sys, json, shutil
import http.server, socketserver, signal

ROWS, COLS = 40, 120
BIN = os.path.abspath("zig-out/bin/zpi")
AGENT = "/tmp/zpi_img4/agent"
PROJ = "/tmp/zpi_img4/proj"
IMG_A = "/tmp/zpi_img4/slide-09.jpg"
IMG_B = "/tmp/zpi_img4/slide-12.jpg"
PORT = 18479
os.makedirs(AGENT, exist_ok=True)
os.makedirs(PROJ, exist_ok=True)
shutil.copy(os.path.expanduser("~/Documents/义乌国资云停车场/pptx-build/slide-09.jpg"), IMG_A)
shutil.copy(os.path.expanduser("~/Documents/义乌国资云停车场/pptx-build/slide-12.jpg"), IMG_B)
with open(f"{AGENT}/settings.json", "w") as f:
    f.write(json.dumps({"defaultProvider": "mock", "defaultModel": "m1", "tuiMode": "regular", "showImages": True, "imageWidthCells": 60}))
with open(f"{AGENT}/models.json", "w") as f:
    f.write(json.dumps({"providers": {"mock": {"name": "Mock", "baseUrl": f"http://127.0.0.1:{PORT}/v1", "api": "openai-completions", "apiKey": "sk-test", "models": [{"id": "m1", "name": "Mock 1", "contextWindow": 128000, "maxTokens": 4096}]}}}))


class MockLLM(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def do_POST(self):
        n = int(self.headers.get("Content-Length", 0))
        body = self.rfile.read(n)
        try:
            req = json.loads(body)
        except Exception:
            req = {}
        had_tool = any(m.get("role") == "tool" for m in req.get("messages", []))
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()

        def sse(obj):
            self.wfile.write(b"data: " + json.dumps(obj).encode() + b"\n\n")
            self.wfile.flush()

        if had_tool:
            sse({"id": "c", "choices": [{"index": 0, "delta": {"role": "assistant", "content": "two images done"}}]})
            sse({"id": "c", "choices": [{"index": 0, "delta": {}}], "usage": {"prompt_tokens": 100, "completion_tokens": 10}})
            self.wfile.write(b"data: [DONE]\n\n")
            return
        args_a = json.dumps({"path": IMG_A})
        args_b = json.dumps({"path": IMG_B})
        sse({"id": "c", "choices": [{"index": 0, "delta": {"tool_calls": [
            {"index": 0, "id": "call_a", "type": "function", "function": {"name": "read", "arguments": args_a}},
            {"index": 1, "id": "call_b", "type": "function", "function": {"name": "read", "arguments": args_b}}
        ]}}]})
        sse({"id": "c", "choices": [{"index": 0, "delta": {}}], "finish_reason": "tool_calls"})
        self.wfile.write(b"data: [DONE]\n\n")


class Server(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    allow_reuse_address = True


srv = Server(("127.0.0.1", PORT), MockLLM)
threading.Thread(target=srv.serve_forever, daemon=True).start()


class Session:
    def __init__(self, argv):
        self.log = bytearray()
        self.alive = True
        env = dict(os.environ)
        env["RPI_CODING_AGENT_DIR"] = AGENT
        env["TERM"] = "xterm-256color"
        env["TERM_PROGRAM"] = "ghostty"
        master, slave = pty.openpty()
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", ROWS, COLS, 0, 0))
        pid = os.fork()
        if pid == 0:
            os.setsid()
            fcntl.ioctl(slave, termios.TIOCSCTTY, 0)
            os.dup2(slave, 0); os.dup2(slave, 1)
            stderr_log = os.open("/tmp/zpi_stderr_resume.log", os.O_WRONLY | os.O_CREAT | os.O_TRUNC)
            os.dup2(stderr_log, 2)
            os.close(master); os.close(slave)
            os.chdir(PROJ)
            os.execve(BIN, [BIN] + argv, env)
            os._exit(127)
        os.close(slave)
        self.master, self.pid = master, pid
        threading.Thread(target=self._drain, daemon=True).start()

    def _drain(self):
        while self.alive:
            r, _, _ = select.select([self.master], [], [], 0.01)
            if r:
                try:
                    self.log.extend(os.read(self.master, 65536))
                except OSError:
                    self.alive = False

    def send(self, data):
        os.write(self.master, data.encode())

    def kill(self):
        try:
            os.kill(self.pid, signal.SIGKILL)
        except Exception:
            pass


def wait_for(s, needle, timeout=30):
    deadline = time.time() + timeout
    while time.time() < deadline:
        if needle in bytes(s.log).decode("utf-8", "replace"):
            return True
        time.sleep(0.2)
    return False


checks = []
s1 = Session([])
try:
    time.sleep(2.0)
    s1.send("/read " + IMG_A + "\r")
    ok = wait_for(s1, "two images done")
    time.sleep(1.5)
    live_text = bytes(s1.log).decode("utf-8", "replace")
    open("/tmp/zpi_img4_live.bin", "wb").write(bytes(s1.log))
    live_ids = sorted({int(m.group(1)) for m in re.finditer(r"\x1b_Ga=T,f=\d+,q=\d+,C=\d+,c=\d+,r=\d+,i=(\d+),m=\d+;", live_text)})
    checks.append(("OK" if len(live_ids) == 2 else "FAIL", "live: uploaded ids %s (expect [1,2])" % live_ids))
finally:
    s1.send("/quit\r")
    time.sleep(1.0)
    s1.kill()
    s1.alive = False

s2 = Session(["-c"])
try:
    time.sleep(2.5)
    time.sleep(1.5)
    resume_text = bytes(s2.log).decode("utf-8", "replace")
    open("/tmp/zpi_img4_resume.bin", "wb").write(bytes(s2.log))
    resume_up = sorted({int(m.group(1)) for m in re.finditer(r"\x1b_Ga=T,f=\d+,q=\d+,C=\d+,c=\d+,r=\d+,i=(\d+),m=\d+;", resume_text)})
    resume_pl = sorted({int(m.group(1)) for m in re.finditer(r"\x1b_Ga=p[^;]*?i=(\d+)[^;]*?\\", resume_text)})
    checks.append(("OK" if len(resume_up) == 2 else "FAIL", "resume(-c): a=T uploads for ids %s (expect 2 images re-encoded)" % resume_up))
    checks.append(("OK" if len(resume_pl) >= 2 else "FAIL", "resume(-c): a=p placements for ids %s (expect >=2)" % resume_pl))
finally:
    s2.kill()
    s2.alive = False
    srv.shutdown()

ok = all(k == "OK" for k, _ in checks)
for k, msg in checks:
    print(k, msg)
print("ALL PASS" if ok else "FAILED")
sys.exit(0 if ok else 1)
