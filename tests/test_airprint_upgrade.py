"""Rehearse RC migration with a private root, simulated scheduler and launchd."""
import os
import plistlib
import re
import shutil
import subprocess
import tempfile
from pathlib import Path
from xml.etree import ElementTree

Q = 'Lenovo_M1520D_Native'
USB = 'usb://Lenovo/M1520D?serial=MOCK01'
IPP = 'ipp://127.0.0.1:18637/ipp/print'
RC2 = 'ipp://127.0.0.1:18636/ipp/print'
UUID = '10000000-1000-1000-1000-100000000001'
OLD_UUID = '10000000-1000-1000-1000-100000000002'
ID = 'io.github.m1520d.settings'
OLD = 'io.github.m1520d.cups.airprint'

def run(*args, ok=True, **kwargs):
    p = subprocess.run(args, text=True, capture_output=True, timeout=30, **kwargs)
    assert (p.returncode == 0) == ok, (args, p.returncode, p.stdout, p.stderr)

# No fallthrough to a system queue even if the simulator rejects an operation.
STUBS = r"""
lpinfo() {
    if [ "${OFFLINE_USB-}" = 1 ]; then return 0; fi
    echo "direct usb://Lenovo/M1520D?serial=MOCK01"
}
lpstat() {
    case "$1" in
        -r) return 0 ;;
        -W) echo "${JOBS-}" ;;
        -v) [ "$2" = Lenovo_M1520D_Native ] && [ -f "$HOME/route" ] || return 1
            echo "用于$2的设备：$(cat "$HOME/route")" ;;
        -d) echo "系统默认目的位置：Lenovo_M1520D_Native" ;;
        *) exit 8 ;;
    esac
}
lpoptions() { echo "printer-is-shared=$(cat "$HOME/share")"; }
lpadmin() {
    if [ -e "$HOME/reuse-only" ]; then touch "$HOME/unexpected-write"; exit 9; fi
    [ "$1" = -p ] && [ "$2" = Lenovo_M1520D_Native ] || exit 9
    shift 2
    while [ "$#" -gt 0 ]; do
        case "$1" in
            -P) cp "$2" "$HOME/queue.ppd"; shift ;;
            -v) echo "$2" > "$HOME/route"; shift ;;
            -o) echo "${2#printer-is-shared=}" > "$HOME/share"; shift ;;
            -D) shift ;;
            -E) ;;
            *) exit 9 ;;
        esac
        shift
    done
    if [ -f "$HOME/break-once" ]; then rm "$HOME/break-once"; return 1; fi
    return 0
}
ipptool() {
    cat >/dev/null
    case "$*" in
        *127.0.0.1:18636/*) echo "printer-uuid (uri) = urn:uuid:10000000-1000-1000-1000-100000000002" ;;
        *) echo "printer-uuid (uri) = urn:uuid:10000000-1000-1000-1000-100000000001" ;;
    esac
    echo "m1520d-tone-default (keyword) = -20:1:0:-2"
    echo "m1520d-rotation-default (keyword) = 180"
    echo "m1520d-skip-blank-default (keyword) = on"
    echo "m1520d-toner-default (keyword) = ${TONER-on}"
}
launchctl() {
    if [ -e "$HOME/reuse-only" ] && [ "$1" != print ]; then
        touch "$HOME/unexpected-write"; exit 9
    fi
    case "$2" in system*) job="$HOME/old" ;; gui/*) job="$HOME/new" ;; *) exit 9;; esac
    case "$1" in
        print) [ -f "$job" ] || return 1; echo "path = $(cat "$job")"
            if [ "${LWCR-}" = 1 ]; then echo "    managed LWCR"; fi
            if [ -n "${SERVICE_PID-}" ]; then echo "    pid = $SERVICE_PID"; fi ;;
        bootstrap) [ ! -e "$job" ] || return 1
            if [ -e "$HOME/reject-new" ] && [ "$(plutil -extract ProgramArguments.3 raw "$3")" = 18637 ]; then
                rm "$HOME/reject-new"
                return 1
            fi
            if [ -e "$HOME/reject-bootstrap-once" ]; then
                rm "$HOME/reject-bootstrap-once"
                return 1
            fi
            if [ -e "$HOME/reject-bootstrap-n" ]; then
                left=$(cat "$HOME/reject-bootstrap-n")
                if [ "$left" -gt 0 ]; then
                    echo $((left - 1)) > "$HOME/reject-bootstrap-n"
                    return 1
                fi
                rm -f "$HOME/reject-bootstrap-n"
            fi
            echo "$3" > "$job" ;;
        bootout) rm "$job" ;;
        *) exit 9 ;;
    esac
}
"""

