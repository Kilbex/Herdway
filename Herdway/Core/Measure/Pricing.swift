import Foundation
import QuotaPierKit

typealias ModelPrice = QuotaPierKit.ModelPrice
typealias Pricing = QuotaPierKit.Pricing

extension QuotaPierKit.Pricing {
    static func cost(model: String, usage: TokenUsage, fast: Bool, batch: Bool, usInference: Bool) -> Double? {
        cost(
            model: model,
            usage: TokenCounts(
                input: usage.input,
                output: usage.output,
                cacheRead: usage.cacheRead,
                cacheWrite5m: usage.cacheWrite5m,
                cacheWrite1h: usage.cacheWrite1h
            ),
            fast: fast,
            batch: batch,
            usInference: usInference
        )
    }

    static func longPromptPrice(for model: String, usage: TokenUsage) -> ModelPrice? {
        longPromptPrice(
            for: model,
            usage: TokenCounts(
                input: usage.input,
                output: usage.output,
                cacheRead: usage.cacheRead,
                cacheWrite5m: usage.cacheWrite5m,
                cacheWrite1h: usage.cacheWrite1h
            )
        )
    }
}
