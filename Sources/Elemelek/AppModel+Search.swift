import Foundation
import ElemelekCore
import MatrixRustSDK

struct SearchHit: Identifiable, Hashable {
    let id: String
    var roomID: String
    var roomName: String
    var sender: String
    var text: String
    var date: Date
}

final class SearchListener: SearchServiceResultsListener, @unchecked Sendable {
    let cb: @Sendable ([SearchServiceResultsUpdate]) -> Void
    init(_ f: @escaping @Sendable ([SearchServiceResultsUpdate]) -> Void) { cb = f }
    func onUpdate(updates: [SearchServiceResultsUpdate]) { cb(updates) }
}

extension AppModel {
    func search(_ query: String) async {
        guard let client else { return }
        if searchService == nil {
            searchGeneration += 1
            let gen = searchGeneration
            searchDiffSink?.finish()
            let (stream, sink) = AsyncStream.makeStream(of: (gen: Int, updates: [SearchServiceResultsUpdate]).self)
            searchDiffSink = sink
            let svc = client.searchService()
            searchService = svc
            Task { [weak self] in
                for await batch in stream {
                    guard let self, batch.gen == self.searchGeneration else { continue }
                    self.apply(batch.updates)
                }
            }
            searchHandle = await svc.subscribeToResults(listener: SearchListener { ups in
                sink.yield((gen, ups))
            })
        }
        let q = query.trimmingCharacters(in: .whitespaces)
        if q.isEmpty {
            searchActive = false
            rawHits = []; searchHits = []
            try? await searchService?.setQuery(query: "")
            return
        }
        searchActive = true
        do { try await searchService?.setQuery(query: q) } catch { self.error = "\(error)" }
    }

    /// The next page of results for the current query.
    func loadMoreSearch() async {
        await Log.sync.attempt("search paginate") { try await searchService?.paginate() }
    }

    func apply(_ ups: [SearchServiceResultsUpdate]) {
        let out = rawHits.apply(ups.map { u -> ListDiff<SearchServiceResult> in
            switch u {
            case .append(let v): .append(v)
            case .clear: .clear
            case .pushFront(let v): .pushFront(v)
            case .pushBack(let v): .pushBack(v)
            case .popFront: .popFront
            case .popBack: .popBack
            case .insert(let i, let v): .insert(Int(i), v)
            case .set(let i, let v): .set(Int(i), v)
            case .remove(let i): .remove(Int(i))
            case .truncate(let n): .truncate(Int(n))
            case .reset(let v): .reset(v)
            }
        })
        if out.outOfRange > 0 {
            Log.sync.fault("search diff out of range (\(out.outOfRange, privacy: .public))")
        }
        guard searchActive else { rawHits = []; searchHits = []; return }
        searchHits = rawHits.map { r in
            switch r {
            case .message(let roomId, let m):
                let text = TimelineModel.summary(of: m.content)
                let name = TimelineModel.senderName(m.sender, m.senderProfile)
                let rn = rooms.first { $0.id == roomId }?.name ?? roomId
                return SearchHit(id: m.eventId, roomID: roomId, roomName: rn, sender: name, text: text,
                                 date: Date(timeIntervalSince1970: Double(m.timestamp) / 1000))
            }
        }
    }
}
