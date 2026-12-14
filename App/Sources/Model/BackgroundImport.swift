import BackgroundTasks
import Foundation
import UIKit

/// Keeps an import running when the app leaves the screen.
///
/// iOS 26+: a continued processing task, which the system shows with a progress bar and a stop
/// button and lets run while the phone is locked (jeph/gr-photo observed downloads over the
/// camera's Wi-Fi continuing this way on a GR IV HDF). Older iOS gets the usual ~30 s of
/// background time; whatever is left resumes from the journal when the app is opened again.
@MainActor
final class BackgroundImport {
    private var taskID: UIBackgroundTaskIdentifier = .invalid
    private var continued: AnyObject?
    private static var registered = false
    /// Called when the system or the user's stop button ends the continued processing task.
    var onExpire: (() -> Void)?

    static var identifier: String { (Bundle.main.bundleIdentifier ?? "grimport") + ".import" }

    func begin(total: Int) {
        if taskID == .invalid {
            taskID = UIApplication.shared.beginBackgroundTask(withName: "GR import") { [weak self] in
                Task { @MainActor in self?.endShortTask() }
            }
        }
        if #available(iOS 26.0, *) {
            submitContinued(total: total)
        }
    }

    func update(done: Int, total: Int) {
        if #available(iOS 26.0, *), let task = continued as? BGContinuedProcessingTask {
            task.progress.totalUnitCount = Int64(max(total, 1))
            task.progress.completedUnitCount = Int64(done)
            task.updateTitle("Importing from your GR", subtitle: "\(done) of \(total) files")
        }
    }

    func end() {
        if #available(iOS 26.0, *), let task = continued as? BGContinuedProcessingTask {
            task.setTaskCompleted(success: true)
        }
        continued = nil
        endShortTask()
    }

    private func endShortTask() {
        if taskID != .invalid {
            UIApplication.shared.endBackgroundTask(taskID)
            taskID = .invalid
        }
    }

    @available(iOS 26.0, *)
    private func submitContinued(total: Int) {
        let id = Self.identifier
        if !Self.registered {
            Self.registered = true
            // Registering on first use is allowed for continued processing tasks.
            _ = BGTaskScheduler.shared.register(forTaskWithIdentifier: id, using: nil) { [weak self] task in
                guard let task = task as? BGContinuedProcessingTask else {
                    task.setTaskCompleted(success: false)
                    return
                }
                task.expirationHandler = {
                    // The system (or the user's stop button) ended it. Pause the import: the app
                    // gets no more background time, and Stop should stop. The queue is journaled;
                    // it resumes the next time the app is open and the camera is reachable.
                    task.setTaskCompleted(success: false)
                    Task { @MainActor in
                        self?.continued = nil
                        self?.onExpire?()
                    }
                }
                Task { @MainActor in self?.continued = task }
            }
        }
        let request = BGContinuedProcessingTaskRequest(identifier: id, title: "Importing from your GR",
                                                       subtitle: "\(total) files")
        request.strategy = .fail
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            // Not available right now (or in the Simulator): the short background task covers us.
        }
    }
}
