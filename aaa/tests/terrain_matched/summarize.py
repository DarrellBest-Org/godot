"""Summarize raw per-frame data, preserving all runs instead of selecting best-of."""
import json, math, statistics, sys
from pathlib import Path

METRICS=("frameMs", "cpuStep", "renderCpuMs", "gpuMs", "drawCalls", "primitives", "memMB", "vramMB", "pending")
def stats(xs):
    xs=sorted(xs)
    n=len(xs)
    return {"median":statistics.median(xs), "p95":xs[math.ceil(.95*n)-1],
            "p99":xs[math.ceil(.99*n)-1], "max":xs[-1]}

def summarize(path):
    d=json.loads(path.read_text())
    excluded={x+i for x in d["captureFrames"] for i in (0,1)}
    kept=lambda k:[x for i,x in enumerate(d[k]) if i not in excluded]
    rows=kept("frameMs")
    return {"run":path.name, "viewport":d["viewport"], "paced":d.get("paced", False),
            "count":len(rows), "hitches_over_25_ms":sum(x>25 for x in rows),
            "capture_adjacent_frames_excluded":sorted(excluded),
            "metrics":{k:stats(kept(k)) for k in METRICS}}

if __name__ == "__main__":
    print(json.dumps([summarize(Path(p)) for p in sys.argv[1:]], indent=2))
