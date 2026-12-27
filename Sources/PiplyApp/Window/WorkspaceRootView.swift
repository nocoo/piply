import PiplyCore
import SwiftUI

struct WorkspaceRootView: View {
    @Bindable var viewModel: PiplyViewModel

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            contentArea
        }
        .background(PiplyTheme.canvas)
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                PiplyBrandLogoView(size: 30)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Piply").font(PiplyTheme.heading)
                    Text("v\(PiplyVersion.current)")
                        .font(PiplyTheme.micro)
                        .foregroundStyle(PiplyTheme.muted)
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 30)
            .padding(.bottom, 12)

            ForEach(Array(WorkspaceTab.allCases.enumerated()), id: \.element.id) { index, tab in
                sidebarButton(tab: tab, shortcutDigit: index + 1)
            }
            Spacer()
            if let notice = viewModel.statusNotice {
                Text(notice)
                    .font(PiplyTheme.micro)
                    .foregroundStyle(PiplyTheme.success)
                    .padding(.horizontal, 12)
            }
            if let err = viewModel.errorNotice {
                Text(err)
                    .font(PiplyTheme.micro)
                    .foregroundStyle(PiplyTheme.danger)
                    .padding(.horizontal, 12)
            }
        }
        .padding(.bottom, 14)
        .frame(width: 184)
        .background(WindowMaterial(material: .sidebar))
    }

    private func sidebarButton(tab: WorkspaceTab, shortcutDigit: Int) -> some View {
        let selected = viewModel.selectedTab == tab
        return Button {
            viewModel.selectedTab = tab
        } label: {
            HStack(spacing: 9) {
                Image(systemName: tab.symbol)
                    .font(.system(size: 13.5, weight: .medium))
                    .frame(width: 18)
                Text(tab.rawValue)
                    .font(PiplyTheme.label)
                Spacer()
                Text("⌘\(shortcutDigit)")
                    .font(PiplyTheme.micro)
                    .foregroundStyle(PiplyTheme.muted)
            }
            .foregroundStyle(selected ? PiplyTheme.accent : PiplyTheme.detail)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(
                selected ? PiplyTheme.surface : Color.clear,
                in: .rect(cornerRadius: 9, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut(KeyEquivalent(Character("\(shortcutDigit)")), modifiers: .command)
        .padding(.horizontal, 10)
    }

    @ViewBuilder
    private var contentArea: some View {
        switch viewModel.selectedTab {
        case .instances:
            InstancesPageView(viewModel: viewModel)
        case .plugins:
            PluginsPageView(viewModel: viewModel)
        case .diagnostics:
            DiagnosticsPageView(viewModel: viewModel)
        case .settings:
            SettingsPageView(viewModel: viewModel)
        }
    }
}
