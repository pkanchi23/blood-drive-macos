"""Cross-read v0.2 and v0.4 indexes, conflict copies, pending review IDs and backup versions."""
from pathlib import Path
import argparse, hashlib, tempfile, json, os, subprocess
parse=argparse.ArgumentParser()
parse.add_argument("worker", type=Path)
parse.add_argument("original", type=Path)
opt=parse.parse_args()
old=opt.original.resolve()/'Contents/Resources'
new=opt.worker.resolve()

def test(top):
    env={**os.environ,'HOME':str(top)}
    s=top/'Library/Application Support/RelayBackups'
    left=top/'Desktop';right=top/'Mirror'
    left.mkdir();right.mkdir()
    def call(native,*args,backup=False):
        if native:
            command=[new,"backup" if backup else "sync"]
        else:
            command=[old/"Runtime/bin/python3.13","-I","-B","-S",old/("engine.py" if backup else "sync.py")]
        out=subprocess.run([*command,*args],env=env,capture_output=True,timeout=60)
        if out.returncode: raise RuntimeError((out.stdout[-450:],out.stderr[-300:]))
        obj=[json.loads(x) for x in out.stdout.splitlines()]
        return obj[-1] if backup else obj[-1]['data']
    tag=call(False,"link",left,right)['id']
    for i in range(18):
        (left/f"Résumé {i} 🎵.txt").write_text(f"old {i}")
    (left/"memo.txt").write_text("password: example-test-only")
    one=call(False,'run',tag)
    assert one['up']==18 and one["skipped"]==1,one
    two=call(True,"run",tag)
    assert two["same"]==18 and two['errors']==0 and two["skipped"]==1,two
    (left/"Résumé 4 🎵.txt").write_text("from Mac")
    (right/"Résumé 4 🎵.txt").write_text("from Drive")
    three=call(True,"run",tag)
    assert three["conflicts"]==1 and three["count"]==19,three
    four=call(False,"run",tag)
    assert four["same"]==19 and four["skipped"]==1,four
    for i in range(8):(left/f"Résumé {i} 🎵.txt").unlink()
    five=call(False,"run",tag)
    assert five["waiting"]==8 and five["review"]
    six=call(True,"recover",tag,five["batch"])
    assert six['down']==8 and six['waiting']==0,six
    for i in range(8):(right/f"Résumé {i} 🎵.txt").unlink()
    seven=call(True,"run",tag)
    assert seven["review"] and seven["waiting"]==8,seven
    # Relay may not approve a visibly held batch. Resolve it with the
    # current explicit action before testing downgrade on a clean index.
    try: call(False,"recover",tag,seven["batch"])
    except RuntimeError: pass
    else: raise AssertionError("Legacy code applied a protected decision")
    items=seven["removals"]
    assert len(items)==8 and all(x["held"] and x["missing"]=="drive" for x in items)
    eight=call(True,"review",tag,"recover","drive",seven["batch"],*(x["id"] for x in items))
    assert eight["up"]==8 and eight["waiting"]==0,eight
    assert call(False,"run",tag)["same"]==19
    print("Shared old/new indexes, Unicode paths, cached exclusions, conflict copies and approvals passed")
    target=top/"Archive";target.mkdir()
    code=top/"My Notes";code.mkdir();(code/"note.txt").write_text("one")
    (s/"google.conf").write_text("[relay]\ntype = alias\nremote = "+str(target)+"\n")
    (s/"account.json").write_text('{"id":"compat"}')
    assert call(False,"backup",code,backup=True)["kind"]=="complete"
    assert call(True,"preview",code,backup=True)["pending"]==0
    restore=top/"Restore";restore.mkdir()
    first=call(True,"restore",code,restore,backup=True)
    assert first["kind"]=="restored" and (Path(first["path"])/"note.txt").read_text()=="one"
    (code/"note.txt").write_text("two")
    assert call(True,"backup",code,backup=True)["kind"]=="complete"
    assert call(False,"preview",code,backup=True)["pending"]==0
    assert {p.read_text() for p in target.rglob('note.txt')}=={'one','two'}
    second=call(False,"restore",code,restore,backup=True)
    assert second["kind"]=="restored" and (Path(second["path"])/"note.txt").read_text()=="two"
    print("Backup manifests, previous versions and bidirectional restores passed")

with tempfile.TemporaryDirectory(prefix="RelayInterop") as d:
    test(Path(d).resolve())
