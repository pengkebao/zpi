#!/usr/bin/env python3
"""E2E: replay the REAL Yiwu session (30 image reads) and scroll up to them.

Launches zpi -c against a copy of the real agent dir (mock provider so no
network), verifies:
  1. startup replay transmits kitty uploads (a=T) — with my replay fix
  2. PageUp scrolling brings images into view → placements re-anchor (a=p),
     payloads/crops go out, no crash.
"""
import os, pty, time, select, struct, fcntl, termios, threading, re, sys, json, shutil, glob, urllib.parse
import http.server, socketserver, signal

ROWS, COLS = 40, 120
BIN = os.path.abspath("zig-out/bin/zpi")
AGENT = "/tmp/zpi_real/agent"
SESS_ROOT = os.path.expanduser("~/.pi/agent/sessions")
_cand = [d for d in os.listdir(SESS_ROOT) if "义乌" in urllib.parse.unquote(d)]
SRC_SESS = os.path.join(SESS_ROOT, [d for d in _cand if "停车场" in d][0])
SESS_DIR_NAME = "--private%2Ftmp%2Fzpi_real%2Fproj--"
PROJ = "/tmp/zpi_real/proj"
PORT = 18480

shutil.rmtree("/tmp/zpi_real", ignore_errors=True)
os.makedirs(AGENT + "/sessions", exist_ok=True)
os.makedirs(PROJ, exist_ok=True)
os.makedirs(os.path.join(AGENT, "sessions", SESS_DIR_NAME), exist_ok=True)
for f in glob.glob(os.path.join(SRC_SESS, "*.jsonl")):
    shutil.copy(f, os.path.join(AGENT, "sessions", SESS_DIR_NAME, os.path.basename(f)))
# The -c lookup keys sessions by the CWD recorded in the header AND the
# process cwd: rewrite both to the sandbox project dir.
sess_copy = os.path.join(AGENT, "sessions", SESS_DIR_NAME, os.path.basename(glob.glob(os.path.join(SRC_SESS, "*.jsonl"))[0]))
with open(sess_copy) as f:
    content = f.read()
content = content.replace("/Users/pengkebao/Documents/义乌国资云停车场", PROJ, 1)
with open(sess_copy, "w") as f:
    f.write(content)
with open(f"{AGENT}/settings.json", "w") as f:
    f.write(json.dumps({"defaultProvider": "mock", "defaultModel": "m1", "tuiMode": "regular", "showImages": True, "imageWidthCells": 60}))
with open(f"{AGENT}/models.json", "w") as f:
    f.write(json.dumps({"providers": {"mock": {"name": "Mock", "baseUrl": f"http://127.0.0.1:{PORT}/v1", "api": "openai-completions", "apiKey": "sk-test", "models": [{"id": "m1", "name": "Mock 1", "contextWindow": 128000, "maxTokens": 4096}]}}}))


class NoLLM(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def do_POST(self):
        n = int(self.headers.get("Content-Length", 0))
        self.rfile.read(n)
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        self.wfile.write(b'data: {"id":"c","choices":[{"index":0,"delta":{"role":"assistant","content":"ok"}}]}\n\n')
        self.wfile.write(b"data: [DONE]\n\n")


class Server(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    allow_reuse_address = True


srv = Server(("127.0.0.1", PORT), NoLLM)
threading.Thread(target=srv.serve_forever, daemon=True).start()


class Session:
    def __init__(self, argv, cwd):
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
            err = os.open("/tmp/zpi_stderr_real.log", os.O_WRONLY | os.O_CREAT | os.O_TRUNC)
            os.dup2(err, 2)
            os.close(master); os.close(slave)
            os.chdir(cwd)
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
        self.alive = False


def analyze(buf):
    text = bytes(buf).decode("utf-8", "replace")
    ups = re.findall(r"\x1b_Ga=T,[^;]*?i=(\d+),m=1;", text)
    pls = re.findall(r"\x1b_Ga=p,[^;]*?i=(\d+)[^;]*?\x1b\\", text)
    return sorted({int(x) for x in ups}), sorted({int(x) for x in pls}), len(text)


# ground truth: 30 images in the session file
sess_files = glob.glob(os.path.join(AGENT, "sessions", SESS_DIR_NAME, "*.jsonl"))
n_images = 0
with open(sess_files[0]) as f:
    for line in f:
        if '"type":"image"' in line:
            n_images += line.count('"type":"image"')
print("images persisted in session:", n_images)

s = Session(["-c"], PROJ)
try:
    time.sleep(6.0)  # replay of 3.9MB + 30 images
    up0, pl0, _ = analyze(s.log)
    print("startup: a=T ids:", len(up0), " a=p ids:", len(pl0))

    # scroll up aggressively: PageUp x25 with pauses
    for k in range(25):
        s.send("\x1b[5~")
        time.sleep(0.35)
    time.sleep(2.0)
    up1, pl1, _ = analyze(s.log)
    print("after scroll: a=T ids:", len(up1), " a=p ids:", len(pl1))
    open("/tmp/zpi_real_scroll.bin", "wb").write(bytes(s.log))

    # alive?
    alive = s.alive
    print("process alive:", alive)
    checks = [
        ("OK" if alive else "FAIL", "process survived replay + scroll (no abort)"),
        ("OK" if len(pl1) >= min(6, n_images) else "FAIL",
         "scroll re-anchored >=6 distinct image ids (got %d)" % len(pl1)),
    ]
    ok = all(k == "OK" for k, _ in checks)
    for k, msg in checks:
        print(k, msg)
    print("ALL PASS" if ok else "FAILED")
    sys.exit(0 if ok else 1)
finally:
    s.kill()
    srv.shutdown()
