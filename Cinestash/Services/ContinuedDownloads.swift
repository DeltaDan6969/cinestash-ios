import Foundation
import BackgroundTasks

/// Keeps downloads running while other apps are in use (iOS 26 and later). iOS shows its own progress
/// card with a stop button for as long as they run. Older versions only allow a short time after leaving.
///
/// One task covers every download in progress. It has to be asked for while the app is open.
@available(iOS 26.0, *)
@MainActor
final class ContinuedDownloads {
    static let shared = ContinuedDownloads()

    /// Listed (ending in *) under BGTaskSchedulerPermittedIdentifiers in Info.plist.
    private static var prefix: String { (Bundle.main.bundleIdentifier ?? "cinestash") + ".download." }

    private var task: BGContinuedProcessingTask?
    /// The request iOS hasn't started yet.
    private var pending: (id: String, at: Date)?
    /// Bytes so far and in total of every download this task has covered, including finished ones,
    /// so the overall progress doesn't jump back when one finishes.
    private var amounts: [String: (written: Int64, expected: Int64)] = [:]

    /// Running, or about to: iOS shows its own card, so the app's one isn't needed.
    var isActive: Bool { task != nil || pending.map { Date().timeIntervalSince($0.at) < 10 } ?? false }

    /// Asks iOS to keep the app going. Does nothing if it already is.
    /// `stillNeeded` is checked when iOS starts the task: a small download may be over by then.
    func begin(title: String, stillNeeded: @escaping @MainActor () -> Bool) {
        guard !isActive else { return }
        // Each request needs its own name: a name can only be registered once.
        let id = Self.prefix + UUID().uuidString
        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: id, using: .main) { task in
            MainActor.assumeIsolated {
                guard let task = task as? BGContinuedProcessingTask else { return task.setTaskCompleted(success: false) }
                ContinuedDownloads.shared.started(task, stillNeeded: stillNeeded())
            }
        }
        guard registered else { return }
        let request = BGContinuedProcessingTaskRequest(identifier: id, title: title, subtitle: "Starting…")
        request.strategy = .fail   // now or not at all: there's no use for it later
        do {
            try BGTaskScheduler.shared.submit(request)
            pending = (id, Date())
        } catch {
            pending = nil   // e.g. not in the foreground: the short background time still applies
        }
    }

    private func started(_ task: BGContinuedProcessingTask, stillNeeded: Bool) {
        pending = nil
        guard stillNeeded, self.task == nil else { return task.setTaskCompleted(success: true) }
        self.task = task
        // Stopped by the user or by iOS. Downloads carry on from here the next time the app is opened.
        task.expirationHandler = { [weak self, weak task] in
            Task { @MainActor in
                guard let self, let task, self.task === task else { return }
                self.finish(stopped: true)
            }
        }
        updateProgress()
    }

    /// Call often: iOS stops tasks that don't seem to be getting anywhere.
    func report(_ key: String, written: Int64, expected: Int64) {
        amounts[key] = (written, expected)
        updateProgress()
    }

    /// A download that was paused, cancelled or failed no longer counts.
    func forget(_ key: String) {
        amounts[key] = nil
        updateProgress()
    }

    private func updateProgress() {
        guard let task else { return }
        let expected = amounts.values.reduce(0) { $0 + $1.expected }
        guard expected > 0 else { return }
        task.progress.totalUnitCount = expected
        task.progress.completedUnitCount = min(expected, amounts.values.reduce(0) { $0 + $1.written })
    }

    func describe(title: String, detail: String) {
        task?.updateTitle(title, subtitle: detail)
    }

    /// Nothing left to download, or stopped. Counts as a success only if what was left really finished.
    func finish(stopped: Bool = false) {
        let success = !stopped && !amounts.isEmpty && amounts.values.allSatisfy { $0.written >= $0.expected }
        if let pending { BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: pending.id) }
        pending = nil
        amounts = [:]
        guard let task else { return }
        self.task = nil
        task.setTaskCompleted(success: success)
    }
}
