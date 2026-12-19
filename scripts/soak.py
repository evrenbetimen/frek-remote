#!/usr/bin/env python3
"""Soak harness: run a real session and watch what it costs over time.

Two workloads:

* ``steady`` — host + viewer, clipboard changes, file transfers, video running.
  This is "does an hour of normal use leak".
* ``pathological`` — the shapes where orphaned tasks and leaks hide: the viewer
  reconnecting every few seconds, the host switching displays on a timer, and a
  client that completes a QUIC handshake and then dies without a password.

Samples host and viewer RSS, thread count and open descriptors on a fixed
interval and writes a CSV plus a summary table. Everything is driven through the
agents' real IPC, so the workload is the product, not a simulation of it.

    python3 scripts/soak.py --minutes 30 --workload steady --out /tmp/soak.csv

Video and audio only move when something on screen moves and something is
playing, so ``--motion`` keeps a small window animating and ``--tone`` plays a
quiet tone; without them the capture path idles and the series says nothing
about the encoder. The harness writes a row per sample, so a run can be watched
while it happens.

Requires the binaries in target/debug (``cargo build -p remoti-core --bins`` and
``cargo build -p remoti-signaling``).
"""

import argparse
import csv
import json
import os
import signal
import struct
import subprocess
import sys
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TARGET = os.environ.get("CARGO_TARGET_DIR", os.path.expanduser("~/.capy/cargo-target"))
AGENT = os.path.join(TARGET, "debug", "remoti-agent")
SIGNALING = os.path.join(TARGET, "debug", "remoti-signaling")
FILE_BYTES = 256 * 1024

# A window that repaints continuously: without screen change the capture path
# reports Unchanged and sends no frames at all.
MOTION = """
import tkinter as tk

root = tk.Tk()
root.title("remoti soak motion")
root.geometry("640x420+80+80")
canvas = tk.Canvas(root, width=640, height=420, bg="black", highlightthickness=0)
canvas.pack()
ball = canvas.create_oval(0, 0, 90, 90, fill="#39f")
label = canvas.create_text(320, 210, text="", fill="white", font=("Menlo", 28))
dx, dy = 7, 5
x, y = 20, 20
frame = 0

def step():
    global x, y, dx, dy, frame
    x += dx
    y += dy
    if x < 0 or x > 550:
        dx = -dx
    if y < 0 or y > 330:
        dy = -dy
    canvas.coords(ball, x, y, x + 90, y + 90)
    frame += 1
    canvas.itemconfigure(label, text="%06d" % frame)
    root.after(16, step)

step()
root.mainloop()
"""


def sh(cmd):
    return subprocess.run(cmd, capture_output=True, text=True).stdout.strip()


def rss_kib(pid):
    out = sh(["ps", "-o", "rss=", "-p", str(pid)])
    return int(out) if out.isdigit() else -1


def threads(pid):
    out = sh(["ps", "-M", "-p", str(pid)])
    # The first line is a header.
    return max(len(out.splitlines()) - 1, 0)


def fds(pid):
    out = sh(["lsof", "-p", str(pid)])
    return max(len(out.splitlines()) - 1, 0)


class Agent:
    """One agent process spoken to over its framed stdio IPC."""

    def __init__(self, args, log_path):
        self.log = open(log_path, "w")
        self.proc = subprocess.Popen(
            [AGENT] + args,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=self.log,
        )
        self.events = []

    def send(self, obj):
        body = json.dumps(obj).encode()
        try:
            self.proc.stdin.write(struct.pack("<I", len(body) + 1))
            self.proc.stdin.write(b"\x01")
            self.proc.stdin.write(body)
            self.proc.stdin.flush()
        except (BrokenPipeError, ValueError):
            pass

    def drain(self, budget=0.0):
        """Reads whatever is waiting without blocking forever."""
        import select

        end = time.time() + budget
        while True:
            left = max(end - time.time(), 0)
            r, _, _ = select.select([self.proc.stdout], [], [], left)
            if not r:
                return
            head = self.proc.stdout.read(4)
            if len(head) < 4:
                return
            (n,) = struct.unpack("<I", head)
            kind = self.proc.stdout.read(1)
            payload = self.proc.stdout.read(n - 1)
            if kind == b"\x01":
                try:
                    self.events.append(json.loads(payload))
                except json.JSONDecodeError:
                    pass

    def last(self, type_name):
        for ev in reversed(self.events):
            if ev.get("type") == type_name:
                return ev
        return None

    def ended(self):
        ev = self.last("session")
        return bool(ev) and ev.get("state") == "ended"

    def counter(self, type_name):
        return sum(1 for ev in self.events if ev.get("type") == type_name)

    def stop(self):
        try:
            self.send({"type": "shutdown"})
            self.proc.wait(timeout=5)
        except Exception:
            self.proc.kill()
        self.log.close()


