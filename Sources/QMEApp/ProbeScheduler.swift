import Foundation
import QMECore

/// Receives scheduler results on the main actor.
@MainActor
protocol ProbeSink: AnyObject, Sendable {
    func probeStarted(_ id: UUID)
    func probeFinished(_ id: UUID, _ result: Result<ProbeReport, any Error>)
    func thumbnailReady(_ id: UUID, _ image: ThumbnailImage)
    func filmstripReady(_ id: UUID, _ images: [ThumbnailImage])
}


/// The only owner of probe + thumbnail work. Files wait in one FIFO queue; at most
/// `maxInFlight` are processed at a time (probe, then that file's thumbnail, in the same slot).
/// Adding files only appends; nothing is spawned per file.
actor ProbeScheduler {
    /// Files probed concurrently. The single place this number lives.
    static let maxInFlight = 2

    struct Item: Sendable { let id: UUID; let url: URL; var duration: Double? = nil; var filmstrip = false }

    private var queue: [(item: Item, scale: CGFloat)] = []
    private var workers = 0
    private let sink: any ProbeSink

    init(sink: any ProbeSink) { self.sink = sink }

    func enqueue(_ items: [Item], thumbnailScale: CGFloat) {
        queue.append(contentsOf: items.map { ($0, thumbnailScale) })
        while workers < Self.maxInFlight, !queue.isEmpty {
            workers += 1
            Task { await self.work() }
        }
    }

    /// Drops a file that has not started yet (no wasted work). In-flight files finish; their result is ignored.
    func cancel(_ id: UUID) {
        queue.removeAll { $0.item.id == id }
    }

    private func work() async {
        while !queue.isEmpty {
            let (item, scale) = queue.removeFirst()
            await process(item, scale: scale)
        }
        workers -= 1
    }

    private func process(_ item: Item, scale: CGFloat) async {
        if item.filmstrip {
            // Same bounded queue and slots as probing: ~10 frames for the trim bar of ONE file.
            let frames = await Filmstrip.make(url: item.url, duration: item.duration ?? 0, scale: scale)
            await sink.filmstripReady(item.id, frames)
            return
        }
        await sink.probeStarted(item.id)
        var duration: Double?
        do {
            let report = try await Pipeline.probe(item.url)
            duration = report.duration
            await sink.probeFinished(item.id, .success(report))
        } catch {
            await sink.probeFinished(item.id, .failure(error))
        }
        if let image = await Thumbnails.make(url: item.url, duration: duration, scale: scale) {
            await sink.thumbnailReady(item.id, image)
        }
    }
}
