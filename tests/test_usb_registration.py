"""Run the native installer, shared registration and embedded removal code in a fake root."""
from pathlib import Path
import os
import plistlib
import re
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
LABEL = "io.github.m1520d.cups.airprint"
QUEUE = "Lenovo_M1520D_Native"
USB = "usb://Lenovo/M1520D?serial=ISOLATED001"

# No system printer, installer, launchd, GUI or privileged command on this PATH.
STUB = r'''#!/bin/sh
set -eu
cd "$FAKE_ROOT"
cmd=${0##*/}
echo "$cmd $*" >> calls
fail_once() {
    if [ -e "fail-$1" ]; then rm "fail-$1"; exit 9; fi
}
case "$cmd" in
    id) echo "${FAKE_UID:-0}" ;;
    stat) if [ "$2" = '%Su' ]; then echo test; else echo 501; fi ;;
    install) [ "$1 $2 $3 $4 $5 $6 $7" = "-S -o root -g wheel -m 0644" ]
             /usr/bin/install -S -m 0644 "$8" "$9" ;;
    codesign|cupstestppd|chown|lp) : ;;
    lpinfo) echo "direct $TEST_USB" ;;
    lpoptions) echo "printer-is-shared=$(cat shared)" ;;
    cupsctl) case "${1:-}" in
                 --share-printers) echo 1 > sharing ;;
                 --no-share-printers) echo 0 > sharing ;;
                 "") echo "_share_printers=$(cat sharing)" ;;
                 *) exit 98 ;;
             esac ;;
    ipptool) if [ -f attributes ]; then cat attributes; fi
             echo 'printer-uuid (uri) = urn:uuid:00000000-0000-0000-0000-000000000001' ;;
    lpstat)
        case "$1" in
            -v) if [ "$#" = 1 ]; then fail_once cups; exit 0; fi
                [ -f "route-$2" ] || exit 1; echo "用于$2的设备：$(cat "route-$2")" ;;
            -W) fail_once jobs; cat jobs ;;
            *) exit 91 ;;
        esac ;;
    osascript)
        [ "$1" = - ] && [ "$2" = "$TEST_QUEUE" ]
        shift
        cat >/dev/null
        FAKE_UID=0 "$FAKE_ROOT/bin/lpadmin" -p "$@" ;;
    lpadmin)
        [ "${FAKE_UID:-0}" = 0 ] || exit 1
        q=$2
        case "$1" in
            -x) rm -f "route-$q" "etc/cups/ppd/$q.ppd"; exit 0 ;;
            -p) shift 2 ;;
            *) exit 92 ;;
        esac
        while [ "$#" -gt 0 ]; do
            case "$1" in
                -P) cp "$2" "etc/cups/ppd/$q.ppd"; shift 2 ;;
                -v) echo "$2" > "route-$q"; shift 2 ;;
                -o) if [ -e fail-ignore ]; then rm fail-ignore; exit 0; fi
                    case "$2" in printer-is-shared=*) echo "${2#*=}" > shared; fail_once share ;; esac
                    shift 2 ;;
                -u) [ "$2" = allow:all ]; fail_once acl; echo "$2" > "acl-$q"; shift 2 ;;
                -D) shift 2 ;;
                -E) shift ;;
                *) exit 93 ;;
            esac
        done ;;
    launchctl)
        case "$1" in
            print-disabled)
                [ "$2" = system ]
                echo 'disabled services = {'
                if [ -f disabled ]; then printf '    "%s" => disabled\n' "$TEST_LABEL"; fi
                printf '    "%s.other" => disabled\n' "$TEST_LABEL"
                echo '}' ;;
            print) [ "$2" = "system/$TEST_LABEL" ] && [ -f loaded ] || exit 1 ;;
            bootout) [ "$2" = "system/$TEST_LABEL" ]; fail_once bootout; rm loaded ;;
            bootstrap) [ "$3" = "$FAKE_ROOT/Library/LaunchDaemons/$TEST_LABEL.plist" ]
                       [ ! -f disabled ] || { echo "Bootstrap failed: 5: Input/output error" >&2; exit 5; }
                       [ ! -f loaded ]; cp "$3" loaded; fail_once bootstrap ;;
            asuser) fail_once migrate ;;
            *) exit 94 ;;
        esac ;;
    dscl) printf '%s\n' 'standard 501' 'second 502' 'third 503' 'root 0' '_daemon 504' ;;
    sudo) if [ "$1" = -n ]; then
              [ "$2" = -H ] && [ "$3" = -u ] && [ "$5" = -- ]
              case "$4" in "#501"|"#502"|"#503") ;; *) exit 96 ;; esac
              account_home="$FAKE_ROOT/home-${4#\#}"
              shift 5
              HOME="$account_home" "$@"
              exit $?
          fi
          case "$*" in
              *legacy-defaults*) for group do :; done
                  if [ -f "legacy-$group" ]; then cat "legacy-$group"; fi ;;
              *) cat legacy ;;
          esac ;;
    *) echo "Unexpected command $cmd" >&2; exit 95 ;;
esac
'''


