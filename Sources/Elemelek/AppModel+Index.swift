import ElemelekCore
import Foundation
import MatrixRustSDK

extension AppModel {
    // MARK: Local index

    /// The SDK indexes every message it processes, decrypted ones included, into the local search store. So that
    /// old messages are searchable too, page back through each room once in the background.
    func startIndexing() {
        indexTask?.cancel()
        indexTask = Task { [weak self] in
            // Give initial sync and the user's open room a moment before background pagination starts.
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self else { return }
            var attempted: Set<String> = []
            while !Task.isCancelled {
                let done = IndexedRooms().ids
                let currentRooms = self.roomObjects
                let todo = currentRooms.filter { !done.contains($0.id()) && !attempted.contains($0.id()) }
                self.indexTotal = currentRooms.count
                self.indexDone = currentRooms.count - todo.count
                guard !todo.isEmpty else { return }
                for room in todo {
                    if Task.isCancelled { return }
                    attempted.insert(room.id())
                    var finished = false
                    if let t = try? await room.timelineWithConfiguration(configuration: TimelineConfiguration(
                        focus: .live(hideThreadedEvents: false), filter: .all, internalIdPrefix: "index-",
                        dateDividerMode: .daily, trackReadReceipts: .disabled, reportUtds: false)) {
                        var pages = 0
                        var failures = 0
                        while pages < 100, !Task.isCancelled {
                            do {
                                let hit = try await t.paginateBackwards(numEvents: 50)
                                failures = 0
                                pages += 1
                                if hit || pages >= 100 { finished = true; break }
                                try? await Task.sleep(for: .milliseconds(120))
                            } catch {
                                failures += 1
                                Log.sync.error("index paginate failed (\(failures, privacy: .public)/3): \(error.localizedDescription, privacy: .public)")
                                if failures >= 3 { break }
                                try? await Task.sleep(for: .seconds(1 << (failures - 1)))
                            }
                        }
                    }
                    self.indexDone += 1
                    if finished {
                        IndexedRooms().insert(room.id())
                    }
                }
            }
        }
    }
}
