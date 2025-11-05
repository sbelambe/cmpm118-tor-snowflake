
# TODO: Only parsing through folders from Nov 4, fix this so that is can just be the most recent snowflake measure folder
# TODO: Add better logging
import re, sys, pathlib, datetime

# pick latest run
if len(sys.argv) > 1:
    run_dir = pathlib.Path(sys.argv[1])
else:
    run_dir = sorted(pathlib.Path(".").glob("snowflake-measure-*"))[-1]

pm = run_dir/"powermetrics.log"
marks = run_dir/"host_marks.log"

def parse_unix_marks(path):
    phases = {}
    order = []
    r = re.compile(r"^==== PHASE:([A-Z_]+) @ (\d+)\s*====$")
    with path.open() as f:
        for line in f:
            m = r.match(line.strip())
            if m:
                name, ts = m.group(1), int(m.group(2))
                phases[name] = ts
                order.append((ts, name))
    order.sort()
    return phases, order

def parse_pm_samples(path):
    hdr = re.compile(r"^\*\*\* Sampled system activity \((.*?)\)")
    cpu = re.compile(r"^CPU Power:\s+([0-9.]+)\s*mW")
    comb = re.compile(r"^Combined Power \(CPU \+ GPU \+ ANE\):\s+([0-9.]+)\s*mW")
    samples = []
    cur_ts = None
    with path.open() as f:
        for line in f:
            m = hdr.match(line)
            if m:
                tstr = m.group(1)
                if tstr.endswith(")") or tstr.endswith("("):
                    tstr = tstr
                parts = tstr.rsplit(" ", 1)
                dt = datetime.datetime.strptime(parts[0], "%a %b %d %H:%M:%S %Y")
                cur_ts = int(dt.timestamp())
                continue
            m2 = comb.match(line) or cpu.match(line)
            if m2 and cur_ts is not None:
                val = float(m2.group(1))
                samples.append((cur_ts, val))
                cur_ts = None
    return samples

phases, order = parse_unix_marks(marks)
samples = parse_pm_samples(pm)

starts = {
    "IDLE": phases.get("IDLE_START"),
    "TRIO": phases.get("TRIO_START"),
    "LOAD": phases.get("LOAD_START"),
}
end = phases.get("END")

def in_window(ts, start, stop):
    return (start is not None and stop is not None and start <= ts < stop)

acc = { "IDLE": [0.0,0], "TRIO": [0.0,0], "LOAD": [0.0,0] }

for ts, val in samples:
    if in_window(ts, starts["IDLE"], starts["TRIO"]):
        acc["IDLE"][0]+=val; acc["IDLE"][1]+=1
    elif in_window(ts, starts["TRIO"], starts["LOAD"]):
        acc["TRIO"][0]+=val; acc["TRIO"][1]+=1
    elif in_window(ts, starts["LOAD"], end):
        acc["LOAD"][0]+=val; acc["LOAD"][1]+=1

for k in ["IDLE","TRIO","LOAD"]:
    s,n = acc[k]
    mean = (s/n) if n else float('nan')
    print(f"{k}: n={n}  mean={mean:.2f} mW")

print(f"\nUsed run folder: {run_dir}")
