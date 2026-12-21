import Foundation

/// Decimals: the API's answers keep every decimal as the string it sent (nothing is rounded on the way in), and a request takes a
/// `Decimal` wherever it takes a decimal string.
///
///     let order = CreateOrderInput(symbol: "AAPL", side: .buy, orderType: .limit)
///         .with(\.quantity, 10)
///         .with(\.limitPrice, Decimal(string: "189.10")!)
///
/// A `Decimal` is sent as its exact plain decimal string, never in scientific notation and never through a `Double`.
extension Decimal {
    /// The exact plain decimal string of the value: `0.3` for `0.1 + 0.2`, `1000000000000000000000000000000` for `1E30`,
    /// `0.000000000000000000000000000001` for `1E-30`, and `0` for a negative zero. `NaN` is `"NaN"`, which the API refuses.
    public var plainString: String {
        if isNaN {
            return "NaN"
        }

        // The description of a `Decimal` is its exact digits in plain notation (`NSDecimalString` with no locale): no exponent, no `Double`.
        return isZero ? "0" : description
    }

    /// A decimal from the string the API sends, `nil` when it is not a plain decimal (`-?digits(.digits)?`).
    public init?(plain text: String) {
        let valid = text.range(of: "^-?[0-9]+(\\.[0-9]+)?$", options: .regularExpression) != nil

        guard valid, let value = Decimal(string: text, locale: Locale(identifier: "en_US_POSIX")) else { return nil }

        self = value
    }
}

extension ModelBuilder {
    /// A copy of the model with a decimal field set from a `Decimal`: it is stored as its exact plain decimal string.
    public func with(_ keyPath: WritableKeyPath<Self, String?>, _ value: Decimal) -> Self {
        with(keyPath, Optional(value.plainString))
    }

    /// A copy of the model with a required decimal field set from a `Decimal`.
    public func with(_ keyPath: WritableKeyPath<Self, String>, _ value: Decimal) -> Self {
        with(keyPath, value.plainString)
    }
}
