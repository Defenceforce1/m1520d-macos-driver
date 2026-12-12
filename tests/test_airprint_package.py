"""Unpack the candidate and run its hooks and association in a disposable root."""
from pathlib import Path
import os, shutil, plistlib, re, socket, subprocess, tempfile, time
from xml.etree import ElementTree

def run(*args, ok=True, **kwargs):
    r = subprocess.run(args, text=True, capture_output=True, timeout=30, **kwargs)
    assert (r.returncode == 0) == ok, (args, r.stdout, r.stderr)
    return r.stdout.strip()

def exercise(root, port, uuid, attrs):
    payload = root/'expanded/Payload'
    queue = 'M1520D_AirPrint_Candidate'
    uri = 'dnssd://M1520D%20AirPrint%20Candidate._ipp._tcp.local./?uuid=' + uuid
    ppd = root/'queue.ppd'
    app = payload/'Applications/M1520D-AirPrint-QA.app'
    stub = root/'bin'
    stub.mkdir()
    for name, body in {
        'launchctl': '''case "$1" in
            print) [ -f "$HOME/launchd-path" ] || exit 1
                echo "path = $(cat "$HOME/launchd-path")" ;;
            bootstrap) [ ! -e "$HOME/launchd-path" ] || exit 1
                [ "$(plutil -extract ProgramArguments.1 raw "$3")" != "${FAIL_BOOT-}" ] || exit 1
                echo "$3" > "$HOME/launchd-path" ;;
            bootout) [ -f "$HOME/launchd-path" ] || exit 1
                rm "$HOME/launchd-path" ;;
            *) exit 2 ;; esac''',
        'lpinfo': 'echo "direct usb://Lenovo/M1520D?serial=${SERIAL-ISOLATED001}"',
        'lpstat': '''case "$1" in
            -d) echo "系统默认目的位置：${DEFAULT-other}" ;;
            -r) exit 0 ;;
            -v) [ -e "$HOME/queue.ppd" ] || exit 1
                echo "用于$2的设备：$ROUTE" ;;
            -W) echo "${JOBS-}" ;;
            *) exit 2 ;; esac''',
        'lpadmin': '''[ "$2" = M1520D_AirPrint_Candidate ] || exit 2
            if [ "$1" = -x ]; then rm "$HOME/queue.ppd"; exit; fi
            if [ "$3" = -D ]; then
                [ "$5" = -v ] && [ "$6" = "$ROUTE" ] && [ "$7" = -P ] && [ "${10}" = printer-is-shared=false ] && [ "${11}" = -E ] || exit 3
                cp "$8" "$HOME/queue.ppd"
                [ "${FAIL_CREATE-}" != 1 ] || exit 1
                exit 0
            fi
            [ "$#" = 4 ] && [ "$1" = -p ] && [ "$2" = M1520D_AirPrint_Candidate ] && [ "$3" = -P ] || exit 2
            echo edit >> "$HOME/edits"
            cp "$4" "$HOME/queue.ppd"
            if [ -f "$HOME/ignore" ]; then rm "$HOME/ignore"; echo '*% changed' >> "$HOME/queue.ppd"; fi'''
    }.items():
        tool = stub/name
        tool.write_text('#!/bin/sh\nset -eu\n'+body+'\n')
        tool.chmod(0o700)
    # Interpose commands as shell functions, so even a missing stub cannot
    # fall through to a real queue edit.
    resources = app/'Contents/Resources'
    text = (resources/'setup.sh').read_text()
    text = text.replace('export PATH LC_ALL=C', 'export PATH LC_ALL=C\n' +
        '\n'.join(f'{name}() {{ "{stub/name}" "$@"; }}' for name in ('lpadmin','lpinfo','lpstat','launchctl')))
    text = text.replace('port=18636',f'port={port}').replace('/etc/cups/ppd/$queue.ppd',str(ppd))
    text = text.replace('/Applications/M1520D-AirPrint-QA.app/',str(app)+'/')
    text = text.replace('queue_icon="/Library/Printers/',f'queue_icon="{root}/sandbox/Library/Printers/')
    assert '/usr/sbin/lpadmin' not in text and 'lpadmin()' in text
    # Exercise an unsigned temporary copy only after checking the payload signature.
    helper = resources/'test.sh'
    helper.write_text(text)
    def call(*args, ok=True, **overrides):
        env = dict(os.environ, HOME=str(root), ROUTE=uri)
        env.update(overrides)
        return run('/bin/sh', helper, *args, env=env, ok=ok)
    # Verify both modes encode a single job. Never load a launchd job in
    # automated tests; real socket activation is a separate acceptance step.
    local_job = plistlib.loads(call('service-plist','local').encode())
    shared = plistlib.loads(call('service-plist','shared',uuid).encode())
    call('service-plist','shared','malformed',ok=False)
    assert local_job['Label'] == shared['Label'] == 'io.github.m1520d.airprint-qa.print'
    assert local_job['ProgramArguments'][1] == 'activate-local'
    assert shared['ProgramArguments'][1] == 'activate-shared'
    assert 'LaunchEvents' not in local_job and list(local_job['Sockets']) == ['Listener']
    assert list(shared['Sockets']) == ['Listener']
    ipv4, ipv6 = shared['Sockets']['Listener']
    assert ipv4['SockFamily'] == 'IPv4' and ipv6['SockFamily'] == 'IPv6'
    assert ipv6['SockNodeName'] == '::' and ipv6['SockServiceName'] == str(port)
    assert local_job['Sockets']['Listener']['SockNodeName'] == '127.0.0.1'
    assert shared['Sockets']['Listener'][0]['SockServiceName'] == str(port)
    assert shared['Sockets']['Listener'][0]['SockNodeName'] == '0.0.0.0'
    event, = shared['LaunchEvents']['com.apple.bonjour.registration'].values()
    assert event['Name'] == 'M1520D AirPrint Candidate'
    for key in ('printer-name','printer-info','printer-dns-sd-name'):
        assert re.search(rf'(?m)^\s*{key} \([^)]+\) = {re.escape(event["Name"])}$',attrs)
    assert 'printer-make-and-model (textWithoutLanguage) = Lenovo M1520D' in attrs
    assert str(event['Port']) == shared['Sockets']['Listener'][0]['SockServiceName'] == str(port)
    assert '_universal' in event['RegistrationType']
    raw = event['TXTRecord']
    fields = {}
    while raw:
        length = raw[0]
        assert length and len(raw) >= 1 + length
        key, value = raw[1:1+length].decode().split('=',1)
        assert key not in fields
        fields[key] = value
        raw = raw[1+length:]
    assert fields['UUID'] == uuid and fields['rp'] == 'ipp/print'
    assert fields['pdl'] == 'image/urf,image/pwg-raster'
    assert fields['Duplex'] == 'T' and 'PQ3-4-5' in fields['URF']
    print('Single launchd label, local/shared sockets and Bonjour TXT OK')
    fixture = os.getenv('QA_APPLE_PPD')
    if fixture:
        data = Path(fixture).read_text()
        data = re.sub(r'^\*AP(?:ScannerUUID|ICADriver|ScannerModulePath):.*\n','',data,flags=re.M)
        data = re.sub(r'^\*PrinterUUID: .*',f'*PrinterUUID: "{uuid}"',data,flags=re.M)
    else:
        data = Path('tests/legacy-m1520d.ppd').read_text().replace('*ModelName: "M1520D"', '*ModelName: "Lenovo M1520D"')
        data = re.sub(r'^\*cupsFilter2: .*\n','',data,flags=re.M)
        data += f'\n*APAirPrint: True\n*PrinterUUID: "{uuid}"\n*cupsFilter2: "image/urf image/urf 10 -"\n'
    ppd.write_text(data)
    assert call('bound-uri') == uri
    for wrong in ('usb://Lenovo/M1520D?serial=OTHER',uri+'0',uri.replace('Candidate','Other')):
        call('bound-uri', ROUTE=wrong, ok=False)
    for conflict in [dict(JOBS='pending'),dict(DEFAULT=queue),dict(SERIAL=''),dict(SERIAL='a&serial=b')]:
        call('attach', ok=False, **conflict)
    for bad in (data.replace(uuid, 'other'),data.replace('*APAirPrint: True','*APAirPrint: False'),
                data+'*APScannerModulePath: "/foreign.app"\n'):
        ppd.write_text(bad)
        call('attach', ok=False)
    assert not (root/'edits').exists()
    ppd.write_text(data)
    call('attach')
    assert ppd.read_text() == data + ('*APScannerUUID: "49534F4C-4154-4544-3030-310000000000"\n'
        '*APICADriver: True\n'+f'*APScannerModulePath: "{app}/Contents/PlugIns/M1520D-Scanner.app"\n')
    call('attach')
    assert (root/'edits').read_text() == 'edit\n'
    call('detach')
    assert ppd.read_text() == data
    (root/'ignore').touch()
    call('attach',ok=False)
    assert ppd.read_text() == data
    for key, values in [('tone','-10 2 0 -1'),('pages','180 on'),('toner','off')]:
        call(key,*values.split())
        assert call(key) == values
    root_helper = root/'root-test.sh'
    root_helper.write_text(text.replace('umask 077', 'umask 077\nid() { echo 0; }'))
    for key, args in [('tone','0 0 0 0'),('pages','0 off'),('toner','auto')]:
        saved = call(key)
        run('/bin/sh',root_helper,key,*args.split(),env=dict(os.environ, HOME=str(root)),ok=False)
        assert call(key) == saved
    call('tone','101','0','0','0',ok=False)
    call('session-mode',ok=False)
    call('session-mode','serve',ok=False)
    call('session-mode','airprint',ok=False)
    call('create', ROUTE=uri+"0", ok=False)
    assert ppd.read_text() == data
    ppd.unlink()
    local = f'ipp://127.0.0.1:{port}/ipp/print'
    # Real ipp2ppd also populates the macOS icon cache. Keep that
    # integration check opt-in; regular regression stays in the temp root.
    if not os.getenv('QA_SYSTEM_IPP2PPD'):
        generator = stub/'fixture-generator'
        generator.write_text('#!/bin/sh\ncat "$HOME/fixture.ppd"\n')
        generator.chmod(0o700)
        (root/'fixture.ppd').write_text(re.sub(r'(\*cupsPrintQuality \w+)/\w+:',r'\1:',data))
        helper.write_text(text.replace('tool=/System/Library/Printers/Libraries/ipp2ppd',
                                       f'tool="{generator}"'))
    call('create',ROUTE=local,SERIAL='',ok=False)
    assert not ppd.exists()
    call('create',ROUTE=local)
    created = ppd.read_text()
    assert '*APAirPrint: True' in created and '*APICADriver: True' in created
    assert 'stationery-recycled/' in created or 'StationeryRecycled' in created
    for level in ('Draft','Normal','High'):
        assert f'*cupsPrintQuality {level}' in created
    call('create',ROUTE=local)
    assert ppd.read_text() == created and call('bound-uri',ROUTE=local)==local
    print('AirPrint queue generation, quality, media, attach, rollback OK')
    print('Local IPP identity, queue guards, ICA attach/idempotency/detach/rollback, isolated defaults OK')

    exercise_installer(root,port,helper,local,ppd)

