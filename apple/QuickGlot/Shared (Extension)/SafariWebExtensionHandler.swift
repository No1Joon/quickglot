//
//  SafariWebExtensionHandler.swift
//  Shared (Extension)
//

import NaturalLanguage
import SafariServices
import Translation
import os.log

private let log = Logger(subsystem: "com.quickglot.app", category: "extension")

// MARK: - Wire protocol
//
// Keep in sync with extension/src/shared/messages.ts.

private enum Failure: String {
    case notInstalled
    case unsupported
    case undetectable
    case sameLanguage
    case unknown
}

private enum Payload {
    case success(text: String, source: String, target: String, pinned: String?)
    case languages([[String: String]])
    case settings(target: String?, languages: [[String: String]])
    case failure(Failure, String)

    /// Log-safe description: never includes the selected text or its translation.
    var summary: String {
        switch self {
        case let .success(_, source, target, _): return "ok \(source)->\(target)"
        case let .languages(list): return "languages \(list.count)"
        case let .settings(target, list): return "settings target=\(target ?? "auto") langs=\(list.count)"
        case let .failure(error, _): return "fail \(error.rawValue)"
        }
    }

    var dictionary: [String: Any] {
        switch self {
        case let .success(text, source, target, pinned):
            return ["ok": true, "text": text, "source": source, "target": target,
                    "pinned": pinned ?? ""]
        case let .languages(list):
            return ["ok": true, "languages": list]
        case let .settings(target, list):
            return ["ok": true, "target": target ?? "", "languages": list]
        case let .failure(error, message):
            return ["ok": false, "error": error.rawValue, "message": message]
        }
    }
}

// MARK: - Shared settings

/// The container app and extension share this setting through their app group.
enum SharedSettings {
    static let targetKey = "targetLanguage"

    static var defaults: UserDefaults? {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "AppGroupIdentifier") as? String,
              !group.isEmpty
        else { return nil }
        return UserDefaults(suiteName: group)
    }

    /// nil means automatic — pick from the user's preferred languages.
    static var target: String? {
        guard let value = defaults?.string(forKey: targetKey), !value.isEmpty else { return nil }
        return value
    }

    static func setTarget(_ target: String) -> Bool {
        guard let defaults else { return false }
        if target.isEmpty {
            defaults.removeObject(forKey: targetKey)
        } else {
            defaults.set(target, forKey: targetKey)
        }
        return true
    }
}

// MARK: - Translation

/// Reuses loaded models while the native handler process is alive.
private actor SessionCache {
    static let shared = SessionCache()
    private var sessions: [String: TranslationSession] = [:]

    private static func key(_ source: Locale.Language, _ target: Locale.Language) -> String {
        "\(source.minimalIdentifier)->\(target.minimalIdentifier)"
    }

    func session(from source: Locale.Language, to target: Locale.Language) -> TranslationSession? {
        sessions[Self.key(source, target)]
    }

    func store(_ session: TranslationSession, from source: Locale.Language, to target: Locale.Language) {
        sessions[Self.key(source, target)] = session
    }

    func drop(from source: Locale.Language, to target: Locale.Language) {
        sessions[Self.key(source, target)] = nil
    }
}

private func elapsed(since start: ContinuousClock.Instant) -> Int {
    Int((ContinuousClock.now - start) / .milliseconds(1))
}

private let translationChunkLimit = 5000

private func translationChunks(_ text: String) -> [Substring] {
    var chunks: [Substring] = []
    var start = text.startIndex
    while start < text.endIndex {
        var end = start
        var length = 0
        var lastPeriod: String.Index?
        var lastWhitespace: String.Index?
        while end < text.endIndex {
            let character = text[end]
            let width = character.utf16.count
            if end != start && length + width > translationChunkLimit { break }

            end = text.index(after: end)
            length += width
            if character == "." { lastPeriod = end }
            if character.isWhitespace { lastWhitespace = end }
        }

        // Leave a trailing remainder alone when it already fits in one request.
        let boundary = end == text.endIndex ? end : lastPeriod ?? lastWhitespace ?? end
        chunks.append(text[start..<boundary])
        start = boundary
    }
    return chunks
}

