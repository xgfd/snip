import Foundation
import SnipCore

/// Caches and refreshes session artifact & recent-message contexts from each
/// registered backend provider.
@MainActor
public enum SessionContextLoader {

    private struct CacheEntry {
        var contexts: [String: SessionContext]
        var scannedIds: Set<String>
        var fetchedAt: Date
    }

    private struct InFlightFetch {
        let requestedIds: Set<String>
        let task: Task<[String: SessionContext], Never>
    }

    private static var cache: [String: CacheEntry] = [:]
    private static var inFlight: [String: InFlightFetch] = [:]
    private static let freshTTL: TimeInterval = 10.0

    static func cached(for backend: CascadeBackend) -> [String: SessionContext] {
        let key = BackendRegistry.provider(for: backend).contextCacheKey()
        return cache[key]?.contexts ?? [:]
    }

    public static func invalidate(cacheKey key: String) {
        cache.removeValue(forKey: key)
        inFlight[key]?.task.cancel()
        inFlight.removeValue(forKey: key)
    }

    /// Loads created/bookmarked artifacts (`.url.json`, `.metadata.json`, `.md`) and
    /// concise recent user prompt + assistant reply snippets for `sessionIds`.
    static func fetch(
        backend: CascadeBackend,
        sessionIds: [String],
        forceRefresh: Bool = false
    ) async -> [String: SessionContext] {
        let safeIds = sessionIds.filter { id in
            !id.isEmpty && id.count <= 80 && id.allSatisfy { ch in
                ch.isASCII && (ch.isLetter || ch.isNumber || ch == "-" || ch == "_")
            }
        }
        guard !safeIds.isEmpty else { return [:] }
        let requestedSet = Set(safeIds)

        let provider = BackendRegistry.provider(for: backend)
        let key = provider.contextCacheKey()
        let now = Date()
        if !forceRefresh,
           let entry = cache[key],
           now.timeIntervalSince(entry.fetchedAt) < freshTTL,
           requestedSet.isSubset(of: entry.scannedIds) {
            return entry.contexts
        }

        // Only coalesce with an existing in-flight task when not force-refreshing
        // and the in-flight task already covers every requested session ID.
        if !forceRefresh,
           let existing = inFlight[key],
           requestedSet.isSubset(of: existing.requestedIds) {
            return await existing.task.value
        }

        // Cancel any superseded in-flight fetch for this key so stale results
        // can never overwrite fresher cache data.
        inFlight[key]?.task.cancel()

        let fallback = cache[key]?.contexts ?? [:]
        let task = Task<[String: SessionContext], Never> { @MainActor in
            let fetched = await provider.fetchSessionContexts(sessionIds: safeIds)
            guard !Task.isCancelled else { return cache[key]?.contexts ?? fallback }
            if let fetched {
                var merged = cache[key]?.contexts ?? [:]
                for id in safeIds {
                    if let ctx = fetched[id] {
                        merged[id] = ctx
                    } else {
                        merged.removeValue(forKey: id)
                    }
                }
                let scanned = (cache[key]?.scannedIds ?? []).union(safeIds)
                cache[key] = CacheEntry(
                    contexts: merged,
                    scannedIds: scanned,
                    fetchedAt: Date()
                )
                return merged
            }
            return fallback
        }

        inFlight[key] = InFlightFetch(requestedIds: requestedSet, task: task)
        let result = await task.value
        if inFlight[key]?.task == task {
            inFlight.removeValue(forKey: key)
        }
        return result
    }
}
