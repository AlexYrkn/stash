import AppKit
import SwiftUI

/// Токены палитры «Кобальт» (светлая / тёмная тема).
extension Color {
    static func themed(light: UInt32, dark: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(red: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
                           blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        })
    }

    /// Акцент (`--accent`).
    static let cobalt = themed(light: 0x2F4FE0, dark: 0x7088FF)
    /// Рубли и доллары на графиках доли валют (`--rub`, `--usd`).
    static let rub = themed(light: 0x2F4FE0, dark: 0x7088FF)
    static let usd = themed(light: 0x0B7D62, dark: 0x3CC29E)
    /// Хорошо / плохо / внимание (`--pos`, `--neg`, `--warn`).
    static let pos = themed(light: 0x1A7F4B, dark: 0x4CC47C)
    static let neg = themed(light: 0xCF3A3A, dark: 0xFF6B6B)
    static let warn = themed(light: 0x9A6400, dark: 0xF0B14A)
    /// Поверхность карточки (`--surface`) и тонкая линия (`--hair`).
    static let surface = themed(light: 0xFFFFFF, dark: 0x222226)
    static let canvas = themed(light: 0xF6F6F4, dark: 0x161618)
    static let sidebar = themed(light: 0xECECE9, dark: 0x1C1C1F)
    static let ink = themed(light: 0x18181B, dark: 0xF2F2F3)
    static let inkSecondary = themed(light: 0x4A4A50, dark: 0xB8B8BF)
    static let selectedInk = themed(light: 0x2F4FE0, dark: 0xA3B2FF)
    static let mark = themed(light: 0x2440C4, dark: 0x7088FF)
    static let hair = ink.opacity(0.08)
    static let strongHair = ink.opacity(0.15)
    static let well = ink.opacity(0.05)

    /// Категориальная палитра графиков, проверена валидатором в обеих темах (`--c1…--c6`).
    static let chart: [Color] = [
        themed(light: 0x2F55D4, dark: 0x5C7CF0), themed(light: 0xE07A1F, dark: 0xD9702A),
        themed(light: 0x1A9A72, dark: 0x24A87C), themed(light: 0x9B4FB5, dark: 0xAC6CC4),
        themed(light: 0xC99A06, dark: 0xB88A10), themed(light: 0x3BA3D6, dark: 0x3A9BD0),
    ]
}

/// Карточка блока: ровная поверхность, тонкая рамка, без градиентов (бренд: «ровные поверхности»).
struct Card<Content: View>: View {
    var title: String?
    var subtitle: String?
    @ViewBuilder var content: Content
    @Environment(\.fillsCardRow) private var fillsRow

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let title {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(StashTypography.heading(15))
                    if let subtitle { Text(subtitle).font(.caption).foregroundStyle(.secondary) }
                }
            }
            content
        }
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: fillsRow ? .infinity : nil, alignment: .topLeading)
        .background(Color.surface, in: .rect(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(Color.hair))
    }
}

/// Строка карточек одной высоты: карточки тянутся до самой высокой в строке.
struct CardRow<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        HStack(alignment: .top, spacing: 12) { content }
            .environment(\.fillsCardRow, true)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Две карточки в ряд: 1,75:1, на узком экране — друг под другом.
struct CardPair<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        PairLayout { content }
            .environment(\.fillsCardRow, true)
    }

    private struct PairLayout: Layout {
        private let gap: CGFloat = 12

        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            let width = proposal.width ?? 920
            let widths = columns(width)
            let heights = zip(subviews, widths).map { $0.sizeThatFits(.init(width: $1, height: nil)).height }
            let height = width >= 820 ? heights.max() ?? 0 : heights.reduce(0, +) + gap
            return CGSize(width: width, height: height)
        }

        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            var origin = bounds.origin
            for (view, width) in zip(subviews, columns(bounds.width)) {
                let beside = bounds.width >= 820
                let height = beside ? bounds.height : view.sizeThatFits(.init(width: width, height: nil)).height
                view.place(at: origin, anchor: .topLeading, proposal: .init(width: width, height: height))
                if beside { origin.x += width + gap } else { origin.y += height + gap }
            }
        }

        private func columns(_ width: CGFloat) -> [CGFloat] {
            guard width >= 820 else { return [width, width] }
            let right = (width - gap) / 2.75
            return [width - gap - right, right]
        }
    }
}

private extension EnvironmentValues {
    @Entry var fillsCardRow = false
}

extension View {
    func screenInsets() -> some View {
        self.padding(.leading, 16).padding(.trailing, 24)
            .padding(.top, 6).padding(.bottom, 32)
    }
}

/// Заголовок раздела экрана: «Состояние», «Динамика»…
struct SectionTitle: View {
    let text: String
    var detail: String?
    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(text).font(StashTypography.heading(21)).tracking(-0.45)
            if let detail { Text(detail).font(.callout).foregroundStyle(.secondary) }
            Spacer()
        }
    }
}

