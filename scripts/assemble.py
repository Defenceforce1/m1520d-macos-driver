"""Assemble the signed app and its private installer scripts from one fixed profile."""
from pathlib import Path
import argparse
import plistlib
import re
import shutil
import subprocess
from urllib.parse import quote

PROFILES = {
    'release': dict(ID='io.github.m1520d.settings', APP='M1520D.app',
                    LABEL='io.github.m1520d.airprint.print', NAME='Lenovo M1520D',
                    QUEUE='Lenovo_M1520D_Native', EVENT='m1520d-airprint', PORT='18637',
                    FOLDER='M1520D AirPrint', MIGRATE='true'),
    'airprint-qa': dict(ID='io.github.m1520d.airprint-qa', APP='M1520D-AirPrint-QA.app',
                        LABEL='io.github.m1520d.airprint-qa.print', NAME='M1520D AirPrint Candidate',
                        QUEUE='M1520D_AirPrint_Candidate', EVENT='m1520d-qa', PORT='18636',
                        FOLDER='M1520D AirPrint QA', MIGRATE='false')
}


def render(template, destination, values):
    source = Path('scripts', template + '.sh.in').read_text()
    script = re.sub(r'@([A-Z_]+)@', lambda m: values[m[1]], source)
    destination.write_text(script)
    destination.chmod(0o755)
    subprocess.run(['/bin/sh', '-n', destination], check=True)


def sign(path):
    subprocess.run(['/usr/bin/codesign', '--force', '--sign', '-', path], check=True)


def assemble(profile):
    config = dict(PROFILES[profile], PROFILE=profile)
    config['ENCODED_NAME'] = quote(config['NAME'])
    build = Path('build')
    output = build/profile
    if output.is_symlink():
        raise ValueError('Refusing to assemble into a symlink')
    app = output/'M1520D.app'
    if app.exists():
        shutil.rmtree(app)
    for name in ('register', 'queue-helper', 'migration'):
        (output/name).unlink(missing_ok=True)
    contents = app/'Contents'
    resources = contents/'Resources'
    helpers = contents/'Helpers'
    module = contents/'PlugIns/M1520D-Scanner.app'
    for folder in (resources, helpers, contents/'MacOS'):
        folder.mkdir(parents=True)
    shutil.copytree(build/module.name, module, symlinks=True)
    info = plistlib.loads(Path('src/settings/Info.plist').read_bytes())
    if profile == 'release':
        if info['CFBundleIdentifier'] != config['ID']:
            raise ValueError('Release bundle identifier mismatch')
        localized = resources/'zh-Hans.lproj'
        localized.mkdir()
        shutil.copy('src/settings/InfoPlist.strings', localized)
        shutil.copy('scripts/airprint-migrate.sh', output/'migration')
    else:
        info.update(CFBundleIdentifier=config['ID'], CFBundleName='M1520D-AirPrint-QA',
                    CFBundleDisplayName='M1520D 隔空打印与扫描（验收）', CFBundleVersion='10')
        plist = module/'Contents/Info.plist'
        scanner = plistlib.loads(plist.read_bytes())
        scanner['CFBundleIdentifier'] = config['ID'] + '.ica'
        plist.write_bytes(plistlib.dumps(scanner))
        sign(module)
    (contents/'Info.plist').write_bytes(plistlib.dumps(info))
    shutil.copy(build/(profile+'-settings'), contents/'MacOS/M1520DSettings')
    shutil.copy(build/'m1520d-device-info', helpers)
    shutil.copy(build/('m1520d-'+profile), helpers/'m1520d-printer')
    sign(helpers/'m1520d-printer')
    render('airprint-install', output/'register', config)
    render('airprint', output/'queue-helper', dict(config, ROOT='/Applications/'+config['APP']+'/Contents'))
    render('airprint', resources/'setup.sh', dict(config, ROOT='$(CDPATH= cd -- "$(dirname "$0")/.." && pwd -P)'))
    sign(app)
    subprocess.run(['/usr/bin/codesign', '--verify', '--deep', '--strict', app], check=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('profile', choices=PROFILES)
    assemble(parser.parse_args().profile)
