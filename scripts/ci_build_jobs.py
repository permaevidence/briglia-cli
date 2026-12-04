"""Compile parallelism for the CI gate scripts' own `swift build` calls.

Each pinned-release gate builds two full trees (the pinned release and the
candidate) inside one job. Two parallel Swift frontends need more than the
7.6 GiB of a 2-vCPU private GitHub Linux runner: the job then lives in the
8 GiB host swap, the machine stops answering and GitHub ends it with "The
hosted runner lost communication with the server" (private CI: Linux gates
A/B in v0.2.74 runs 47231694179 and earlier, the wire and active-turn gates
in the 2026-12-04 measurement run 47401355806, each mid-compile). One
frontend at a time stays inside RAM (a sequential build peaked at 5.35 GiB
in a 7 GiB container, 0.2.59 measurement). Hosts with 12 GiB or more (the
public 4-vCPU/16 GiB runners) keep -j 2. Off Linux: the build's own default.
"""
import sys

MIN_BYTES_FOR_TWO = 12 * 1024 ** 3


def linux_jobs(meminfo="/proc/meminfo"):
    if not sys.platform.startswith("linux"):
        return []
    try:
        with open(meminfo, encoding="ascii") as f:
            for line in f:
                if line.startswith("MemTotal:"):
                    total = int(line.split()[1]) * 1024
                    return ["-j", "2"] if total >= MIN_BYTES_FOR_TWO else ["-j", "1"]
    except (OSError, ValueError, IndexError):
        pass
    return ["-j", "1"]  # unknown memory: the safe choice
