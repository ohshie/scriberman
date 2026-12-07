import Foundation

/// Decoded transcripts keyed by the stored bytes they came from.
///
/// Views read a session's transcript on every body evaluation, and each read used to decode the
/// whole JSON blob. Keyed by content, so a changed blob misses and decodes afresh; nothing has to
/// invalidate it. Lives outside the models on purpose: a cache stored on an `@Model` is observed,
/// and filling it from a getter during a body evaluation would invalidate that body.
enum TranscriptDecodeCache {
    private final class Entry {
        let transcript: Transcript
        init(_ transcript: Transcript) { self.transcript = transcript }
    }

    // NSCache is thread-safe; it is not marked Sendable.
    nonisolated(unsafe) private static let cache: NSCache<NSData, Entry> = {
        let cache = NSCache<NSData, Entry>()
        cache.countLimit = 32
        return cache
    }()

    static func transcript(from data: Data) -> Transcript? {
        let key = data as NSData
        if let entry = cache.object(forKey: key) {
            return entry.transcript
        }
        guard let transcript = try? JSONDecoder().decode(Transcript.self, from: data) else {
            return nil
        }
        cache.setObject(Entry(transcript), forKey: key)
        return transcript
    }
}
