#!/bin/bash
# Logs the load of the macOS host of the benchmark machine, one line every
# 5 s: the time in seconds, the load average, the processor use of the VM and
# the processor use of every other process, in percent of one core. Run it on
# the host while a benchmark runs:
#   bash bench/grpc/hostload.sh > hostload.log &
while true; do
    ps -Ao pcpu=,comm= | awk -v t="$(date +%s)" -v la="$(sysctl -n vm.loadavg | awk '{print $2}')" '
        /Virtualization.VirtualMachine/ { vm += $1; next }
        { other += $1 }
        END { printf "%d %s %.0f %.0f\n", t, la, vm, other }'
    sleep 5
done