def exercise_installer(root, port, helper, local, ppd):
    """Run real hooks against the packaged app, never real launchd/CUPS."""
    scripts = root/'expanded/Scripts'
    source = root/'expanded/Payload/Applications/M1520D-AirPrint-QA.app'
    target = root/'sandbox'
    app = target/'Applications'/source.name
    app.parent.mkdir(parents=True)
    link = target/'Library/Image Capture/Devices/io.github.m1520d.airprint-qa.ica.app'
    link.parent.mkdir(parents=True)
    icon = target/'Library/Printers/io.github.m1520d.airprint-qa.icns'
    icon.parent.mkdir(parents=True)
    original_icon = icon.parent/'Lenovo/Icons/Lenovo CMFP.icns'
    original_icon.parent.mkdir(parents=True)
    placeholder = root/'expanded/Payload/Library/Printers'/icon.name
    assert placeholder.read_bytes() == b''
    module = app/'Contents/PlugIns/M1520D-Scanner.app'
    reg = root/'Library/LaunchAgents/io.github.m1520d.airprint-qa.print.plist'
    live = root/'launchd-path'
    staged = root/'hooks'
    staged.mkdir()
    helper = helper.rename(staged/'user-helper')
    raw = (scripts/'register').read_text()
    raw = raw.replace('$(id -u)', '0').replace('app=/Applications/',f'app={target}/Applications/')
    raw = raw.replace('link="/Library/',f'link="{target}/Library/')
    raw = raw.replace('="/Library/Printers/',f'="{target}/Library/Printers/')
    assert '="/Library/' not in raw
    raw = raw.replace('$(stat -f %u /dev/console)',str(os.getuid())).replace(
        '$(stat -f %Su /dev/console)', '$(id -un)')
    # Substitute both console operations. Any remaining privileged call fails the test.
    raw = raw.replace('launchctl print "gui/$console_uid"', 'true')
    raw = raw.replace('launchctl asuser "$console_uid" sudo -n -H -u "#$console_uid" /bin/sh "$setup"',
                      f'/bin/sh "{helper}"')
    assert 'launchctl' not in raw and 'sudo ' not in raw and 'app=/Applications/' not in raw
    register = staged/'register'
    register.write_text(raw)
    queue = (scripts/'queue-helper').read_text()
    assert queue == (source/'Contents/Resources/setup.sh').read_text().replace(
        'root=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd -P)',
        'root=/Applications/M1520D-AirPrint-QA.app/Contents')
    # Both scripts point at the isolated root. Do not edit the signed app.
    text = helper.read_text().replace(str(source),str(app))
    text = text.replace('root=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd -P)',f'root="{app}/Contents"')
    assert 'lpadmin()' in text and 'launchctl()' in text and '/etc/cups/' not in text
    # cupstestppd requires a root-owned icon. In this unprivileged fixture
    # substitute a system-owned file only for that check. The queue retains
    # the sandbox path; check the real staged bytes and mode separately.
    reference = Path('/System/Library/CoreServices/CoreTypes.bundle/Contents/Resources/GenericDocumentIcon.icns')
    assert reference.stat().st_uid == 0
    validate = 'cupstestppd -q -W translations "$tmp/new.ppd"'
    assert text.count(validate) == 1
    text = text.replace(validate, f'''sed 's|^\\*APPrinterIconPath: "{icon}"$|*APPrinterIconPath: "{reference}"|' "$tmp/new.ppd" > "$tmp/check.ppd"
        cupstestppd -q -W translations "$tmp/check.ppd"''')
    helper.write_text(text)
    (staged/'queue-helper').write_text(text)
    def phase(name,ok=True,**env):
        if name == 'preinstall':
            shutil.rmtree(staged/'install-state',ignore_errors=True)
        return run('/bin/sh', register, name, 'airprint-qa','/',ok=ok,
                   env=dict(os.environ,HOME=str(root),ROUTE=local,**env))
    def unpack():
        shutil.copyfile(placeholder,icon)
        if app.exists(): shutil.rmtree(app)
        run('ditto',source,app)
        if link.is_symlink(): link.unlink()
        link.symlink_to(module)
    ppd.unlink()
    link.symlink_to('/other')
    phase('preinstall',False)
    assert os.readlink(link)=='/other'
    link.unlink()
    icon.symlink_to('/other')
    phase('preinstall',False)
    assert os.readlink(icon)=='/other'
    icon.unlink()
    phase('preinstall',False,SERIAL='')
    # Failure at either socket, or after CUPS has partially created its queue.
    for failure in [dict(FAIL_BOOT='activate-local'),dict(FAIL_BOOT='activate-shared'),
                    dict(FAIL_CREATE='1'),dict(SERIAL='')]:
        phase('preinstall')
        unpack()
        phase('postinstall',False,**failure)
        assert not any(p.exists() or p.is_symlink() for p in (reg,live,ppd,link,app,icon)),failure
    phase('preinstall')
    unpack()
    phase('postinstall')
    assert live.read_text().strip()==str(reg)
    assert list(reg.parent.glob('*.plist'))==[reg]
    data=plistlib.loads(reg.read_bytes())
    assert data['ProgramArguments'][1]=='activate-shared' and data['LaunchEvents']
    assert data['ProgramArguments'][0]==str(app/'Contents/Helpers/m1520d-printer')
    assert data['ProgramArguments'][-1]==str(port)
    assert str(module) in ppd.read_text() and link.resolve()==module
    assert not icon.exists()
    # Upgrade a QA6 queue with an Apple-generated icon. Retain all other
    # generated options and never modify the original artwork or its mode.
    before=ppd.read_text()
    if '*APPrinterIconPath:' not in before:
        ppd.write_text(before+'*APPrinterIconPath: "/Library/Printers/Icons/mock.icns"\n')
    original_icon.write_bytes(b'icns-test')
    original_icon.chmod(0o755)
    phase('preinstall')
    unpack()
    phase('postinstall')
    assert ppd.read_text().count('*APPrinterIconPath:') == 1
    assert f'*APPrinterIconPath: "{icon}"' in ppd.read_text()
    assert icon.read_bytes()==original_icon.read_bytes() and icon.stat().st_mode & 0o777==0o644
    assert original_icon.stat().st_mode & 0o777==0o755
    assert re.sub(r'^\*APPrinterIconPath:.*\n','',before,flags=re.M)==re.sub(
        r'^\*APPrinterIconPath:.*\n','',ppd.read_text(),flags=re.M)
    original_icon.write_bytes(b'icns-update')
    phase('preinstall')
    unpack()
    phase('postinstall',False,SERIAL='')
    assert icon.read_bytes()==b'icns-test'
    original_icon.unlink()
    phase('preinstall')
    unpack()
    phase('postinstall')
    assert icon.read_bytes()==b'icns-test'
    print('QA queue icon fallback, upgrade, permissions and rollback OK')
    original = (ppd.read_bytes(),reg.read_bytes(),live.read_bytes())
    phase('preinstall',False,JOBS='pending')
    phase('preinstall',False,DEFAULT='M1520D_AirPrint_Candidate')
    # Preserve the old app and registration even if the new payload is corrupt.
    phase('preinstall')
    unpack()
    (app/'Contents/Helpers/m1520d-printer').unlink()
    phase('postinstall',False)
    run('codesign','--verify','--deep','--strict',app)
    assert original==(ppd.read_bytes(),reg.read_bytes(),live.read_bytes())
    phase('preinstall')
    unpack()
    phase('postinstall')
    assert original==(ppd.read_bytes(),reg.read_bytes(),live.read_bytes())
    live.write_text('/unrelated.plist\n')
    phase('preinstall')
    unpack()
    phase('postinstall',False)
    assert live.read_text().strip()=='/unrelated.plist' and reg.read_bytes()==original[1]
    print('QA clean install, upgrade, busy/default/foreign guards, bootstrap and partial queue rollback OK')


