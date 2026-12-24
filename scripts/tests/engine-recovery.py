#!/usr/bin/env python3
"""Exercise the packaged macOS engine on silent private pipes after an input outage.

Pass a staged DALI.app, with no need for the app, a microphone, or speakers.
Never opens a saved music database. Only the test FIFO may be selected.
"""

import getpass
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.request


def check(condition, message):
    if not condition:
        raise RuntimeError(message)


def ports():
    with socket.socket() as one, socket.socket() as two:
        one.bind(("127.0.0.1", 0))
        two.bind(("127.0.0.1", 0))
        return one.getsockname()[1], two.getsockname()[1]


def run(bundle, root):
    helper = bundle / "Contents/Helpers/owntone"
    binary = helper / "owntone"
    check(binary.is_file() and not binary.resolve().is_relative_to("/Applications"),
          "Use a separate staged bundle for this test")
    media = root / "media"
    media.mkdir()
    (media / "Music Library.musiclibrary").mkdir()
    (media / "Music Library.musiclibrary.backup").mkdir()
    (root / "cache").mkdir()
    source, sink = media / "beam.pipe", root / "silent.fifo"
    os.mkfifo(source)
    os.mkfifo(sink)
    port, websocket = ports()
    config = root / "owntone.conf"
    log = root / "owntone.log"
    config.write_text(f'''general {{
 uid={json.dumps(getpass.getuser())} db_path="{root}/library.db" logfile="{log}"
 cache_dir="{root}/cache" loglevel=debug bind_address="127.0.0.1"
 trusted_networks={{"localhost"}} websocket_port={websocket} ipv6=no
 speaker_autoselect=false start_buffer_ms=500
}}
library {{
 name="DALI private test" port={port} directories={{"{media}"}}
 filepath_ignore={{"[.]musiclibrary$", "[.]musiclibrary/"}}
 pipe_autostart=true filescan_disable=false pipe_sample_rate=44100 pipe_bits_per_sample=16
}}
audio {{ type="disabled" }}
fifo {{ nickname="DALI test sink" path="{sink}" }}
mpd {{ port=0 }}
sqlite {{ vacuum=false }}
''')
    # No outbound IP connections outside loopback, and no ownership of the
    # Mac's shared speaker clock, even when the real DALI app isn't open.
    profile = '''(version 1) (allow default)
        (deny network-outbound (remote ip "*:*"))
        (allow network-outbound (remote ip "localhost:*"))
        (deny ipc-posix-shm-write* (ipc-posix-name "/airptp_shm"))'''
    command = ["/usr/bin/sandbox-exec", "-p", profile, str(binary), "-f", "-c", str(config),
               "-P", str(root / "test.pid"), "-s", str(helper / "lib/owntone-sqlext.so"),
               "-w", str(bundle / "Contents/Resources/OwnTone"),
               "--mdns-no-rsp", "--mdns-no-daap", "--mdns-no-web", "--mdns-no-cname"]
    opening = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    stop = threading.Event()
    feed = threading.Event()
    received = 0

    def request(path, body=None):
        check(engine.poll() is None, "test engine exited early")
        req = urllib.request.Request(f"http://127.0.0.1:{port}/api/{path}")
        if body is not None:
            req.method = "PUT"
            req.add_header("Content-Type", "application/json")
            req.data = json.dumps(body).encode()
        with opening.open(req, timeout=3) as response:
            data = response.read()
        return json.loads(data) if data else None

    def transfer():
        nonlocal received
        writer = None
        quantum = bytes(1764)  # 10 ms of 44.1 kHz 16-bit stereo silence
        next_write = time.monotonic()
        try:
            while not stop.is_set():
                try:
                    received += len(os.read(reader, 65536))
                except BlockingIOError:
                    pass
                if feed.is_set() and time.monotonic() >= next_write:
                    try:
                        if writer is None:
                            writer = os.open(source, os.O_WRONLY | os.O_NONBLOCK)
                        os.write(writer, quantum)
                        next_write = max(next_write + 0.01, time.monotonic())
                    except BlockingIOError:
                        pass
                    except OSError:
                        if writer is not None:
                            os.close(writer)
                            writer = None
                if not feed.is_set():
                    next_write = time.monotonic()
                stop.wait(0.002)
        finally:
            if writer is not None:
                os.close(writer)

    def verify_stream(previous):
        until = time.monotonic() + 10
        while time.monotonic() < until:
            if request("player")["state"] == "play" and received - previous > 88_200:
                selected = [o["id"] for o in request("outputs")["outputs"] if o["selected"]]
                check(selected == [sink_id], "unexpected output selected")
                return
            time.sleep(0.2)
        raise RuntimeError("engine failed to resume delivering PCM")

    reader = os.open(sink, os.O_RDONLY | os.O_NONBLOCK)
    worker = threading.Thread(target=transfer)
    engine = subprocess.Popen(command, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        until = time.monotonic() + 12
        while True:
            try:
                request("config")
                break
            except OSError:
                if time.monotonic() >= until:
                    raise
                time.sleep(0.2)
        until = time.monotonic() + 8
        while "Bulk library scan completed" not in log.read_text(errors="replace"):
            check(time.monotonic() < until, "private scan never completed")
            time.sleep(0.1)
        scan = log.read_text(errors="replace")
        check(f"Processing directory {media.resolve()}/Music Library.musiclibrary.backup " in scan,
              "an ordinary music directory was skipped")
        check(f"Processing directory {media.resolve()}/Music Library.musiclibrary " not in scan,
              "the protected Music package was opened")
        print("PASS: scanner skips the Music package and still reads its sibling", flush=True)
        outputs = request("outputs")["outputs"]
        candidates = [o for o in outputs if o["type"] == "fifo" and o["name"] == "DALI test sink"]
        check(len(candidates) == 1, "private FIFO was not discovered")
        sink_id = candidates[0]["id"]
        request("outputs/set", {"outputs": [sink_id]})
        selected = [o["id"] for o in request("outputs")["outputs"] if o["selected"]]
        check(selected == [sink_id], "only the private output may be active")
        worker.start()
        feed.set()
        verify_stream(0)
        for cycle in range(1, 4):
            time.sleep(2)
            feed.clear()
            time.sleep(5)
            previous = received
            feed.set()
            verify_stream(previous)
            count = log.read_text(errors="replace").count("temporarily suspending")
            check(count >= cycle, f"outage {cycle} did not exercise the suspend path")
            print(f"PASS: outage {cycle}, API responsive, PCM resumed on the private FIFO", flush=True)
    finally:
        stop.set()
        if worker.is_alive():
            worker.join(timeout=2)
        os.close(reader)
        if engine.poll() is None:
            engine.terminate()
            try:
                engine.wait(timeout=6)
            except subprocess.TimeoutExpired:
                engine.kill()
                engine.wait()
                raise RuntimeError("test engine did not shut down cleanly")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("usage: python3 scripts/tests/engine-recovery.py /path/to/staged/DALI.app")
    with tempfile.TemporaryDirectory(prefix="dali-fifo-") as directory:
        run(Path(sys.argv[1]).resolve(), Path(directory))
