#!/usr/bin/env python3
"""What each screen update costs while a stream or clip runs.

Reads counters macOS already keeps, so nothing is traced, nothing in Serval
changes & the measuring costs almost nothing.

  Scripts/element-cost.py                    # one 3 second reading
  Scripts/element-cost.py --seconds 10 --json

For the same frames every run, play the saved clip: record it once while a
stream runs (serval-ctl.sh record seconds=5), stop, then
serval-ctl.sh replay fullscreen=1. Keep Serval in front & leave the Mac alone
while it reads.

Graphics ms is time the chip was busy. macOS changes the chip's speed with
load, so compare it only between readings at a similar MHz.
"""
import argparse, ctypes, ctypes.util, json, re, struct, subprocess, sys, time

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
        "clock": clock,
        "processor": {n: (after_processor[n] - processor[n]) * 1000 / elapsed / rate for n in processor},
        "heat": heat(),
    }


def show(sample):
    parts = ", ".join(f"{name} {spent:.2f}" for name, spent in sample["processor"].items())
    total = sum(sample["processor"].values())
    print(f"{sample['updates']:.0f} screen updates a second. Each takes {sample['graphics']:.2f} ms of the "
          f"graphics chip at {sample['clock']:.0f} MHz & {total:.2f} ms of processor ({parts}). "
          f"Heat level {sample['heat']}, where 0 is normal.")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--seconds", type=float, default=3, help="length of the reading")
    parser.add_argument("--json", action="store_true")
    options = parser.parse_args()
    if options.seconds <= 0:
        parser.error("--seconds must be above zero")

    report, table = Report(), speeds()
    if not table:
        sys.exit("This Mac doesn't list its graphics speeds.")
    sample = measure(report, table, options.seconds)
    print(json.dumps(sample)) if options.json else show(sample)


if __name__ == "__main__":
    main()
