import Foundation
import Observation

/// The one operation that may run at a time, with weighted steps so the bar
/// moves in proportion to real time. Kept apart from `AppModel` so that
/// progress ticks only redraw the progress panel, not the whole window.
@MainActor
@Observable
final class OperationProgress {
    enum StepState: Equatable {
        case pending
        case running
        case done
        case skipped
        case failed
    }

    struct Step: Identifiable, Equatable {
        let id: String
        var title: String
        var weight: Double
        var state: StepState = .pending
        var fraction: Double = 0
        var detail: String?
    }

    private(set) var isRunning = false
    /// Quiet operations (an automatic status read) show a slim bar only.
    private(set) var quiet = false
    private(set) var title = ""
    private(set) var steps: [Step] = []
    private(set) var detail = ""
    private(set) var started: Date?
    var cancellable = false
    private(set) var cancelRequested = false
    /// Set from the bootloader reset until the band is back. Quitting and
    /// cancelling are refused while this is on.
    var critical = false
    @ObservationIgnored private(set) var token = CancelToken()

    var fraction: Double {
        let counted = steps.filter { $0.state != .skipped }
        let total = counted.reduce(0) { $0 + $1.weight }
        guard total > 0 else { return 0 }
        let done = counted.reduce(0.0) { sum, step in
            switch step.state {
            case .done: return sum + step.weight
            case .running, .failed: return sum + step.weight * step.fraction
            default: return sum
            }
        }
        return min(1, max(0, done / total))
    }

    var currentStep: Step? {
        steps.first { $0.state == .running }
    }

    func begin(title: String, steps: [(id: String, title: String, weight: Double)], cancellable: Bool = false, quiet: Bool = false) {
        token = CancelToken()
        self.title = title
        self.steps = steps.map { Step(id: $0.id, title: $0.title, weight: $0.weight) }
        self.cancellable = cancellable
        self.quiet = quiet
        cancelRequested = false
        critical = false
        detail = ""
        started = Date()
        isRunning = true
    }

    func start(_ id: String, detail text: String? = nil) {
        guard let index = index(id) else { return }
        steps[index].state = .running
        steps[index].fraction = 0
        if let text {
            steps[index].detail = text
            detail = text
        } else {
            detail = steps[index].title
        }
    }

    func update(_ id: String, fraction value: Double? = nil, detail text: String? = nil) {
        guard let index = index(id) else { return }
        if steps[index].state == .pending { steps[index].state = .running }
        if let value { steps[index].fraction = max(steps[index].fraction, min(1, value)) }
        if let text {
            steps[index].detail = text
            detail = text
        }
    }

    func finish(_ id: String, detail text: String? = nil) {
        guard let index = index(id) else { return }
        steps[index].state = .done
        steps[index].fraction = 1
        if let text { steps[index].detail = text }
    }

    func skip(_ id: String, detail text: String? = nil) {
        guard let index = index(id) else { return }
        steps[index].state = .skipped
        if let text { steps[index].detail = text }
    }

    func fail(_ id: String?, detail text: String) {
        detail = text
        let target = id.flatMap(index) ?? steps.firstIndex { $0.state == .running }
        if let target {
            steps[target].state = .failed
            steps[target].detail = text
        }
    }

    func requestCancel() {
        guard isRunning, cancellable, !critical else { return }
        cancelRequested = true
        detail = "Cancelling…"
        token.cancel()
    }

    func end() {
        isRunning = false
        quiet = false
        cancellable = false
        critical = false
    }

    private func index(_ id: String) -> Int? {
        steps.firstIndex { $0.id == id }
    }
}
