import OKutCore
import SwiftUI

struct AIVideoStatusLabel: View {
    let status: AIVideoSegment.Status
    var showsTitle = true

    var body: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(status.dot)
                .overlay {
                    if status == .incomplete {
                        Circle().strokeBorder(Style.handle, lineWidth: 1)
                    }
                }
                .frame(width: 7, height: 7)
                .accessibilityHidden(true)
            if showsTitle {
                Text(status.title)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(status.ink)
            }
        }
        .fixedSize()
    }
}

extension AIVideoSegment.Status {
    var title: String {
        switch self {
        case .incomplete: "未填写"
        case .ready: "待制作"
        case .generating: "制作中"
        case .completed: "已完成"
        case .failed: "制作失败"
        }
    }

    fileprivate var dot: Color {
        switch self {
        case .incomplete: .white
        case .ready: Style.handle
        case .generating: Color(red: 0.87, green: 0.44, blue: 0.14)
        case .completed: Style.audioWave
        case .failed: Style.warning
        }
    }

    fileprivate var ink: Color {
        switch self {
        case .incomplete, .ready: Style.secondary
        case .generating: Color(red: 0.58, green: 0.28, blue: 0.07)
        case .completed: Style.audioInk
        case .failed: Style.warning
        }
    }
}
