import array, json, math, random, statistics, struct, hashlib, os
from pathlib import Path
ROOT=Path(os.environ["CITY_TERRAIN_DIR"])
data={}; digests={}
for z in range(2):
 for x in range(2):
  p=ROOT/f"x{x}z{z}"/"height.bin"
  raw=p.read_bytes(); digests[f"x{x}z{z}"]=hashlib.sha256(raw).hexdigest()
  assert struct.unpack("<4siiiiqq",raw[:36])==(b"SBH1",1,2001,2001,1000,x*2000000,z*2000000)
  a=array.array("i"); a.frombytes(raw[36:]); assert len(a)==2001**2; data[x,z]=a
def actual(x,z):
 x=max(0,min(4000,x));z=max(0,min(4000,z));tx=min(x//2000,1);tz=min(z//2000,1)
 return data[tx,tz][(z-tz*2000)*2001+x-tx*2000]*.001
seams=[]
for i in range(2001):
 for z in range(2):seams.append(abs(data[0,z][i*2001+2000]-data[1,z][i*2001]))
 for x in range(2):seams.append(abs(data[x,0][2000*2001+i]-data[x,1][i]))
def sample(x,z,diag="bilinear"):
 ix=min(max(math.floor(x),0),3999); iz=min(max(math.floor(z),0),3999); tx=x-ix;tz=z-iz
 a,b,c,d=actual(ix,iz),actual(ix+1,iz),actual(ix,iz+1),actual(ix+1,iz+1)
 if diag=="triangle":
  return a+(b-a)*tx+(c-a)*tz if tx+tz<=1 else d+(c-d)*(1-tx)+(b-d)*(1-tz)
 return (a*(1-tx)+b*tx)*(1-tz)+(c*(1-tx)+d*tx)*tz
def overview(x,z):
 gx=x/31.25; gz=z/31.25; ix=min(int(gx),127); iz=min(int(gz),127); fx=gx-ix;fz=gz-iz
 a,b,c,d=sample(ix*31.25,iz*31.25),sample((ix+1)*31.25,iz*31.25),sample(ix*31.25,(iz+1)*31.25),sample((ix+1)*31.25,(iz+1)*31.25)
 return (a*(1-fx)+b*fx)*(1-fz)+(c*(1-fx)+d*fx)*fz
def summary(v):
 v=sorted(v);return dict(n=len(v),rmse=math.sqrt(sum(x*x for x in v)/len(v)),median=statistics.median(v),p95=v[int(.95*(len(v)-1))],p99=v[int(.99*(len(v)-1))],max=v[-1])
rng=random.Random(309); diag=[]; over=[]; baseline={}
for i in range(50000):
 x=rng.uniform(0,4000);z=rng.uniform(0,4000)
 diag.append(abs(sample(x,z)-sample(x,z,"triangle")))
 over.append(abs(overview(x,z)-sample(x,z,"triangle")))
 for step in (5,10,25,50):
  ix=min(int(x//step)*step,4000-step);iz=min(int(z//step)*step,4000-step)
  tx=(x-ix)/step;tz=(z-iz)/step;a,b,c,d=actual(ix,iz),actual(ix+step,iz),actual(ix,iz+step),actual(ix+step,iz+step)
  val=a+(b-a)*tx+(c-a)*tz if tx+tz<=1 else d+(c-d)*(1-tx)+(b-d)*(1-tz)
  baseline.setdefault(step,[]).append(abs(val-sample(x,z,"triangle")))
r=dict(data_sha256=digests,seam_samples=len(seams),seam_max_mm=max(seams),diagonal_error_m=summary(diag),candidate_overview_input_error_m=summary(over),reference_regular_grid_error_m={s:summary(v) for s,v in baseline.items()},limitations="Overview input and reference regular-grid samples only; not actual rendered mesh, not visibility, no collision/performance inference.")
Path("fidelity.json").write_text(json.dumps(r,indent=2));print(json.dumps(r,indent=2))