private enum Translator {
    /// Selections shorter than this are too ambiguous for reliable language ID
    /// ("die" is German and English), so we lean on the hypothesis score instead.
    static let shortTextThreshold = 12
    static let minimumConfidence = 0.55

    static func detect(_ text: String) -> Locale.Language? {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        guard let dominant = recognizer.dominantLanguage else { return nil }

        if text.count < shortTextThreshold {
            let hypotheses = recognizer.languageHypotheses(withMaximum: 1)
            guard let score = hypotheses[dominant], score >= minimumConfidence else { return nil }
        }
        return Locale.Language(identifier: dominant.rawValue)
    }

    static func preferredTargets() -> [Locale.Language] {
        let preferred = Locale.preferredLanguages.map(Locale.Language.init(identifier:))
        return preferred.isEmpty ? [Locale.current.language] : preferred
    }

    static func label(_ language: Locale.Language) -> String {
        language.languageCode?.identifier ?? language.minimalIdentifier
    }

    /// Every language the on-device models can translate *into*, deduplicated to
    /// one entry per language code and sorted for display.
    static func supportedTargets() async -> [[String: String]] {
        var seen = Set<String>()
        var result: [[String: String]] = []

        for language in await LanguageAvailability().supportedLanguages {
            let code = label(language)
            guard seen.insert(code).inserted else { continue }
            let name = Locale.current.localizedString(forLanguageCode: code) ?? code
            result.append(["code": code, "name": name])
        }
        return result.sorted { ($0["name"] ?? "") < ($1["name"] ?? "") }
    }

    static func translate(text: String, requestedTarget: String?) async -> Payload {
        let started = ContinuousClock.now
        guard let source = detect(String(text.prefix(translationChunkLimit))) else {
            return .failure(.undetectable, "Could not identify the language of the selection")
        }
        log.info("detect \(elapsed(since: started), privacy: .public)ms")

        let candidates = requestedTarget
            .map { [Locale.Language(identifier: $0)] } ?? preferredTargets()
        let usable = candidates.filter { label($0) != label(source) }

        guard !usable.isEmpty else {
            return .failure(.sameLanguage, "Already in your language")
        }

        // Prefer a pair that is ready to go; remember the best downloadable
        // alternative so the user can be told what to fetch.
        let availability = LanguageAvailability()
        var installed: Locale.Language?
        var downloadable: Locale.Language?

        for candidate in usable {
            switch await availability.status(from: source, to: candidate) {
            case .installed:
                installed = candidate
            case .supported:
                if downloadable == nil { downloadable = candidate }
            case .unsupported:
                break
            @unknown default:
                break
            }
            if installed != nil { break }
        }

        log.info("availability \(elapsed(since: started), privacy: .public)ms")

        guard let target = installed else {
            if let pending = downloadable {
                return .failure(
                    .notInstalled,
                    "\(label(source)) to \(label(pending)) is supported but not downloaded"
                )
            }
            return .failure(
                .unsupported,
                "\(label(source)) is not supported on device"
            )
        }

        if let session = await SessionCache.shared.session(from: source, to: target) {
            log.info("session reused \(elapsed(since: started), privacy: .public)ms")
            return await run(session, text: text, from: source, to: target,
                             pinned: requestedTarget, started: started)
        }

        let session = TranslationSession(installedSource: source, target: target)
        await SessionCache.shared.store(session, from: source, to: target)
        log.info("session created \(elapsed(since: started), privacy: .public)ms")
        return await run(session, text: text, from: source, to: target,
                         pinned: requestedTarget, started: started)
    }

