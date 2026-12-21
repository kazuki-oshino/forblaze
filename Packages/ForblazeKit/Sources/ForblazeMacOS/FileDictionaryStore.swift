import Foundation
import ForblazeCore
import ForblazeApplication
public actor FileDictionaryStore: DictionaryStore, DictionaryEditingStore {
    private let directory:URL
    private let samples:String
    private let now: @Sendable () -> Date
    private var countedSessions: [String: Set<SessionID>] = [:]
    public static let maximumBytes=1_048_576
    public init(samples:String="") {
        directory=FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0].appendingPathComponent("forblaze",isDirectory:true)
        self.samples=samples
        now = Date.init
    }
    init(directory: URL, samples: String = "", now: @escaping @Sendable () -> Date = Date.init) {
        self.directory = directory
        self.samples = samples
        self.now = now
    }
    private var file:URL {directory.appendingPathComponent("dictionary.txt")}
    private func ensureDirectory() throws {
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        if try directory.resourceValues(forKeys:[.isSymbolicLinkKey]).isSymbolicLink==true {throw DictionaryFailure.read}
    }
    public func load() throws -> DictionarySnapshot {
        .init(samples:samples,personal:try readText())
    }
    public func readText() throws -> String {try readText(createIfMissing:true)}
    private func readText(createIfMissing:Bool) throws -> String {
        do {
            try ensureDirectory()
            if !FileManager.default.fileExists(atPath:file.path) {
                guard createIfMissing else {throw DictionaryFailure.changed}
                do {try Data("# 誤認識表記 => 正しい表記\n".utf8).write(to:file,options:.withoutOverwriting)}
                catch {guard FileManager.default.fileExists(atPath:file.path) else {throw DictionaryFailure.read}}
            }
            let data = try readBoundedData(file)
            guard let text=String(data:data,encoding:.utf8) else {throw DictionaryFailure.read}
            return text
        } catch let failure as DictionaryFailure {throw failure}
        catch {throw DictionaryFailure.read}
    }
    private func readBoundedData(_ url: URL) throws -> Data {
        let properties = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .fileSizeKey, .isRegularFileKey])
        guard properties.isSymbolicLink != true, properties.isRegularFile == true else { throw DictionaryFailure.read }
        guard (properties.fileSize ?? 0) <= Self.maximumBytes else { throw DictionaryFailure.tooLarge }
        let data = try Data(contentsOf: url)
        guard data.count <= Self.maximumBytes else { throw DictionaryFailure.tooLarge }
        return data
    }
    public func saveText(_ text:String,replacing original:String) throws {
        guard try readText(createIfMissing:false)==original else {throw DictionaryFailure.changed}
        try save(text)
    }
    public func save(_ text:String) throws {
        let data=Data(text.utf8)
        guard data.count<=Self.maximumBytes else {throw DictionaryFailure.tooLarge}
        do {
            try ensureDirectory()
            if FileManager.default.fileExists(atPath:file.path) {
                let properties=try file.resourceValues(forKeys:[.isSymbolicLinkKey,.isRegularFileKey])
                guard properties.isSymbolicLink != true,properties.isRegularFile==true else {throw DictionaryFailure.write}
            }
            try data.write(to:file,options:.atomic)
        } catch {throw DictionaryFailure.write}
    }
}

extension FileDictionaryStore: CorrectionStore {
    private struct Entry: Codable {
        enum State: Codable {
            case pending(replacement: String, count: Int)
            case suppressed
        }
        let source: String
        let date: Date
        let state: State

        var candidate: CorrectionCandidate? {
            guard case let .pending(replacement, count) = state else { return nil }
            return CorrectionCandidate(rule: .init(source: source, replacement: replacement), count: count, lastCorrectedAt: date)
        }
    }

    private static let maximumEntries = 128
    private var correctionsFile: URL { directory.appendingPathComponent("corrections.json") }

    public func candidates() throws -> [CorrectionCandidate] {
        try entries(excluding: load()).compactMap(\.candidate)
    }

