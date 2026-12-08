import AppKit
import SwiftUI

struct AppChrome<Period: View, Content: View>: View {
    let section: AppSection
    let vaultName: String
    let isDemo: Bool
    let select: (AppSection) -> Void
    let record: () -> Void
    let lock: () -> Void
    @ViewBuilder var period: Period
    @ViewBuilder var content: Content

    var body: some View {
        GeometryReader { geometry in
            let compact = geometry.size.width < 1020
            HStack(alignment: .top, spacing: 8) {
                sidebar(compact: compact)
                VStack(spacing: 0) {
                    toolbar(showDemo: geometry.size.width >= 1280)
                    content.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
            }
            .padding(.leading, 8)
            .background(Color.canvas)
        }
        .font(StashTypography.text(14.5))
        .foregroundStyle(Color.ink)
    }

    private func sidebar(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            StashBrand(markSize: 30, showsWordmark: !compact)
                .frame(maxWidth: .infinity, alignment: compact ? .center : .leading)
                .padding(.horizontal, compact ? 0 : 8)
                .padding(.bottom, 14)

            if !compact {
                Text("Учёт")
                    .font(StashTypography.text(12, weight: 600))
                    .foregroundStyle(Color.inkSecondary)
                    .padding(.leading, 10)
                    .padding(.bottom, 4)
            }
            ForEach(Array(AppSection.ledger.enumerated()), id: \.element) { index, item in
                navButton(item, compact: compact)
                    .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")))
            }
            if !compact {
                Text("Портфель")
                    .font(StashTypography.text(12, weight: 600))
                    .foregroundStyle(Color.inkSecondary)
                    .padding(.leading, 10)
                    .padding(.top, 14)
                    .padding(.bottom, 4)
            } else {
                Rectangle().fill(Color.hair).frame(height: 1).padding(.vertical, 8)
            }
            ForEach(Array(AppSection.portfolio.enumerated()), id: \.element) { index, item in
                navButton(item, compact: compact)
                    .keyboardShortcut(KeyEquivalent(Character("\(AppSection.ledger.count + index + 1)")))
            }
            Rectangle().fill(Color.hair).frame(height: 1).padding(.vertical, 8)
            navButton(.settings, compact: compact)

            Spacer(minLength: 12)
            if let release = UpdateChecker.shared.available {
                Button { UpdateChecker.shared.openRelease() } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.down.circle")
                        if !compact { Text("Доступна версия \(release.version)") }
                    }
                    .font(StashTypography.text(12, weight: 600))
                    .foregroundStyle(Color.cobalt)
                    .frame(maxWidth: .infinity, alignment: compact ? .center : .leading)
                    .padding(10)
                    .background(Color.cobalt.opacity(0.1), in: .rect(cornerRadius: 12))
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .help("Открыть страницу релиза с DMG")
                .accessibilityLabel("Доступна версия \(release.version), скачать")
                .padding(.bottom, 6)
            }
            HStack(spacing: 8) {
                Image(systemName: "lock")
                if !compact { Text("Зашифровано · AES-256") }
            }
            .font(StashTypography.text(12))
            .foregroundStyle(Color.inkSecondary)
            .frame(maxWidth: .infinity, alignment: compact ? .center : .leading)
            .padding(10)
            .background(Color.well, in: .rect(cornerRadius: 12))
            .accessibilityLabel("Зашифровано AES-256")
        }
        .padding(.horizontal, 10)
        .padding(.top, 44)
        .padding(.bottom, 10)
        .frame(width: compact ? 62 : 232)
        .background(Color.sidebar, in: .rect(cornerRadius: 19))
        .overlay(RoundedRectangle(cornerRadius: 19).strokeBorder(Color.hair))
        .padding(.vertical, 8)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Разделы")
    }

    private func navButton(_ item: AppSection, compact: Bool) -> some View {
        Button { select(item) } label: {
            HStack(spacing: 10) {
                Image(systemName: item.icon).frame(width: 17)
                if !compact { Text(item.rawValue) }
            }
            .frame(maxWidth: .infinity, alignment: compact ? .center : .leading)
        }
        .buttonStyle(SidebarButtonStyle(selected: item == section))
        .help(item.rawValue)
        .accessibilityLabel(item.rawValue)
        .accessibilityAddTraits(item == section ? .isSelected : [])
    }

    private func toolbar(showDemo: Bool) -> some View {
        HStack(spacing: 10) {
            Text(section.title)
                .font(StashTypography.heading(20)).tracking(-0.45)
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            if isDemo && showDemo {
                Label("Демо", systemImage: "flask")
                    .font(StashTypography.text(12, weight: 700))
                    .foregroundStyle(Color.warn)
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(Color.warn.opacity(0.13), in: Capsule())
                    .help("Выдуманные данные")
            }
            period
            Button(action: record) {
                HStack(spacing: 7) {
                    Image(systemName: "plus")
                    Text("Записать")
                    Text("⌘K").font(.system(size: 11, weight: .semibold))
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(Color.canvas.opacity(0.18), in: .rect(cornerRadius: 5))
                        .accessibilityHidden(true)
                }
            }
            .buttonStyle(ChromeButtonStyle(prominent: true))
            .keyboardShortcut("k")
            Button(action: lock) {
                Label(vaultName, systemImage: isDemo ? "flask" : "lock")
                    .lineLimit(1)
            }
            .buttonStyle(ChromeButtonStyle())
            .help("Заблокировать сейф (⌘L)")
        }
        .padding(.leading, 8).padding(.trailing, 16)
        .frame(height: 62)
    }
}

