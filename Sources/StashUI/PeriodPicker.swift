import StashCore
import SwiftUI

/// Период и валюта в тулбаре (Е1): пресеты + «Свой период…» с двумя датами, ₽/$.
struct PeriodPicker: View {
    @Environment(Workspace.self) private var workspace
    @State private var showCustom = false

    var body: some View {
        let r = workspace.range
        PeriodControls(preset: workspace.period.preset, currency: workspace.currency) { preset in
            if preset == .custom {
                showCustom = true
            } else {
                workspace.period = PeriodSelection(preset: preset)
            }
        } setCurrency: { workspace.currency = $0 }
            .help(Fmt.period(r.from, r.to))
            .popover(isPresented: $showCustom) { CustomPeriod(from: r.from.date, to: r.to.date) }
    }
}

struct PeriodControls: View {
    let preset: PeriodSelection.Preset
    let currency: String
    let select: (PeriodSelection.Preset) -> Void
    let setCurrency: (String) -> Void
    @State private var showsPresets = false

    var body: some View {
        HStack(spacing: 10) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 2) {
                    ForEach(PeriodSelection.Preset.allCases) { item in
                        Button(item == .all ? "Всё" : item.title) { select(item) }
                            .buttonStyle(SegmentStyle(selected: item == preset))
                            .accessibilityLabel(item.title)
                            .accessibilityAddTraits(item == preset ? .isSelected : [])
                    }
                }
                .fixedSize()
                .modifier(Track())
                Button { showsPresets = true } label: {
                    HStack(spacing: 6) {
                        Text(preset.title)
                        Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                    }
                }
                .buttonStyle(SegmentStyle(selected: true))
                .fixedSize()
                .modifier(Track())
                .popover(isPresented: $showsPresets, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(PeriodSelection.Preset.allCases) { item in
                            Button {
                                showsPresets = false
                                select(item)
                            } label: {
                                HStack {
                                    Text(item.title)
                                    Spacer()
                                    if item == preset { Image(systemName: "checkmark") }
                                }
                            }
                            .buttonStyle(SegmentStyle(selected: item == preset))
                            .accessibilityAddTraits(item == preset ? .isSelected : [])
                        }
                    }
                    .frame(width: 174)
                    .padding(8)
                    .background(Color.canvas)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Период")

            HStack(spacing: 2) {
                currencyButton("₽", code: "RUB", name: "Рубли", color: .rub)
                currencyButton("$", code: "USD", name: "Доллары", color: .usd)
            }
            .fixedSize()
            .modifier(Track())
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Валюта отчёта")
        }
    }

    private func currencyButton(_ title: String, code: String, name: String, color: Color) -> some View {
        Button(title) { setCurrency(code) }
            .buttonStyle(SegmentStyle(selected: currency == code, accent: color))
            .accessibilityLabel(name)
            .accessibilityAddTraits(currency == code ? .isSelected : [])
    }

    private struct Track: ViewModifier {
        func body(content: Content) -> some View {
            content.padding(3)
                .background(Color.well, in: Capsule())
                .overlay(Capsule().strokeBorder(Color.hair))
        }
    }

    private struct SegmentStyle: ButtonStyle {
        let selected: Bool
        var accent: Color?

        func makeBody(configuration: Configuration) -> some View {
            configuration.label
                .font(StashTypography.text(13, weight: 600))
                .foregroundStyle(selected ? (accent == nil ? Color.ink : Color.canvas) : Color.inkSecondary)
                .padding(.horizontal, 9).padding(.vertical, 5)
                .background(selected ? accent ?? .surface : configuration.isPressed ? Color.well : .clear, in: Capsule())
                .contentShape(Capsule())
        }
    }
}

private struct CustomPeriod: View {
    @Environment(Workspace.self) private var workspace
    @Environment(\.dismiss) private var dismiss
    @State var from: Date
    @State var to: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Свой период").font(.headline)
            DatePicker("С", selection: $from, displayedComponents: .date)
            DatePicker("По", selection: $to, in: from..., displayedComponents: .date)
            HStack {
                Spacer()
                Button("Отмена") { dismiss() }
                Button("Показать") {
                    workspace.period = PeriodSelection(preset: .custom, from: Day(from), to: Day(to))
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 280)
    }
}
