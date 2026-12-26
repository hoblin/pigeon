import PigeonKit
import Testing

struct ModelTests {
    @Test func aModelReadsAsTheNamePiGivesIt() {
        #expect(Model(provider: "anthropic", id: "claude-sonnet-4-5", name: "Claude Sonnet 4.5").title == "Claude Sonnet 4.5")
    }

    @Test func anUnnamedModelReadsAsWordsFromItsId() {
        #expect(Model(provider: "ollama", id: "mistral-v4.1-small:cloud").title == "Mistral V4.1 Small Cloud")
    }

    @Test func aNameThatRepeatsTheIdReadsAsWordsFromIt() {
        let model = Model(provider: "ollama", id: "mistral-v4.1-small:cloud", name: "mistral-v4.1-small:cloud")
        #expect(model.title == "Mistral V4.1 Small Cloud")
    }

    @Test func anEmptyNameReadsAsWordsFromTheId() {
        #expect(Model(provider: "ollama", id: "qwen3:8b", name: "").title == "Qwen3 8b")
    }

    @Test func modelsThatDifferBySizeTagReadApart() {
        #expect(Model(provider: "ollama", id: "qwen2.5-coder:7b").title == "Qwen2.5 Coder 7b")
        #expect(Model(provider: "ollama", id: "qwen2.5-coder:32b").title == "Qwen2.5 Coder 32b")
    }

    @Test func aProviderPathInTheIdIsLeftOut() {
        #expect(Model(provider: "ollama", id: "ollama/qwen3-coder_30b").title == "Qwen3 Coder 30b")
    }

    @Test func shortNumbersInARowReadAsAVersion() {
        #expect(Model(provider: "anthropic", id: "claude-sonnet-4-5").title == "Claude Sonnet 4.5")
    }

    @Test func aDateStaysApartFromTheVersion() {
        #expect(Model(provider: "anthropic", id: "claude-sonnet-4-20250514").title == "Claude Sonnet 4 20250514")
    }
}
