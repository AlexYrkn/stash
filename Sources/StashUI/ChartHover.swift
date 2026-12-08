import Charts
import SwiftUI

extension View {
    /// Значение оси X под курсором; `nil`, когда мышь ушла с графика. К точке данных прилипает сам график.
    func chartHoverX<X: Plottable>(_ selection: Binding<X?>) -> some View {
        chartOverlay { proxy in
            GeometryReader { g in
                Rectangle().fill(.clear).contentShape(Rectangle())
                    .onContinuousHover { phase in
                        guard case .active(let point) = phase, let frame = proxy.plotFrame else {
                            selection.wrappedValue = nil
                            return
                        }
                        selection.wrappedValue = proxy.value(atX: point.x - g[frame].origin.x, as: X.self)
                    }
            }
        }
    }
}

/// Плашка подсказки графика (`.tip` макета): значения жирным, подписи серым.
struct ChartTip<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 1) { content }
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize()
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color.surface, in: .rect(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.strongHair))
            .shadow(color: .black.opacity(0.18), radius: 10, y: 6)
    }
}

/// Значение в подсказке: крупно и жирно.
struct TipValue: View {
    let text: String
    var color: Color = .ink

    var body: some View {
        Text(text).font(StashTypography.heading(14)).monospacedDigit().foregroundStyle(color)
    }
}

/// Вертикальная линия под курсором (`--hair2`).
func hoverRule<X: Plottable>(_ label: String, _ x: X) -> some ChartContent {
    RuleMark(x: .value(label, x)).foregroundStyle(Color.strongHair).lineStyle(StrokeStyle(lineWidth: 1))
}

/// Подсвеченная точка ряда: цветной кружок с обводкой цветом карточки.
func hoverPoint<X: Plottable, Y: Plottable>(_ x: PlottableValue<X>, _ y: PlottableValue<Y>, _ color: Color) -> some ChartContent {
    PointMark(x: x, y: y).symbol {
        Circle().fill(color).frame(width: 10, height: 10).overlay(Circle().stroke(Color.surface, lineWidth: 2))
    }
}

/// Подсказка над точкой; у краёв графика сдвигается внутрь.
var tipOverflow: AnnotationOverflowResolution { .init(x: .fit(to: .chart), y: .fit(to: .chart)) }
