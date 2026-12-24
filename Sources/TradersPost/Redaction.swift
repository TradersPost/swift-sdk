import Foundation

// The generated models that carry a credential say so without showing it: in a log, an interpolated string, a debugger or `dump`.
// The property and the encoded JSON still hold it.

extension WebhookUrl: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// Hides the address: anyone holding it can send signals to the strategy.
    public var description: String { "WebhookUrl(webhookId: \"\(webhookId)\", url: <redacted>)" }

    public var debugDescription: String { description }

    public var customMirror: Mirror { Mirror(self, children: ["description": description], displayStyle: .struct) }
}

extension StreamingEndpoint: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// Hides the ticket.
    public var description: String { "StreamingEndpoint(url: \"\(url)\", ticket: <redacted>, expiresAt: \(expiresAt))" }

    public var debugDescription: String { description }

    public var customMirror: Mirror { Mirror(self, children: ["description": description], displayStyle: .struct) }
}
