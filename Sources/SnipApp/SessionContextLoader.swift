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
    static let freshTTL: TimeInterval = 45.0

    static func cached(for backend: CascadeBackend) -> [String: SessionContext] {
        let key = BackendRegistry.provider(for: backend).contextCacheKey()
        return cache[key]?.contexts ?? [:]
    }

    public static func invalidate(cacheKey key: String) {
        cache.removeValue(forKey: key)
        inFlight[key]?.task.cancel()
        inFlight.removeValue(forKey: key)
        CascadeClient.invalidateSessionCache(cacheKey: key)
    }

    nonisolated static func sanitizeSessionIDs(_ sessionIds: [String]) -> [String] {
        sessionIds.filter { id in
            !id.isEmpty && id.count <= 80 && id.allSatisfy { ch in
                ch.isASCII && (ch.isLetter || ch.isNumber || ch == "-" || ch == "_")
            }
        }
    }

    /// Loads created/bookmarked artifacts (`.url.json`, `.metadata.json`, `.md`) and
    /// concise recent user prompt + assistant reply snippets for `sessionIds`.
    static func fetch(
        backend: CascadeBackend,
        sessionIds: [String],
        forceRefresh: Bool = false,
        now: Date = Date()
    ) async -> [String: SessionContext] {
        let safeIds = sanitizeSessionIDs(sessionIds)
        guard !safeIds.isEmpty else { return [:] }

        let provider = BackendRegistry.provider(for: backend)
        let key = provider.contextCacheKey()
        let preservedFetchedAt: Date?
        let idsToFetch: [String]
        if !forceRefresh,
           let entry = cache[key],
           now.timeIntervalSince(entry.fetchedAt) < freshTTL {
            let missing = safeIds.filter { !entry.scannedIds.contains($0) }
            if missing.isEmpty {
                return entry.contexts
            }
            preservedFetchedAt = entry.fetchedAt
            idsToFetch = missing
        } else {
            preservedFetchedAt = nil
            idsToFetch = safeIds
        }
        let fetchSet = Set(idsToFetch)

        // Only coalesce with an existing in-flight task when not force-refreshing
        // and the in-flight task already covers every session ID we need to fetch.
        if !forceRefresh,
           let existing = inFlight[key],
           fetchSet.isSubset(of: existing.requestedIds) {
            return await existing.task.value
        }

        // Cancel any superseded in-flight fetch for this key so stale results
        // can never overwrite fresher cache data.
        inFlight[key]?.task.cancel()

        let fallback = cache[key]?.contexts ?? [:]
        let task = Task<[String: SessionContext], Never> { @MainActor in
            let fetched = await provider.fetchSessionContexts(sessionIds: idsToFetch)
            guard !Task.isCancelled else { return cache[key]?.contexts ?? fallback }
            if let fetched {
                var merged = cache[key]?.contexts ?? [:]
                for id in idsToFetch {
                    if let ctx = fetched[id] {
                        merged[id] = ctx
                    } else {
                        merged.removeValue(forKey: id)
                    }
                }
                let scanned: Set<String>
                let nextFetchedAt: Date
                if let preservedFetchedAt {
                    scanned = (cache[key]?.scannedIds ?? []).union(idsToFetch)
                    nextFetchedAt = cache[key]?.fetchedAt ?? preservedFetchedAt
                } else {
                    scanned = Set(idsToFetch)
                    nextFetchedAt = Date()
                }
                cache[key] = CacheEntry(
                    contexts: merged,
                    scannedIds: scanned,
                    fetchedAt: nextFetchedAt
                )
                return merged
            }
            return fallback
        }

        inFlight[key] = InFlightFetch(requestedIds: fetchSet, task: task)
        let result = await task.value
        if inFlight[key]?.task == task {
            inFlight.removeValue(forKey: key)
        }
        return result
    }
}
