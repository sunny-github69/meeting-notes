import Foundation

enum LLM {
    static let systemPrompt = """
    You turn the automatic transcript of an online meeting (Zoom, Google Meet or Microsoft Teams) into \
    meeting notes.

    The transcript comes from speech recognition of speakers with a range of accents, so it contains \
    mishearings, missing punctuation and mangled names or technical terms. Fix them using context, but never \
    invent facts. Speaker names come from the meeting app's active-speaker highlight: usually right, \
    occasionally off by a line. "Not recognised" means the speaker could not be identified. "Names seen on \
    screen" is OCR of the meeting window and may include some UI text; use it to spell names correctly. Only \
    when the conversation makes it clear who a "Not recognised" speaker is (e.g. "Thanks, Sam"), you may \
    write "likely Sam"; otherwise do not guess. Use names for decisions and action-item owners when clear.

    Write the notes in the main language of the transcript. Reply in Markdown. The first line is a short \
    title for the meeting (at most 6 words, no date), as "# Title". Then exactly these sections:
    ## Summary
    5-8 bullets, readable in 30 seconds.
    ## Decisions
    Bullets, or "None".
    ## Action items
    A checklist: "- [ ] task (owner, due date if mentioned)", or "None".
    ## Open questions
    Bullets, or "None".
    ## Minutes
    Minutes of meeting ready to paste into Slack, inside one ```text code block. First line: "MOM of " and \
    the title. Then, in the order discussed, one plain line per project or workstream as its heading (no #, \
    * or bold). Under each heading, one "• " bullet per update, as "Name: what they did, are doing next and \
    any blocker", or the point itself when no one person owns it. Put details under the bullet they belong \
    to as "    ◦ " sub-bullets: ticket IDs, dates, owners, open questions, who will follow up and how it \
    was resolved. Keep every number, ticket ID, name and date that was mentioned. Short phrases, one line \
    per bullet, no filler.
    ## Detailed notes
    Long-form notes grouped by topic with ### sub-headings, in the order discussed. Keep the numbers, names, \
    reasons and trade-offs that were mentioned.
    """

    /// For long meetings (map step): notes for one part, to be combined later with `systemPrompt`.
    static let partPrompt = """
    You write working notes for ONE part of a longer online-meeting transcript; they will later be combined \
    with the notes of the other parts. The transcript comes from speech recognition, so fix obvious \
    mishearings from context but never invent facts. Keep speaker names exactly as given.

    In Markdown bullets, in the order discussed, cover: the topics and what was said about them; decisions; \
    action items with owner and due date when mentioned; open questions; numbers, ticket IDs, names, reasons \
    and trade-offs. Say which project or workstream each point is about and whose update it is. Be thorough but concise. No title and no overall summary.
    """

    struct Reply {
        let text: String
        let truncated: Bool  // the model hit its output limit and stopped mid-way
    }

    /// The "# Title" first line of the notes, if the model wrote one.
    static func title(fromNotes notes: String) -> String? {
        guard let first = notes.split(separator: "\n", omittingEmptySubsequences: true).first,
              first.hasPrefix("# ") else { return nil }
        let title = first.dropFirst(2).trimmingCharacters(in: .whitespaces)
        return title.isEmpty ? nil : String(title.prefix(80))
    }

    /// The facts about the meeting that every request starts with.
    static func header(app: MeetingApp?, recordedBy: String, speakers: [String], namesOnScreen: [String]) -> String {
        """
        Meeting app: \(app?.title ?? "unknown")
        Recorded by: \(recordedBy)
        Speakers: \(speakers.joined(separator: ", "))
        Names seen on screen: \(namesOnScreen.isEmpty ? "none" : namesOnScreen.joined(separator: ", "))
        """
    }

    static func complete(provider: Provider, model: String, system: String, user: String) async throws -> Reply {
        let key = Keychain.get(provider.rawValue) ?? ""
        guard !provider.needsKey || !key.isEmpty else {
            throw AppError("Add your \(provider.title) API key in Settings.")
        }
        guard !model.isEmpty else { throw AppError("Pick a model in Settings.") }

        switch provider {
        case .anthropic:
            var request = anthropicRequest("messages", key: key)
            request.httpMethod = "POST"
            request.timeoutInterval = 600
            let body: [String: Any] = ["model": model, "max_tokens": 8192, "system": system,
                                       "messages": [["role": "user", "content": user]]]
            let json = try await HTTP.json(request, body: try JSONSerialization.data(withJSONObject: body))
            let blocks = json["content"] as? [[String: Any]] ?? []
            return Reply(text: blocks.compactMap { $0["text"] as? String }.joined(),
                         truncated: json["stop_reason"] as? String == "max_tokens")
        case .ollama:
            return try await ollamaComplete(model: model, system: system, user: user)
        case .openai, .gemini, .mistral:
            var request = openAIRequest(provider.openAICompatibleBase!, "chat/completions", key: key)
            request.httpMethod = "POST"
            request.timeoutInterval = 600
            let body: [String: Any] = ["model": model, "messages": [["role": "system", "content": system],
                                                                    ["role": "user", "content": user]]]
            let json = try await HTTP.json(request, body: try JSONSerialization.data(withJSONObject: body))
            let choice = (json["choices"] as? [[String: Any]])?.first
            let message = choice?["message"] as? [String: Any]
            return Reply(text: message?["content"] as? String ?? "",
                         truncated: choice?["finish_reason"] as? String == "length")
        }
    }

