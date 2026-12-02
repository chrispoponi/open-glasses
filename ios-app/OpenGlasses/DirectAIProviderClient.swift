import Foundation
import UIKit

/// Supported AI backends for Open Smart Glasses — works 100% standalone from iPhone
/// (Claude, OpenAI, Gemini, OpenRouter, or Local Ollama/LM Studio) OR via a Self-Hosted Bridge.
enum DirectAIProvider: String, CaseIterable, Identifiable {
    case bridge = "bridge"
    case anthropic = "anthropic"
    case openai = "openai"
    case gemini = "gemini"
    case openrouter = "openrouter"
    case ollama = "ollama"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .bridge: return "Self-Hosted Bridge"
        case .anthropic: return "Anthropic Claude"
        case .openai: return "OpenAI (GPT-4o)"
        case .gemini: return "Google Gemini"
        case .openrouter: return "OpenRouter (Any Model)"
        case .ollama: return "Local Ollama / Open LLM"
        }
    }

    var shortBadge: String {
        switch self {
        case .bridge: return "Bridge"
        case .anthropic: return "Claude"
        case .openai: return "OpenAI"
        case .gemini: return "Gemini"
        case .openrouter: return "OpenRouter"
        case .ollama: return "Ollama"
        }
    }

    var defaultModel: String {
        switch self {
        case .bridge: return "bridge"
        case .anthropic: return "claude-sonnet-4-5"
        case .openai: return "gpt-4o"
        case .gemini: return "gemini-2.5-flash"
        case .openrouter: return "anthropic/claude-sonnet-4.5"
        case .ollama: return "llama3.2-vision"
        }
    }

    var defaultBaseURL: String {
        switch self {
        case .bridge: return "https://your-bridge.example.com"
        case .anthropic: return "https://api.anthropic.com/v1"
        case .openai: return "https://api.openai.com/v1"
        case .gemini: return "https://generativelanguage.googleapis.com/v1beta/openai"
        case .openrouter: return "https://openrouter.ai/api/v1"
        case .ollama: return "http://192.168.1.100:11434/v1"
        }
    }

    var requiresAPIKey: Bool {
        self != .bridge && self != .ollama
    }

    var keyPlaceholder: String {
        switch self {
        case .anthropic: return "sk-ant-api03-..."
        case .openai: return "sk-proj-..."
        case .gemini: return "AIza..."
        case .openrouter: return "sk-or-v1-..."
        case .ollama: return "Optional (blank for local Ollama)"
        case .bridge: return ""
        }
    }
}

/// Direct on-iPhone client for Anthropic Claude, OpenAI, Google Gemini, OpenRouter, and Local Ollama.
/// Keys remain strictly in Apple Keychain on-device and talk directly to the user's chosen API endpoint.
enum DirectAIProviderClient {
    struct DirectReply {
        let text: String
        let audioBase64: String?
    }

    private static let systemInstruction =
        "You are a fast, helpful smart-glasses voice and vision assistant. " +
        "Answer in 2 to 4 crisp, natural spoken sentences (zero markdown, zero bullet points) ready to be spoken aloud through smart glasses."

    static func ask(
        provider: DirectAIProvider,
        apiKey: String,
        model: String,
        customBaseURL: String,
        prompt: String,
        history: [ChatTurn],
        imageURL: URL?,
        wantOpenAITTS: Bool
    ) async throws -> DirectReply {
        let cleanModel = model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? provider.defaultModel
            : model.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if provider.requiresAPIKey && cleanKey.isEmpty {
            throw NSError(
                domain: "OpenGlassesDirectAI",
                code: 401,
                userInfo: [NSLocalizedDescriptionKey: "Add your \(provider.displayName) API key in the Bluetooth / Settings tab first."]
            )
        }

        let imageBase64: String? = encodeJPEGForVision(imageURL)
        let replyText: String

        switch provider {
        case .anthropic:
            replyText = try await callAnthropic(apiKey: cleanKey, model: cleanModel, prompt: prompt, history: history, imageBase64: imageBase64)
        case .openai, .gemini, .openrouter, .ollama:
            let base = customBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? provider.defaultBaseURL
                : customBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            replyText = try await callOpenAICompatible(
                baseURL: base,
                apiKey: cleanKey,
                model: cleanModel,
                prompt: prompt,
                history: history,
                imageBase64: imageBase64
            )
        case .bridge:
            throw NSError(domain: "OpenGlassesDirectAI", code: -1, userInfo: [NSLocalizedDescriptionKey: "Use Bridge mode for self-hosted server."])
        }

        var audioB64: String? = nil
        if wantOpenAITTS && provider == .openai && !cleanKey.isEmpty {
            audioB64 = await fetchOpenAITTS(apiKey: cleanKey, text: replyText)
        }
        return DirectReply(text: replyText, audioBase64: audioB64)
    }

