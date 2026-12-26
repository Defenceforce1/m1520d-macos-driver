"""Exercise the fake USB driver over an isolated loopback IPP listener."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
import os
from pathlib import Path
import re
import socket
import subprocess
import tempfile
import threading
import time
from urllib.request import urlopen

# The executable and URF generator are fixed make targets; no live queue is used.
binary = Path("build/test-ipp-server").resolve()
generator = Path("build/test-ipp-raster").resolve()
workspace = tempfile.TemporaryDirectory(prefix="m1520d-ipp-test-")
run = Path(workspace.name)
fixture = run / "test.urf"
subprocess.run([generator, fixture], check=True)
spool, output, state = (run/name for name in ("spool", "output", "state"))
with socket.socket() as sock:
    sock.bind(("127.0.0.1", 0))
    port = sock.getsockname()[1]
uri = f"ipp://127.0.0.1:{port}/ipp/print"
env = dict(os.environ, M1520D_TEST_STATE=str(state), M1520D_TEST_OUTPUT=str(output))
env["LC_ALL"] = "C"
env.pop("CUPS_SERVER", None)
env.pop("IPP_PORT", None)
env.pop("M1520D_MANAGED_LOG", None)

def mode(value):
    temporary = run/"next"
    temporary.write_text(value)
    temporary.replace(state)

def stream():
    return output.read_bytes() if output.exists() else b""

def eventually(predicate, timeout=16):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if result := predicate(): return result
        time.sleep(0.20)
    raise AssertionError(f"condition timed out: {run}")

def request(operation, attrs="", job="", expected="successful-ok", body=None, language="en"):
    spec = run/f"request-{threading.get_ident()}.test"
    template = f"""{{ OPERATION {operation}
    GROUP operation-attributes-tag
    ATTR charset attributes-charset utf-8
    ATTR language attributes-natural-language {language}
    ATTR uri printer-uri $uri
    ATTR name requesting-user-name audit
    {attrs}
    {"GROUP job-attributes-tag" if job else ""}
    {job}
    {"FILE " + '"' + str(body) + '"' if body else ""}
    STATUS {expected}
    }}"""
    spec.write_text(template, encoding="utf-8")
    proc = subprocess.run(["/usr/bin/ipptool", "-tv", "-T", "4", uri, spec], capture_output=True, env=env,
                          text=True, timeout=8)
    assert proc.returncode == 0, proc.stdout + proc.stderr
    return proc.stdout

duplex = "ATTR keyword sides two-sided-long-edge"
body = {"mime": "ATTR mimeMediaType document-format image/urf", "file": fixture}
def submit(job="", expected="successful-ok"):
    answer = request("Print-Job", body["mime"], job, expected, body["file"])
    if expected == "successful-ok": return int(re.search(r"job-id \(integer\) = (\d+)", answer)[1])
    assert not re.search(r"job-id \(integer\) = \d+", answer)

def get_state(job):
    return re.search(r"job-state \(enum\) = (\w+)", request("Get-Job-Attributes", f"ATTR integer job-id {job}"))[1]

def get_printer_status():
    attrs = request("Get-Printer-Attributes")
    pstate = re.search(r"printer-state \(enum\) = (\w+)", attrs)[1]
    message = re.search(r"printer-state-message \(textWithoutLanguage\) = (.*)", attrs)[1]
    reasons_line = re.search(r"printer-state-reasons \([^)]+\) = (.*)", attrs)
    reasons = [r.strip() for r in reasons_line[1].split(",")]
    return pstate, message, reasons

@contextmanager
def serve(limit, fds=(), **options):
    child_env = dict(env, M1520D_TEST_QUEUE_LIMIT=str(limit), **options)
    with (run / f"server-{limit}.log").open("ab") as log:
        process = subprocess.Popen([binary, "serve", spool, str(port)], env=child_env, pass_fds=fds, stdout=log, stderr=log)

        def owns_listener():
            assert process.poll() is None, (process.returncode, run)
            check = subprocess.run(
                ["/usr/sbin/lsof", "-a", "-nP", "-p", str(process.pid),
                 f"-iTCP@127.0.0.1:{port}", "-sTCP:LISTEN"],
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=3,
            )
            return check.returncode == 0

        try:
            eventually(owns_listener)
            yield process
        finally:
            if process.poll() is None:
                process.terminate()
            process.wait(timeout=12)

mode("offline")
with serve(12) as producer:
    restored = [submit() for _ in range(9)]
    assert len(set(restored)) == 9
    assert b"" == stream()
    producer.kill()
    producer.wait(timeout=5)

with serve(8) as current:
    assert all(get_state(job) in ["processing", "pending"] for job in restored)
    submit(expected="server-error-busy")
    print("Queue over current limit: all 9 old job IDs restored; new job refused", flush=True)
    for problem in ("port-timeout", "port-short", "id-timeout", "id-short", "both-stall", "port-fault", "paper", "no-feed"):
        mode(problem)
        time.sleep(1.15)
        assert not stream(), (problem, len(stream()))
    mode("ready")
    eventually(lambda: all(get_state(job) == "completed" for job in restored), timeout=35)
    starts = b"\x1bLH@sj"
    assert stream().count(starts) == stream().count(b"@PJL EOJ") == 9
    print("Unverified status, empty paper and misfeed started no output; recovery transmitted exactly 9 times", flush=True)
    for index, fallback in enumerate(("port-stall", "id-stall", "id-only", "home"), start=10):
        mode(fallback)
        job = submit()
        eventually(lambda: get_state(job) == "completed")
        assert stream().count(starts) == index, fallback
    print("Fallback query succeeds after one STALL; plain device ID and scanner homing case behave as intended", flush=True)
    capabilities = request("Get-Printer-Attributes")
    for attribute, values in {
        "document-format-supported": ["image/urf", "image/pwg-raster"],
        "urf-supported": ["W8", "PQ3-4-5", "RS600-1200"],
        "media-supported": ["iso_a4_210x297mm", "iso_a5_148x210mm"],
        "media-type-supported": ["stationery-recycled", "stationery-heavyweight"],
        "sides-default": ["two-sided-long-edge"],
        "sides-supported": ["one-sided", "two-sided-long-edge", "two-sided-short-edge"],
        "print-quality-supported": [],
    }.items():
        line = next((line for line in capabilities.splitlines() if line.strip().startswith(attribute + " (")), "")
        assert line and all(value in line for value in values), (attribute, line)
    for language, label in (("en", "Recycled Paper"), ("zh-cn", "再生纸")):
        attributes = request("Get-Printer-Attributes", language=language)
        strings = re.search(r"printer-strings-uri \(uri\) = (http://[^\s]+)", attributes)
        assert strings, attributes
        with urlopen(strings[1], timeout=4) as response:
            assert f'"media-type.stationery-recycled" = "{label}";' in response.read().decode("utf-8")
    assert "job-presets-supported (" not in capabilities
    quality = next(line for line in capabilities.splitlines() if "print-quality-supported (" in line)
    assert all(value in quality for value in ("draft","normal","high")), quality
    request("Validate-Job", "ATTR mimeMediaType document-format application/pdf",
            expected="client-error-attributes-or-values-not-supported")
    recycled_a4 = ("ATTR collection media-col { MEMBER collection media-size "
                   "{ MEMBER integer x-dimension 21000 MEMBER integer y-dimension 29700 } "
                   "MEMBER keyword media-type stationery-recycled }")
    request("Validate-Job", body["mime"],
            f"{duplex}\n{recycled_a4}\nATTR enum print-quality 4\nATTR integer copies 2")
    print("Driverless IPP advertises media and duplex capabilities and accepts recycled A4 duplex", flush=True)
    incorrect = ["ATTR keyword media iso_a5_148x210mm",
                 "ATTR keyword media-type labels",
                 "ATTR collection media-col { MEMBER keyword media-type stationery-heavyweight }",
                 "ATTR collection media-col { MEMBER collection media-size { MEMBER integer x-dimension 14800 MEMBER integer y-dimension 21000 } }"]
    size = len(stream())
    for combination in incorrect:
        request("Validate-Job", body["mime"], combination)
        request("Validate-Job", body["mime"], "ATTR keyword sides one-sided\n" + combination)
        settings = f"{duplex}\n{combination}"
        request("Validate-Job", body["mime"], settings, "client-error-attributes-or-values-not-supported")
        request("Create-Job", "", settings, "client-error-attributes-or-values-not-supported")
        submit(settings, "client-error-attributes-or-values-not-supported")
        assert len(stream()) == size
    print("Validate-Job, Create-Job and Print-Job rejected 4 illegal duplex combinations", flush=True)
    request("Validate-Job", body["mime"], "ATTR integer copies 99")
    request("Validate-Job", body["mime"], "ATTR integer copies 100", "client-error-attributes-or-values-not-supported")
    print("IPP copies: 99 accepted, 100 rejected", flush=True)
    mode("broken")
    failing = submit()
    eventually(lambda: get_state(failing) == "aborted")
    partial = len(stream())
    assert partial > size
    current.kill()
    current.wait(timeout=5)

mode("ready")
with serve(8):
    time.sleep(1.25)
    assert len(stream()) == partial
    native_client = Path("build/test-ipp-native-client").resolve()
    result = subprocess.run([native_client, uri, fixture], env=env, capture_output=True, text=True, timeout=12)
    assert result.returncode == 0, result.stderr + result.stdout
    final = int(result.stdout)
    eventually(lambda: get_state(final) == "completed")
    job_stream = stream()[partial:]
    assert b"@PJL SET DUPLEX=ON" in job_stream
    assert b"@PJL SET COPIES=2" in job_stream
    assert b"\x1bLH@sp\x02\x02" in job_stream  # LHPL recycled media type
    assert stream().count(starts) == 14
    page_marker = b"\x1bLH@sp"
    assert job_stream.count(page_marker) == 2  # one logical side plus a white back
    for pages in (2, 3, 4):
        path = run / f"duplex-{pages}.urf"
        subprocess.run([generator, path, "urf", "two-sided-long-edge", str(pages)], check=True)
        before = len(stream())
        receipt = request("Print-Job", body["mime"], duplex, body=path)
        job = int(re.search(r"job-id \(integer\) = (\d+)", receipt)[1])
        eventually(lambda: get_state(job) == "completed")
        sides = stream()[before:].split(page_marker)[1:]
        assert len(sides) == pages + pages % 2, (pages, len(sides))
        if pages == 3:
            # The generated second page is already blank; compare complete
            # encoded data up to the final end-of-job command.
            assert sides[1] == sides[3].split(b"\x1b%-12345X@PJL EOJ")[0]
    print("Odd duplex jobs padded once, even jobs unchanged; final back is white", flush=True)
    print("A partial USB write was not replayed; recycled A4 duplex and two copies reached the USB backend", flush=True)
    for settings, expected in [("", True), ("ATTR keyword sides one-sided", False),
                               ("ATTR keyword sides two-sided-short-edge", True),
                               ("ATTR collection media-col { MEMBER keyword media-type stationery-heavyweight }", False)]:
        before = len(stream())
        receipt = request("Print-Job", body["mime"], settings, body=run / "duplex-2.urf")
        job = int(re.search(r"job-id \(integer\) = (\d+)", receipt)[1])
        eventually(lambda: get_state(job) == "completed")
        assert (b"@PJL SET DUPLEX=ON" in stream()[before:]) == expected, settings
    print("Default duplex, explicit simplex/short edge and heavyweight fallback OK", flush=True)
# Never register with launchd. Simulate descriptor handoff in reverse order.
with socket.socket(socket.AF_INET6) as v6, socket.socket() as v4:
    v6.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
    v6.bind(("::1",0))
    port = v6.getsockname()[1]
    v4.bind(("127.0.0.1", port))
    v4.listen()
    v6.listen()
    pair = v6.fileno(),v4.fileno()
    with serve(8, pair, M1520D_TEST_LISTENERS="%d,%d" % pair):
        for host in ("127.0.0.1","[::1]"):
            uri = f"ipp://{host}:{port}/ipp/print"
            visible = request("Get-Printer-Attributes")
            assert "printer-name" in visible
            subprocess.run([native_client, "--verify-uri", uri], check=True, timeout=8, env=env)
    print("IPv4/IPv6 activation and IPP over both loopback addresses OK", flush=True)

uri = f"ipp://127.0.0.1:{port}/ipp/print"
mode("offline")
with serve(8, M1520D_TEST_REMOTE="1"):
    submit(expected="server-error-not-accepting-jobs")
    request("Create-Job", expected="server-error-not-accepting-jobs")
    mode("ready")
    job = submit()
    eventually(lambda: get_state(job) == "completed")
    for result in (request("Get-Job-Attributes", f"ATTR integer job-id {job}"),
                   request("Get-Jobs", "ATTR keyword which-jobs completed")):
        assert "job-id (integer)" in result
        assert "job-name (" not in result and "job-originating-user-name (" not in result
    print("Disconnected LAN submissions refused, remote job tracking without names OK", flush=True)

mode("offline")
with serve(8):
    expected_states = [
        ("offline", "stopped", "Offline.", "offline"),
        ("cover-open", "stopped", "Cover open.", "cover-open"),
        ("media-jam", "stopped", "Paper jam.", "media-jam"),
        ("paper", "stopped", "Out of paper.", "media-empty"),
        ("no-feed", "stopped", "Out of paper.", "media-needed"),
        ("toner-empty", "stopped", "Supply empty.", "toner-empty"),
        ("port-timeout", "stopped", "Status unavailable.", "other"),
        ("id-timeout", "stopped", "Status unavailable.", "other"),
        ("both-stall", "stopped", "Status unavailable.", "other"),
        ("port-fault", "stopped", "Status unavailable.", "other"),
        ("open-busy", "stopped", "Status unavailable.", "other"),
        ("home-port-timeout", "stopped", "Status unavailable.", "other"),
        ("home", "idle", "Idle.", "none"),
        ("ready", "idle", "Idle.", "none"),
    ]
    for sim_mode, exp_state, exp_msg, exp_reason in expected_states:
        mode(sim_mode)
        last = [None]
        def matches(es=exp_state, em=exp_msg, er=exp_reason):
            last[0] = get_printer_status()
            st, msg, reasons = last[0]
            return st == es and msg == em and er in reasons and "paused" not in reasons
        try:
            eventually(matches, timeout=4)
        except AssertionError:
            raise AssertionError(f"mode={sim_mode} expected=({exp_state}, {exp_msg}, {exp_reason}) got={last[0]}")
    # Verify idle -> processing -> idle transition without stale status after job completion.
    mode("slow-ready")
    st, _, _ = get_printer_status()
    assert st == "idle", st
    job = submit()
    eventually(lambda: get_printer_status()[0] == "processing", timeout=4)
    eventually(lambda: get_state(job) == "completed", timeout=10)
    st, msg, reasons = get_printer_status()
    assert st == "idle" and msg == "Idle." and "none" in reasons, (st, msg, reasons)
    # Verify USB disconnect -> reconnect transitions stopped(offline) -> idle promptly.
    mode("offline")
    eventually(lambda: get_printer_status()[:2] == ("stopped", "Offline."), timeout=4)
    mode("ready")
    eventually(lambda: get_printer_status()[:2] == ("idle", "Idle."), timeout=4)
    # Verify concurrent Get-Printer-Attributes queries coalesce cleanly without error.
    mode("slow-ready")
    with ThreadPoolExecutor(max_workers=4) as pool:
        results = list(pool.map(lambda _: get_printer_status(), range(4)))
    assert all(st == "idle" and msg == "Idle." and "none" in reasons for st, msg, reasons in results), results
    print("Printer status transitions (offline, cover-open, jam, paper, unknown, home, concurrent, idle->processing->idle) OK", flush=True)

before = stream()
for flag in ("M1520D_TEST_JOB_BYTES","M1520D_TEST_QUEUE_BYTES"):
    with serve(8, **{flag:"1"}):
        request("Print-Job", body["mime"], expected="client-error-request-entity-too-large",
                body=run/"duplex-4.urf")
        assert not list((spool/"queue-1").glob("p*j*-*"))
        assert stream() == before
print("Per-job and queue quotas leave no partial raster or USB output", flush=True)
workspace.cleanup()
