# Benchmarks an ankikobo binary in serve mode: startup, decks, next, answers, memory.
import json, os, shutil, socket, subprocess, sys, time
binary, src = sys.argv[1], sys.argv[2]
work = src + "-run"
shutil.rmtree(work, ignore_errors=True); shutil.copytree(src, work)
def req(**kw):
    s = socket.socket(socket.AF_UNIX); s.connect(work + ".sock"); f = s.makefile("rw")
    f.write(json.dumps(kw) + "\n"); f.flush(); r = json.loads(f.readline()); s.close(); return r
t0 = time.perf_counter()
p = subprocess.Popen(["taskset", "-c", "0", binary, "--dir", work, "serve", "--socket", work + ".sock"] + (["--warm"] if os.environ.get("WARM") else []), stdout=subprocess.DEVNULL)
while True:
    try: req(cmd="ping"); break
    except OSError: time.sleep(0.005)
start = (time.perf_counter() - t0) * 1000
def timed(**kw):
    t = time.perf_counter(); r = req(**kw); return r, (time.perf_counter() - t) * 1000
d, td = timed(cmd="decks")
deck = d["decks"][0]["id"]
n, tn = timed(cmd="next", deck=deck)
ts = []
hits = tries = 0
for i in range(60):
    up = (n.get("upcoming") or {}).get("card_id")
    assert not n.get("done") and "error" not in n, n
    n, t = timed(cmd="answer", deck=deck, card=n["card_id"], rating=3 if i % 3 else 1, ms=2000)
    assert "error" not in n, n
    if up: tries += 1; hits += (n.get("card_id") == up)
    ts.append(t)
u, tu = timed(cmd="undo", deck=deck)
d2, td2 = timed(cmd="decks")
st = open(f"/proc/{p.pid}/status").read()
mem = {k: v.strip() for k, v in (l.split(":", 1) for l in st.splitlines()) if k in ("VmRSS", "VmHWM", "Threads")}
req(cmd="quit"); p.wait()
ts.sort()
print(f"startup {start:.0f}ms | decks {td:.1f}ms (again {td2:.1f}) | first next {tn:.1f}ms | "
      f"look-ahead hit {hits}/{tries} | answer median {ts[len(ts)//2]:.1f}ms p95 {ts[int(len(ts)*.95)]:.1f}ms | undo {tu:.1f}ms | {mem}")
