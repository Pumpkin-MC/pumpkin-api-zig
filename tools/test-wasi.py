"""Exercise the built WASI and networking probes on a temporary Pumpkin server."""

import argparse
import http.server
import pathlib
import re
import shutil
import statistics
import subprocess
import sys
import tempfile
import threading
import time

ROOT = pathlib.Path(__file__).resolve().parent.parent
PAYLOAD = b"x" * 32768


class Fixture(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path != "/fixture":
            self.send_error(404)
            return
        # Give the independent timer a chance to resume before HTTP completes.
        time.sleep(0.2)
        self.send_response(200)
        self.send_header("Content-Length", str(len(PAYLOAD)))
        self.end_headers()
        # Exercise repeated reads in the same task. The bounded request
        # deliberately closes the response as soon as it crosses its limit.
        try:
            for start in range(0, len(PAYLOAD), 128):
                self.wfile.write(PAYLOAD[start:start + 128])
                time.sleep(0.001)
        except ConnectionError:
            return


def exercise(server, log):
    def wait_for(marker, seconds):
        end = time.monotonic() + seconds
        while time.monotonic() < end:
            text = log.read_text(encoding="utf-8", errors="replace")
            text = re.sub(r"\x1b\[[0-9;]*m", "", text)
            if server.poll() is not None or re.search(r"FAIL |ERROR \[plugin\]|panicked|wasm trap|Wasm scheduled task failed|Failed to load plugin", text):
                raise RuntimeError(f"Pumpkin failed while waiting for {marker}")
            if marker in text:
                return text
            time.sleep(0.05)
        raise RuntimeError(f"Timed out waiting for {marker}")

    def command(line):
        server.stdin.write(line + "\n")
        server.stdin.flush()

    wait_for("Server is now running", 120)
    command("wasitest")
    wait_for("WASI 7/7 passed", 10)
    wait_for("WASI cancellation passed", 5)
    wait_for("WASI async path passed", 5)
    wait_for("WASI async file passed", 5)
    wait_for("WASI suspended cleanup passed", 5)
    command("wasitest http")
    wait_for("WASI invalid HTTP passed", 5)
    wait_for("WASI async HTTP limit passed", 10)
    text = wait_for("WASI async HTTP passed", 10)
    wait_for("WASI HTTP cleanup passed", 5)
    if not 0 <= text.find("WASI concurrent timer passed") < text.find("WASI async HTTP passed"):
        raise RuntimeError("Timer did not run during HTTP")
    for _ in range(4):
        command("wasitest bench")
    command("nettest portable")
    text = wait_for("21/21 passed", 45)
    print("SKIP TCP connect timeout (requires a silent destination)")
    rows = re.findall(r"WASI 1 MiB write (\d+) us read (\d+) us memory (\d+) arena (\d+) handles (\d+)", text)
    if len(rows) != 4 or len({row[2:] for row in rows[1:]}) != 1:
        raise RuntimeError(f"Missing benchmarks or unstable memory after warmup {rows}")
    write, read, memory, arena, handles = [statistics.median(map(int, col)) for col in zip(*rows[1:])]
    command("stop")
    if server.wait(timeout=20) != 0:
        raise RuntimeError("Pumpkin did not stop cleanly")
    shutdown = log.read_text(encoding="utf-8", errors="replace")
    if "failed to unload cleanly" in shutdown or "Wasm plugin store driver stopped" in shutdown:
        raise RuntimeError("Plugin cleanup failed during shutdown")
    print(f"WASI 7/7 and network 21/21 passed. Median 1 MiB write {write} us, read {read} us")
    print(f"Linear memory {memory} bytes, arena {arena} bytes, tracked handles {handles}")


def main(binary, work):
    plugins = work / "plugins"
    plugins.mkdir()
    for name in ("wasitest", "nettest"):
        shutil.copy(ROOT / "zig-out" / f"example-{name}.wasm", plugins)
    (work / "pumpkin.toml").write_text("""
[networking.java]
address = "127.0.0.1:35674"
[networking.bedrock]
enabled = false
[networking.lan_broadcast]
enabled = false
[telemetry]
enabled = false
[commands]
use_tty = false
default_op_level = 2
[plugins]
enabled = true
allow_unsigned = true
[plugins.overrides.example-wasitest]
allowed_permissions = ["fs.read.data", "fs.write.data", "network.tcp", "http.outbound"]
[plugins.overrides.example-nettest]
allowed_permissions = ["network.tcp", "network.udp", "network.dns"]
""")
    log = work / "server.log"
    with http.server.ThreadingHTTPServer(("127.0.0.1", 35675), Fixture) as fixture, log.open("w") as output:
        threading.Thread(target=fixture.serve_forever, daemon=True).start()
        with subprocess.Popen([str(binary)], cwd=work, encoding="utf-8", stdin=subprocess.PIPE,
                              stdout=output, stderr=subprocess.STDOUT) as server:
            try:
                exercise(server, log)
            except BaseException:
                server.kill()
                print(log.read_text(encoding="utf-8", errors="replace")[-6000:], file=sys.stderr)
                raise
            finally:
                fixture.shutdown()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(
        description=__doc__,
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog=r"""Run zig build first. Leave loopback ports 35674 and 35675 free.

Linux and macOS: python3 tools/test-wasi.py /path/to/pumpkin
Windows:         py -3 tools/test-wasi.py "C:\path to\pumpkin.exe"

The runner uses /nettest portable. It skips the TCP connect timeout
because that test needs a destination that silently drops packets.""",
    )
    parser.add_argument("pumpkin", type=pathlib.Path, help="path to the Pumpkin executable")
    args = parser.parse_args()
    binary = args.pumpkin.resolve()
    if not binary.is_file():
        parser.error(f"Pumpkin executable not found: {binary}")

    with tempfile.TemporaryDirectory(prefix="pumpkin-wasi-") as directory:
        main(binary, pathlib.Path(directory))
