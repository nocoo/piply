#!/usr/bin/env bash
# scripts/measure-footprint.sh — Sample Darwin ri_phys_footprint (MiB) and CPU time for a target PID.
# Verifies continuous PID identity and fails non-zero if the target exits early or sampling drops.
# Usage: ./scripts/measure-footprint.sh --pid <pid> [--settle-sec 60] [--duration-sec 300] [--interval-sec 5]
set -euo pipefail

TARGET_PID=""
SETTLE_SEC=60
DURATION_SEC=300
INTERVAL_SEC=5

while [[ $# -gt 0 ]]; do
    case "$1" in
        --pid) TARGET_PID="$2"; shift 2 ;;
        --settle-sec) SETTLE_SEC="$2"; shift 2 ;;
        --duration-sec) DURATION_SEC="$2"; shift 2 ;;
        --interval-sec) INTERVAL_SEC="$2"; shift 2 ;;
        *) echo "Unknown option: $1" >&2; exit 2 ;;
    esac
done

if [[ -z "$TARGET_PID" ]]; then
    echo "Usage: $0 --pid <pid> [--settle-sec 60] [--duration-sec 300] [--interval-sec 5]" >&2
    exit 2
fi

swift - "$TARGET_PID" "$SETTLE_SEC" "$DURATION_SEC" "$INTERVAL_SEC" <<'SWIFT'
import Darwin
import Foundation

let pid = Int32(CommandLine.arguments[1]) ?? 0
let settle = Double(CommandLine.arguments[2]) ?? 60
let duration = Double(CommandLine.arguments[3]) ?? 300
let interval = max(0.5, Double(CommandLine.arguments[4]) ?? 5)

struct Sample {
    let monotonicNs: UInt64
    let startTimeUs: Int64
    let footprintBytes: UInt64
    let cpuNs: UInt64
}

func sampleProcess(_ pid: Int32) -> Sample? {
    var bsd = proc_bsdinfo()
    let bsdSize = Int32(MemoryLayout<proc_bsdinfo>.stride)
    guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, bsdSize) == bsdSize else { return nil }
    let startUs = Int64(bsd.pbi_start_tvsec) * 1_000_000 + Int64(bsd.pbi_start_tvusec)

    var info = rusage_info_v4()
    let rc = withUnsafeMutablePointer(to: &info) { ptr -> Int32 in
        ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { raw in
            proc_pid_rusage(pid, RUSAGE_INFO_V4, raw)
        }
    }
    guard rc == 0 else { return nil }
    var tb = mach_timebase_info_data_t()
    mach_timebase_info(&tb)
    let ticks = info.ri_user_time + info.ri_system_time
    let cpuNs = (ticks * UInt64(tb.numer)) / UInt64(max(1, tb.denom))
    return Sample(
        monotonicNs: DispatchTime.now().uptimeNanoseconds,
        startTimeUs: startUs,
        footprintBytes: info.ri_phys_footprint,
        cpuNs: cpuNs
    )
}

if settle > 0 { Thread.sleep(forTimeInterval: settle) }
guard let first = sampleProcess(pid) else {
    fputs("ERROR: Unable to read process \(pid) at start of sampling window\n", stderr)
    exit(1)
}
let targetEndNs = first.monotonicNs + UInt64(max(0.0, duration) * 1_000_000_000.0)
var footprints: [Double] = [Double(first.footprintBytes) / 1_048_576.0]
var last = first

while DispatchTime.now().uptimeNanoseconds < targetEndNs {
    Thread.sleep(forTimeInterval: interval)
    guard let cur = sampleProcess(pid), cur.startTimeUs == first.startTimeUs else {
        fputs("ERROR: Target pid \(pid) exited or changed identity during sampling window\n", stderr)
        exit(1)
    }
    footprints.append(Double(cur.footprintBytes) / 1_048_576.0)
    last = cur
}

guard footprints.count >= 2 || duration <= 0 else {
    fputs("ERROR: Insufficient valid samples collected (\(footprints.count))\n", stderr)
    exit(1)
}
let elapsedSec = max(0.001, Double(last.monotonicNs - first.monotonicNs) / 1_000_000_000.0)
let cpuDeltaSec = Double(last.cpuNs &- first.cpuNs) / 1_000_000_000.0
let cpuPct = (cpuDeltaSec / elapsedSec) * 100.0
let sorted = footprints.sorted()
let p50 = sorted[sorted.count / 2]
let p95Index = min(sorted.count - 1, Int(ceil(Double(sorted.count) * 0.95)) - 1)
let p95 = sorted[max(0, p95Index)]

print(String(
    format: "pid=%d samples=%d elapsed=%.1fs p50=%.2fMiB p95=%.2fMiB max=%.2fMiB avg_cpu=%.3f%%",
    pid, sorted.count, elapsedSec, p50, p95, sorted.last ?? 0, cpuPct
))
SWIFT
