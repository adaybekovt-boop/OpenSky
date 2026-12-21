import Foundation

/// What a provider/model can and cannot take. The wire builders and decoders read these flags instead of guessing by name.
public struct ProviderCapabilities: Sendable, Equatable {
    /// `tool_choice: "required"` is accepted. Some hosts (Groq, NVIDIA NIM) answer 400 when the model wants to reply in text.
    public var supportsToolChoiceRequired = true
    /// Pictures (`image_url`) may be sent. Text-only models get no screenshot.
    public var supportsVision = true
    /// JSON Schema may contain `additionalProperties`. Gemini's validator rejects it, so it is stripped from tool schemas.
    public var allowsAdditionalProperties = true
    /// Reasoning models put `<think>…</think>` into the text: it is cut out before the user sees it.
    public var stripsReasoningTags = false
    /// `reasoning_effort` is sent (OpenAI reasoning models only).
    public var supportsReasoningEffort = false
    /// Opt in only for compatible endpoints. Some custom servers reject this field.
    public var supportsCompletionBudget = false
    public var maxContextTokens = 128_000
    /// `stream_options.include_usage` is accepted (token counts for the cost panel). Hosts that are strict about unknown fields leave it out.
    public var streamsUsage = false
    /// Small per-request prompt (top commands and apps for this phrase) instead of the full stable prefix:
    /// for hosts with token-per-minute limits or no prompt cache (Groq, NVIDIA, local servers).
    public var slicesPrompt = false

    public init() {}

    public static let `default` = ProviderCapabilities()
}
