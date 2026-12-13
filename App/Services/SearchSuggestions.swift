import Foundation
import WinkEngine

/// The search engine's suggestions for what's typed into the address bar or
/// the command bar, as Safari, Chrome and Firefox show them (Settings ›
/// Privacy › Search suggestions while typing; off by default).
///
/// Only text Wink would search for is sent: never an address (nor the page
/// you're on), never more than 100 characters, never from a private window.
/// The question goes out once typing pauses, a newer one cancels it, and it
/// carries no cookies, cache or saved sign-in, so the engine can't tie it to
/// an account. The answers are kept in memory only, until browsing data is
/// cleared or suggestions are turned off.
@MainActor
final class SearchSuggestions {
    static let shared = SearchSuggestions()

    /// The most suggestions shown for one text.
    nonisolated static let limit = 4
    /// Longer text is never sent (Firefox's limit).
    static let maxCharacters = 100
    /// How long typing must pause before Wink asks.
    static let pause: Duration = .milliseconds(100)
    /// The most an answer may weigh; a bigger one is no answer.
    nonisolated static let maxBytes = 64 * 1024

    /// Development (DebugDriver): where to ask instead of the engine; "%s" is the text.
    var endpointOverride: String?
    /// Development (DebugDriver): how many questions went out.
    private(set) var asked = 0
    /// How many answers are kept.
    var keptCount: Int { answers.count }

    private let session: URLSession
    private var answers: [String: [String]] = [:]
    private var order: [String] = []
    /// Counts forgettings: an answer to a question asked before the last one is neither kept nor shown.
    private var generation = 0
    private static let kept = 64

    private init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.timeoutIntervalForRequest = 3
        configuration.timeoutIntervalForResource = 5
        configuration.httpMaximumConnectionsPerHost = 2
        session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    }

    /// The question to ask for `raw`, or nil when it mustn't go out.
    func question(for raw: String, isPrivate: Bool) -> URLRequest? {
        guard WinkSettings.shared.searchSuggestions, !isPrivate else { return nil }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= Self.maxCharacters, !Self.looksPersonal(text) else { return nil }
        let engine = WinkSettings.shared.searchEngine
        // Only what Wink would search for: an address stays on this Mac.
        guard URLInput.resolution(text, searchEngine: engine).url == engine.searchURL(for: text) else { return nil }
        let address: String
        if let endpointOverride {
            let q = text.addingPercentEncoding(withAllowedCharacters: .urlQueryValueAllowed) ?? text
            address = endpointOverride.replacingOccurrences(of: "%s", with: q)
        } else {
            address = engine.suggestionsURL(for: text)
        }
        guard let url = URL(string: address) else { return nil }
        var request = URLRequest(url: url)
        // As the engine's own pages are asked, so the question doesn't stand out.
        request.setValue(WinkRuntime.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(Self.acceptLanguage, forHTTPHeaderField: "Accept-Language")
        request.setValue("application/x-suggestions+json, application/json;q=0.9, */*;q=0.1", forHTTPHeaderField: "Accept")
        return request
    }

    /// The suggestions for this question, if an answer to it is kept.
    func known(_ question: URLRequest) -> [String]? {
        question.url.flatMap { answers[$0.absoluteString] }
    }

    /// Asks; nil when no answer came as expected (it is then asked again next time),
    /// or when the answers were forgotten (or suggestions turned off) meanwhile.
    func ask(_ question: URLRequest, for text: String) async -> [String]? {
        asked += 1
        let asking = generation
        guard let found = await Self.fetch(question, session: session, for: text),
              generation == asking, WinkSettings.shared.searchSuggestions else { return nil }
        if let key = question.url?.absoluteString {
            if answers.updateValue(found, forKey: key) == nil { order.append(key) }
            if order.count > Self.kept { answers[order.removeFirst()] = nil }
        }
        return found
    }

    /// Forgets every answer kept (Clear Browsing Data; suggestions turned off).
    func forget() {
        answers = [:]
        order = []
        generation += 1
    }

    /// Text Wink would search for that still says who someone is or where to
    /// reach them, which stays on this Mac as an address does: an email
    /// address, or a "scheme:" of some other kind ("mailto:…", "tel:…").
    static func looksPersonal(_ text: String) -> Bool {
        text.range(of: #"[^\s@]+@[^\s@]+\.[^\s@]+"#, options: .regularExpression) != nil
            || text.range(of: #"^[A-Za-z][A-Za-z0-9+.-]*:[^\s/]"#, options: .regularExpression) != nil
    }

    // MARK: The question and its answer

    /// The languages the engine's pages are asked in (EngineConfiguration), with
    /// their weights as Chrome writes them: "en-US,fr-FR;q=0.9,de-DE;q=0.8".
    private static var acceptLanguage: String {
        EngineConfiguration.languages.enumerated().map { index, language in
            index == 0 ? language : "\(language);q=\(String(format: "%.1f", max(0.1, 1 - Double(index) / 10)))"
        }.joined(separator: ",")
    }

    private nonisolated static func fetch(_ question: URLRequest, session: URLSession, for text: String) async -> [String]? {
        guard let answer = try? await session.bytes(for: question) else { return nil }
        let (bytes, response) = answer
        guard (response as? HTTPURLResponse)?.statusCode == 200, response.expectedContentLength <= maxBytes else {
            bytes.task.cancel()
            return nil
        }
        var data = Data()
        do {
            for try await byte in bytes {
                data.append(byte)
                if data.count > maxBytes {
                    bytes.task.cancel()
                    return nil
                }
            }
        } catch {
            return nil
        }
        return parse(data, for: text)
    }

    /// OpenSearch's suggestions, `["text", ["suggestion", …], …]`: those worth a
    /// row, in the engine's order. Not what was typed, not blank, on one line
    /// with nothing that hides or turns text (control and format characters),
    /// at most 200 characters, each once whatever its case.
    nonisolated static func parse(_ data: Data, for raw: String) -> [String]? {
        guard let answer = try? JSONSerialization.jsonObject(with: data) as? [Any], answer.count >= 2,
              let list = answer[1] as? [Any] else { return nil }
        let typed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var seen: Set<String> = [typed]
        var found: [String] = []
        for case let item as String in list {
            let suggestion = item.trimmingCharacters(in: .whitespaces)
            guard !suggestion.isEmpty, suggestion.count <= 200,
                  suggestion.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil,
                  seen.insert(suggestion.lowercased()).inserted else { continue }
            found.append(suggestion)
            if found.count == limit { break }
        }
        return found
    }
}

/// One field's questions to the engine: a newer one (or none) cancels the one
/// before, so an answer never lands on text typed over since.
@MainActor
final class SuggestionAsker {
    private var task: Task<Void, Never>?

    /// The engine's suggestions for `text` known now. If none are, asks once
    /// typing pauses, and hands the answer to `answered` when it comes.
    func suggestions(for text: String, isPrivate: Bool,
                     answered: @escaping @MainActor ([String]) -> Void) -> [String] {
        cancel()
        let shared = SearchSuggestions.shared
        guard let question = shared.question(for: text, isPrivate: isPrivate) else { return [] }
        if let known = shared.known(question) { return known }
        task = Task {
            try? await Task.sleep(for: SearchSuggestions.pause)
            guard !Task.isCancelled, let found = await shared.ask(question, for: text), !Task.isCancelled else { return }
            answered(found)
        }
        return []
    }

    func cancel() {
        task?.cancel()
        task = nil
    }
}

/// A suggestion service that sends its asker elsewhere gets no answer: the
/// question goes where Wink sent it, and nowhere else.
private final class NoRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