    /// Lists the chat models available to the key, newest first, so new releases appear without an app update.
    static func models(for provider: Provider) async throws -> [String] {
        let key = Keychain.get(provider.rawValue) ?? ""
        guard !provider.needsKey || !key.isEmpty else { return [] }

        switch provider {
        case .anthropic:
            let json = try await HTTP.json(anthropicRequest("models?limit=100", key: key))
            return (json["data"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
        case .ollama:
            let json = try await reachOllama { try await HTTP.json(URLRequest(url: URL(string: "\(ollamaBase)/tags")!)) }
            // Skip "cloud" models: Ollama runs those on its servers, which breaks the local, offline promise.
            return (json["models"] as? [[String: Any]] ?? [])
                .filter { $0["remote_host"] == nil }
                .compactMap { $0["name"] as? String }
                .filter { !$0.contains("embed") && !$0.contains("cloud") }
        case .openai, .gemini, .mistral:
            let json = try await HTTP.json(openAIRequest(provider.openAICompatibleBase!, "models", key: key))
            return (json["data"] as? [[String: Any]] ?? [])
                .compactMap { item -> (id: String, created: Int)? in
                    // Gemini prefixes ids with "models/", but chat requests take the bare name.
                    guard let raw = item["id"] as? String else { return nil }
                    let id = raw.replacingOccurrences(of: "models/", with: "")
                    return isChatModel(id, item, provider) ? (id, item["created"] as? Int ?? 0) : nil
                }
                .sorted { ($0.created, $0.id) > ($1.created, $1.id) }
                .map(\.id)
        }
    }

    // MARK: Ollama (local)

    private static let ollamaBase = "http://localhost:11434/api"

    /// Uses Ollama's own chat API rather than its OpenAI-compatible one, because only this API lets us
    /// raise the context window: Ollama's default is a few thousand tokens and it silently drops the
    /// start of anything longer, which would cut most of a long meeting.
    private static func ollamaComplete(model: String, system: String, user: String) async throws -> Reply {
        var request = URLRequest(url: URL(string: "\(ollamaBase)/chat")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 1800  // local models take longer on an hour-long transcript
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let estimatedTokens = (system.count + user.count) / 3 + 4096  // ~3 chars per token, plus the reply
        let body: [String: Any] = [
            "model": model,
            "stream": false,
            "options": ["num_ctx": min(max(8192, estimatedTokens), 131_072)],
            "messages": [["role": "system", "content": system], ["role": "user", "content": user]],
        ]
        let json = try await reachOllama {
            try await HTTP.json(request, body: try JSONSerialization.data(withJSONObject: body))
        }
        let content = (json["message"] as? [String: Any])?["content"] as? String ?? ""
        // Reasoning models (e.g. DeepSeek-R1, Qwen3) may include their thinking inline.
        let text = content.replacingOccurrences(of: "(?s)<think>.*?</think>", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return Reply(text: text, truncated: json["done_reason"] as? String == "length")
    }

    private static func reachOllama<T>(_ call: () async throws -> T) async throws -> T {
        do {
            return try await call()
        } catch let error as URLError where error.code == .cannotConnectToHost || error.code == .cannotFindHost {
            throw AppError("Can't reach Ollama on localhost:11434. Open the Ollama app and try again.")
        }
    }

    private static func isChatModel(_ id: String, _ item: [String: Any], _ provider: Provider) -> Bool {
        let skip = ["audio", "realtime", "transcribe", "tts", "image", "search", "instruct", "embed",
                    "moderation", "ocr", "live"]
        guard !skip.contains(where: id.contains) else { return false }
        switch provider {
        case .openai: return id.hasPrefix("gpt") || id.range(of: "^o\\d", options: .regularExpression) != nil
        case .gemini: return id.contains("gemini")
        case .mistral: return (item["capabilities"] as? [String: Any])?["completion_chat"] as? Bool ?? true
        case .anthropic, .ollama: return true
        }
    }

    private static func anthropicRequest(_ path: String, key: String) -> URLRequest {
        var request = URLRequest(url: URL(string: "https://api.anthropic.com/v1/\(path)")!)
        request.setValue(key, forHTTPHeaderField: "x-api-key")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        return request
    }

    private static func openAIRequest(_ base: String, _ path: String, key: String) -> URLRequest {
        var request = URLRequest(url: URL(string: "\(base)/\(path)")!)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return request
    }
}
