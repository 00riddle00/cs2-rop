"""Extract only the Mirage and Dust2 demos from the test archives, as <name>_test.dem."""
import glob, re, sys, time
from pathlib import Path
from unrar.cffi import rarfile
src = Path.home() / "mnt/cs2-rop/demos/testdemos"
done = []
T0 = time.time(); BUDGET = float(sys.argv[1]) if len(sys.argv) > 1 else 150
for f in sorted(glob.glob(str(src / "*.rar"))):
    rf = rarfile.RarFile(f)
    for i in rf.infolist():
        if not re.search(r"-(mirage|dust2)\.dem$", i.filename):
            continue
        out = src / (Path(i.filename).stem + "_test.dem")
        if out.exists() and out.stat().st_size == i.file_size:
            print("skip (exists)", out.name, flush=True); continue
        if out.exists():
            print("NAME CLASH, size differs:", out.name, Path(f).name, flush=True); sys.exit(1)
        if time.time() - T0 > BUDGET:
            print("BUDGET", flush=True); sys.exit(0)
        t = time.time()
        tmp = out.with_suffix(".part")
        with open(tmp, "wb") as fh:
            fh.write(rf.read(i.filename))
        tmp.rename(out)
        print(f"ok {out.name} {i.file_size/1e6:.0f} MB {time.time()-t:.0f}s  <- {Path(f).name}", flush=True)
print("DONE", flush=True)
