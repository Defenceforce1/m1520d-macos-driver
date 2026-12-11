"""Check the final CUPS filter on files only, with no queue or USB connection."""
import os
from pathlib import Path
import subprocess
import tempfile

build = Path(__file__).resolve().parents[1] / "build"

with tempfile.TemporaryDirectory() as temporary:
    for fmt, mime in [("urf", "image/urf"), ("pwg", "image/pwg-raster")]:
        for sides in ["one-sided", "two-sided-long-edge"]:
            raster = Path(temporary) / f"{fmt}-{sides}"
            subprocess.run([build / "test-ipp-raster", raster, fmt, sides], check=True)

            def check(content_type, options, expected, success=True):
                result = subprocess.run(
                    [build / "m1520d-cups-filter", "1", "qa", "Synthetic", "2", options, raster],
                    env=dict(os.environ, CONTENT_TYPE=content_type),
                    stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
                assert (result.returncode == 0) == success, result.stderr
                records = [line for line in result.stderr.splitlines() if line.startswith("PAGE:")]
                assert records == expected, (fmt, sides, records, expected)

            job = f"sides={sides} media=A4"
            sheets = 3 if sides == "one-sided" else 2
            check(mime, job, [f"PAGE: {i+1} 2" for i in range(sheets)])
            check(mime, job + " m1520d-skip-blank=on", ["PAGE: 1 2", "PAGE: 2 2"])
            check("application/pdf", job, [])
            with raster.open("r+b") as output:
                output.truncate(64)
            check(mime, job, [], success=False)
print("Direct URF/PWG sheet accounting, copies, duplex, blank skip and rejected jobs: OK")
