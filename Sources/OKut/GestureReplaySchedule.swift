#if ZOOM_QA
import Foundation

struct GestureReplaySchedule {
    let fast = CommandLine.arguments.contains("--fast")
    let times: [Double]
    let duration = 4.0
    init() {
        let gaps = CommandLine.arguments.contains("--sparse")
            ? [0.045, 0.067, 0.110, 0.038, 0.083, 0.055, 0.155, 0.045] : [1.0 / 240]
        var times: [Double] = []
        var time = 0.0
        while time < duration - 1e-9 {
            time = min(duration, time + gaps[times.count % gaps.count])
            times.append(time)
        }
        self.times = times
    }
}
#endif