    public func record(_ rule: DictionaryRule, session: SessionID) throws -> CorrectionCandidate? {
        guard Self.valid(rule) else { return nil }
        let dictionary = try load()
        var current = try entries(excluding: dictionary)
        guard !dictionary.rules.contains(where: { $0.source == rule.source }) else { return nil }
        var count = 1
        if let index = current.firstIndex(where: { $0.source == rule.source }) {
            guard let previous = current.remove(at: index).candidate else { return nil }
            guard previous.rule == rule else {
                try suppress(rule.source, remaining: current)
                return nil
            }
            guard previous.count < Int.max, countedSessions[rule.source]?.contains(session) != true else { return nil }
            count = previous.count + 1
        }
        let entry = Entry(source: rule.source, date: now(), state: .pending(replacement: rule.replacement, count: count))
        current.insert(entry, at: 0)
        try saveEntries(Array(current.prefix(Self.maximumEntries)))
        countedSessions[rule.source, default: []].insert(session)
        return count == 2 ? entry.candidate : nil
    }

    public func accept(_ rule: DictionaryRule) throws {
        let original = try readText(createIfMissing: false)
        let dictionary = DictionarySnapshot(samples: samples, personal: original)
        var current = try entries(excluding: dictionary)
        guard let index = current.firstIndex(where: { $0.candidate?.rule == rule }) else { throw DictionaryFailure.changed }
        guard dictionary.rules.count < RetentionLimits.dictionaryRules else { throw DictionaryFailure.tooLarge }
        let separator = original.isEmpty || original.hasSuffix("\n") ? "" : "\n"
        let updated = original + separator + rule.source + " => " + rule.replacement + "\n"
        try saveText(updated, replacing: original)
        current.remove(at: index)
        try? saveEntries(current)
    }

    public func dismiss(_ rule: DictionaryRule) throws {
        var current = try entries(excluding: load())
        guard let index = current.firstIndex(where: { $0.candidate?.rule == rule }) else { throw DictionaryFailure.changed }
        current.remove(at: index)
        try suppress(rule.source, remaining: current)
    }

    public func resetLearning() throws {
        try saveEntries([])
    }

    private func suppress(_ source: String, remaining: [Entry]) throws {
        try saveEntries([Entry(source: source, date: now(), state: .suppressed)] + remaining)
    }

    private static func valid(_ rule: DictionaryRule) -> Bool {
        let line = rule.source + " => " + rule.replacement
        guard !rule.replacement.isEmpty, line.rangeOfCharacter(from: .newlines) == nil else { return false }
        return DictionarySnapshot(samples: "", personal: line).rules == [rule]
    }

    private func entries(excluding dictionary: DictionarySnapshot) throws -> [Entry] {
        guard FileManager.default.fileExists(atPath: correctionsFile.path) else { return [] }
        let stored: [Entry]
        do {
            stored = try JSONDecoder().decode([Entry].self, from: readBoundedData(correctionsFile))
        } catch let failure as DictionaryFailure { throw failure }
        catch { throw DictionaryFailure.read }
        guard stored.count <= Self.maximumEntries else { throw DictionaryFailure.tooLarge }
        let registered = Set(dictionary.rules.map(\.source))
        let cutoff = now().addingTimeInterval(-30 * 86_400)
        var sources = Set<String>()
        let current = try stored.filter { entry in
            guard sources.insert(entry.source).inserted else { throw DictionaryFailure.read }
            if let candidate = entry.candidate {
                guard candidate.count > 0, Self.valid(candidate.rule) else { throw DictionaryFailure.read }
            }
            return entry.date > cutoff && !registered.contains(entry.source)
        }
        if current.count != stored.count { try saveEntries(current) }
        return current
    }

    private func saveEntries(_ entries: [Entry]) throws {
        do {
            try ensureDirectory()
            let data = try JSONEncoder().encode(entries)
            guard data.count <= Self.maximumBytes else { throw DictionaryFailure.tooLarge }
            let temporary = directory.appendingPathComponent("." + UUID().uuidString)
            let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
            guard descriptor >= 0 else { throw DictionaryFailure.write }
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            defer { try? FileManager.default.removeItem(at: temporary) }
            try handle.write(contentsOf: data)
            try handle.close()
            guard rename(temporary.path, correctionsFile.path) == 0 else { throw DictionaryFailure.write }
            let pending = Set(entries.compactMap { $0.candidate?.rule.source })
            countedSessions = countedSessions.filter { pending.contains($0.key) }
        } catch let failure as DictionaryFailure { throw failure }
        catch { throw DictionaryFailure.write }
    }
}
