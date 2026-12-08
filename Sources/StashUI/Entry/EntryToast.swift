import Observation
import SwiftUI

/// Тост «Записано · Отменить». Живёт отдельно от листа: лист закрывается сразу после записи,
/// а тост ещё ~8 секунд висит поверх окна (`entryToastHost()` в `MainView`).
@MainActor @Observable
final class EntryToasts {
    static let shared = EntryToasts()

    struct Toast: Identifiable {
        let id = UUID()
        let message: String
        let undo: (@MainActor () async throws -> Void)?
    }

    private(set) var current: Toast?
    @ObservationIgnored private var timer: Task<Void, Never>?

    func show(_ message: String, undo: (@MainActor () async throws -> Void)? = nil, seconds: Double = 8) {
        let toast = Toast(message: message, undo: undo)
        current = toast
        timer?.cancel()
        timer = Task {
            try? await Task.sleep(for: .seconds(seconds))
            if !Task.isCancelled, current?.id == toast.id { current = nil }
        }
    }

    func undo() async {
        guard let undo = current?.undo else { return }
        current = nil  // второй клик по «Отменить» не повторит отмену
        do {
            try await undo()
            show("Отменено", seconds: 3)
        } catch {
            show("Не отменилось: \(error.localizedDescription)", seconds: 6)
        }
    }
}

struct EntryToastHost: ViewModifier {
    private let toasts = EntryToasts.shared

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .bottom) {
                if let toast = toasts.current {
                    EntryToastView(message: toast.message, canUndo: toast.undo != nil) { Task { await toasts.undo() } }
                        .id(toast.id)
                        .padding(.bottom, 20)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.snappy, value: toasts.current?.id)
    }
}

extension View {
    /// Показывать тосты ⌘K поверх этого вида. Вешается один раз, на содержимое окна.
    func entryToastHost() -> some View { modifier(EntryToastHost()) }
}

struct EntryToastView: View {
    let message: String
    let canUndo: Bool
    let onUndo: () -> Void

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.pos)
            Text(message).lineLimit(2)
            if canUndo {
                Button("Отменить", action: onUndo).buttonStyle(.plain).foregroundStyle(Color.cobalt).fontWeight(.semibold)
            }
        }
        .font(.callout)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.hair))
        .shadow(color: .black.opacity(0.12), radius: 10, y: 3)
    }
}
