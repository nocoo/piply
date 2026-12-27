import PiplyCore
import SwiftUI

struct InstanceSelectorCard: View {
    let snapshot: InstanceRuntimeSnapshot
    let telemetry: InstanceTelemetryState?
    let selected: Bool
    let action: () -> Void
    @State private var hovered = false

    private var isRunning: Bool { snapshot.observedState == .running }

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Circle()
                        .fill(isRunning ? PiplyTheme.success : PiplyTheme.muted)
                        .frame(width: 8, height: 8)
                        .shadow(color: isRunning ? PiplyTheme.success.opacity(0.55) : .clear, radius: 3, y: 1)
                    Text(snapshot.instance.name)
                        .font(.system(size: 13.5, weight: selected ? .semibold : .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if let rtt = telemetry?.rttMs, rtt > 0 {
                        Text("\(Int(rtt.rounded()))ms")
                            .font(PiplyTheme.micro.monospacedDigit())
                            .foregroundStyle(PiplyTheme.accent)
                    }
                }
                HStack(spacing: 6) {
                    Text(snapshot.instance.socksEndpoint.displayString)
                        .font(PiplyTheme.mono)
                        .foregroundStyle(PiplyTheme.detail)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if let sig = snapshot.logSignal {
                        Text(sig.badge)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(sig.severity == .ok ? PiplyTheme.success : PiplyTheme.caution)
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .background {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(PiplyTheme.surface.opacity(selected ? 0.94 : (hovered ? 0.72 : 0.45)))
                    .overlay {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(
                                selected ? PiplyTheme.accent.opacity(0.62) : PiplyTheme.edge,
                                lineWidth: selected ? 1.3 : 0.7
                            )
                    }
                    .shadow(color: .black.opacity(selected ? 0.06 : 0), radius: 8, y: 3)
            }
            .contentShape(.rect(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(PressFeedback())
        .onHover { hovered = $0 }
    }
}

struct InstanceHealthGroup: View {
    let snapshot: InstanceRuntimeSnapshot
    let telemetry: InstanceTelemetryState?
    let probeReport: SOCKS5ProbeReport?
    let onProbe: () -> Void

    var body: some View {
        PreferenceGroup("Health & Telemetry") {
            if let rtt = telemetry?.rttMs {
                telemetrySummaryRow(rttMs: rtt)
                Divider()
            }
            PreferenceRow(
                title: "5-Stage SOCKS5 Probe",
                detail: "Verifies listener ownership, greeting, auth negotiation, connect, and echo",
                symbol: "antenna.radiowaves.left.and.right"
            ) {
                Button("Run Probe", action: onProbe)
                    .buttonStyle(PiplyButtonStyle(role: .secondary, compact: true))
            }
            if let rep = probeReport {
                Divider()
                HStack(spacing: 8) {
                    stageBadge("Own", rep.listenerOwnership.status)
                    stageBadge("Greet", rep.greeting.status)
                    stageBadge("Auth", rep.subnegotiation.status)
                    stageBadge("Connect", rep.connect.status)
                    stageBadge("Echo", rep.roundTrip.status)
                    Spacer()
                }
                .padding(.vertical, 12)
            }
        }
    }

    private func telemetrySummaryRow(rttMs: Double) -> some View {
        let up = telemetry?.bytesUp ?? 0
        let down = telemetry?.bytesDown ?? 0
        let loss = telemetry?.lossPct ?? 0
        return HStack(spacing: 18) {
            metricCell(title: "RTT", value: "\(Int(rttMs.rounded())) ms", tint: PiplyTheme.accent)
            Divider().frame(height: 28)
            metricCell(
                title: "Loss",
                value: String(format: "%.1f%%", loss),
                tint: loss > 2 ? PiplyTheme.caution : PiplyTheme.success
            )
            Divider().frame(height: 28)
            metricCell(title: "Traffic", value: "\(formatBytes(up)) ↑ / \(formatBytes(down)) ↓", tint: .primary)
            Divider().frame(height: 28)
            metricCell(
                title: "Transport",
                value: telemetry?.secured == true ? "Secured" : "Standard",
                tint: telemetry?.secured == true ? PiplyTheme.success : PiplyTheme.detail
            )
            Spacer(minLength: 0)
        }
        .padding(.vertical, 12)
    }

    private func metricCell(title: String, value: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(PiplyTheme.micro).foregroundStyle(PiplyTheme.muted)
            Text(value).font(.system(size: 13.5, weight: .semibold).monospacedDigit()).foregroundStyle(tint)
        }
    }

    private func formatBytes(_ bytes: Int) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        if bytes < 1_048_576 { return String(format: "%.1f KB", Double(bytes) / 1024) }
        return String(format: "%.1f MB", Double(bytes) / 1_048_576)
    }

    private func stageBadge(_ label: String, _ status: SOCKS5StageStatus) -> some View {
        let tint: Color = switch status {
        case .ok: PiplyTheme.success
        case .authRequired: PiplyTheme.caution
        case .failed: PiplyTheme.danger
        case .skipped: PiplyTheme.muted
        }
        return PiplyStatusPill(text: "\(label): \(status.rawValue)", tint: tint)
    }
}

struct InstanceLogsGroup: View {
    let logPath: String
    let tail: LogTailSnapshot?
    let onReload: () -> Void

    var body: some View {
        PreferenceGroup("Redacted Logs") {
            PreferenceRow(title: "Bounded Log Sink", detail: logPath, symbol: "terminal") {
                Button("Reload Logs", action: onReload)
                    .buttonStyle(PiplyButtonStyle(role: .secondary, compact: true))
            }
            Divider()
            Group {
                if let tail, !tail.lines.isEmpty {
                    ScrollView {
                        Text(tail.lines.joined(separator: "\n"))
                            .font(PiplyTheme.mono)
                            .foregroundStyle(.white.opacity(0.9))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(14)
                            .textSelection(.enabled)
                    }
                } else {
                    Text("Click Reload Logs to inspect the latest redacted output.")
                        .font(PiplyTheme.caption)
                        .foregroundStyle(.white.opacity(0.55))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(height: 184)
            .background(PiplyTheme.console, in: .rect(cornerRadius: 12, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(.white.opacity(0.08), lineWidth: 0.7)
            }
            .padding(.vertical, 12)
        }
    }
}