/// Плитка числа: подпись, крупная сумма, строка пояснения (изменение, «за период»).
struct Kpi: View {
    let label: String
    let value: String
    var note: String?
    var noteColor: Color = .secondary
    var valueColor: Color = .ink

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(StashTypography.text(12.5, weight: 500)).foregroundStyle(.secondary)
            Text(value).font(StashTypography.heading(26)).tracking(-0.6).foregroundStyle(valueColor)
                .lineLimit(1).minimumScaleFactor(0.6)
            if let note { Text(note).font(StashTypography.text(12.5)).foregroundStyle(noteColor) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Общая область заглушки внутри прокручиваемого экрана.
struct ScreenEmpty<Actions: View>: View {
    let title: String
    let symbol: String
    let message: String
    @ViewBuilder var actions: Actions

    var body: some View {
        ContentUnavailableView {
            Label(title, systemImage: symbol)
        } description: {
            Text(message)
        } actions: {
            actions
        }
        .frame(maxWidth: .infinity, minHeight: 360)
    }
}

/// Пустое состояние экрана: в сейфе ещё нет данных.
struct EmptyVault: View {
    @Environment(\.openEntry) private var openEntry

    var body: some View {
        ScreenEmpty(title: "Данных пока нет", symbol: "tray",
                    message: "Добавьте счёт с текущим балансом или попросите агента импортировать выписку: stash import …") {
            Button("Добавить счёт") { openEntry(EntryRequest(kind: .balance)) }.buttonStyle(.action)
        }
    }
}

/// Маленькая кнопка действия в карточке («Обновить», «Записать баланс»): своя отрисовка —
/// системные кнопки не рисуются в `ImageRenderer`, а на снимках действия должны быть видны.
struct ActionButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.callout.weight(.medium))
            .foregroundStyle(Color.cobalt)
            .padding(.horizontal, 10).padding(.vertical, 4)
            .background(Color.cobalt.opacity(configuration.isPressed ? 0.22 : 0.1), in: Capsule())
            .contentShape(Capsule())
    }
}

extension ButtonStyle where Self == ActionButtonStyle {
    static var action: ActionButtonStyle { ActionButtonStyle() }
}

/// Действие в строке таблицы текстом-ссылкой («Обновить», «Позиции» у счёта; `button.upd` макета).
struct RowLinkButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(StashTypography.text(12, weight: 600))
            .foregroundStyle(Color.cobalt.opacity(configuration.isPressed ? 0.6 : 1))
            .contentShape(Rectangle())
    }
}

extension ButtonStyle where Self == RowLinkButtonStyle {
    static var rowLink: RowLinkButtonStyle { RowLinkButtonStyle() }
}

/// Статус-чип (`.chip` макета): текст цвета статуса на его бледном фоне.
struct Chip: View {
    let text: String
    var color: Color = .inkSecondary

    var body: some View {
        Text(text).font(StashTypography.text(12, weight: 600)).foregroundStyle(color).lineLimit(1)
            .padding(.horizontal, 9).padding(.vertical, 3)
            .background(color.opacity(0.12), in: Capsule())
    }
}

/// Переключатель «пилюлями» (вкладки в карточках: «Общее · Выплаты · Прибыль»). Своя отрисовка — видна на снимках.
struct PillPicker<Value: Hashable>: View {
    let items: [Value]
    @Binding var selection: Value
    let title: (Value) -> String

    var body: some View {
        HStack(spacing: 2) {
            ForEach(items, id: \.self) { item in
                let selected = item == selection
                Button { selection = item } label: {
                    Text(title(item))
                        .font(StashTypography.text(13, weight: 600))
                        .foregroundStyle(selected ? Color.ink : Color.inkSecondary)
                        .lineLimit(1)
                        .padding(.horizontal, 11).padding(.vertical, 5)
                        .background(selected ? Color.surface : .clear, in: Capsule())
                        .shadow(color: selected ? .black.opacity(0.08) : .clear, radius: 1, y: 1)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(3)
        .background(Color.well, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.hair))
        .fixedSize()
    }
}

/// Кнопка-контур («Обновить цены») — своя отрисовка, видна на снимках.
struct OutlineButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.callout.weight(.semibold))
            .foregroundStyle(Color.ink)
            .padding(.horizontal, 14).padding(.vertical, 7)
            .background(configuration.isPressed ? Color.well : Color.surface, in: Capsule())
            .overlay(Capsule().strokeBorder(Color.strongHair))
            .contentShape(Capsule())
    }
}

extension ButtonStyle where Self == OutlineButtonStyle {
    static var outline: OutlineButtonStyle { OutlineButtonStyle() }
}
