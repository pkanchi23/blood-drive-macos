"""Compare release executables on disposable local pairs. No Drive activity."""
from pathlib import Path
import argparse,json,tempfile,os,subprocess,statistics,time,signal
parser=argparse.ArgumentParser()
parser.add_argument("worker",type=Path)
parser.add_argument("original",type=Path,help="Original Relay.app")
parser.add_argument("--count",type=int,default=3200)
parser.add_argument("--samples",type=int,default=11)
parser.add_argument("--output",type=Path,default=Path("performance.json"))
options=parser.parse_args()
res=options.original.resolve()/"Contents/Resources"
old=[res/"Runtime/bin/python3.13","-I","-B","-S",res/"sync.py"]
previousWorker=options.original.resolve()/"Contents/MacOS/relay-worker"
if previousWorker.exists():old=[previousWorker,"sync"]
new=[options.worker.resolve(),"sync"]
N=options.count
if N<160:raise ValueError("Use at least 160 files")
def main(top):
    env={**os.environ,"HOME":str(top)}
    left=top/"Desktop";right=top/"Drive"
    def timed_out(*_):
        raise TimeoutError("Preview took more than one minute")
    signal.signal(signal.SIGALRM,timed_out)
    def call(exe,*args):
        # wait4 reports peak RSS for this worker in bytes on macOS. Use files so
        # a large preview never fills a pipe while the parent is waiting.
        with tempfile.TemporaryFile() as out, tempfile.TemporaryFile() as err:
            start=time.perf_counter_ns()
            with subprocess.Popen([*exe,*args],env=env,stdout=out,stderr=err) as proc:
                try:
                    signal.alarm(60)
                    _,status,usage=os.wait4(proc.pid,0)
                    proc.returncode=os.waitstatus_to_exitcode(status)
                except BaseException:
                    proc.kill()
                    proc.wait()
                    raise
                finally:
                    signal.alarm(0)
            ms=(time.perf_counter_ns()-start)/1e6
            cpu=1000*(usage.ru_utime+usage.ru_stime)
            out.seek(0);err.seek(0)
            raw=out.read()
            if proc.returncode:raise RuntimeError(raw[-450:],err.read()[-500:])
            return json.loads(raw.splitlines()[-1])["data"],ms,cpu,usage.ru_maxrss
    def item(root,i):
        return root/f"Folder {i%32}"/f"Report {i:04d}.txt"
    for root in (left,right):
        for d in range(32):(root/f"Folder {d}").mkdir(parents=True)
        for i in range(N):item(root,i).write_bytes((f"Notebook {i} " * 32).encode())
    tag=call(old,"link",left,right)[0]["id"]
    current=call(old,"run",tag)[0]
    assert current["same"]==N and current["errors"]==0
    ret={"count":N,"trials":options.samples,"baseline":"0.3.1" if previousWorker.exists() else "0.2.0","candidate":"0.4.0"}
    for scenario in ["unchanged","edited","rules"]:
        if scenario=="edited":
            for i in range(32):
                item(left,i).write_text("Local edit")
                item(right,i+32).write_text("Drive edit")
                item(left,i+64).write_text("Mac version")
                item(right,i+64).write_text("Drive version")
                item(left,i+96).unlink()
                item(right,i+128).unlink()
        if scenario=="rules":
            (left/".relayignore").write_text("private/\n*.scratch\n")
            for root in [left,right]:
                (root/"private").mkdir()
                (root/"private/ignore.txt").write_text("skip")
                (root/".DS_Store").write_text("skip")
                (root/"Sample.scratch").write_text("skip")
        def normalized(v):
            return (v['files'],sorted(v["rows"]),v['issues'],sorted(v['skips']),v["bytes"],v["bulk"])
        data=[[],[]]
        cpus=[[],[]]
        memory=[[],[]]
        reference=normalized(call(old,"preview",tag)[0])
        assert reference[0]==N and len(reference[1])==(0 if scenario=="unchanged" else 160) and not reference[2]
        assert reference==normalized(call(new,"preview",tag)[0])
        for i in range(options.samples):
            for j in ([0,1] if i%2==0 else [1,0]):
                facts,ms,cpu,rss=call([old,new][j],"preview",tag)
                assert normalized(facts)==reference,"preview differs"
                data[j].append(ms)
                cpus[j].append(cpu)
                memory[j].append(rss)
        a,b=[statistics.median(x) for x in data]
        c,d=[statistics.median(x) for x in cpus]
        e,f=[statistics.median(x) for x in memory]
        ret[scenario]=dict(baseline_rss_bytes=memory[0],native_rss_bytes=memory[1],baseline_peak_median=e,native_peak_median=f,baseline_cpu_ms=cpus[0],native_cpu_ms=cpus[1],baseline_cpu_median=c,native_cpu_median=d,baseline_ms=data[0],native_ms=data[1],baseline_median=a,native_median=b,reduction_percent=round(100*(1-b/a),2))
        print(scenario,round(a,2),"->",round(b,2),"ms",ret[scenario]['reduction_percent'],"% time reduction, CPU",round(c,2),"->",round(d,2),"ms, peak RSS",round(e/2**20,2),"->",round(f/2**20,2),"MiB",flush=True)
    return ret
with tempfile.TemporaryDirectory(prefix="RelaySpeed") as tmp:
    out=main(Path(tmp).resolve())
options.output.write_text(json.dumps(out,indent=2)+"\n")
