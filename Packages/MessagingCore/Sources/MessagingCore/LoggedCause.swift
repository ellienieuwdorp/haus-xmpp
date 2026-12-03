import Foundation
import MessageStore

/// What a public log line may say about a failed file, backup or transfer step: the error's case and numbers, or its
/// domain and code. Paths and entry names in these errors can spell an account's or contact's address.
public func loggedCause(_ error: any Error) -> String {
    // SQLite's own words name tables and columns, never values.
    if error is MessageStoreError { return String(describing: error) }
    let value = Mirror(reflecting: error)
    guard value.displayStyle == .enum else {
        let cause = error as NSError
        return "\(cause.domain) \(cause.code)"
    }
    let type = String(reflecting: Swift.type(of: error))
    guard let payload = value.children.first else { return "\(type).\(error)" }
    let numbers = ([payload.value] + Mirror(reflecting: payload.value).children.map(\.value))
        .compactMap { ($0 as? any FixedWidthInteger).map { String(describing: $0) } }
    return "\(type).\(payload.label ?? "")" + (numbers.isEmpty ? "" : "(\(numbers.joined(separator: ", ")))")
}