    /// Sends a lightweight connection test to the user's chosen provider and returns a plain-English diagnostic.
    static func testConnection(
        provider: DirectAIProvider,
        apiKey: String,
        model: String,
        customBaseURL: String
    ) async -> (Bool, String) {
        do {
            let res = try await ask(
                provider: provider,
                apiKey: apiKey,
                model: model,
                customBaseURL: customBaseURL,
                prompt: "Reply with exactly two words: Connection OK.",
                history: [],
                imageURL: nil,
                wantOpenAITTS: false
            )
            return (true, "✅ Connected to \(provider.displayName) (\(model.isEmpty ? provider.defaultModel : model)): \"\(res.text.prefix(60))\"")
        } catch {
            let raw = error.localizedDescription
            if raw.contains("401") || raw.lowercased().contains("authentication") || raw.lowercased().contains("invalid") {
                return (false, "❌ Invalid API Key (HTTP 401). Double-check you pasted the full key from your \(provider.displayName) developer console with no extra spaces.")
            }
            if raw.contains("429") || raw.contains("402") || raw.lowercased().contains("credit") || raw.lowercased().contains("quota") || raw.lowercased().contains("billing") {
                return (false, "⚠️ Billing / Credits Needed (HTTP 429). Note: ChatGPT Plus and Claude Pro web plans are separate from API credits — add $5 in API billing on \(provider.displayName)'s developer portal.")
            }
            if raw.contains("404") || raw.lowercased().contains("model") {
                return (false, "⚠️ Model Not Found (HTTP 404). Try the default model `\(provider.defaultModel)` or check your model spelling.")
            }
            if provider == .ollama {
                return (false, "❌ Cannot reach Ollama at \(customBaseURL.isEmpty ? provider.defaultBaseURL : customBaseURL). Make sure Ollama is running with `OLLAMA_HOST=0.0.0.0` on the same Wi-Fi network.")
            }
            return (false, "❌ \(raw)")
        }
    }

    private static func encodeJPEGForVision(_ fileURL: URL?) -> String? {
        guard let fileURL,
              let raw = try? Data(contentsOf: fileURL),
              let img = UIImage(data: raw) else { return nil }
        // Resize cleanly to <= 1280px max dimension for fast high-detail vision upload
        let maxSide: CGFloat = 1280
        let scale = min(1.0, maxSide / max(img.size.width, img.size.height))
        let targetSize = CGSize(width: img.size.width * scale, height: img.size.height * scale)
        let renderer = UIGraphicsImageRenderer(size: targetSize)
        let resized = renderer.image { _ in img.draw(in: CGRect(origin: .zero, size: targetSize)) }
        return resized.jpegData(compressionQuality: 0.82)?.base64EncodedString()
    }

    private static func callAnthropic(
        apiKey: String,
        model: String,
        prompt: String,
        history: [ChatTurn],
        imageBase64: String?
    ) async throws -> String {
        guard let url = URL(string: "https://api.anthropic.com/v1/messages") else {
            throw NSError(domain: "OpenGlassesDirectAI", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid Anthropic URL"])
        }

        var messages: [[String: Any]] = []
        for turn in history.suffix(8) {
            messages.append(["role": turn.isUser ? "user" : "assistant", "content": turn.text])
        }

        if let b64 = imageBase64 {
            messages.append([
                "role": "user",
                "content": [
                    [
                        "type": "image",
                        "source": [
                            "type": "base64",
                            "media_type": "image/jpeg",
                            "data": b64
                        ]
                    ],
                    ["type": "text", "text": prompt]
                ]
            ])
        } else {
            messages.append(["role": "user", "content": prompt])
        }

        let payload: [String: Any] = [
            "model": model,
            "max_tokens": 320,
            "system": systemInstruction,
            "messages": messages
        ]

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 30
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else {
            let msg = String(data: data, encoding: .utf8) ?? "HTTP \(code)"
            throw NSError(domain: "OpenGlassesDirectAI", code: code, userInfo: [NSLocalizedDescriptionKey: "Claude error (HTTP \(code)): \(msg.prefix(160))"])
        }
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let content = obj["content"] as? [[String: Any]] else {
            return "No reply returned from Claude."
        }
        let texts = content.compactMap { $0["text"] as? String }
        return texts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func callOpenAICompatible(
        baseURL: String,
        apiKey: String,
        model: String,
        prompt: String,
        history: [ChatTurn],
        imageBase64: String?
    ) async throws -> String {
        let trimmed = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
        guard let url = URL(string: "\(trimmed)/chat/completions") else {
            throw NSError(domain: "OpenGlassesDirectAI", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid API Base URL: \(baseURL)"])
        }

        var messages: [[String: Any]] = [
            ["role": "system", "content": systemInstruction]
        ]
        for turn in history.suffix(8) {
            messages.append(["role": turn.isUser ? "user" : "assistant", "content": turn.text])
        }

        if let b64 = imageBase64 {
            messages.append([
                "role": "user",
                "content": [
                    ["type": "text", "text": prompt],
                    ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64,\(b64)", "detail": "high"]]
                ]
            ])
        } else {
            messages.append(["role": "user", "content": prompt])
        }

        let payload: [String: Any] = [
            "model": model,
            "messages": messages,
            "max_tokens": 300,
            "temperature": 0.4
        ]

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 35
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !apiKey.isEmpty {
            req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else {
            let msg = String(data: data, encoding: .utf8) ?? "HTTP \(code)"
            throw NSError(domain: "OpenGlassesDirectAI", code: code, userInfo: [NSLocalizedDescriptionKey: "Provider error (HTTP \(code)): \(msg.prefix(160))"])
        }
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = obj["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any],
              let text = message["content"] as? String else {
            return "No reply returned from provider."
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func fetchOpenAITTS(apiKey: String, text: String) async -> String? {
        guard let url = URL(string: "https://api.openai.com/v1/audio/speech") else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 15
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        let payload: [String: Any] = [
            "model": "tts-1",
            "voice": "coral",
            "speed": 1.05,
            "input": String(text.prefix(1200)),
            "response_format": "mp3"
        ]
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              data.count > 500 else { return nil }
        return data.base64EncodedString()
    }
}