def simulate(root, payload, packaged):
    app = root/'Applications/M1520D.app'
    source = payload/'Applications/M1520D.app'
    module = app/'Contents/PlugIns/M1520D-Scanner.app'
    link = root/f'Library/Image Capture/Devices/{ID}.ica.app'
    old = root/f'Library/LaunchDaemons/{OLD}.plist'
    icon = root/f'Library/Printers/{ID}.icns'
    pdf = root/'Library/PDF Services/M1520D 本次打印.app'
    agents = root/'Library/LaunchAgents'
    settings = root/'Library/Application Support/M1520D AirPrint/spool'
    entry = settings.parent/'领像 M1520D 隔空打印'
    printer = app/'Contents/Helpers/m1520d-printer'
    hooks = root/'hooks'
    ppd = root/'queue.ppd'
    route = root/'route'
    share = root/'share'
    for folder in (app.parent, link.parent, old.parent, icon.parent, pdf.parent, hooks):
        folder.mkdir(parents=True, exist_ok=True)
    generator = root/'generator'
    generator.write_text('#!/bin/sh\ncat "$HOME/airprint.ppd"\n')
    generator.chmod(0o700)
    fixture = Path('tests/legacy-m1520d.ppd').read_text()
    if os.getenv('QA_APPLE_PPD'):
        data = Path(os.environ['QA_APPLE_PPD']).read_text()
        data = re.sub(r'^\*AP(?:ScannerUUID|ICADriver|ScannerModulePath|PrinterIconPath):.*\n','',data,flags=re.M)
        data = re.sub(r'^\*PrinterUUID: .*',f'*PrinterUUID: "{UUID}"',data,flags=re.M)
        data = data.replace('127.0.0.1:18636/', '127.0.0.1:18637/')
    else:
        data = fixture.replace('*ModelName: "M1520D"', '*ModelName: "Lenovo M1520D"')
        data = re.sub(r'^\*cupsFilter2: .*\n','',data,flags=re.M)
        data = re.sub(r'(\*cupsPrintQuality \w+)/\w+:',r'\1:',data)
        for key, value in [('StationeryRecycled','stationery-recycled'),('StationeryHeavyweight','stationery-heavyweight'),('Stationery','stationery'),('Labels','labels')]:
            data = data.replace(key,value)
        data += f'\n*APAirPrint: True\n*PrinterUUID: "{UUID}"\n*cupsFilter2: "image/urf image/urf 10 -"\n'
    if '*APSupplies:' not in data:
        data += '*APSupplies: "http://127.0.0.1:18637/supplies"\n'
    (root/'airprint.ppd').write_text(data)
    for name in ('register','migration','queue-helper'):
        raw = (packaged/name).read_text()
        if name == 'register':
            raw = raw.replace('$(id -u)', '0').replace('$(stat -f %u /dev/console)',str(os.getuid()))
            raw = raw.replace('$(stat -f %Su /dev/console)', '$(id -un)')
            raw = raw.replace('launchctl print "gui/$console_uid"', 'true')
            raw = raw.replace('launchctl asuser "$console_uid" sudo -n -H -u "#$console_uid" /bin/sh "$setup"',
                              f'/bin/sh "{hooks}/queue-helper"')
        assert 'sudo ' not in raw and 'cupsctl ' not in raw and '/usr/sbin/lpadmin' not in raw
        raw = raw.replace('/etc/cups/ppd/$queue.ppd',str(ppd)).replace('/Applications/',str(root)+'/Applications/')
        raw = raw.replace('="/Library/',f'="{root}/Library/').replace('=/var/run/',f'={root}/')
        raw = raw.replace('tool=/System/Library/Printers/Libraries/ipp2ppd',f'tool="{generator}"')
        assert '="/Library/' not in raw and '=/Applications/' not in raw and '=/var/run/' not in raw
        if name != 'migration':
            raw = raw.replace('export PATH LC_ALL=C', 'export PATH LC_ALL=C\n'+STUBS)
            assert 'lpadmin()' in raw and 'launchctl()' in raw
        (hooks/name).write_text(raw)

    def phase(stage, ok=True, **env):
        if stage == 'preinstall':
            shutil.rmtree(hooks/'install-state',ignore_errors=True)
        run('/bin/sh',hooks/'register',stage,'release','/',ok=ok,env=dict(os.environ, HOME=str(root),**env))

    def unpack(bundle=source):
        if app.exists(): shutil.rmtree(app)
        run('ditto',bundle,app)
        icon.write_bytes(b'')
        if link.is_symlink(): link.unlink()
        link.symlink_to(module)

    # Clean install must reject offline USB, and must not depend on a legacy ICA or other existing queue.
    phase('preinstall', False, OFFLINE_USB='1')
    phase('preinstall')
    unpack()
    phase('postinstall')
    assert link.resolve()==module and pdf.resolve()==app
    assert route.read_text().strip()==IPP and '*DefaultDuplex: DuplexNoTumble' in ppd.read_text()
    assert len(list(agents.glob('*.plist')))==1
    assert entry.is_symlink() and entry.resolve()==printer
    entry.unlink()
    print('RC clean install, long-edge A4, PDF and ICA registration OK')
    (root/'new').unlink()
    shutil.rmtree(agents)
    (app/'legacy').touch()
    route.write_text(USB+'\n')
    share.write_text('true\n')
    old.write_bytes(plistlib.dumps(dict(Label=OLD,ProgramArguments=['/bin/sh','-c','mock','m1520d-airprint',Q])))
    (root/'old').write_text(str(old)+'\n')
    legacy = fixture.replace('DefaultMediaType: Stationery','DefaultMediaType: StationeryRecycled')
    legacy = legacy.replace('DefaultcupsPrintQuality: Normal','DefaultcupsPrintQuality: High')
    legacy += f'\n*APScannerModulePath: "{module}"\n*cupsFilter2: "image/urf test 1 {app}/Contents/Helpers/m1520d-cups-filter"\n'
    ppd.write_text(legacy)
    qa = root/'Applications/M1520D-AirPrint-QA.app'
    qa.mkdir()
    phase('preinstall',False)
    qa.rmdir()
    phase('preinstall',False,JOBS='job-1')
    route.write_text(USB+'2')
    phase('preinstall',False)
    route.write_text(USB)
    for failure in ('settings','route'):
        phase('preinstall')
        unpack()
        if failure=='route': (root/'break-once').touch()
        phase('postinstall',False,TONER='bad' if failure=='settings' else 'on')
        assert not (root/'break-once').exists()
        assert old.exists() and (root/'old').exists() and not (root/'new').exists()
        assert (app/'legacy').exists() and link.resolve()==module and pdf.resolve()==app
        assert share.read_text().strip()=='true' and route.read_text().strip()==USB and ppd.read_text()==legacy
        assert not list(settings.glob('*.conf'))
        assert not entry.is_symlink()
    print('Busy/foreign rejection, invalid preferences and partial destination rollback OK')
    phase('preinstall')
    unpack()
    phase('postinstall')
    assert route.read_text().strip()==IPP and share.read_text().strip()=='false'
    assert not old.exists() and not (root/'old').exists()
    assert link.resolve()==module and pdf.resolve()==app
    reg, = agents.glob('*.plist')
    assert reg.name=='io.github.m1520d.airprint.print.plist'
    assert plistlib.loads(reg.read_bytes())['LaunchEvents']['com.apple.bonjour.registration']['m1520d-airprint']['Name']=='Lenovo M1520D'
    for pair in ('Duplex: DuplexNoTumble','MediaType: stationery-recycled','cupsPrintQuality: High'):
        assert '*Default'+pair in ppd.read_text()
    for key,value in [('pages','180 on'),('tone','-20 1 0 -2'),('toner','on')]:
        assert (settings/(key+'.conf')).read_text().strip()==value
    before = ppd.read_bytes(),reg.stat().st_ino
    phase('preinstall')
    unpack()
    phase('postinstall')
    assert before==(ppd.read_bytes(),reg.stat().st_ino)
    print('USB migration, settings, single on-demand registration and repeat upgrade OK')
    expected = plistlib.loads(reg.read_bytes())
    assert expected['ProgramArguments'][0]==str(entry) and entry.resolve()==printer
    old_job = plistlib.loads(reg.read_bytes())
    old_job['Sockets']['Listener'] = old_job['Sockets']['Listener'][0]
    reg.write_bytes(plistlib.dumps(old_job))
    for fail in (True, False):
        phase('preinstall')
        unpack()
        if fail: (root/'reject-new').touch()
        phase('postinstall', not fail)
        assert plistlib.loads(reg.read_bytes()) == (old_job if fail else expected)
        assert entry.resolve() == printer and before[0] == ppd.read_bytes()
        assert not (settings/'.install').exists()
    print("IPv4-only 1.0.0 upgrade and registration rollback OK")
    old_job['ProgramArguments'][0] = str(printer)
    entry.unlink()
    reg.write_bytes(plistlib.dumps(old_job))
    entry.symlink_to(root/'other')
    phase('preinstall')
    unpack()
    phase('postinstall',False)
    assert entry.resolve()==root/'other' and plistlib.loads(reg.read_bytes())==old_job
    entry.unlink()
    for fail in (True,False):
        phase('preinstall')
        unpack()
        if fail: (root/'reject-new').touch()
        phase('postinstall',not fail)
        assert not (root/'reject-new').exists() and (root/'new').read_text().strip()==str(reg)
        assert route.read_text().strip()==IPP and ppd.read_bytes()==before[0]
        assert plistlib.loads(reg.read_bytes())==(old_job if fail else expected)
        assert entry.is_symlink()!=fail
    assert entry.resolve()==printer
    print('Named AirPrint entry, foreign link rejection and same-address upgrade/rollback OK')
    # RC3 can already have the named entry. Reuse it without deregistering,
    # replacing the link, changing the queue or losing any saved preferences.
    def snapshot():
        return (entry.lstat().st_ino,reg.stat().st_ino,reg.read_bytes(),ppd.read_bytes(),
                route.read_bytes(),share.read_bytes(),{p.name:p.read_bytes() for p in settings.glob('*.conf')})
    for key,build in [('RC3_PKG','41'),('RC4_PKG','42'),(None,None)]:
        if key:
            if not os.getenv(key): continue
            run('pkgutil','--expand-full',Path(os.environ[key]).resolve(),root/key)
            previous = root/key/'Payload/Applications/M1520D.app'
            run('codesign','--verify','--deep','--strict',previous)
            assert plistlib.loads((previous/'Contents/Info.plist').read_bytes())['CFBundleVersion']==build
            unpack(previous)
            assert (app/'Contents/Helpers/m1520d-capture').is_file()
        preserved = snapshot()
        (root/'reuse-only').touch()
        phase('preinstall')
        unpack()
        phase('postinstall')
        assert snapshot()==preserved and not (root/'unexpected-write').exists()
        assert entry.resolve()==printer and pdf.resolve()==app and link.resolve()==module
        assert list(app.rglob('m1520d-capture'))==[module/'Contents/MacOS/m1520d-capture']
        assert not (settings/'.install').exists() and list(agents.glob('*.plist'))==[reg]
        (root/'reuse-only').unlink()
        if key: print(f'{key} simulated upgrade retained one capture binary')
    print('Existing named registration and queue reused with zero launchd or CUPS writes')
    # Verify managed LWCR refresh (idle & running), transient bootstrap retry, and rollback recovery.
    for extra_env in (dict(LWCR='1'), dict(LWCR='1', SERVICE_PID='4242')):
        phase('preinstall', **extra_env)
        unpack()
        (root/'reject-bootstrap-once').touch()
        phase('postinstall', **extra_env)
        assert not (root/'reject-bootstrap-once').exists()
        assert (root/'new').read_text().strip() == str(reg)
        assert not (settings/'.install').exists()
    phase('preinstall', LWCR='1')
    unpack()
    # Fail all 5 attempts of bootstrap_service during install_session, then allow restore_existing/undo_user to succeed.
    (root/'reject-bootstrap-n').write_text('5\n')
    phase('postinstall', False, LWCR='1')
    assert (root/'new').read_text().strip() == str(reg)
    assert not (settings/'.install').exists()
    print('managed LWCR refresh, transient bootstrap retry, and rollback recovery OK')
    # Verify offline in-place upgrade of an existing 1.0.x queue preserves scanner UUID and queue.
    preserved_offline = snapshot()
    phase('preinstall', OFFLINE_USB='1', LWCR='1')
    unpack()
    phase('postinstall', OFFLINE_USB='1', LWCR='1')
    assert snapshot() == preserved_offline
    assert (root/'new').read_text().strip() == str(reg)
    print('Offline in-place upgrade of existing AirPrint queue OK')
    entry.unlink()
    old_job['ProgramArguments'][3] = '18636'
    old_job['Sockets']['Listener']['SockServiceName'] = '18636'
    event = old_job['LaunchEvents']['com.apple.bonjour.registration']['m1520d-airprint']
    event['Port'] = 18636
    event['TXTRecord'] = event['TXTRecord'].replace(UUID.encode(), OLD_UUID.encode())
    old_reg = plistlib.dumps(old_job)
    reg.write_bytes(old_reg)
    route.write_text(RC2)
    old_ppd = before[0].replace(UUID.encode(),OLD_UUID.encode()).replace(b':18637/',b':18636/')
    info = app/'Contents/Info.plist'
    prior = plistlib.loads(info.read_bytes())
    prior['CFBundleShortVersionString'] = '1.0.0'
    prior['CFBundleVersion'] = '40'
    info.write_bytes(plistlib.dumps(prior))
    phase('preinstall',False)  # foreign UUID
    ppd.write_bytes(old_ppd)
    phase('preinstall',False,JOBS='busy')
    for fault in ('reject-new','break-once'):
        phase('preinstall')
        unpack()
        (root/fault).touch()
        phase('postinstall',False)
        assert not (root/fault).exists()
        assert route.read_text().strip()==RC2 and ppd.read_bytes()==old_ppd
        assert reg.read_bytes()==old_reg and (root/'new').read_text().strip()==str(reg)
        assert not (settings/'.install').exists() and plistlib.loads(info.read_bytes())==prior
        assert not entry.is_symlink()
    phase('preinstall')
    unpack()
    phase('postinstall')
    assert route.read_text().strip()==IPP and ppd.read_bytes()==before[0]
    assert list(agents.glob('*.plist'))==[reg] and plistlib.loads(reg.read_bytes())==expected
    assert (root/'new').read_text().strip()==str(reg) and not (settings/'.install').exists()
    assert pdf.resolve()==app and link.resolve()==module
    print('RC endpoint migration, busy/UUID guards, bootstrap and partial lpadmin rollback OK')
    for size,stock,binding in [('A5','Stationery','None'), ('Letter','Stationery','DuplexNoTumble'),
                               ('A4','StationeryHeavyweight','None'), ('A4','Labels','None')]:
        route.write_text(USB)
        ppd.write_text(legacy.replace('DefaultPageSize: A4','DefaultPageSize: '+size)
                       .replace('DefaultMediaType: StationeryRecycled','DefaultMediaType: '+stock))
        phase('preinstall')
        unpack()
        phase('postinstall')
        assert '*DefaultDuplex: '+binding in ppd.read_text()
        assert '*DefaultPageSize: '+size in ppd.read_text()
    print('Migrated A5, Letter, heavyweight and labels have compatible defaults')

