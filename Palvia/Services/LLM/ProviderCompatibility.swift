import Foundation

/// Compatibility rules for provider records created by older Palvia releases.
///
/// Provider configurations predate the current API-style and provider-type
/// enums. Keep their stored representation tolerant of old or incomplete
/// values so adding or editing a provider does not require users to recreate
/// their configuration after an app update.
enum ProviderCompatibility {
    static func normalize(_ provider: LLMProvider) {
        provider.name = provider.name.trimmingCharacters(in: .whitespacesAndNewlines)
        provider.endpoint = normalizedEndpoint(provider.endpoint)
        provider.modelName = provider.modelName.trimmingCharacters(in: .whitespacesAndNewlines)

        // Old releases only stored OpenAI and Anthropic. Unknown values must
        // remain usable through the OpenAI-compatible adapter instead of
        // making the whole record invalid for the current model.
        if APIStyle(rawValue: provider.apiStyleRaw) == nil {
            provider.apiStyleRaw = APIStyle.openAI.rawValue
        }
        if ProviderType(rawValue: provider.providerTypeRaw) == nil {
            provider.providerTypeRaw = ProviderType.llm.rawValue
        }

        // The current model name has always been an enabled model. Older
        // records can omit the legacy backing field, which is valid, but an
        // explicit normalized list avoids a duplicate/empty write cycle.
        provider.enabledModels = provider.enabledModels
    }

    private static func normalizedEndpoint(_ rawEndpoint: String) -> String {
        var endpoint = rawEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        // Do not trim either slash from a bare URL scheme (`https://`). It
        // may be incomplete and therefore rejected elsewhere, but changing
        // it to `https:/` corrupts the user's value and makes correction
        // harder. Complete endpoint paths may safely lose trailing slashes.
        while endpoint.count > 1 && endpoint.hasSuffix("/") && !endpoint.hasSuffix("://") {
            endpoint.removeLast()
        }
        return endpoint
    }
}
