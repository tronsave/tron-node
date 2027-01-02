#!/bin/bash
set -uo pipefail
cd "$(dirname "$0")/.."
image="tron-node-supervisor-test"
docker build -q -t "$image" - > /dev/null <<'D' || exit 1
FROM python:3.13-slim
RUN apt-get update -qq && apt-get install -y -qq --no-install-recommends curl > /dev/null
D
docker run --rm -i --memory 512m --cpus 2 -v "$PWD/scripts:/scripts:ro" "$image" python3 - <<'P'
import os, socket, subprocess, tempfile, threading, time, sys
from concurrent.futures import ThreadPoolExecutor

FAKE = '''
import http.server, json, os, signal, sys, threading, time
runs, port, plan = sys.argv[1], int(sys.argv[2]), sys.argv[3].split(",")
run = len(open(runs).read()) if os.path.exists(runs) else 0
open(runs, "a").write("x")
kind = plan[min(run, len(plan) - 1)]
def stop(*_):
    open(runs + ".term", "a").write("t")
    if "slowstop" in kind: time.sleep(5); open(runs + ".clean", "a").write("c")
    os._exit(143)
if "deaf" in kind: signal.signal(signal.SIGTERM, signal.SIG_IGN)
else: signal.signal(signal.SIGTERM, stop)
if kind == "crash": time.sleep(1); os._exit(7)
t0 = time.time()
def number():
    t = time.time() - t0
    if kind.startswith("frozen"): return 1000
    if kind.startswith("stall"): t = min(t, 5)
    if kind == "aheadonce": return 2000 if t < 17 else 900
    if kind == "slowstart": t = max(0, t - 9)
    if kind == "pause": t = t if t < 4 else max(4, t - 7)
    return 1000 + int(t)
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_): pass
    def do_POST(self):
        if kind == "slowapi" and time.time() - t0 > 4: time.sleep(4)
        if kind == "silent" and time.time() - t0 > 4: time.sleep(60)
        b = json.dumps({"block_header": {"raw_data": {"number": number(), "timestamp": int(time.time() * 1000)}}}, separators=(",", ":")).encode()
        self.send_response(200); self.end_headers(); self.wfile.write(b)
http.server.ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()
'''
d = tempfile.mkdtemp()
open(d + "/fake.py", "w").write(FAKE)

class Node:
    def __init__(self, port, plan, **env):
        self.runs, self.port = f"{d}/{port}", port
        self.env = dict(os.environ, HTTP_PORT=str(port), HEALTH_STATE_FILE=self.runs + ".state", HEALTH_STALL_SEC="3",
            WATCHDOG_POLL_SEC="1", WATCHDOG_RESTART_STALL_SEC="6", WATCHDOG_START_SEC="6", WATCHDOG_RESET_SEC="3600", WATCHDOG_STOP_SEC="3", WATCHDOG_SILENT_SEC="14")
        self.env.update(env)
        self.out = open(self.runs + ".log", "w")
        self.p = subprocess.Popen(["/scripts/node-supervisor.sh", "python3", d + "/fake.py", self.runs, str(port), plan],
            env=self.env, stdout=self.out, stderr=subprocess.STDOUT)
    def health(self):
        r = subprocess.run(["/scripts/healthcheck.sh"], env=self.env, capture_output=True, text=True)
        return r.returncode == 0, r.stdout.strip()
    def starts(self): return len(open(self.runs).read()) if os.path.exists(self.runs) else 0
    def terms(self): return len(open(self.runs + ".term").read()) if os.path.exists(self.runs + ".term") else 0
    def log(self): return open(self.runs + ".log").read()
    def until(self, want, limit):
        end = time.time() + limit
        while time.time() < end:
            if want(): return True
            time.sleep(0.3)
        return False
    def stop(self):
        self.p.terminate()
        try: return self.p.wait(8)
        except subprocess.TimeoutExpired: self.p.kill(); return "hung"

def healthy_stays(n):
    assert n.until(lambda: n.health()[0], 8)
    for _ in range(12): assert n.health()[0], n.health(); time.sleep(1)
    assert n.starts() == 1
    assert n.stop() == 143 and n.terms() == 1
def first_start_exempt(n):
    time.sleep(8); assert "starting" in n.health()[1] and n.starts() == 1, n.log()
    assert n.until(lambda: n.health()[0], 8) and n.starts() == 1
def first_start_never_restarts(n):
    time.sleep(16); assert n.starts() == 1 and not n.health()[0]
def unhealthy_before_restart(n):
    assert n.until(lambda: n.health()[0], 8)
    assert n.until(lambda: "not moved" in n.health()[1], 10) and n.starts() == 1
    assert n.until(lambda: n.health()[0], 10) and n.starts() == 1, n.log()
def one_restart_recovers(n):
    assert n.until(lambda: n.starts() == 2, 20)
    assert n.until(lambda: n.health()[0], 8); time.sleep(8); assert n.health()[0] and n.starts() == 2 and n.terms() == 1
