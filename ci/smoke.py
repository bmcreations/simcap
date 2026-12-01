#!/usr/bin/env python3
"""Smoke-test simcap against a booted simulator on this machine.

Boots an iPhone simulator, streams it with `simcap <udid>` while sending
swipes through `simcap <udid> -input`, then parses the stream and reports
what arrived. Written for a hosted CI runner, where the open questions are
whether SimulatorKit hands out surfaces and VideoToolbox encodes at all on a
virtual machine; it runs the same on a desk Mac.

    ci/smoke.py [out-dir]     default .build/smoke

Exits non-zero when the stream has too few frames, no keyframe, or an input
command did not answer as expected. A simcap built against Xcode 27's
CoreDevice (`-caps` lists `pasteboard`) must route input through CoreDevice
and read the pasteboard; one built against Xcode 26's must fall back to the
legacy client and refuse the pasteboard and hinge commands with an error.
"""
import json
import os
import queue
import shutil
import struct
import subprocess
import sys
import threading
import time

SIMCAP = ".build/simcap"
CAPTURE_SECS = 12
MIN_FRAMES = 30
FIRST_BYTES_SECS = 150
STARTUP_SECS = 150
REPLY_SECS = 30
UI_TRIES = 10
UI_RETRY_SECS = 3
FLAG_CONFIG = 1 << 63
FLAG_KEY = 1 << 62


def run(*cmd, timeout=120):
    try:
        p = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        return -1, f"timed out after {timeout}s"
    return p.returncode, (p.stdout + p.stderr).strip()


def pick_simulator():
    """An ordinary iPhone on the newest iOS runtime. The iPhone Duo is passed
    over when there is another: it is a foldable on its own runtime build, and
    this check is about the host, not that device."""
    _, out = run("xcrun", "simctl", "list", "-j", "devices", "available")
    best = None
    for runtime, devices in json.loads(out)["devices"].items():
        if "iOS" not in runtime:
            continue
        version = tuple(int(n) for n in runtime.rsplit("iOS-", 1)[-1].split("-") if n.isdigit())
        for d in devices:
            if not d["name"].startswith("iPhone"):
                continue
            rank = ("Duo" not in d["name"], version)
            if best is None or rank > best[0]:
                best = (rank, d["udid"], d["name"], runtime)
    if best is None:
        sys.exit("no available iPhone simulator")
    return best[1], best[2], best[3]


