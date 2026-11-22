#!/bin/bash
# Logs the load of the host of the benchmark machine, one line every 5 s: the
# time in seconds, the load average, the processor use of the benchmark and
# the processor use of every other process, in percent of one core. Run it on
# the host while a benchmark runs:
#   bash bench/grpc/hostload.sh > hostload.log &
# On macOS the benchmark is the VM. On Linux the benchmark is the processes of
# the cgroup that the first argument names, for example of a container:
#   bash bench/grpc/hostload.sh /sys/fs/cgroup/system.slice/docker-<id>.scope > hostload.log &
if [ "$(uname -s)" = Linux ]; then
    hz=$(getconf CLK_TCK)
    # The time, the process time of all processors and the time of the cgroup,
    # in µs. The process time leaves out interrupt time: the loopback traffic
    # of the benchmark runs in softirq time, which the cgroup does not hold.
    sample() {
        echo "$(date +%s.%N)" \
            "$(awk -v hz="$hz" '/^cpu / { printf "%.0f", ($2 + $3 + $4) * 1e6 / hz }' /proc/stat)" \
            "$(awk '/^usage_usec/ { print $2 }' "$1/cpu.stat")"
    }
    prev=$(sample "$1")
    while true; do
        sleep 5
        cur=$(sample "$1")
        echo "$prev $cur" | awk -v la="$(cut -d' ' -f1 /proc/loadavg)" '{
            secs = $4 - $1; all = ($5 - $2) / secs / 1e4; bench = ($6 - $3) / secs / 1e4
            printf "%d %s %.0f %.0f\n", $4, la, bench, all - bench }'
        prev=$cur
    done
else
    while true; do
        ps -Ao pcpu=,comm= | awk -v t="$(date +%s)" -v la="$(sysctl -n vm.loadavg | awk '{print $2}')" '
            /Virtualization.VirtualMachine/ { vm += $1; next }
            { other += $1 }
            END { printf "%d %s %.0f %.0f\n", t, la, vm, other }'
        sleep 5
    done
fi