def dead_after_two(n):
    assert n.until(lambda: "DEAD" in n.log(), 65), n.log()
    time.sleep(8); assert n.starts() == 3 and n.p.poll() is None and "dead" in n.health()[1], n.health()
    with socket.socket() as probe: assert probe.connect_ex(("127.0.0.1", n.port)) != 0
    assert n.stop() == 1
def deaf_replaced(n):
    assert n.until(lambda: n.starts() == 2 and n.health()[0], 30) and "killing it" in n.log(), n.log()
def counter_resets(n):
    assert n.until(lambda: "counter reset" in n.log(), 30), n.log()
def held(n):
    assert n.until(lambda: "not restarting" in n.log(), 20), n.log()
    time.sleep(6); assert n.starts() == 1 and n.log().count("not restarting") == 1 and not n.health()[0]
def off(n):
    assert n.p.wait(10) == 7 and n.starts() == 1
def off_stall(n):
    time.sleep(16); assert n.starts() == 1 and not n.health()[0]
def stop_during_restart(n):
    assert n.until(lambda: "stopping java" in n.log(), 20)
    assert n.stop() == "hung" and n.starts() == 1 and "killing it" not in n.log(), n.log()

def stop_waits_for_java(n):
    assert n.until(lambda: n.terms() == 1, 20)
    assert n.stop() == 0 and n.starts() == 1 and os.path.exists(n.runs + ".clean"), n.log()
def slow_api(n):
    time.sleep(25); assert n.starts() == 1 and n.terms() == 0, n.log()
def silent_api(n):
    assert n.until(lambda: n.starts() == 2, 40) and "no valid answer" in n.log(), n.log()
def held_counter(n):
    assert n.until(lambda: n.starts() == 2, 20)
    assert n.until(lambda: n.log().count("not restarting") >= 1, 25), n.log()
    time.sleep(12); assert "counter reset" not in n.log() and n.starts() == 2, n.log()

cases = [
  ("moving node stays healthy, stop reaches java", healthy_stays, "ok", {}),
  ("first start is exempt until the head moves", first_start_exempt, "slowstart", {}),
  ("first start without progress is not restarted", first_start_never_restarts, "frozen", {}),
  ("short stall is unhealthy but not restarted", unhealthy_before_restart, "pause", {"WATCHDOG_RESTART_STALL_SEC": "20"}),
  ("one restart recovers", one_restart_recovers, "stall,ok", {}),
  ("dead after two stalled restarts", dead_after_two, "stall", {}),
  ("dead after two restarts without progress", dead_after_two, "stall,frozen", {}),
  ("dead after two crashes", dead_after_two, "crash", {}),
  ("deaf java is killed and replaced", deaf_replaced, "stall-deaf,ok", {}),
  ("counter resets after a stable run", counter_resets, "stall,ok", {"WATCHDOG_RESET_SEC": "5"}),
  ("network halt does not restart", held, "stall", {"WATCHDOG_REFERENCE_URLS": "http://127.0.0.1:7001"}),
  ("unreachable references do not restart", held, "stall", {"WATCHDOG_REFERENCE_URLS": "http://127.0.0.1:1"}),
  ("reference ahead allows the restart", one_restart_recovers, "stall,ok", {"WATCHDOG_REFERENCE_URLS": "http://127.0.0.1:1, http://127.0.0.1:7002"}),
  ("watchdog off: java exit ends the container", off, "crash", {"WATCHDOG_MAX_RESTARTS": "0"}),
  ("watchdog off: stall is only reported", off_stall, "stall", {"WATCHDOG_MAX_RESTARTS": "0"}),
  ("counter does not reset when the head stops just before the mark", dead_after_two, "stall", {"WATCHDOG_RESET_SEC": "5", "WATCHDOG_RESTART_STALL_SEC": "12"}),
  ("container stop waits for a slow java shutdown", stop_waits_for_java, "stall-slowstop", {}),
  ("slow API with a moving head is not a stall", slow_api, "slowapi", {}),
  ("API without an answer is restarted after its own limit", silent_api, "silent,ok", {}),
  ("counter does not reset while the head stands still", held_counter, "stall", {"WATCHDOG_RESET_SEC": "8", "WATCHDOG_REFERENCE_URLS": "http://127.0.0.1:7003"}),
  ("container stop during a restart leaves the kill to Docker", stop_during_restart, "stall-deaf", {}),
]
refs = [subprocess.Popen(["python3", d + "/fake.py", f"{d}/ref{p}", str(p), k]) for p, k in ((7001, "frozen"), (7002, "ok"), (7003, "aheadonce"))]
time.sleep(1)
def run(i):
    name, check, plan, env = cases[i]
    n = Node(8100 + i, plan, **env)
    try: check(n); return None
    except AssertionError as e: return f"{e}\n{n.log()}"
    finally:
        if n.p.poll() is None: n.stop()
with ThreadPoolExecutor(len(cases)) as pool: results = list(pool.map(run, range(len(cases))))
for (name, *_), error in zip(cases, results): print("ok  " if error is None else "FAIL", name, "" if error is None else "\n" + error)
for r in refs: r.kill()
sys.exit(any(e is not None for e in results))
P