def parse(path, h264_path):
    """Read simcap's stream: a 64-byte name, codec, width, height, then
    packets of (pts|flags: u64, length: u32, payload). A capture that was
    killed mid-write ends in a short packet, which is dropped."""
    data = open(path, "rb").read()
    r = {"bytes": len(data), "frames": 0, "keyframes": 0, "configs": 0}
    if len(data) < 76:
        return r
    r["name"] = data[:64].rstrip(b"\0").decode("utf-8", "replace")
    codec, r["width"], r["height"] = struct.unpack(">4sII", data[64:76])
    r["codec"] = codec.decode("ascii", "replace")
    off, pts = 76, []
    with open(h264_path, "wb") as h264:
        while off + 12 <= len(data):
            head, size = struct.unpack(">QI", data[off:off + 12])
            if off + 12 + size > len(data):
                break
            h264.write(data[off + 12:off + 12 + size])
            off += 12 + size
            if head & FLAG_CONFIG:
                r["configs"] += 1
                continue
            r["frames"] += 1
            r["keyframes"] += 1 if head & FLAG_KEY else 0
            pts.append(head & ~(FLAG_CONFIG | FLAG_KEY))
    if len(pts) > 1:
        r["seconds"] = round((pts[-1] - pts[0]) / 1e6, 2)
        gaps = sorted(b - a for a, b in zip(pts, pts[1:]))
        r["gap_ms_p50"] = round(gaps[len(gaps) // 2] / 1000, 1)
        r["gap_ms_max"] = round(gaps[-1] / 1000, 1)
        if r["seconds"] > 0:
            r["fps"] = round((len(pts) - 1) / r["seconds"], 1)
    return r


def sample(pid, path):
    """Where a process is waiting, from three seconds of `sample`.
    Unprivileged sample returned an empty call graph on the runner, so this
    uses sudo when it needs no password."""
    sudo = ["sudo", "-n"] if run("sudo", "-n", "true")[0] == 0 else []
    run(*sudo, "sample", str(pid), "3", "-file", path)
    run(*sudo, "chmod", "a+r", path)
    text = open(path, errors="replace").read() if os.path.exists(path) else "(no sample written)"
    return text.split("Binary Images:")[0][-7000:]


def drive(udid, cmds, out, failures, note):
    """Send each command to one `simcap <udid> -input` session and read its
    reply before sending the next. Returns (command, tries, seconds since
    the session started, reply) for each command answered.

    The first reply waits on simcap's startup as well, so it gets
    STARTUP_SECS. On the xcode-27 runner, run 46723782507, startup gave no
    answer in 30 s while the stream ran at 1.4 fps. A command left
    unanswered has the input process sampled before it is killed.

    `ui` is sent again until it answers or UI_TRIES run out. Its first
    request answered "err no frontmost application" on both runners
    (runs 46721593818 and 46721600157); on macos-26 the third answered
    (run 46723775589)."""
    t0 = time.time()
    with open(os.path.join(out, "input.log"), "wb") as err:
        p = subprocess.Popen([SIMCAP, udid, "-input"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                             stderr=err, text=True)
    lines = queue.Queue()
    threading.Thread(target=lambda: [lines.put(l.rstrip("\n")) for l in p.stdout], daemon=True).start()

    def ask(c, wait):
        p.stdin.write(c + "\n")
        p.stdin.flush()
        try:
            return lines.get(timeout=wait)
        except queue.Empty:
            return None

    replies = []
    try:
        for i, (c, want) in enumerate(cmds):
            wait = STARTUP_SECS if i == 0 else REPLY_SECS
            got, tries = ask(c, wait), 1
            while c == "ui" and got is not None and not got.startswith(want) and tries < UI_TRIES:
                time.sleep(UI_RETRY_SECS)
                wait = REPLY_SECS
                got, tries = ask(c, wait), tries + 1
            if got is None:
                failures.append(f"input: no answer to {c!r} within {wait}s")
                if p.poll() is None:
                    note("simcap -input sample", sample(p.pid, os.path.join(out, "input-sample.txt")))
                p.kill()
                break
            replies.append((c, tries, round(time.time() - t0, 1), got))
            if not got.startswith(want):
                failures.append(f"input: {c!r} answered {got[:120]!r}, want {want!r}")
    except BrokenPipeError:
        failures.append(f"input: simcap -input exited with status {p.poll()}")
    finally:
        try:
            p.stdin.close()
        except BrokenPipeError:
            pass
        try:
            p.wait(timeout=10)
        except subprocess.TimeoutExpired:
            p.kill()
    return replies


def main():
    out = sys.argv[1] if len(sys.argv) > 1 else ".build/smoke"
    os.makedirs(out, exist_ok=True)
    report, failures = [], []

    def note(title, body):
        report.append(f"### {title}\n\n```\n{body}\n```\n")
        print(f"== {title}\n{body}\n", flush=True)

    host = [run("sw_vers")[1], run("xcodebuild", "-version")[1],
            run("sysctl", "-n", "hw.model", "machdep.cpu.brand_string")[1]]
    note("Host", "\n".join(host))
    note("Displays and GPU", run("system_profiler", "SPDisplaysDataType")[1])
    caps = run(SIMCAP, "-caps")[1]
    note("simcap -caps", caps)
    coredevice27 = "pasteboard" in caps.split()

    udid, name, runtime = pick_simulator()
    t0 = time.time()
    code, boot = run("xcrun", "simctl", "boot", udid, timeout=300)
    if code != 0 and "current state: Booted" not in boot:
        sys.exit(f"simctl boot failed: {boot}")
    code, status = run("xcrun", "simctl", "bootstatus", udid, "-b", timeout=600)
    note("Simulator", f"{name}  {udid}\n{runtime}\nbootstatus exit {code} after {time.time() - t0:.0f}s\n{status[-600:]}")

    # simctl's own screenshot before simcap touches the simulator. If this
    # fails, the simulator is not drawing on this host and a simcap failure
    # below says nothing about simcap. The first screenshot after boot took
    # 77 s, 109 s and over 120 s on the hosted xcode-27 runner.
    t1 = time.time()
    code, msg = run("xcrun", "simctl", "io", udid, "screenshot", os.path.join(out, "simctl-before.png"),
                    timeout=300)
    note("simctl screenshot before simcap", f"exit {code} in {time.time() - t1:.1f}s\n{msg}")
    if code != 0:
        failures.append("simulator: simctl could not take a screenshot before simcap started")

    stream = os.path.join(out, "stream.bin")
    with open(stream, "wb") as so, open(os.path.join(out, "simcap.log"), "wb") as se:
        # stdin is a pipe held open: simcap stops at EOF on stdin, and a CI
        # job's stdin is already closed.
        cap = subprocess.Popen([SIMCAP, udid, "-fps", "30"], stdin=subprocess.PIPE, stdout=so, stderr=se)
        # The first simctl screenshot on a hosted runner took 77 s, so give
        # simcap's first bytes longer than a desk Mac needs.
        t2 = time.time()
        while time.time() - t2 < FIRST_BYTES_SECS and os.path.getsize(stream) == 0 and cap.poll() is None:
            time.sleep(1)
        first = os.path.getsize(stream)
        note("First bytes", f"{first} bytes after {time.time() - t2:.0f}s" if first
             else f"none after {time.time() - t2:.0f}s")
        if not first and cap.poll() is None:
            note("simcap sample", sample(cap.pid, os.path.join(out, "simcap-sample.txt")))

        # Swipes across the home screen give the encoder motion and test the
        # input path at once. Coordinates are framebuffer pixels. Each
        # command is paired with the start its reply must have; `route` says
        # which client carries input, `ok hub` or `ok legacy <why>`.
        cmds = [("size", "ok"), ("route", "ok hub" if coredevice27 else "ok legacy")]
        for _ in range(3):
            cmds += [("swipe 900 1200 200 1200 300", "ok"), ("swipe 200 1200 900 1200 300", "ok")]
        cmds += [("key 4", "ok"), ("button home", "ok"), ("ui", "ok")]
        if coredevice27:
            cmds += [("pbget", "ok"), ("hingeangle", "ok")]
        else:
            cmds += [("pbget", "err pasteboard needs Xcode 27"), ("hingeangle", "err hingeangle needs CoreDevice")]
        replies = drive(udid, cmds, out, failures, note)
        with open(os.path.join(out, "input-replies.txt"), "w") as f:
            f.write("".join(f"{c}\t{tries}\t{secs}\t{r}\n" for c, tries, secs, r in replies))
        note("Input replies (command, seconds since start, try, reply)",
             "\n".join(f"{c:30} {secs:6.1f}s  try {tries} -> {r[:150]}" for c, tries, secs, r in replies))

        time.sleep(max(0, CAPTURE_SECS - 3))
        early = cap.poll()
        cap.terminate()
        try:
            cap.wait(timeout=10)
        except subprocess.TimeoutExpired:
            cap.kill()
    if early is not None:
        failures.append(f"capture: simcap exited on its own with status {early}")

    log = open(os.path.join(out, "simcap.log"), errors="replace").read().strip()
    note("simcap stderr", log[-3000:] or "(empty)")

    h264 = os.path.join(out, "stream.h264")
    r = parse(stream, h264)
    note("Stream", json.dumps(r, indent=2))
    if r["frames"] < MIN_FRAMES:
        failures.append(f"stream: {r['frames']} frames in {CAPTURE_SECS}s, want at least {MIN_FRAMES}")
    if r["keyframes"] == 0:
        failures.append("stream: no keyframe")

    # simctl's own screenshot, for comparing against a decoded stream frame.
    code, msg = run("xcrun", "simctl", "io", udid, "screenshot", os.path.join(out, "simctl-screenshot.png"))
    note("simctl screenshot after simcap", f"exit {code}\n{msg}")
    if shutil.which("ffmpeg") and r["frames"]:
        frame = os.path.join(out, "stream-frame.png")
        code, msg = run("ffmpeg", "-y", "-loglevel", "error", "-i", h264, "-vf",
                        f"select=eq(n\\,{r['frames'] // 2})", "-frames:v", "1", frame)
        run("ffmpeg", "-y", "-loglevel", "error", "-r", "30", "-i", h264, "-c", "copy",
            os.path.join(out, "stream.mp4"))
        note("Decode", "decoded a mid-stream frame to stream-frame.png" if code == 0 else f"ffmpeg failed: {msg}")
        if code != 0:
            failures.append("decode: ffmpeg could not decode the stream")
    else:
        note("Decode", "skipped: no ffmpeg on PATH, or no frames")

    verdict = "PASS" if not failures else "FAIL\n" + "\n".join(f"- {f}" for f in failures)
    print(f"== Result\n{verdict}")
    summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary:
        with open(summary, "a") as f:
            f.write(f"## simcap simulator smoke: {verdict}\n\n" + "\n".join(report))
    sys.exit(1 if failures else 0)


if __name__ == "__main__":
    main()