class Registration(unittest.TestCase):
    def setUp(self):
        self.assertNotEqual(os.geteuid(), 0, "Run as an ordinary user")
        tmp = tempfile.TemporaryDirectory(prefix="m1520d-test-", dir="/private/tmp")
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.bin = self.root / "bin"
        self.plist = self.root / "Library/LaunchDaemons" / (LABEL + ".plist")
        self.loaded = self.root / "loaded"
        self.app = self.root / "Applications/M1520D.app"
        self.link = self.root / "Library/Image Capture/Devices/io.github.m1520d.settings.ica.app"
        self.marker = self.root / "var/run/io.github.m1520d.settings.installing"
        self.ppd = self.root / ("etc/cups/ppd/" + QUEUE + ".ppd")
        self.route = self.root / ("route-" + QUEUE)
        self.shared = self.root / "shared"
        self.setup = self.app / "Contents/Resources/setup.sh"
        for d in (self.bin, self.app.parent, self.ppd.parent, self.marker.parent,
                  self.link.parent, self.plist.parent, self.root / "Library/Printers"):
            d.mkdir(parents=True)
        for name in ("dirname tr grep sed plutil chmod cat rm mkdir touch cp mv cmp find "
                     "readlink hexdump awk mktemp basename").split():
            (self.bin / name).symlink_to(shutil.which(name, path="/usr/bin:/bin"))
        for name in ("id stat lpstat lpinfo lpoptions cupsctl ipptool lpadmin lp launchctl "
                     "codesign cupstestppd chown sudo osascript dscl install").split():
            path = self.bin / name
            path.write_text(STUB)
            path.chmod(0o700)
        self.env = dict(PATH=str(self.bin), HOME=str(self.root), FAKE_ROOT=str(self.root),
                        TEST_USB=USB, TEST_LABEL=LABEL, TEST_QUEUE=QUEUE)
        for name, value in (("sharing", "1"), ("shared", "false"), ("jobs", ""), ("legacy", "")):
            (self.root / name).write_text(value)
        self.installer = self.root / "register"
        self.installer.write_text(self.isolate("scripts/native-package-install.sh"))

    def isolate(self, name):
        script = (ROOT / name).read_text()
        script = script.replace("PATH=/usr/bin:/bin:/usr/sbin:/sbin", "PATH=" + str(self.bin))
        for prefix in ("/Applications/", "/Library/LaunchDaemons/", "/Library/Image Capture/",
                       "/Library/Printers/", "/etc/cups/ppd/", "/var/run/"):
            script = script.replace(prefix, str(self.root) + prefix)
        script = re.sub(r"/(?:usr/)?s?bin/(lp\w*|cupsctl|ipptool|launchctl|osascript|sudo|dscl)\b",
                        str(self.bin) + r"/\1", script)
        return script

    def execute(self, *args, fail=False):
        run = subprocess.run(args, cwd=self.root, env=self.env, capture_output=True, text=True, timeout=12)
        self.assertEqual(run.returncode != 0, fail, run.stderr + run.stdout)
        return run.stdout.strip()

    def install(self, profile="native", fail=False):
        state = self.root / "install-state"
        if state.exists():
            shutil.rmtree(state)
        self.execute("/bin/sh", self.installer, "preinstall", profile, "/")
        test = profile == "test"
        app = self.app.with_name("M1520D-Install-Test.app") if test else self.app
        bundle = "io.github.m1520d.settings" + (".install-test" if test else "")
        link = self.link.with_name(bundle + ".ica.app")
        module = app / "Contents/PlugIns/M1520D-Scanner.app"
        for d in (app / "Contents/Helpers", app / "Contents/Resources", module / "Contents/MacOS"):
            d.mkdir(parents=True, exist_ok=True)
        (self.root / "Library/Printers" / (bundle + ".icns")).write_bytes(b"")
        (app / "Contents/Info.plist").write_bytes(plistlib.dumps({"CFBundleIdentifier": bundle}))
        (app / "Contents/Resources/setup.sh").write_text(self.isolate("scripts/native-settings.sh"))
        (app / "Contents/Resources/M1520D.ppd").write_text(self.isolate("src/cups/M1520D.ppd"))
        (module / "Contents/MacOS/M1520DScanner").touch()
        binary = app / "Contents/Helpers/m1520d-cups-filter"
        binary.touch()
        binary.chmod(0o755)
        if not link.is_symlink():
            link.symlink_to(module)
        self.execute("/bin/sh", self.installer, "postinstall", profile, "/", fail=fail)
        self.assertFalse(self.marker.exists())

    def mode(self, *args, fail=False):
        return self.execute("/bin/sh", self.setup, "session-mode", *args, fail=fail)

    def configuration(self, on):
        self.assertEqual(list(self.plist.parent.iterdir()), [self.plist])
        self.assertEqual(self.loaded.read_bytes(), self.plist.read_bytes())
        config = plistlib.loads(self.plist.read_bytes())
        self.assertEqual(config["Label"], LABEL)
        self.assertEqual(config["KeepAlive"], {"PathState": {str(self.app): False}})
        self.assertNotIn("RunAtLoad", config)
        self.assertNotIn("Sockets", config)
        self.assertEqual("LaunchEvents" in config, on)
        if on:
            events = config["LaunchEvents"]["com.apple.bonjour.registration"]
            self.assertEqual(list(events), ["m1520d-cups-airprint"])
            self.assertIn(b"rp=printers/Lenovo_M1520D_Native", events["m1520d-cups-airprint"]["TXTRecord"])
        self.assertEqual(self.shared.read_text().strip(), str(on).lower())
        self.assertEqual(self.mode(), "airprint" if on else "serve")
        self.assertEqual(list(self.marker.parent.iterdir()), [])
        return config["ProgramArguments"]

    def test_queue_icon_upgrade_rollback_and_removal(self):
        self.install()
        data = self.root / "Library/Printers"
        queue_icon = data / "io.github.m1520d.settings.icns"
        self.assertFalse(queue_icon.exists())
        self.assertNotIn("APPrinterIconPath", self.ppd.read_text())
        original = data / "OEM.icns"
        original.write_bytes(b"icns-original")
        original.chmod(0o755)
        (self.app / "Contents/Resources/M1520D.icns").symlink_to(original)
        self.install()
        self.assertIn(f'*APPrinterIconPath: "{queue_icon}"', self.ppd.read_text())
        self.assertEqual(queue_icon.read_bytes(), original.read_bytes())
        self.assertEqual(queue_icon.stat().st_mode & 0o777, 0o644)
        self.assertEqual(original.stat().st_mode & 0o777, 0o755)
        original.write_bytes(b"icns-updated")
        (self.root / "fail-migrate").touch()
        self.install(fail=True)
        self.assertEqual(queue_icon.read_bytes(), b"icns-original")
        self.install()
        self.assertEqual(queue_icon.read_bytes(), b"icns-updated")
        self.mode("serve")
        self.install("test")
        self.assertEqual(queue_icon.read_bytes(), b"icns-updated")
        args = self.configuration(False)
        self.app.rename(self.root / "Trash")
        self.execute(*args)
        self.assertFalse(queue_icon.exists())
        self.assertTrue(original.exists())

    def test_toggle_and_upgrade(self):
        self.install()
        self.configuration(True)
        self.mode("airprint")
        self.configuration(True)
        self.install()
        self.configuration(True)
        self.mode("serve")
        self.configuration(False)
        self.shared.write_text("true")
        self.assertEqual(self.mode(), "serve")
        self.mode("serve")
        self.install()
        self.configuration(False)
        (self.root / "sharing").write_text("0")
        self.mode("airprint", fail=True)
        self.configuration(False)

    def test_disabled_airprint_fresh_install_and_recovery(self):
        (self.root / "disabled").touch()
        self.install()
        self.assertTrue(self.route.is_file() and self.link.is_symlink() and self.app.is_dir())
        self.assertNotIn("LaunchEvents", plistlib.loads(self.plist.read_bytes()))
        self.assertFalse(self.loaded.exists())
        self.assertEqual(self.mode(), "serve")
        self.mode("airprint", fail=True)
        # Reproduce a failed upgrade with the USB queue and scanner symlink left behind.
        shutil.rmtree(self.app)
        self.plist.unlink()
        self.shared.write_text("true")
        self.install()
        self.assertTrue(self.app.is_dir() and self.link.resolve().is_dir())
        self.assertEqual(self.shared.read_text().strip(), "false")
        self.assertNotIn("launchctl bootstrap ", (self.root / "calls").read_text())
        self.assertNotIn("launchctl enable ", (self.root / "calls").read_text())
        (self.root / "disabled").unlink()
        self.mode("airprint")
        self.configuration(True)

    def test_upgrade_when_system_sharing_was_turned_off(self):
        self.install()
        self.configuration(True)
        (self.root / "sharing").write_text("0")
        self.install()
        self.configuration(False)
        self.assertEqual(self.route.read_text().strip(), USB)
        self.assertTrue(self.link.resolve().is_dir())
        self.assertEqual((self.root / "sharing").read_text(), "0")
        (self.root / "sharing").write_text("1")
        self.mode("airprint")
        self.configuration(True)
        self.assertEqual((self.root / ("acl-" + QUEUE)).read_text().strip(), "allow:all")

    def test_unknown_sharing_state_rolls_back_upgrade(self):
        self.install()
        (self.root / "sharing").write_text("unknown")
        self.install(fail=True)
        self.configuration(True)

    def test_reinstall_reattaches_usb_queue_after_app_removal(self):
        self.install()
        shutil.rmtree(self.app)
        self.plist.unlink()
        self.loaded.unlink()
        (self.root / ("acl-" + QUEUE)).write_text("restricted")
        self.install()
        self.configuration(True)
        self.assertTrue(self.link.resolve().is_dir())
        self.assertEqual(self.route.read_text().strip(), USB)
        self.assertEqual((self.root / ("acl-" + QUEUE)).read_text().strip(), "allow:all")

    def test_first_install_without_system_sharing(self):
        (self.root / "sharing").write_text("0")
        self.install()
        self.configuration(True)
        self.assertEqual((self.root / "sharing").read_text().strip(), "1")
        self.assertEqual((self.root / ("acl-" + QUEUE)).read_text().strip(), "allow:all")

    def test_acl_failure_restores_local_only_install(self):
        (self.root / "sharing").write_text("0")
        (self.root / "fail-acl").touch()
        self.install()
        self.configuration(False)
        self.assertEqual((self.root / "sharing").read_text().strip(), "0")
        self.assertFalse((self.root / ("acl-" + QUEUE)).exists())

    def test_upgrade_repairs_enabled_ipad_access(self):
        self.install()
        acl = self.root / ("acl-" + QUEUE)
        acl.write_text("restricted")
        self.install()
        self.assertEqual(acl.read_text().strip(), "allow:all")
        self.mode("serve")
        acl.write_text("restricted")
        self.install()
        self.configuration(False)
        self.assertEqual(acl.read_text(), "restricted")

    def test_first_install_discovery_failure_preserves_local_queue(self):
        (self.root / "fail-bootstrap").touch()
        self.install()
        self.configuration(False)
        self.assertTrue(self.route.exists())

    def next_boot(self):
        self.assertTrue(self.plist.is_file())
        self.assertFalse(self.loaded.exists())
        self.execute(self.bin / "launchctl", "bootstrap", "system", self.plist)
        self.execute(*plistlib.loads(self.loaded.read_bytes())["ProgramArguments"])

    def test_usb_identity_and_rollback(self):
        base = "usb://Lenovo/M1520D?"
        original = base + "location=123&serial=IS%4F-12_3%20A&interface=1"
        self.env["TEST_USB"] = original
        self.install()
        self.configuration(True)
        self.assertIn('*APScannerUUID: "49534F2D-3132-5F33-2041-000000000000"', self.ppd.read_text())
        updated = base + "serial=ISO-12_3%20A&location=456"
        self.env["TEST_USB"] = updated
        (self.root / "fail-migrate").touch()
        self.install(fail=True)
        self.assertEqual(self.route.read_text().strip(), original)
        self.install()
        self.assertEqual(self.route.read_text().strip(), updated)
        self.env["TEST_USB"] = base + "serial=OTHER"
        self.execute("/bin/sh", self.installer, "preinstall", "native", "/", fail=True)
        self.assertEqual(self.route.read_text().strip(), updated)

    def test_reject_ambiguous_or_invalid_usb(self):
        base = "usb://Lenovo/M1520D?"
        for query in ["location=4", "serial=", "serial=A&serial=B", "serial=A%00", "serial=%0A",
                      "serial=%0", "serial=A%XY", "serial=X#serial=Y", "serial=A\ndirect " + base + "serial=B"]:
            with self.subTest(query=query):
                self.env["TEST_USB"] = base + query
                self.execute("/bin/sh", self.installer, "preinstall", "native", "/", fail=True)
                self.assertFalse(self.marker.exists() or self.route.exists())

    def test_legacy_and_native_removal_match(self):
        self.install()
        program = self.configuration(True)[2]
        legacy = self.isolate("scripts/setup.sh")
        self.assertIn("clean='" + program + "'", legacy)
        self.assertIn("clean_pdf='" + self.configuration(True)[-1] + "'", legacy)

    def test_remove_when_off(self):
        self.install()
        self.mode("airprint")
        self.mode("serve")
        args = self.configuration(False)
        self.execute(*args)
        self.assertTrue(self.route.exists())
        self.marker.touch()
        self.app.rename(self.root / "Trash")
        self.execute(*args)
        self.assertTrue(self.route.exists())
        self.marker.unlink()
        (self.root / "fail-jobs").touch()
        self.execute(*args)
        self.assertTrue(self.route.exists())
        self.assertFalse(self.loaded.exists())
        (self.root / "jobs").write_text("pending-job")
        self.next_boot()
        self.assertTrue(self.route.exists() and self.link.is_symlink() and self.plist.exists())
        self.assertFalse(self.loaded.exists())
        self.assertEqual((self.root / "jobs").read_text(), "pending-job")
        (self.root / "jobs").write_text("")
        self.next_boot()
        self.assertFalse(self.route.exists() or self.link.is_symlink() or self.plist.exists() or self.loaded.exists())

    def test_pdf_links_after_uninstall(self):
        self.install()
        self.mode("serve")
        args = self.configuration(False)
        links = []
        for uid in (501, 502, 503, 504):
            link = self.root / f"home-{uid}/Library/PDF Services/M1520D 本次打印.app"
            link.parent.mkdir(parents=True)
            links.append(link)
        ours, foreign, regular, daemon = links
        ours.symlink_to(self.app)
        foreign.symlink_to("another workflow.app")
        regular.write_text("Keep this file")
        daemon.symlink_to(self.app)
        self.execute(*args)
        self.assertTrue(ours.is_symlink())
        self.app.rename(self.root / "Trash")
        self.execute(*args)
        self.assertFalse(ours.is_symlink())
        self.assertEqual(os.readlink(foreign), "another workflow.app")
        self.assertEqual(regular.read_text(), "Keep this file")
        self.assertTrue(daemon.is_symlink())

    def test_validated_legacy_defaults_and_shared_reads(self):
        (self.root / "legacy-tone").write_text("42 -1 0 2")
        (self.root / "legacy-pages").write_text("* on")
        (self.root / "legacy-toner").write_text("off")
        self.install()
        calls = (self.root / "calls").read_text()
        self.assertIn("-o m1520d-tone-default=42:-1:0:2", calls)
        self.assertIn("-o m1520d-toner-default=off", calls)
        self.assertNotIn("-o m1520d-rotation-default=", calls)
        (self.root / "attributes").write_text(
            "    m1520d-tone-default (nameWithoutLanguage) = 42:-1:0:2\n"
            "    m1520d-skip-blank-default (nameWithoutLanguage) = on\n")
        self.assertEqual(self.execute("/bin/sh", self.setup, "tone"), "42 -1 0 2")
        self.assertEqual(self.execute("/bin/sh", self.setup, "pages"), "0 on")

    def test_standard_user_settings_authorization(self):
        self.install()
        self.env["FAKE_UID"] = "501"
        self.execute("/bin/sh", self.setup, "pages", "180", "on")
        calls = (self.root / "calls").read_text()
        self.assertIn("osascript - " + QUEUE + " -o m1520d-rotation-default=180 -o m1520d-skip-blank-default=on", calls)
        self.execute("/bin/sh", self.setup, "pages", "90", "on", fail=True)
        self.assertEqual((self.root / "calls").read_text().count("osascript - "), 1)

    def test_foreign_ownership(self):
        self.install()
        args = self.configuration(True)
        self.ppd.write_text("different filter")
        self.mode("airprint", fail=True)
        self.app.rename(self.root / "Trash")
        self.link.unlink()
        self.link.symlink_to("other-driver")
        self.execute(*args)
        self.assertTrue(self.route.exists() and self.link.is_symlink())
        self.assertFalse(self.loaded.exists())

    def test_removed_queue_and_offline_scheduler(self):
        self.install()
        args = self.configuration(True)
        self.app.rename(self.root / "Trash")
        self.route.unlink()
        (self.root / "fail-cups").touch()
        self.execute(*args)
        self.assertTrue(self.link.is_symlink() and self.plist.exists())
        self.next_boot()
        self.assertFalse(self.link.is_symlink() or self.loaded.exists() or self.plist.exists())

    def test_other_queue(self):
        self.install()
        self.mode("airprint")
        args = self.configuration(True)
        self.app.rename(self.root / "Trash")
        self.route.write_text("ipp://example.invalid/usb://Lenovo/M1520D?serial=example")
        self.execute(*args)
        self.assertTrue(self.route.exists())
        self.assertFalse(self.link.is_symlink() or self.loaded.exists())

    def test_rollback(self):
        self.install()
        self.mode("serve")
        for before, target in ((False, "airprint"), (True, "serve")):
            original = self.plist.read_bytes()
            for failure in ("bootout", "bootstrap", "share", "ignore"):
                (self.root / ("fail-" + failure)).touch()
                self.mode(target, fail=True)
                self.assertEqual(self.plist.read_bytes(), original)
                self.configuration(before)
            self.mode(target)
        self.plist.write_bytes(plistlib.dumps({"Label": "foreign"}))
        self.mode("airprint", fail=True)
        self.assertEqual(plistlib.loads(self.plist.read_bytes()), {"Label": "foreign"})

    def test_failed_install_and_migration(self):
        (self.root / "sharing").write_text("0")
        (self.root / "fail-migrate").touch()
        self.install(fail=True)
        self.assertFalse(self.app.exists() or self.loaded.exists() or self.plist.exists()
                         or self.link.is_symlink() or self.route.exists())
        self.install()
        self.configuration(True)
        original = self.plist.read_bytes()
        (self.root / "fail-migrate").touch()
        self.install(fail=True)
        self.assertEqual(self.plist.read_bytes(), original)
        self.configuration(True)

    def test_test_profile_is_isolated(self):
        self.install("test")
        self.assertFalse(self.route.exists() or self.loaded.exists() or self.plist.exists()
                         or self.link.is_symlink() or self.app.exists())

    def test_upgrade_old_registration_and_pending_job(self):
        self.install()
        self.mode("airprint")
        previous = plistlib.loads(self.plist.read_bytes())
        previous["ProgramArguments"][2] = "exit 0"
        self.plist.write_bytes(plistlib.dumps(previous))
        self.loaded.write_bytes(self.plist.read_bytes())
        self.install()
        self.assertIn("not-completed", self.configuration(True)[2])
        shutil.rmtree(self.root / "install-state")
        (self.root / "jobs").write_text("pending-job")
        self.execute("/bin/sh", self.installer, "preinstall", "native", "/", fail=True)
        self.configuration(True)
        self.assertFalse(self.marker.exists())


if __name__ == "__main__":
    unittest.main(verbosity=2)
