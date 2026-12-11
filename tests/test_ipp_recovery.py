"""Exercise the fake USB driver over an isolated loopback IPP listener."""
from contextlib import contextmanager
import os
from pathlib import Path
import re
import socket
import subprocess
import tempfile
import time

# The executable and URF generator are fixed make targets; no live queue is used.
binary = Path("build/test-ipp-server").resolve()
generator = Path("build/test-ipp-raster").resolve()
run = Path(tempfile.mkdtemp(prefix="m1520d-ipp-test-"))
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

def request(operation, attrs="", job="", expected="successful-ok", body=None):
    spec = run/"request.test"
    template = f"""{{ OPERATION {operation}
    GROUP operation-attributes-tag
    ATTR charset attributes-charset utf-8
    ATTR language attributes-natural-language en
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

@contextmanager
def serve(limit):
    child_env = dict(env, M1520D_TEST_QUEUE_LIMIT=str(limit))
    with (run / f"server-{limit}.log").open("ab") as log:
        process = subprocess.Popen([binary, "serve", spool, str(port)], env=child_env, stdout=log, stderr=log)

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
    incorrect = ["ATTR keyword media iso_a5_148x210mm",
                 "ATTR keyword media-type labels",
                 "ATTR collection media-col { MEMBER keyword media-type stationery-heavyweight }",
                 "ATTR collection media-col { MEMBER collection media-size { MEMBER integer x-dimension 14800 MEMBER integer y-dimension 21000 } }"]
    size = len(stream())
    for combination in incorrect:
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
    final = submit(duplex)
    eventually(lambda: get_state(final) == "completed")
    assert b"@PJL SET DUPLEX=ON" in stream()[partial:]
    assert stream().count(starts) == 14
    print("A partial USB write was not replayed after restart; valid A4 duplex completed", flush=True)
print(run)
