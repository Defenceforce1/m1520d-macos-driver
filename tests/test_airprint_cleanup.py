"""Exercise the after-removal helper in a private home with no system commands for administration."""
import os
from pathlib import Path
import plistlib
import subprocess
import tempfile

LABEL = "io.github.m1520d.airprint.print"
QUEUE = "Lenovo_M1520D_Native"
STUBS = r"""
id() { echo 501; }
stat() { echo 501; }
pkgutil() { [ -f "$HOME/receipt" ] || return 1; cat "$HOME/receipt"; }
lpstat() {
    case "$1" in
      -v) [ -f "$HOME/route" ] || return 1; cat "$HOME/route" ;;
      -W) [ ! -f "$HOME/unreadable" ] || return 1; if [ -f "$HOME/busy" ]; then echo job; fi ;;
      -e) echo Other ;;
      *) exit 9 ;;
    esac
}
launchctl() {
    case "$1:$2" in
      print:gui/501) return 0 ;;
      print:gui/501/io.github.m1520d.airprint.print) [ -f "$HOME/live" ] || return 1; cat "$HOME/live" ;;
      bootout:gui/501/io.github.m1520d.airprint.print) unlink "$HOME/live" ;;
      *) exit 9 ;;
    esac
}
mock_admin() {
    case "$*" in
      -v) [ ! -f "$HOME/denied" ] ;;
      "/usr/sbin/lpadmin -x Lenovo_M1520D_Native") unlink "$HOME/route"; unlink "$ppd" ;;
      "/bin/unlink $scanner"|"/bin/unlink $icon") unlink "$2" ;;
      "/usr/sbin/pkgutil --forget io.github.m1520d.settings") unlink "$HOME/receipt" ;;
      *) exit 9 ;;
    esac
}
"""
with tempfile.TemporaryDirectory() as tmp:
    home = Path(tmp).resolve()
    app = home/"Applications/M1520D.app"
    scanner = home/"Library/Image Capture/Devices/io.github.m1520d.settings.ica.app"
    icon = home/"Library/Printers/io.github.m1520d.settings.icns"
    pdf = home/"Library/PDF Services/M1520D 本次打印.app"
    agent = home/f"Library/LaunchAgents/{LABEL}.plist"
    folder = home/"Library/Application Support/M1520D AirPrint"
    entry = folder/"领像 M1520D 隔空打印"
    queue = folder/"spool/queue-1"
    ppd = home/f"{QUEUE}.ppd"
    script = home/"check.sh"
    raw = Path("scripts/cleanup-airprint.sh").read_text()
    raw = raw.replace("app=/Applications/",'app="$HOME"/Applications/').replace('="/Library/', '="$HOME/Library/')
    raw = raw.replace('="/etc/cups/ppd/', '="$HOME/').replace("sudo ", "mock_admin ")
    assert 'sudo ' not in raw and '="/Library/' not in raw and '=/Applications/' not in raw
    assert '/etc/cups/' not in raw and 'mock_admin /usr/sbin/lpadmin' in raw
    script.write_text(raw.replace('export PATH LC_ALL=C', 'export PATH LC_ALL=C\n'+STUBS))
    for obj in [scanner,icon,pdf,agent,entry,app,queue/"sequence"]:
        obj.parent.mkdir(parents=True,exist_ok=True)
    (queue/"sequence").write_text("1")
    (home/"Other").write_text("unrelated")
    def fixture():
        scanner.symlink_to(app/"Contents/PlugIns/M1520D-Scanner.app")
        pdf.symlink_to(app)
        entry.symlink_to(app/"Contents/Helpers/m1520d-printer")
        icon.write_bytes(b"icns")
        ppd.write_text('*APAirPrint: True\n*ModelName: "Lenovo M1520D"\n*APScannerModulePath: "'+os.readlink(scanner)+'"\n')
        (home/"live").write_text(f"path = {agent}\n")
        (home/"route").write_text(f"用于{QUEUE}的设备：ipp://127.0.0.1:18637/ipp/print\n")
        (home/"receipt").write_text("version: 1.0.0.42\n")
        agent.write_bytes(plistlib.dumps(dict(Label=LABEL,ProgramArguments=[str(entry),"activate-shared",str(folder/"spool"),"18637"])))
    def snapshot():
        return {p:os.readlink(p) if p.is_symlink() else p.read_bytes() for p in home.rglob("*") if p.is_symlink() or p.is_file()}
    def run(*args,ok=True,unchanged=True):
        before = snapshot()
        result = subprocess.run(["/bin/sh",script,*args],env={"HOME":str(home)},capture_output=True,timeout=10)
        assert (result.returncode==0)==ok,(args,result.stdout,result.stderr)
        if unchanged:
            assert before==snapshot()
    original=snapshot()
    fixture()
    marker = queue/"000000001.out"
    marker.write_bytes(b"interrupted")
    run("--check")
    for name in ("000000001.ipp", "p1j1-001", ".partial", "000000000.out", "1.out", "000000001.out.bak"):
        f = queue/name
        f.touch()
        run("--remove",ok=False)
        f.unlink()
    link = queue/"000000002.out"
    link.symlink_to(home/"Other")
    run("--remove",ok=False)
    link.unlink()
    (home/"receipt").write_text("version: 1.0.1.44\n")
    run()
    app.mkdir()
    run("--remove",ok=False)
    app.rmdir()
    for path,bad in [(home/"route",b"device for test: usb://other"),(home/"busy",b""),(home/"unreadable",b""),
                     (queue/"job-2",b"private"),(home/"denied",b""),(home/"receipt",b"version: 0.19.11"),
                     (home/"live",b"path = /foreign"),(home/"live",f"path = {agent}\npid = 123".encode()),
                     (agent,plistlib.dumps(dict(Label="foreign"))),(ppd,b"foreign")]:
        prior=path.read_bytes() if path.exists() else None
        path.write_bytes(bad)
        run("--remove",ok=False)
        if prior is None: path.unlink()
        else: path.write_bytes(prior)
    for path in (scanner,pdf,entry):
        dest=os.readlink(path)
        path.unlink()
        path.symlink_to(home/"Other")
        run("--remove",ok=False)
        path.unlink()
        path.symlink_to(dest)
    run("--remove",unchanged=False)
    assert original==snapshot()
    run("--remove")
    fixture()
    for path in (agent,home/"live",home/"receipt",pdf): path.unlink()
    run("--remove",unchanged=False)
    assert original==snapshot()
    print("Cleanup: dry run, active App, foreign attributes and links, pending jobs, denied authorization, repeated and partial removal OK")