def port_busy(port):
    """A stale server on the port makes every later number a lie."""
    import socket

    with socket.socket() as probe:
        probe.settimeout(0.5)
        return probe.connect_ex(("127.0.0.1", port)) == 0


def start_signaling(port):
    stun = port + 2000
    proc = subprocess.Popen(
        [
            SIGNALING,
            "--listen",
            f"127.0.0.1:{port}",
            "--stun-listen",
            f"127.0.0.1:{stun}",
            "--relay-url",
            f"ws://127.0.0.1:{port}/relay",
            "--public-stun",
            f"127.0.0.1:{stun}",
        ],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    time.sleep(2)
    return proc


def wait_for(agent, type_name, seconds=15):
    end = time.time() + seconds
    while time.time() < end:
        agent.drain(0.2)
        ev = agent.last(type_name)
        if ev:
            return ev
    return None


def write_tone(path):
    """A quiet sine tone, because audio capture with nothing playing is silent."""
    import math
    import wave

    rate = 48000
    frames = bytearray()
    for i in range(rate):
        sample = int(3000 * math.sin(2 * math.pi * 220 * i / rate))
        frames += struct.pack("<h", sample)
    with wave.open(path, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(rate)
        w.writeframes(bytes(frames))


def pasteboard(text):
    """Changes the system clipboard so the host has something to send."""
    try:
        p = subprocess.run(["pbcopy"], input=text.encode(), timeout=5)
        return p.returncode == 0
    except Exception:
        return False


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--minutes", type=float, default=30)
    ap.add_argument("--interval", type=float, default=10)
    ap.add_argument("--workload", choices=["steady", "pathological"], default="steady")
    ap.add_argument("--out", default="/tmp/soak.csv")
    ap.add_argument("--port", type=int, default=8099)
    ap.add_argument("--work-dir", default="/tmp/soak-work")
    ap.add_argument("--die-every", type=float, default=0, help="kill a connecting viewer mid-handshake, every N seconds")
    ap.add_argument("--choke", default="", help="START:END seconds during which the viewer reports a sick link")
    ap.add_argument("--big-file", type=int, default=0, help="send one file of N bytes mid-run and watch what it does to video")
    ap.add_argument("--force-relay", action="store_true", help="make the viewer take the TCP relay fallback")
    ap.add_argument("--capture", default="", help="host capture backend: auto or synthetic")
    ap.add_argument("--motion-after", type=float, default=0, help="start the motion window this many seconds in")
    ap.add_argument("--motion", action="store_true", help="keep a window animating so video frames actually flow")
    ap.add_argument("--tone", action="store_true", help="play a quiet looping tone so audio capture has input")
    args = ap.parse_args()

    if port_busy(args.port):
        print(f"port {args.port} is already serving something; stop it first", file=sys.stderr)
        return 2

    os.makedirs(args.work_dir, exist_ok=True)
    payload = os.path.join(args.work_dir, "payload.bin")
    with open(payload, "wb") as f:
        f.write(os.urandom(FILE_BYTES))
    big = None
    if args.big_file:
        big = os.path.join(args.work_dir, "big.bin")
        with open(big, "wb") as f:
            f.write(os.urandom(args.big_file))

    extra = []
    pending_motion = None
    if args.motion and args.motion_after > 0:
        motion_path = os.path.join(args.work_dir, "motion.py")
        with open(motion_path, "w") as f:
            f.write(MOTION)
        pending_motion = [sys.executable, motion_path]
    elif args.motion:
        motion_path = os.path.join(args.work_dir, "motion.py")
        with open(motion_path, "w") as f:
            f.write(MOTION)
        extra.append(subprocess.Popen([sys.executable, motion_path]))
    if args.tone:
        tone_path = os.path.join(args.work_dir, "tone.wav")
        write_tone(tone_path)
        extra.append(
            subprocess.Popen(
                ["/bin/sh", "-c", f'while true; do afplay -v 0.05 "{tone_path}"; done'],
                stderr=subprocess.DEVNULL,
            )
        )

    signaling = start_signaling(args.port)
    url = f"ws://127.0.0.1:{args.port}/ws"
    host_args = ["--signaling", url, "--ephemeral-identity", "--recv-dir", os.path.join(args.work_dir, "recv")]
    if args.capture:
        host_args += ["--capture", args.capture]

    def start_host():
        h = Agent(
            host_args,
            os.path.join(args.work_dir, "host.log"),
        )
        h.send({"type": "host.start", "allowControl": True})
        # Set before the first viewer joins: the setting is stored, and the
        # stream loop picks it up when the session starts.
        h.send({"type": "host.setAudio", "enabled": True})
        ready = wait_for(h, "host.ready")
        if not ready:
            return None, None, None
        return h, ready["deviceId"], ready["password"]

    host, device_id, password = start_host()
    if host is None:
        print("host never became ready", file=sys.stderr)
        signaling.kill()
        return 1
    print(f"hosting {device_id}")

    viewer_args = ["--signaling", url, "--ephemeral-identity", "--recv-dir", os.path.join(args.work_dir, "vrecv")]
    if args.force_relay:
        viewer_args.append("--force-relay")

    def start_viewer():
        v = Agent(viewer_args, os.path.join(args.work_dir, "viewer.log"))
        v.send({"type": "viewer.connect", "deviceId": device_id, "password": password})
        return v

    viewer = start_viewer()
    wait_for(viewer, "session", 15)

    choke = None
    if args.choke:
        lo, _, hi = args.choke.partition(":")
        choke = (float(lo), float(hi or 10_000))

    started = time.time()
    out_file = open(args.out, "w", newline="")
    writer = None
    next_clipboard = started + 3
    next_file = started + 8
    next_big = started + 20
    next_display = started + 15
    next_cycle = started + 20
    next_die = started + 5
    restarts = 0
    rows = []
    display_ids = []

    while time.time() - started < args.minutes * 60:
        now = time.time()
        host.drain(0.05)
        viewer.drain(0.05)

        if choke and choke[0] <= now - started <= choke[1]:
            # A viewer that cannot keep up makes the rate controller back off,
            # which is how the host's own estimate of the link collapses.
            viewer.send({"type": "viewer.report", "framesDropped": 4, "decodeQueue": 6})

        if now >= next_clipboard:
            pasteboard(f"soak {int(now - started)} {os.urandom(6).hex()}")
            next_clipboard = now + 12

        if now >= next_file:
            viewer.send({"type": "viewer.sendFile", "path": payload})
            next_file = now + 45

        if big and now >= next_big:
            viewer.send({"type": "viewer.sendFile", "path": big})
            next_big = float("inf")
            print("big file offered", file=sys.stderr)

        if args.die_every and now >= next_die:
            # A client that dies mid-handshake: spawned, then killed before it
            # can authenticate, which is the shape where an accept task or a
            # half-authenticated session can be orphaned. A bare QUIC client
            # cannot reach this far (the endpoint answers only negotiated
            # peers), so the dying client is the real one.
            doomed = Agent(
                ["--signaling", url, "--ephemeral-identity", "--recv-dir", os.path.join(args.work_dir, "drecv")],
                os.path.join(args.work_dir, "doomed.log"),
            )
            doomed.send({"type": "viewer.connect", "deviceId": device_id, "password": password})
            time.sleep(0.35)
            doomed.proc.kill()
            doomed.proc.wait()
            next_die = now + args.die_every

        if args.workload == "pathological":
            if now >= next_display:
                if not display_ids:
                    displays = host.last("displays") or {}
                    display_ids = [d["id"] for d in displays.get("displays", [])]
                if len(display_ids) > 1:
                    host.send({"type": "host.selectDisplay", "id": display_ids[int(now) % len(display_ids)]})
                next_display = now + 20
            if now >= next_cycle:
                # Reconnect: the previous viewer is left to be replaced, which is
                # exactly the case where a session task can be orphaned.
                viewer.stop()
                viewer = start_viewer()
                wait_for(viewer, "session", 10)
                next_cycle = now + 25

        # A session that ends on its own (a capture error on the host, a link
        # that gave up) must not end the measurement: the workload is what the
        # machine costs over a long run, so reconnect and count it.
        if host.proc.poll() is not None:
            # The host going away is what a long run has to survive: a fresh
            # host means a fresh device id, so the viewer has to be rebuilt too.
            restarts += 1
            print(f"host exited at t={round(now - started)}s; restarting", file=sys.stderr)
            viewer.stop()
            host, device_id, password = start_host()
            if host is None:
                print("host could not restart", file=sys.stderr)
                break
            viewer = start_viewer()
            wait_for(viewer, "session", 12)

        if args.workload == "steady" and (viewer.proc.poll() is not None or viewer.ended()):
            restarts += 1
            viewer.stop()
            viewer = start_viewer()
            wait_for(viewer, "session", 12)

        stats = viewer.last("stats") or {}
        heard = host.last("audio") or viewer.last("audio") or {}
        row = {
            "t_s": round(now - started, 1),
            "host_rss_kib": rss_kib(host.proc.pid),
            "viewer_rss_kib": rss_kib(viewer.proc.pid),
            "host_threads": threads(host.proc.pid),
            "viewer_threads": threads(viewer.proc.pid),
            "host_fds": fds(host.proc.pid),
            "viewer_fds": fds(viewer.proc.pid),
            "viewer_fps": stats.get("fps", 0),
            "viewer_bitrate_bps": stats.get("bitrateBps", 0),
            "viewer_files_done": sum(
                1 for e in viewer.events if e.get("type") == "file" and e.get("state") == "done"
            ),
            "viewer_connects": viewer.counter("session"),
            "restarts": restarts,
            "clipboard_events": host.counter("clipboard") + viewer.counter("clipboard"),
            "transport": (viewer.last("session") or {}).get("transport") or "none",
            "rtt_ms": stats.get("rttMs", 0),
            "host_target_kbps": ((host.last("stats") or {}).get("bitrateBps") or 0) // 1000,
            "host_target_fps": (host.last("stats") or {}).get("fps") or 0,
            "host_scale": (host.last("stats") or {}).get("scalePercent") or 0,
            "audio": "on/" + ("flowing" if heard.get("capturing") else (heard.get("reason") or "silent"))
            if heard.get("enabled")
            else "off/" + (heard.get("reason") or "silent"),
        }
        rows.append(row)
        if writer is None:
            writer = csv.DictWriter(out_file, fieldnames=list(row.keys()))
            writer.writeheader()
        writer.writerow(row)
        out_file.flush()
        time.sleep(args.interval)

    for p in extra:
        p.terminate()
    viewer.stop()
    host.stop()
    signaling.send_signal(signal.SIGTERM)
    time.sleep(0.5)
    signaling.kill()

    out_file.close()

    keys = ["host_rss_kib", "viewer_rss_kib", "host_threads", "viewer_threads", "host_fds", "viewer_fds"]
    print(f"\n{args.workload} soak, {len(rows)} samples, {args.minutes} min")
    print(f"{'metric':18}{'first':>10}{'last':>10}{'delta':>10}{'peak':>10}")
    for k in keys:
        series = [r[k] for r in rows if r[k] >= 0]
        if not series:
            continue
        print(f"{k:18}{series[0]:>10}{series[-1]:>10}{series[-1] - series[0]:>+10}{max(series):>10}")
    fps = [r["viewer_fps"] for r in rows if r["viewer_fps"]]
    if fps:
        print(f"{'viewer_fps':18}{fps[0]:>10}{fps[-1]:>10}{'':>10}{max(fps):>10}")
    print(f"csv: {args.out}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
