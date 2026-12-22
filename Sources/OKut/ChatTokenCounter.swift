import SwiftUI
import OKutCore

@MainActor @Observable
final class ChatUsageMeter {
    private(set) var confirmed = ChatTokenUsage()
    private(set) var hasReport = false
    var unmeteredHistory = false
    private var estimates: [UUID: Int] = [:]
    var estimated: Bool { !estimates.isEmpty }
    var total: Int { confirmed.total + estimates.values.reduce(0, +) }

    func estimate(_ count: Int, for job: UUID) {
        guard (estimates[job] ?? 0) != count else { return }
        estimates[job] = count > 0 ? count : nil
    }

    func record(_ usage: ChatTokenUsage) {
        confirmed.add(usage)
        if !hasReport { hasReport = true }
    }
}

struct ChatTokenCounter: View {
    let total: Int?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        CountLabel(total: total)
            .animation(reduceMotion ? nil : .linear(duration: 0.09), value: total)
    }

    private struct CountLabel: View, Animatable {
        let total: Int?
        var animatableData: Double

        init(total: Int?) {
            self.total = total
            animatableData = Double(total ?? 0)
        }

        var body: some View {
            if let total {
                let count = animatableData >= Double(total) ? total : Int(max(0, animatableData))
                Text(verbatim: count.formatted())
            } else {
                Text(verbatim: "—")
            }
        }
    }
}
