import Foundation

/// A member a request may leave out, clear or set is a `NullEncodable`: `.encodeNothing` (the default) leaves it as it is,
/// `.encodeNull` sends `null`, which clears it, and `.encodeValue(x)` sets it. A literal is a value.
///
///     let changes = UpdateStrategyInput(amountPerPosition: "1000", quantity: .encodeNull)
extension NullEncodable: ExpressibleByUnicodeScalarLiteral where Wrapped: ExpressibleByStringLiteral, Wrapped.StringLiteralType == String {
    public init(unicodeScalarLiteral value: String) {
        self = .encodeValue(Wrapped(stringLiteral: value))
    }
}

extension NullEncodable: ExpressibleByExtendedGraphemeClusterLiteral where Wrapped: ExpressibleByStringLiteral, Wrapped.StringLiteralType == String {
    public init(extendedGraphemeClusterLiteral value: String) {
        self = .encodeValue(Wrapped(stringLiteral: value))
    }
}

extension NullEncodable: ExpressibleByStringLiteral where Wrapped: ExpressibleByStringLiteral, Wrapped.StringLiteralType == String {
    public init(stringLiteral value: String) {
        self = .encodeValue(Wrapped(stringLiteral: value))
    }
}

extension NullEncodable: ExpressibleByIntegerLiteral where Wrapped: ExpressibleByIntegerLiteral, Wrapped.IntegerLiteralType == Int {
    public init(integerLiteral value: Int) {
        self = .encodeValue(Wrapped(integerLiteral: value))
    }
}

extension NullEncodable: ExpressibleByBooleanLiteral where Wrapped: ExpressibleByBooleanLiteral, Wrapped.BooleanLiteralType == Bool {
    public init(booleanLiteral value: Bool) {
        self = .encodeValue(Wrapped(booleanLiteral: value))
    }
}

extension NullEncodable: ExpressibleByArrayLiteral where Wrapped: RangeReplaceableCollection {
    public init(arrayLiteral elements: Wrapped.Element...) {
        self = .encodeValue(Wrapped(elements))
    }
}

extension ModelBuilder {
    /// A copy of the model with a member that can be cleared set to a value.
    public func with<Value>(_ keyPath: WritableKeyPath<Self, NullEncodable<Value>>, _ value: Value) -> Self {
        with(keyPath, NullEncodable.encodeValue(value))
    }

    /// A copy of the model with a decimal member that can be cleared set from a `Decimal`.
    public func with(_ keyPath: WritableKeyPath<Self, NullEncodable<String>>, _ value: Decimal) -> Self {
        with(keyPath, NullEncodable.encodeValue(value.plainString))
    }
}

extension KeyedDecodingContainer {
    /// Reads a model back as it was written: a key that is not there was left out.
    func decode<Value: Codable>(_ type: NullEncodable<Value>.Type, forKey key: Key) throws -> NullEncodable<Value> {
        guard contains(key) else { return .encodeNothing }

        if try decodeNil(forKey: key) {
            return .encodeNull
        }

        return .encodeValue(try decode(Value.self, forKey: key))
    }
}
