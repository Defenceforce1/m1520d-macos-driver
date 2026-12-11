"""Check the final CUPS filter on files only, with no queue or USB connection."""
import os
from pathlib import Path
import struct
import subprocess
import tempfile

build = Path(__file__).resolve().parents[1] / "build"

with tempfile.TemporaryDirectory() as temporary:
    for fmt, mime in [("urf", "image/urf"), ("pwg", "image/pwg-raster")]:
        for sides in ["one-sided", "two-sided-long-edge"]:
            raster = Path(temporary) / f"{fmt}-{sides}"
            subprocess.run([build / "test-ipp-raster", raster, fmt, sides], check=True)

            def check(content_type, options, expected, page_count, success=True, added_back=False):
                result = subprocess.run(
                    [build / "m1520d-cups-filter", "1", "qa", "Synthetic", "2", options, raster],
                    env=dict(os.environ, CONTENT_TYPE=content_type),
                    capture_output=True)
                assert (result.returncode == 0) == success, result.stderr
                records = [line for line in result.stderr.decode().splitlines() if line.startswith("PAGE:")]
                assert records == expected, (fmt, sides, records, expected)

                if not success:
                    assert not result.stdout
                    return
                data = result.stdout
                pos = data.index(b"\x1bLH@sj") + 64
                payloads = []
                while data[pos:pos+6] == b"\x1bLH@sp":
                    length = struct.unpack_from("<I", data, pos+20)[0]
                    payloads.append(data[pos+64:pos+64+length])
                    pos += 64 + length
                    assert data[pos:pos+6] == b"\x1bLH@ep"
                    pos += 64
                assert len(payloads) == page_count and data[pos:].startswith(b"\x1b%"), len(payloads)
                if added_back:
                    # The second input page is pure white; the added fourth side must match.
                    assert payloads[1] == payloads[3] and payloads[2] != payloads[3]

            job = f"sides={sides} media=A4"
            count = 3 if sides == "one-sided" else 4
            def records(n):
                return [f"PAGE: {i+1} 2" for i in range(n)]
            check(mime, job, records(count), count, added_back=count == 4)
            kept = 2 if sides == "one-sided" else 4
            check(mime, job + " m1520d-skip-blank=on", records(kept), kept)
            check("application/pdf", job, [], count)
            with raster.open("r+b") as output:
                output.truncate(64)
            check(mime, job, [], 0, success=False)
            if sides == "two-sided-long-edge":
                for pages in (1, 2, 4):
                    raster.unlink()
                    subprocess.run([build / "test-ipp-raster", raster, fmt, sides, str(pages)], check=True)
                    count = pages + pages % 2
                    check(mime, job, records(count), count)
print("Direct URF/PWG sheet accounting, copies, duplex, blank skip and rejected jobs: OK")
