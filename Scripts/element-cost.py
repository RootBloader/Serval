#!/usr/bin/env python3
"""What each part of the stream window costs per screen update.

Plays the saved clip, switches one part at a time, & reads counters macOS
already keeps, so nothing is traced & the measuring costs almost nothing.

  Scripts/element-cost.py                    # every part, on the saved clip
  Scripts/element-cost.py hostlist hints     # only these
  Scripts/element-cost.py --live hints       # on the stream that's running
  Scripts/element-cost.py --watch            # change nothing, read what's running

Record the clip once, while a stream runs: serval-ctl.sh record seconds=5.
Leave the Mac alone while it measures. Every setting goes back afterwards.

Graphics ms is work: busy time corrected for the chip's speed, which macOS
changes with load. A part that only raises the speed shows as faster updates,
not as saved ms. "Noise" is the standard error of the rounds. Treat a cost
smaller than about twice its noise as zero.
"""
import argparse, ctypes, ctypes.util, json, os, re, struct, subprocess, sys, time
from pathlib import Path
from statistics import mean, stdev

CTL = Path(__file__).with_name("serval-ctl.sh")
HIDEABLE = ["hostlist", "titlebar", "hints"]
SETTINGS = ["stats", "mic"]
PARTS = HIDEABLE + SETTINGS
PROCESSES = {"WindowServer": "WindowServer", "Serval": "Serval", "VTDecoderXPCService": "Decoder"}


def run(*command):
    return subprocess.run(command, capture_output=True, text=True).stdout


class Report:
    """The IOReport counters behind powermetrics, which need no root."""

    def __init__(self):
        cf = ctypes.CDLL(ctypes.util.find_library("CoreFoundation"))
        io = ctypes.CDLL("/usr/lib/libIOReport.dylib")
        ref, i32, i64, u32, u64 = (ctypes.c_void_p, ctypes.c_int, ctypes.c_int64,
                                   ctypes.c_uint32, ctypes.c_uint64)

        def bind(library, name, result, *arguments):
            function = getattr(library, name)
            function.restype, function.argtypes = result, list(arguments)
            return function

        self._make = bind(cf, "CFStringCreateWithCString", ref, ref, ctypes.c_char_p, u32)
        self._text = bind(cf, "CFStringGetCString", ctypes.c_bool, ref, ctypes.c_char_p, i64, u32)
        self._count = bind(cf, "CFArrayGetCount", i64, ref)
        self._item = bind(cf, "CFArrayGetValueAtIndex", ref, ref, i64)
        self._value = bind(cf, "CFDictionaryGetValue", ref, ref, ref)
        self._release = bind(cf, "CFRelease", None, ref)
        copy = bind(cf, "CFDictionaryCreateMutableCopy", ref, ref, i64, ref)
        group = bind(io, "IOReportCopyChannelsInGroup", ref, ref, ref, u64, u64, u64)
        merge = bind(io, "IOReportMergeChannels", None, ref, ref, ref)
        subscribe = bind(io, "IOReportCreateSubscription", ref, ref, ref,
                         ctypes.POINTER(ref), u64, ref)
        self._sample = bind(io, "IOReportCreateSamples", ref, ref, ref, ref)
        self._delta = bind(io, "IOReportCreateSamplesDelta", ref, ref, ref, ref)
        self._group = bind(io, "IOReportChannelGetGroup", ref, ref)
        self._subgroup = bind(io, "IOReportChannelGetSubGroup", ref, ref)
        self._integer = bind(io, "IOReportSimpleGetIntegerValue", i64, ref, ref)
        self._states = bind(io, "IOReportStateGetCount", i32, ref)
        self._state = bind(io, "IOReportStateGetNameForIndex", ref, ref, i32)
        self._residency = bind(io, "IOReportStateGetResidency", i64, ref, i32)

        channels = group(self.string("GPU Stats"), self.string("GPU Performance States"), 0, 0, 0)
        if not channels:
            sys.exit("This Mac doesn't report its graphics chip's speed.")
        for display in ["DCP"] + [f"DCPEXT{n}" for n in ("", 0, 1, 2, 3)]:
            swaps = group(self.string(display), self.string("swap"), 0, 0, 0)
            if swaps:
                merge(channels, swaps, None)
        self._channels = copy(None, 0, channels)
        self._subscribed = ref()
        self._subscription = subscribe(None, self._channels, ctypes.byref(self._subscribed), 0, None)
        if not self._subscription:
            sys.exit("macOS refused the graphics counters.")

    def string(self, text):
        return self._make(None, text.encode(), 0x08000100)

    def read(self, reference):
        buffer = ctypes.create_string_buffer(128)
        return buffer.value.decode() if reference and self._text(reference, buffer, 128, 0x08000100) else ""

    def sample(self):
        return self._sample(self._subscription, self._subscribed, None)

    def between(self, before, after):
        """Time in each speed state, & the busiest display's screen updates."""
        delta = self._delta(before, after, None)
        channels = self._value(delta, self.string("IOReportChannels"))
        states, swaps = {}, {}
        for index in range(self._count(channels)):
            channel = self._item(channels, index)
            name = self.read(self._group(channel))
            if self.read(self._subgroup(channel)) == "swap":
                swaps[name] = swaps.get(name, 0) + self._integer(channel, None)
            else:
                for state in range(self._states(channel)):
                    states[self.read(self._state(channel, state))] = self._residency(channel, state)
        for reference in (before, after, delta):
            self._release(reference)
        return states, max(swaps.values(), default=0)


