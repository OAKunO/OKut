import Foundation

package enum SpeechSelectionError: LocalizedError {
    case invalidResult, unavailable(String)
    package var errorDescription: String? {
        switch self {
        case .invalidResult: "模型返回的范围与当前字格不一致，请重试。"
        case .unavailable(let message): message
        }
    }
}

package struct SpeechKeepRange: Decodable {
    let start: Int
    let end: Int
    let first: String
    let last: String
}

package struct SpeechSuggestion: Decodable {
    struct Correction: Decodable {
        let start: Int
        let end: Int
        let heard: String
        let text: String
        var timing: [SpeechAlternativeWord]? = nil
    }
    package var keep: [SpeechKeepRange]
    var corrections: [Correction] = []
    var breakBefore: [Int] = []

    mutating func verifySpellings(in manuscript: String) {
        let reference = Self.referenceSpelling(manuscript)
        corrections = corrections.filter { edit in
            if reference.contains(Self.referenceSpelling(edit.text)) { return true }
            guard edit.text.count == edit.heard.count, edit.text.count <= 6 else { return false }
            return zip(edit.heard, edit.text).allSatisfy { heard, text in
                if heard == text { return true }
                guard let raw = Self.mandarinReading(heard), let corrected = Self.mandarinReading(text) else { return false }
                return raw == corrected
            }
        }
    }

    private static func referenceSpelling(_ text: String) -> String {
        text.precomposedStringWithCompatibilityMapping.lowercased().filter { !$0.isWhitespace }
    }

    private static func mandarinReading(_ glyph: Character) -> String? {
        guard glyph.unicodeScalars.contains(where: { $0.properties.isIdeographic }),
              let reading = String(glyph).applyingTransform(.mandarinToLatin, reverse: false) else { return nil }
        let syllable = reading.folding(options: .diacriticInsensitive, locale: Locale(identifier: "zh_CN"))
        return syllable.hasSuffix("ng") ? String(syllable.dropLast()) : syllable
    }
}

package enum SpeechSelectionClient {
    package static func suggest(for session: SpeechCutSession, polishOnly: Bool = false, document: URL? = nil, route: ChatModelRoute? = nil, usage: ChatUsageHandler? = nil) async throws -> SpeechSuggestion {
        guard session.currentRecognition else { throw SpeechCutError.obsolete }
        guard !ManuscriptAlignment.clauses(in: session.manuscript).isEmpty else {
            throw SpeechAlignmentError.emptyManuscript
        }
        let manuscript = ManuscriptAlignment.spokenText(from: session.manuscript)
        let glyphs: [[String: Any]] = session.originalPhrases.flatMap { phrase in
            phrase.glyphs.map { glyph in
                ["id": glyph.id, "text": glyph.text, "prefix": glyph.prefix, "phraseStart": glyph.id == phrase.id,
                 "start": EditTime.seconds(glyph.time.lowerBound), "end": EditTime.seconds(glyph.time.upperBound)]
            }
        }
        var suggestion = try await request(tool: "select_by_manuscript",
            arguments: ["manuscript": manuscript, "glyphs": glyphs, "polishOnly": polishOnly], document: document, route: route, usage: usage)
        suggestion.verifySpellings(in: manuscript)
        return suggestion
    }

    static func request(tool: String, arguments: [String: Any], document: URL? = nil, route: ChatModelRoute? = nil, usage: ChatUsageHandler? = nil) async throws -> SpeechSuggestion {
        let filename = "speech_selection_mcp"
        guard let server = Bundle.main.url(forResource: filename, withExtension: "py") ??
                Bundle.module.url(forResource: filename, withExtension: "py") else {
            throw SpeechSelectionError.unavailable("应用缺少口播选字服务，请重新安装 OKut。")
        }

        let input = Pipe(), output = Pipe()
        let process = Process()
        route?.configure(process)
        var environment = process.environment ?? ProcessInfo.processInfo.environment
        if let document { environment["OKUT_AI_DOCUMENT"] = document.path }
        environment["OKUT_SPEECH_CHAT_USAGE"] = usage != nil ? "1" : nil
        process.environment = environment
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-IB", server.path]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try Task.checkCancellation()
        try process.run()
        defer {
            try? input.fileHandleForWriting.close()
            try? output.fileHandleForReading.close()
        }

        return try await withTaskCancellationHandler {
            var lines = AIVideoGeneration.workerLines(output.fileHandleForReading).makeAsyncIterator()
            func send(_ method: String, id: Int? = nil, params: [String: Any] = [:]) throws {
                try Task.checkCancellation()
                var request: [String: Any] = ["jsonrpc": "2.0", "method": method, "params": params]
                if let id { request["id"] = id }
                var data = try JSONSerialization.data(withJSONObject: request)
                data.append(10)
                try input.fileHandleForWriting.write(contentsOf: data)
            }
            func response(_ id: Int) async throws -> [String: Any] {
                var response: [String: Any]?
                while let line = try await lines.next() {
                    try Task.checkCancellation()
                    guard let message = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                          message["jsonrpc"] as? String == "2.0" else { throw SpeechSelectionError.invalidResult }
                    if message["method"] as? String == "notifications/okut/usage", message["id"] == nil,
                       let params = message["params"] as? [String: String],
                       let line = params["line"], let event = ChatUsageEvent.fromWorkerLine(line) {
                        await usage?(event)
                        continue
                    }
                    guard message["id"] as? Int == id else { throw SpeechSelectionError.invalidResult }
                    response = message
                    break
                }
                guard let message = response else {
                    try Task.checkCancellation()
                    throw SpeechSelectionError.unavailable("本机 MCP 选字服务已退出，请重试。")
                }
                if let error = message["error"] as? [String: Any], let detail = error["message"] as? String {
                    throw SpeechSelectionError.unavailable(detail)
                }
                guard let result = message["result"] as? [String: Any] else { throw SpeechSelectionError.invalidResult }
                return result
            }

            let version = "2025-06-18"
            try send("initialize", id: 1, params: ["protocolVersion": version, "capabilities": [:],
                                                   "clientInfo": ["name": "OKut", "version": "1"]])
            let hello = try await response(1)
            guard hello["protocolVersion"] as? String == version,
                  let capabilities = hello["capabilities"] as? [String: Any], capabilities["tools"] != nil else {
                throw SpeechSelectionError.unavailable("本机选字服务的 MCP 版本不匹配。")
            }
            try send("notifications/initialized")
            try send("tools/call", id: 2, params: ["name": tool, "arguments": arguments])
            let result = try await response(2)
            if result["isError"] as? Bool == true {
                let detail = (result["content"] as? [[String: Any]])?.first?["text"] as? String
                throw SpeechSelectionError.unavailable(detail ?? "模型未能完成选字，请重试。")
            }
            guard let body = result["structuredContent"] as? [String: Any] else {
                throw SpeechSelectionError.invalidResult
            }
            return try JSONDecoder().decode(SpeechSuggestion.self, from: JSONSerialization.data(withJSONObject: body))
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
    }
}