    private static func run(
        _ session: TranslationSession, text: String,
        from source: Locale.Language, to target: Locale.Language,
        pinned: String?, started: ContinuousClock.Instant
    ) async -> Payload {
        do {
            var output = ""
            var resolvedSource = source
            var resolvedTarget = target
            for chunk in translationChunks(text) {
                guard let start = chunk.firstIndex(where: { !$0.isWhitespace }),
                      let last = chunk.lastIndex(where: { !$0.isWhitespace }) else {
                    output += chunk
                    continue
                }
                let end = chunk.index(after: last)
                let response = try await session.translate(String(chunk[start..<end]))
                output += chunk[..<start]
                output += response.targetText
                output += chunk[end...]
                resolvedSource = response.sourceLanguage
                resolvedTarget = response.targetLanguage
            }
            log.info("translate \(elapsed(since: started), privacy: .public)ms")
            return .success(
                text: output,
                source: label(resolvedSource),
                target: label(resolvedTarget),
                pinned: pinned
            )
        } catch {
            await SessionCache.shared.drop(from: source, to: target)
            return failure(error)
        }
    }

    private static func failure(_ error: Error) -> Payload {
        if let error = error as? TranslationError {
            switch error {
            case .notInstalled:
                return .failure(.notInstalled, "Language pair is not downloaded")
            case .unsupportedLanguagePairing, .unsupportedSourceLanguage, .unsupportedTargetLanguage:
                return .failure(.unsupported, "Unsupported language pair")
            case .unableToIdentifyLanguage:
                return .failure(.undetectable, "Could not identify the language")
            default:
                log.error("translation failed")
                return .failure(.unknown, "Translation failed")
            }
        }
        log.error("translation failed")
        return .failure(.unknown, "Translation failed")
    }
}

// MARK: - Handler

class SafariWebExtensionHandler: NSObject, NSExtensionRequestHandling {

    func beginRequest(with context: NSExtensionContext) {
        let request = context.inputItems.first as? NSExtensionItem
        let message = request?.userInfo?[SFExtensionMessageKey]

        guard let body = message as? [String: Any] else {
            Self.complete(context, with: .failure(.unknown, "Malformed request"))
            return
        }

        switch body["type"] as? String {
        case "settings":
            Task {
                let payload = Payload.settings(
                    target: SharedSettings.target,
                    languages: await Translator.supportedTargets()
                )
                log.debug("result: \(payload.summary, privacy: .public)")
                Self.complete(context, with: payload)
            }

        case "target":
            Self.complete(context, with: .settings(
                target: SharedSettings.target, languages: []
            ))

        case "setTarget":
            guard let target = body["target"] as? String, SharedSettings.setTarget(target) else {
                Self.complete(context, with: .failure(.unknown, "Could not save target language"))
                return
            }
            Self.complete(context, with: .settings(
                target: SharedSettings.target, languages: []
            ))

        case "languages":
            Task {
                let payload = Payload.languages(await Translator.supportedTargets())
                log.debug("result: \(payload.summary, privacy: .public)")
                Self.complete(context, with: payload)
            }

        case "translate":
            let text = (body["text"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !text.isEmpty else {
                Self.complete(context, with: .failure(.unknown, "Empty selection"))
                return
            }
            let requestedTarget = SharedSettings.target
            log.debug("request: \(text.count, privacy: .public) chars")

            Task {
                let payload = await Translator.translate(
                    text: text,
                    requestedTarget: requestedTarget
                )
                log.debug("result: \(payload.summary, privacy: .public)")
                Self.complete(context, with: payload)
            }

        default:
            Self.complete(context, with: .failure(.unknown, "Unknown request type"))
        }
    }

    private static func complete(_ context: NSExtensionContext, with payload: Payload) {
        let response = NSExtensionItem()
        response.userInfo = [SFExtensionMessageKey: payload.dictionary]
        context.completeRequest(returningItems: [response], completionHandler: nil)
    }
}
