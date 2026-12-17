import Foundation
import SwiftUI
import UIKit

/// On-device processing jobs (Object Capture, material preview, splat preview…): one at a time,
/// cancellable, with progress for the UI. Jobs keep the screen awake and stop when the app is backgrounded
/// for long (iOS suspends us); every job writes into its asset folder and can simply be run again.
@MainActor
final class Jobs: ObservableObject {
    static let shared = Jobs()

    struct Job: Identifiable, Equatable {
        let id: String              // asset folder path + kind
        let title: String
        var progress: Double = 0
        var status = "Queued"
        var done = false
        var failed: String?
    }

    @Published private(set) var jobs: [String: Job] = [:]
    private var tasks: [String: Task<Void, Never>] = [:]

    func job(_ folder: URL, _ kind: String) -> Job? { jobs[key(folder, kind)] }
    private func key(_ folder: URL, _ kind: String) -> String { folder.path + "#" + kind }

    /// Starts a job unless the same one is running. `work` reports progress through the callback.
    func run(_ folder: URL, kind: String, title: String,
             _ work: @escaping @Sendable (_ report: @escaping @Sendable (Double, String) -> Void) async throws -> String) {
        let k = key(folder, kind)
        if let j = jobs[k], !j.done, j.failed == nil { return }
        jobs[k] = Job(id: k, title: title, status: "Starting…")
        UIApplication.shared.isIdleTimerDisabled = true
        Diagnostics.log("job start: \(title) (\(folder.lastPathComponent))")
        tasks[k] = Task.detached(priority: .userInitiated) {
            let report: @Sendable (Double, String) -> Void = { p, s in
                Task { @MainActor in
                    guard var j = Jobs.shared.jobs[k] else { return }
                    j.progress = max(j.progress, min(1, p)); j.status = s
                    Jobs.shared.jobs[k] = j
                }
            }
            do {
                let summary = try await work(report)
                await MainActor.run { Jobs.shared.finish(k, failed: nil, status: summary) }
            } catch is CancellationError {
                await MainActor.run { Jobs.shared.finish(k, failed: "Cancelled", status: "Cancelled") }
            } catch {
                await MainActor.run { Jobs.shared.finish(k, failed: error.localizedDescription, status: "Failed") }
            }
        }
    }

    func cancel(_ folder: URL, _ kind: String) { tasks[key(folder, kind)]?.cancel() }

    private func finish(_ k: String, failed: String?, status: String) {
        guard var j = jobs[k] else { return }
        j.done = failed == nil
        j.failed = failed
        j.status = status
        if failed == nil { j.progress = 1 }
        jobs[k] = j
        tasks[k] = nil
        Diagnostics.log("job end: \(j.title): \(failed ?? status)")
        if tasks.isEmpty { UIApplication.shared.isIdleTimerDisabled = false }
        CaptureStore.shared.refresh()
    }
}

struct JobError: LocalizedError {
    let errorDescription: String?
    init(_ s: String) { errorDescription = s }
}

/// Progress row for a job, with cancel.
struct JobRow: View {
    let folder: URL
    let kind: String
    @ObservedObject private var jobs = Jobs.shared
    var body: some View {
        if let j = jobs.job(folder, kind) {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(j.title).font(.callout.bold())
                    Spacer()
                    if !j.done && j.failed == nil {
                        Button("Cancel", role: .destructive) { jobs.cancel(folder, kind) }.font(.caption)
                    } else if j.done {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    } else {
                        Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
                    }
                }
                if !j.done && j.failed == nil { ProgressView(value: j.progress) }
                Text(j.failed ?? j.status).font(.caption).foregroundStyle(j.failed == nil ? Color.secondary : Color.red)
            }
        }
    }
}
