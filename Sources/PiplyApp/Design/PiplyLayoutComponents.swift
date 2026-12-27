import SwiftUI

extension View {
    func preferenceSurface(cornerRadius: CGFloat = PiplyTheme.radius) -> some View {
        modifier(PreferenceSurface(cornerRadius: cornerRadius))
    }
}

private struct PreferenceSurface: ViewModifier {
    let cornerRadius: CGFloat
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        content.background {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(PiplyTheme.surface.opacity(reduceTransparency ? 1 : 0.74))
                .overlay {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(PiplyTheme.edge, lineWidth: 0.8)
                }
                .shadow(color: .black.opacity(0.055), radius: 10, y: 4)
        }
    }
}

struct PageHeader<Actions: View>: View {
    let title: String
    let actions: Actions

    init(_ title: String, @ViewBuilder actions: () -> Actions) {
        self.title = title
        self.actions = actions()
    }

    var body: some View {
        HStack(spacing: 10) {
            Text(title)
                .font(PiplyTheme.title)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            actions
        }
        .frame(minHeight: 38)
    }
}

struct PreferenceGroup<Content: View>: View {
    let title: String
    let content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(title)
                .font(PiplyTheme.heading)
                .padding(.leading, 4)
                .accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 0) {
                content
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .preferenceSurface()
        }
    }
}

struct PreferenceRow<Trailing: View>: View {
    let title: String
    var detail: String?
    var symbol: String?
    @ViewBuilder let trailing: () -> Trailing

    var body: some View {
        HStack(spacing: 12) {
            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(PiplyTheme.accent)
                    .frame(width: 22)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(PiplyTheme.label)
                if let detail, !detail.isEmpty {
                    Text(detail)
                        .font(PiplyTheme.caption)
                        .foregroundStyle(PiplyTheme.detail)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            trailing()
        }
        .frame(minHeight: 46)
        .padding(.vertical, 12)
        .accessibilityElement(children: .contain)
    }
}

struct PiplyEmptyState: View {
    let symbol: String
    let title: String
    let description: String
    var minHeight: CGFloat = 240

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 24, weight: .medium))
                .foregroundStyle(PiplyTheme.detail)
                .frame(width: 56, height: 56)
                .background(PiplyTheme.inset.opacity(0.85), in: Circle())
                .overlay { Circle().strokeBorder(PiplyTheme.edge, lineWidth: 0.7) }
                .accessibilityHidden(true)
            Text(title)
                .font(PiplyTheme.heading)
                .foregroundStyle(.primary)
                .multilineTextAlignment(.center)
            Text(description)
                .font(.system(size: 13))
                .foregroundStyle(PiplyTheme.detail)
                .multilineTextAlignment(.center)
                .lineSpacing(3)
                .frame(maxWidth: 340)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 28)
        .frame(maxWidth: .infinity, minHeight: minHeight, alignment: .center)
    }
}

struct PiplyStatusPill: View {
    let text: String
    let tint: Color

    var body: some View {
        Text(text)
            .font(PiplyTheme.micro)
            .foregroundStyle(tint)
            .padding(.horizontal, 9)
            .frame(height: 22)
            .background(tint.opacity(0.13), in: Capsule())
    }
}
