import AppKit
import PiplyCore
import SwiftUI

struct InstanceSelectorCard: View {
    let snapshot: InstanceRuntimeSnapshot
    let telemetry: InstanceTelemetryState?
    let remoteEndpoint: String?
    let selected: Bool
    let action: () -> Void
    @State private var hovered = false

    private var isRunning: Bool { snapshot.observedState == .running }

    private var dotColor: Color {
        switch snapshot.observedState {
        case .running:
            return snapshot.health == .degraded ? PiplyTheme.caution : PiplyTheme.success
        case .starting, .stopping:
            return PiplyTheme.caution
        case .backoff, .portConflict, .ambiguous:
            return PiplyTheme.danger
        case .stopped:
            return snapshot.health == .dead ? PiplyTheme.danger : PiplyTheme.muted
        }
    }

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 8, height: 8)
                        .shadow(color: isRunning ? dotColor.opacity(0.55) : .clear, radius: 3, y: 1)
                    Text(snapshot.instance.name)
                        .font(.system(size: 13.5, weight: selected ? .semibold : .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if snapshot.binaryOutdated {
                        Text("Update")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(PiplyTheme.caution)
                    } else if let rtt = telemetry?.rttMs ?? snapshot.latencyMs, rtt > 0 {
                        Text("\(Int(rtt.rounded()))ms")
                            .font(PiplyTheme.micro.monospacedDigit())
                            .foregroundStyle(PiplyTheme.accent)
                    }
                }
                if let remoteEndpoint {
                    Text(remoteEndpoint)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(PiplyTheme.muted)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                HStack(spacing: 6) {
                    Text(":\(snapshot.instance.socksEndpoint.port)")
                        .font(PiplyTheme.mono)
                        .foregroundStyle(PiplyTheme.detail)
                    if let tel = telemetry, tel.hasActiveTraffic {
                        let down = tel.effectiveDownBytesPerSec
                        let up = tel.effectiveUpBytesPerSec
                        Text(down >= up ? "↓\(Self.compactRate(down))" : "↑\(Self.compactRate(up))")
                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced).monospacedDigit())
                            .foregroundStyle(PiplyTheme.accent)
                        if let loss = tel.lossPct {
                            Text(loss < 0.05 ? "0%" : String(format: "%.1f%%", loss))
                                .font(.system(size: 10, design: .monospaced).monospacedDigit())
                                .foregroundStyle(loss > 2 ? PiplyTheme.danger : PiplyTheme.detail)
                        }
                    }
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

    private static func compactRate(_ bps: Double) -> String {
        if bps < 1_048_576 { return String(format: "%.0fK/s", bps / 1024) }
        return String(format: "%.1fM/s", bps / 1_048_576)
    }
}

struct InstanceHealthGroup: View {
    let snapshot: InstanceRuntimeSnapshot
    let telemetry: InstanceTelemetryState?
    let probeReport: SOCKS5ProbeReport?
    let onProbe: () -> Void