with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp).resolve()
    pkg = root/'rc.pkg'
    if os.environ.get('RELEASE_PKG'):
        pkg = Path(os.environ['RELEASE_PKG']).resolve()
    else:
        run('/bin/sh','scripts/build-native-installer.sh',pkg)
    run('pkgutil','--expand-full',pkg,root/'expanded')
    payload = root/'expanded/Payload'
    info = ElementTree.parse(root/'expanded/PackageInfo').getroot()
    assert info.get('identifier')==ID and info.get('version')=='1.0.3.46'
    app = payload/'Applications/M1520D.app'
    run('codesign','--verify','--deep','--strict',app)
    assert info.find(f"upgrade-bundle/bundle[@id='{ID}']") is not None
    capture = 'Contents/PlugIns/M1520D-Scanner.app/Contents/MacOS/m1520d-capture'
    assert list(payload.rglob('m1520d-capture')) == [app/capture] and os.access(app/capture,os.X_OK)
    settings = (app/'Contents/MacOS/M1520DSettings').read_bytes()
    assert capture.encode() in settings
    for leftover in (b'Contents/Helpers/m1520d-capture', b'AirPrint Candidate', b'M1520D_Install_Test', b'airprint-qa'):
        assert leftover not in settings
    helper = (app/'Contents/Helpers/m1520d-printer').read_bytes()
    assert b'/tls-new-crt' not in helper and b'OpenSSL 3.' not in helper
    assert set(p.name for p in (app/'Contents/Helpers').iterdir()) == {'m1520d-printer','m1520d-device-info'}
    assert not list(payload.rglob('*.ppd')) and not list(payload.rglob('m1520d-cups-filter'))
    assert not list(payload.rglob('Launch*'))
    assert os.readlink(payload/f'Library/Image Capture/Devices/{ID}.ica.app')=='/Applications/M1520D.app/Contents/PlugIns/M1520D-Scanner.app'
    scripts = root/'expanded/Scripts'
    for script in [scripts/'register', scripts/'queue-helper', app/'Contents/Resources/setup.sh']:
        text = script.read_text()
        assert 'AirPrint Candidate' not in text and '上个打印版本' not in text
        assert 'M1520D-AirPrint-QA.app' not in text and not re.search(r'@[A-Z_]+@', text)
        run('/bin/sh','-n',script)
    assert b'M1520D_TEST_' not in helper
    simulate(root,payload,scripts)
