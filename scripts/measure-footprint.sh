#!/usr/bin/env bash
# scripts/measure-footprint.sh — Sample Darwin ri_phys_footprint (MiB) and CPU time for a target PID.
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

func sampleRUsage(_ pid: Int32) -> (footprintBytes: UInt64, cpuNs: UInt64)? {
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
    return (info.ri_phys_footprint, cpuNs)
}

if settle > 0 { Thread.sleep(forTimeInterval: settle) }
guard let startSample = sampleRUsage(pid) else {
    fputs("ERROR: Unable to read proc_pid_rusage for pid \(pid)\n", stderr)
    exit(1)
}
let startWall = Date()
var footprints: [Double] = [Double(startSample.footprintBytes) / 1_048_576.0]
var lastSample = startSample

while Date().timeIntervalSince(startWall) < duration {
    Thread.sleep(forTimeInterval: interval)
    guard let cur = sampleRUsage(pid) else { break }
    footprints.append(Double(cur.footprintBytes) / 1_048_576.0)
    lastSample = cur
}

let elapsedSec = max(0.001, Date().timeIntervalSince(startWall))
let cpuDeltaSec = Double(lastSample.cpuNs - startSample.cpuNs) / 1_000_000_000.0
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