with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp).resolve()
    pkg = root/'candidate.pkg'
    run('/bin/sh','scripts/build-native-installer.sh','--airprint-qa',pkg)
    run('pkgutil','--expand-full',pkg,root/'expanded')
    payload = root/'expanded/Payload'
    identifier = 'io.github.m1520d.airprint-qa'
    info = ElementTree.parse(root/'expanded/PackageInfo').getroot()
    assert info.get('identifier') == identifier and info.get('version') == '1.0.1.10'
    assert info.get('relocatable') == 'false'
    assert info.find(f"bundle[@id='{identifier}']").get('CFBundleVersion') == '10'
    app = payload/'Applications/M1520D-AirPrint-QA.app'
    module = app/'Contents/PlugIns/M1520D-Scanner.app'
    settings = (app/'Contents/MacOS/M1520DSettings').read_bytes()
    for legacy in ('AirPrint 局域网共享', 'session-mode', 'system-sharing'):
        assert legacy.encode() not in settings, legacy
    link = payload/f'Library/Image Capture/Devices/{identifier}.ica.app'
    assert os.readlink(link) == '/'+str(module.relative_to(payload))
    assert not list(payload.rglob('*.ppd')) and not list(payload.rglob('m1520d-cups-filter'))
    assert not list(payload.rglob('Launch*')) and list((payload/'Applications').iterdir()) == [app]
    for bundle, suffix in ((app,''),(module,'.ica')):
        run('codesign','--verify','--deep','--strict',bundle)
        assert plistlib.loads((bundle/'Contents/Info.plist').read_bytes())['CFBundleIdentifier'] == identifier+suffix
    match = plistlib.loads((module/'Contents/Resources/DeviceMatchingInfo.plist').read_bytes())['usb']['IOUSBDevice'][0]
    assert (match['idVendor'],match['idProduct']) == ('0x17EF','0x56D0')
    with socket.socket() as sock:
        sock.bind(('127.0.0.1',0))
        port=sock.getsockname()[1]
    env=dict(os.environ,M1520D_TEST_STATE=str(root/'state'),M1520D_TEST_OUTPUT=str(root/'output'))
    (root/'state').write_text('ready')
    child=subprocess.Popen(['build/test-ipp-server','serve',root/'spool',str(port)],env=env,
                           stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
    try:
        for i in range(60):
            assert child.poll() is None
            if not subprocess.call(['lsof','-a','-nP','-p',str(child.pid),f'-iTCP@127.0.0.1:{port}','-sTCP:LISTEN'],
                                   stdout=subprocess.DEVNULL): break
            time.sleep(.1)
        else: raise RuntimeError('No mock listener')
        attrs=run('ipptool','-tv','-T','3',f'ipp://127.0.0.1:{port}/ipp/print','/usr/share/cups/ipptool/get-printer-attributes.test')
        exercise(root,port,re.search(r'printer-uuid \(uri\) = urn:uuid:([\da-f-]+)',attrs)[1],attrs)
    finally:
        child.terminate()
        try: child.wait(timeout=5)
        except subprocess.TimeoutExpired:
            child.kill()
            child.wait()