    var body: some View {
        PreferenceGroup("Health & Live Telemetry") {
            if let telemetry, let rtt = telemetry.rttMs {
                telemetryPrimaryRow(telemetry: telemetry, rttMs: rtt)
                Divider()
                telemetrySecondaryRow(telemetry: telemetry)
                if telemetry.history.count >= 2 {
                    Divider()
                    TelemetryTrendStrip(samples: telemetry.history)
                        .padding(.vertical, 12)
                }
                Divider()
            }
            if let hc = snapshot.instance.healthCheck, hc.enabled {
                healthCheckStatusRow(hc)
                Divider()
            }
            PreferenceRow(
                title: "5-Stage SOCKS5 Probe",
                detail: "Verifies listener ownership, greeting, auth negotiation, connect, and round-trip",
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

    private func healthCheckStatusRow(_ hc: HealthCheckConfig) -> some View {
        let endpoint = hc.httpPath.map { "\(hc.target.displayString)\($0)" } ?? hc.target.displayString
        let latencyPart = snapshot.latencyMs.map { " · \(Int($0.rounded())) ms" } ?? ""
        let errPart = snapshot.lastError.map { " · \($0)" } ?? ""
        let stats = "threshold \(hc.failureThreshold), restarts \(snapshot.restartCount)"
        let detail = "\(endpoint) every \(hc.intervalSec)s (\(stats))\(latencyPart)\(errPart)"
        let tint: Color = switch snapshot.health {
        case .healthy: PiplyTheme.success
        case .degraded: PiplyTheme.caution
        case .dead: PiplyTheme.danger
        case .unknown: PiplyTheme.detail
        }
        return PreferenceRow(title: "Application Health Check", detail: detail, symbol: "heart.text.square") {
            PiplyStatusPill(text: snapshot.health.rawValue.capitalized, tint: tint)
        }
    }

    private func telemetryPrimaryRow(telemetry: InstanceTelemetryState, rttMs: Double) -> some View {
        let jitter = telemetry.jitterMs.map { "+\(Int($0.rounded()))ms" } ?? "baseline"
        let active = telemetry.hasActiveTraffic
        let loss = telemetry.lossPct ?? 0
        let lossValue = active ? String(format: "%.2f%%", loss) : "—"
        let lossSub = active ? lossStatus(loss) : "Low traffic"
        let lossTint: Color = !active
            ? PiplyTheme.muted
            : (loss > 2 ? PiplyTheme.danger : (loss > 0.2 ? PiplyTheme.caution : PiplyTheme.success))
        let speedValue = active
            ? "↓ \(formatRate(telemetry.effectiveDownBytesPerSec)) · ↑ \(formatRate(telemetry.effectiveUpBytesPerSec))"
            : "Idle"
        let speedSub = active
            ? "Peak ↓ \(formatRate(telemetry.peakDownBytesPerSec))"
            : "No recent traffic"
        return HStack(spacing: 16) {
            metricCell(
                title: "Latency / Jitter",
                value: "\(Int(rttMs.rounded())) ms",
                sub: jitter,
                tint: PiplyTheme.accent
            )
            Divider().frame(height: 32)
            metricCell(title: "Packet Loss", value: lossValue, sub: lossSub, tint: lossTint)
            Divider().frame(height: 32)
            metricCell(
                title: "Live Speed",
                value: speedValue,
                sub: speedSub,
                tint: active ? .primary : PiplyTheme.muted
            )
            Spacer(minLength: 0)
        }
        .padding(.vertical, 12)
    }

    private func telemetrySecondaryRow(telemetry: InstanceTelemetryState) -> some View {
        let btlbw = telemetry.bandwidthMbps.map { String(format: "%.2f Mbps", $0) } ?? "—"
        let traffic = "\(formatBytes(telemetry.bytesUp ?? 0)) ↑ / \(formatBytes(telemetry.bytesDown ?? 0)) ↓"
        let mtu = telemetry.maxWire.map { "\($0) B" } ?? "—"
        let fecSub = (telemetry.recovered ?? 0) > 0
            ? "\(telemetry.recovered ?? 0) FEC recovered"
            : "Zero recovery needed"
        return HStack(spacing: 16) {
            metricCell(title: "Est. Bandwidth", value: btlbw, sub: "Passive BBR", tint: PiplyTheme.violet)
            Divider().frame(height: 32)
            metricCell(title: "Session Traffic", value: traffic, sub: fecSub, tint: .primary)
            Divider().frame(height: 32)
            metricCell(
                title: "Wire MTU",
                value: mtu,
                sub: telemetry.secured == true ? "Secured" : "Standard",
                tint: telemetry.secured == true ? PiplyTheme.success : PiplyTheme.detail
            )
            Spacer(minLength: 0)
        }
        .padding(.vertical, 12)
    }

    private func metricCell(title: String, value: String, sub: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(PiplyTheme.micro).foregroundStyle(PiplyTheme.muted)
            Text(value).font(.system(size: 13.5, weight: .semibold).monospacedDigit()).foregroundStyle(tint)
            Text(sub).font(.system(size: 11).monospacedDigit()).foregroundStyle(PiplyTheme.detail)
        }
    }

    private func lossStatus(_ loss: Double) -> String {
        if loss <= 0.05 { return "Clean" }
        if loss <= 2.0 { return "Mild" }
        return "Degraded"
    }

    private func formatRate(_ bps: Double) -> String {
        if bps < 1024 { return String(format: "%.0f B/s", bps) }
        if bps < 1_048_576 { return String(format: "%.1f KB/s", bps / 1024) }
        return String(format: "%.2f MB/s", bps / 1_048_576)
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

private struct TelemetryTrendStrip: View {
    let samples: [TelemetrySample]

    var body: some View {
        HStack(spacing: 14) {
            sparkCard(
                title: "Throughput (Downlink)",
                values: samples.map(\.downBytesPerSec),
                tint: PiplyTheme.accent,
                footer: "Window \(samples.count) samples"
            )
            sparkCard(
                title: "Latency Trend (RTT ms)",
                values: samples.map(\.rttMs),
                tint: PiplyTheme.success,
                footer: latencyDeltaText
            )
            sparkCard(
                title: "Packet Loss (%)",
                values: samples.map(\.lossPct),
                tint: maxLoss > 1.0 ? PiplyTheme.caution : PiplyTheme.violet,
                footer: String(format: "Peak %.2f%%", maxLoss)
            )
        }
    }

    private var maxLoss: Double { samples.map(\.lossPct).max() ?? 0 }

    private var latencyDeltaText: String {
        guard let first = samples.first?.rttMs, let last = samples.last?.rttMs else { return "Stable" }
        let delta = Int((last - first).rounded())
        if abs(delta) <= 5 { return "Stable" }
        return delta > 0 ? "+\(delta) ms" : "\(delta) ms"
    }

    private func sparkCard(title: String, values: [Double], tint: Color, footer: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(PiplyTheme.detail)
            SparklinePath(values: values, tint: tint)
                .frame(height: 30)
            Text(footer).font(.system(size: 10.5).monospacedDigit()).foregroundStyle(PiplyTheme.muted)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(PiplyTheme.inset.opacity(0.55), in: .rect(cornerRadius: 12, style: .continuous))
    }
}

private struct SparklinePath: View {
    let values: [Double]
    let tint: Color

    var body: some View {
        GeometryReader { geo in
            let maxVal = max(values.max() ?? 0, 1e-6)
            let minVal = min(values.min() ?? 0, 0)
            let span = max(maxVal - minVal, 1e-6)
            let stepX = values.count > 1 ? geo.size.width / CGFloat(values.count - 1) : geo.size.width
            Path { path in
                for (idx, val) in values.enumerated() {
                    let xPos = CGFloat(idx) * stepX
                    let norm = CGFloat((val - minVal) / span)
                    let yPos = geo.size.height - max(2, min(geo.size.height - 2, norm * (geo.size.height - 4) + 2))
                    if idx == 0 {
                        path.move(to: CGPoint(x: xPos, y: yPos))
                    } else {
                        path.addLine(to: CGPoint(x: xPos, y: yPos))
                    }
                }
            }
            .stroke(tint, style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
        }
    }
}

struct InstanceConfigPreviewGroup: View {
    let instance: InstanceDefinition
    let items: [ConfigPreviewItem]

    var body: some View {
        PreferenceGroup("Configuration") {
            if case let .externalConfig(ext) = instance.configSource {
                PreferenceRow(title: "External Config File", detail: ext.path, symbol: "doc.text") {
                    Button("Reveal") {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: ext.path)])
                    }
                    .buttonStyle(PiplyButtonStyle(role: .secondary, compact: true))
                }
                if !items.isEmpty { Divider() }
            }
            if !items.isEmpty {
                let cols = [GridItem(.flexible(), spacing: 14), GridItem(.flexible(), spacing: 14)]
                LazyVGrid(columns: cols, spacing: 10) {
                    ForEach(items) { item in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.label).font(PiplyTheme.micro).foregroundStyle(PiplyTheme.muted)
                            Text(item.value)
                                .font(PiplyTheme.mono)
                                .foregroundStyle(item.isEndpoint ? PiplyTheme.accent : .primary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .textSelection(.enabled)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(PiplyTheme.inset.opacity(0.45), in: .rect(cornerRadius: 10, style: .continuous))
                    }
                }
                .padding(.vertical, 12)
            } else {
                PreferenceRow(
                    title: "Config Source",
                    detail: "Mode: \(instance.configSource.modeKey) · Sensitive values are never displayed",
                    symbol: "lock.shield"
                ) { EmptyView() }
            }
        }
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