/// Векторные версии утверждённых fold-w800.svg и word-unbounded.svg из brand/round5.
struct StashBrand: View {
    let markSize: CGFloat
    var showsWordmark = true
    var stacked = false

    private static let mark = load("StashMark")
    private static let wordmark = load("StashWordmark")

    var body: some View {
        let layout = stacked ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(spacing: markSize / 3))
        layout {
            Image(nsImage: Self.mark).renderingMode(.template).resizable()
                .frame(width: markSize, height: markSize)
                .foregroundStyle(Color.mark)
            if showsWordmark {
                Image(nsImage: Self.wordmark).renderingMode(.template).resizable().scaledToFit()
                    .frame(height: markSize * (stacked ? 0.47 : 0.63))
            }
        }
        .accessibilityLabel("stash")
    }

    private static func load(_ name: String) -> NSImage {
        // Ресурсы обязательны для обоих потребителей StashUI: приложения и снимков.
        NSImage(contentsOf: StashResources.bundle.url(forResource: name, withExtension: "pdf")!)!
    }
}

private struct SidebarButtonStyle: ButtonStyle {
    let selected: Bool
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(StashTypography.text(14, weight: selected ? 600 : 500))
            .foregroundStyle(selected ? Color.selectedInk : Color.inkSecondary)
            .padding(.horizontal, 10).padding(.vertical, 8)
            .background(selected ? Color.cobalt.opacity(configuration.isPressed ? 0.22 : 0.13)
                        : hovering || configuration.isPressed ? Color.well : .clear, in: .rect(cornerRadius: 10))
            .contentShape(.rect(cornerRadius: 10))
            .onHover { hovering = $0 }
    }
}

struct ChromeButtonStyle: ButtonStyle {
    var prominent = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(StashTypography.text(13, weight: 600))
            .foregroundStyle(prominent ? Color.canvas : Color.ink)
            .padding(.horizontal, prominent ? 14 : 12).padding(.vertical, 7)
            .background(prominent ? Color.ink.opacity(configuration.isPressed ? 0.8 : 1)
                        : configuration.isPressed ? Color.well : .clear, in: Capsule())
            .overlay(Capsule().strokeBorder(prominent ? .clear : Color.strongHair))
            .contentShape(Capsule())
    }
}
