"""The device rig's socket sampler (#1391's trace, test/device/trace1391.py),
run on the norns: sclang's UDP socket's queued bytes and drop counter from
/proc/net/udp, a line each time either changes (wall time, bytes, drops),
every half millisecond for the seconds given. With PIDS (comma-separated),
also every 2 ms each of their threads' CPU (the last it ran on), time run
and time waited to run (/proc/<pid>/task/<tid>/schedstat, ns), into
OUT.threads, a line each time a thread's figures change.

    python3 rxq_sampler.py SECONDS OUT [PORT_HEX [PIDS]]
"""
import os
import sys
import time

seconds, out_path = float(sys.argv[1]), sys.argv[2]
port = ":" + (sys.argv[3] if len(sys.argv) > 3 else "DF20")
pids = [p for p in (sys.argv[4] if len(sys.argv) > 4 else "").split(",") if p]
end, last, seen, next_threads = time.monotonic() + seconds, None, {}, 0.0
threads = open(out_path + ".threads", "w") if pids else None


def thread_lines(now):
    for pid in pids:
        try:
            tids = os.listdir("/proc/%s/task" % pid)
        except OSError:
            continue
        for tid in tids:
            try:
                with open("/proc/%s/task/%s/stat" % (pid, tid)) as handle:
                    stat = handle.read()
                with open("/proc/%s/task/%s/schedstat" % (pid, tid)) as handle:
                    run_ns, wait_ns, _ = handle.read().split()
            except OSError:
                continue
            cpu = stat[stat.rindex(")") + 2:].split()[36]
            state = (cpu, run_ns, wait_ns)
            if seen.get(tid) != state:
                seen[tid] = state
                threads.write("%.6f %s %s %s %s %s\n" % (now, pid, tid, cpu, run_ns, wait_ns))


with open(out_path, "w") as out:
    while time.monotonic() < end:
        with open("/proc/net/udp") as table:
            for line in table:
                fields = line.split()
                if len(fields) > 12 and fields[1].endswith(port):
                    state = (int(fields[4].split(":")[1], 16), int(fields[-1]))
                    if state != last:
                        out.write("%.6f %d %d\n" % (time.time(), state[0], state[1]))
                        last = state
        if threads is not None and time.monotonic() >= next_threads:
            next_threads = time.monotonic() + 0.002
            thread_lines(time.time())
        time.sleep(0.0005)
if threads is not None:
    threads.close()
