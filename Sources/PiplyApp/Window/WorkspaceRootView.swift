import PiplyCore
import SwiftUI

struct WorkspaceRootView: View {
    @Bindable var viewModel: PiplyViewModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        HStack(spacing: 0) {
            WorkspaceSidebar(viewModel: viewModel)
            contentArea
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .id(viewModel.selectedTab)
                .transition(.opacity)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: viewModel.selectedTab)
                .safeAreaInset(edge: .bottom, spacing: 0) { toastBanner }
                .background {
                    if reduceTransparency {
                        PiplyTheme.canvas
                    } else {
                        WindowMaterial(material: .underWindowBackground, alwaysActive: false)
                        PiplyTheme.canvas.opacity(0.46)
                    }
                }
        }
        .tint(PiplyTheme.accent)
        .ignoresSafeArea(.container, edges: .top)
    }

    @ViewBuilder
    private var contentArea: some View {
        switch viewModel.selectedTab {
        case .instances:
            InstancesPageView(viewModel: viewModel)
        case .plugins:
            ScrollView {
                PluginsPageView(viewModel: viewModel)
                    .padding(.horizontal, 30)
                    .padding(.top, 52)
                    .padding(.bottom, 30)
                    .frame(maxWidth: 920, alignment: .topLeading)
                    .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
        case .diagnostics:
            ScrollView {
                DiagnosticsPageView(viewModel: viewModel)
                    .padding(.horizontal, 30)
                    .padding(.top, 52)
                    .padding(.bottom, 30)
                    .frame(maxWidth: 920, alignment: .topLeading)
                    .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
        case .settings:
            ScrollView {
                SettingsPageView(viewModel: viewModel)
                    .padding(.horizontal, 30)
                    .padding(.top, 52)
                    .padding(.bottom, 30)
                    .frame(maxWidth: 920, alignment: .topLeading)
                    .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }

    @ViewBuilder
    private var toastBanner: some View {
        if let err = viewModel.errorNotice {
            toastRow(message: err, symbol: "exclamationmark.triangle.fill", tint: PiplyTheme.danger) {
                viewModel.errorNotice = nil
            }
        } else if let notice = viewModel.statusNotice {
            toastRow(message: notice, symbol: "checkmark.circle.fill", tint: PiplyTheme.success) {
                viewModel.statusNotice = nil
            }
        }
    }

    private func toastRow(message: String, symbol: String, tint: Color, onDismiss: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            Label(message, systemImage: symbol)
                .foregroundStyle(tint)
                .textSelection(.enabled)
            Spacer()
            Button("Dismiss", systemImage: "xmark.circle.fill", action: onDismiss)
                .labelStyle(.iconOnly)
                .foregroundStyle(PiplyTheme.detail)
                .buttonStyle(.plain)
        }
        .font(PiplyTheme.label)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.regularMaterial, in: .rect(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(PiplyTheme.edge, lineWidth: 0.7)
        }
        .shadow(color: .black.opacity(0.08), radius: 10, y: 4)
        .padding(.horizontal, 28)
        .padding(.bottom, 16)
    }
}

private struct WorkspaceSidebar: View {
    @Bindable var viewModel: PiplyViewModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Namespace private var navigation
    @State private var hovered: WorkspaceTab?
    @State private var hoveredStatus = false

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            brandHeader
            sectionHeader("WORKSPACE", isFirst: true)
            navigationButton(.instances, shortcut: "1")
            navigationButton(.plugins, shortcut: "2")
            sectionHeader("SYSTEM", isFirst: false)
            navigationButton(.diagnostics, shortcut: "3")
            navigationButton(.settings, shortcut: "4")
            Spacer(minLength: 12)
            Divider()
                .opacity(0.5)
                .padding(.horizontal, 6)
                .padding(.bottom, 4)
            ownerStatusButton
        }
        .padding(.horizontal, 14)
        .padding(.top, 52)
        .padding(.bottom, 16)
        .frame(width: 206)
        .frame(maxHeight: .infinity)
        .background {
            if reduceTransparency {
                PiplyTheme.sidebar
            } else {
                WindowMaterial(material: .sidebar, alwaysActive: false)
                LinearGradient(
                    colors: [PiplyTheme.sidebar.opacity(0.36), PiplyTheme.sidebar.opacity(0.14)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            }
        }
        .overlay(alignment: .trailing) {
            Rectangle().fill(PiplyTheme.edge.opacity(0.55)).frame(width: 0.5)
        }
        .animation(reduceMotion ? nil : .spring(duration: 0.25, bounce: 0.1), value: viewModel.selectedTab)
    }

    private var brandHeader: some View {
        HStack(spacing: 11) {
            PiplyBrandLogoView(size: 42)
            VStack(alignment: .leading, spacing: 3) {
                Text("Piply").font(.system(size: 20, weight: .bold))
                PiplyVersionBadge(compact: true)
            }
        }
        .padding(.leading, 6)
        .padding(.bottom, 16)
    }

    private func sectionHeader(_ title: String, isFirst: Bool) -> some View {
        Text(title)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(PiplyTheme.detail.opacity(0.75))
            .padding(.leading, 13)
            .padding(.top, isFirst ? 0 : 14)
            .padding(.bottom, 3)
            .accessibilityAddTraits(.isHeader)
    }

    private func navigationButton(_ tab: WorkspaceTab, shortcut: Character) -> some View {
        let selected = tab == viewModel.selectedTab
        return Button {
            viewModel.selectedTab = tab
        } label: {
            HStack(spacing: 10) {
                Image(systemName: tab.symbol)
                    .font(.system(size: 14.5, weight: .medium))
                    .frame(width: 19)
                    .foregroundStyle(selected ? Color.white : PiplyTheme.detail)
                Text(tab.rawValue)
                    .font(.system(size: 13.5, weight: selected ? .semibold : .medium))
                Spacer()
                if tab == .instances && !viewModel.snapshots.isEmpty {
                    Text("\(viewModel.runningCount)/\(viewModel.snapshots.count)")
                        .font(.system(size: 11, weight: .semibold, design: .rounded).monospacedDigit())
                        .foregroundStyle(selected ? Color.white.opacity(0.88) : PiplyTheme.muted)
                }
            }
            .foregroundStyle(selected ? Color.white : Color.primary)
            .padding(.horizontal, 13)
            .frame(height: 36)
            .background {
                if selected {
                    selection.matchedGeometryEffect(id: "currentTab", in: navigation)
                } else if tab == hovered {
                    Capsule().fill(PiplyTheme.accent.opacity(0.09))
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(PressFeedback())
        .keyboardShortcut(KeyEquivalent(shortcut), modifiers: .command)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .onHover { isInside in
            if isInside { hovered = tab } else if tab == hovered { hovered = nil }
        }
    }

    private var selection: some View {
        Capsule()
            .fill(PiplyTheme.action.gradient)
            .overlay {
                #if compiler(>=6.2)
                if #available(macOS 26, *), !reduceTransparency {
                    Color.clear.glassEffect(.regular.tint(PiplyTheme.action).interactive(!reduceMotion))
                }
                #endif
            }
            .shadow(color: PiplyTheme.action.opacity(0.22), radius: 6, y: 3)
    }

    private var ownerStatusButton: some View {
        let online = viewModel.envDiagnostics.onlineOwnerReachable
        return Button {
            viewModel.selectedTab = .diagnostics
        } label: {
            HStack(spacing: 8) {
                Image(systemName: online ? "checkmark.shield.fill" : "exclamationmark.triangle.fill")
                    .font(.system(size: 13))
                    .frame(width: 16)
                    .foregroundStyle(online ? PiplyTheme.success : PiplyTheme.caution)
                Text(online ? "Owner Online" : "Diagnostics")
                    .font(PiplyTheme.caption)
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
            }
            .foregroundStyle(PiplyTheme.detail)
            .padding(.horizontal, 12)
            .frame(height: 32)
            .background {
                if hoveredStatus {
                    Capsule().fill(PiplyTheme.accent.opacity(0.08))
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(PressFeedback())
        .onHover { hoveredStatus = $0 }
    }
}