def speeds():
    """The graphics chip's speed in each state, in MHz. State P1 is entry 1."""
    match = re.search(r'"perf-states" = <([0-9a-f]+)>', run("ioreg", "-r", "-n", "sgx", "-d", "1", "-l"))
    if not match:
        return {}
    table = bytes.fromhex(match[1])
    return {f"P{n}": struct.unpack_from("<I", table, n * 8)[0] / 1e6 for n in range(1, len(table) // 8)}


def graphics_time():
    """Nanoseconds each process has kept the graphics chip busy, by client."""
    times, owners, client = {}, {}, None
    for line in run("ioreg", "-r", "-c", "AGXDeviceUserClient", "-d", "1", "-l").splitlines():
        if found := re.search(r"<class AGXDeviceUserClient, id (0x[0-9a-f]+)", line):
            client = found[1]
        elif found := re.search(r'"IOUserClientCreator" = "pid \d+, (.*)"', line):
            owners[client] = found[1]
        elif '"AppUsage"' in line:
            times[client] = sum(map(int, re.findall(r'"accumulatedGPUTime"=(\d+)', line)))
    return {c: spent for c, spent in times.items() if owners.get(c) in ("WindowServer", "Serval")}


def processor_time():
    seconds = dict.fromkeys(PROCESSES.values(), 0.0)
    for line in run("ps", "-axo", "time=,comm=").splitlines():
        spent, path = line.split(None, 1)
        if name := PROCESSES.get(path.rsplit("/", 1)[-1]):
            minutes, rest = spent.rsplit(":", 1)
            hours, _, minutes = minutes.rpartition(":")
            seconds[name] += int(hours or 0) * 3600 + int(minutes) * 60 + float(rest)
    return seconds


def heat():
    return int((run("notifyutil", "-g", "com.apple.system.thermalpressurelevel").split() or ["-1"])[-1])


def measure(report, table, seconds):
    started, before = time.monotonic(), report.sample()
    graphics, processor = graphics_time(), processor_time()
    time.sleep(seconds)
    after_graphics, after_processor = graphics_time(), processor_time()
    states, updates = report.between(before, report.sample())
    elapsed = time.monotonic() - started
    if not updates:
        sys.exit("The screen isn't updating. Is a stream or clip running?")
    busy = {state: spent for state, spent in states.items() if state in table and spent > 0}
    clock = sum(table[s] * t for s, t in busy.items()) / max(1, sum(busy.values()))
    # The counters are read a moment inside the updates' window, so each is
    # turned into a rate over its own time before it's divided per update.
    rate = updates / elapsed
    spent = sum(max(0, after_graphics[c] - graphics.get(c, 0)) for c in after_graphics) / 1e6 / elapsed
    return {
        "updates": rate,
        "graphics": spent / rate,
        "work": spent * clock / rate,
        "clock": clock,
        "processor": {n: (after_processor[n] - processor[n]) * 1000 / elapsed / rate for n in processor},
        "heat": heat(),
    }


def ctl(*arguments, quiet=False):
    result = subprocess.run([str(CTL), *arguments], capture_output=True, text=True)
    text = (result.stdout + result.stderr).strip()
    if result.returncode and not quiet:
        sys.exit(f"serval-ctl.sh {' '.join(arguments)}: {text}")
    return text if result.returncode == 0 else ""


def switches():
    return {k: v == "1" for k, v in re.findall(r"(\w+)=([01])", ctl("diagnostics", "kind=elements"))}


def is_front():
    return '"Serval"' in run("lsappinfo", "info", "-only", "name", run("lsappinfo", "front").strip())


def front(app):
    subprocess.run(["open", "-a", app], check=True)
    for _ in range(20):
        time.sleep(0.25)
        if is_front():
            return
    sys.exit("Serval didn't come to the front, so the numbers would be wrong.")


def measure_in_front(report, table, options):
    """Another app over the stream changes what macOS draws, so read again."""
    for _ in range(5):
        if not is_front():
            front(options.app)
            time.sleep(1)
        sample = measure(report, table, options.seconds)
        if is_front():
            return sample
        print("Another app came to the front. Reading again.", file=sys.stderr)
    sys.exit("Other apps kept coming to the front. Leave the Mac alone while it measures.")


def play(fullscreen):
    ctl("replay", f"fullscreen={int(fullscreen)}")
    for _ in range(40):
        time.sleep(0.25)
        if "Streaming" in ctl("diagnostics", "kind=stream"):
            break
    else:
        sys.exit("The clip didn't start.")
    time.sleep(3)  # the fullscreen animation & the first seconds' alerts
    if fullscreen and "fullscreen=true" not in ctl("diagnostics", "kind=stream"):
        sys.exit("The clip isn't in fullscreen, so the numbers would be wrong.")


def total(sample):
    return sum(sample["processor"].values())


def show(sample):
    parts = ", ".join(f"{name} {spent:.2f}" for name, spent in sample["processor"].items())
    print(f"{sample['updates']:.0f} screen updates a second. Each takes {sample['graphics']:.2f} ms of the "
          f"graphics chip at {sample['clock']:.0f} MHz & {total(sample):.2f} ms of processor ({parts}). "
          f"Heat level {sample['heat']}, where 0 is normal.")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("parts", nargs="*", metavar="part", help=", ".join(PARTS))
    parser.add_argument("--live", action="store_true", help="measure the running stream, not the clip")
    parser.add_argument("--watch", action="store_true", help="only read what's running")
    parser.add_argument("--windowed", action="store_true", help="play the clip in a window")
    parser.add_argument("--rounds", type=int, default=3)
    parser.add_argument("--seconds", type=float, default=3, help="length of each reading")
    parser.add_argument("--json", action="store_true")
    parser.add_argument("--app", default=os.environ.get("SERVAL_APP", "/Applications/Serval.app"))
    options = parser.parse_args()
    if unknown := set(options.parts) - set(PARTS):
        parser.error(f"unknown part {', '.join(sorted(unknown))}; choose from {', '.join(PARTS)}")
    if options.rounds < 1 or options.seconds <= 0:
        parser.error("--rounds & --seconds must be above zero")

    os.environ["SERVAL_APP"] = options.app
    report, table = Report(), speeds()
    if not table:
        sys.exit("This Mac doesn't list its graphics speeds.")
    if options.watch:
        sample = measure(report, table, options.seconds)
        print(json.dumps(sample)) if options.json else show(sample)
        return

    original = switches()
    state = ctl("diagnostics", "kind=stream")
    if options.live and "Streaming" not in state:
        sys.exit("--live needs a running stream.")
    if not options.live and state != "none":
        sys.exit("A stream is on screen. Stop it, or use --live to measure it.")
    if not options.live and not original["clip"]:
        sys.exit("No clip is saved. While a stream runs: Scripts/serval-ctl.sh record seconds=5")

    fullscreen = "fullscreen=true" in state if options.live else not options.windowed
    # Fullscreen has no title bar to back.
    parts = options.parts or [p for p in PARTS if p != "titlebar" or not fullscreen]

    def switch(part, on):
        if part in HIDEABLE:
            hidden = {p for p in HIDEABLE if not original[p]}
            hidden = hidden - {part} if on else hidden | {part}
            ctl("configure", "hide=" + (",".join(sorted(hidden)) or "none"))
        else:
            ctl("configure", f"{part}={int(on)}")
        time.sleep(3 if part == "mic" else 1)  # the mic shows an alert for 1.8 s

    costs, baselines = {part: [] for part in parts}, []
    try:
        ctl("configure", "profiling=1")
        front(options.app)
        if not options.live:
            play(fullscreen)
            front(options.app)
        baselines.append(measure_in_front(report, table, options))
        for turn in range(options.rounds):
            # Every other round runs backwards, so warming up doesn't always
            # count against the same part.
            for part in parts if turn % 2 == 0 else reversed(parts):
                switch(part, not original[part])
                flipped = measure_in_front(report, table, options)
                switch(part, original[part])
                baselines.append(measure_in_front(report, table, options))
                near = baselines[-2:]
                sign = 1 if original[part] else -1
                clock = mean(b["clock"] for b in near)
                costs[part].append({
                    "graphics": sign * (mean(b["work"] for b in near) - flipped["work"]) / clock,
                    "processor": sign * (mean(map(total, near)) - total(flipped)),
                    "updates": sign * (mean(b["updates"] for b in near) - flipped["updates"]),
                    "clock": sign * (clock - flipped["clock"]),
                })
    finally:
        hidden = ",".join(p for p in HIDEABLE if not original[p]) or "none"
        # Hiding needs profiling on, so that goes back last.
        ctl("configure", f"hide={hidden}", *(f"{p}={int(original[p])}" for p in SETTINGS), quiet=True)
        ctl("configure", f"profiling={int(original['profiling'])}", quiet=True)
        if not options.live:
            ctl("stop", quiet=True)

    base = {k: mean(b[k] for b in baselines) for k in ("updates", "graphics", "work", "clock")}
    base["processor"] = {n: mean(b["processor"][n] for b in baselines) for n in baselines[0]["processor"]}
    base["heat"] = max(b["heat"] for b in baselines)

    def spread(values):
        return stdev(values) / len(values) ** 0.5 if len(values) > 1 else float("nan")

    rows = []
    for part in parts:
        row = {"part": part, "on": original[part]}
        for key in ("graphics", "processor", "updates", "clock"):
            values = [c[key] for c in costs[part]]
            row[key], row[key + "Noise"] = mean(values), spread(values)
        row["graphicsShare"] = row["graphics"] / (base["work"] / base["clock"]) * 100
        row["processorShare"] = row["processor"] / total(base) * 100
        rows.append(row)
    rows.sort(key=lambda row: -row["graphics"])
    if options.json:
        print(json.dumps({"baseline": base, "parts": rows}, indent=2))
        return
    show(base)
    print(f"\n{'part':<10}{'graphics ms':>12}{'%':>6}{'noise':>7}{'processor ms':>14}{'%':>6}{'noise':>7}"
          f"{'updates/s':>11}{'noise':>7}{'MHz':>7}")
    for row in rows:
        print(f"{row['part'] + ('' if row['on'] else '*'):<10}{row['graphics']:>12.2f}{row['graphicsShare']:>6.0f}"
              f"{row['graphicsNoise']:>7.2f}{row['processor']:>14.2f}{row['processorShare']:>6.0f}"
              f"{row['processorNoise']:>7.2f}{row['updates']:>+11.0f}{row['updatesNoise']:>7.0f}{row['clock']:>+7.0f}")
    print("\nms, updates/s & MHz are what having the part on adds.", end="")
    print(" * is off in Settings; its cost is what turning it on would add." if not all(r["on"] for r in rows) else "")


if __name__ == "__main__":
    main()
