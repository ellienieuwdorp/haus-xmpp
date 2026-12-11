import Foundation

/// Why a file could not be read as WebM or Matroska.
public enum WebMError: Error, Equatable, Sendable {
    /// The file does not start with an EBML header naming a `webm` or `matroska` document type.
    case notWebM
    /// The file ends inside an element.
    case truncated
    /// An element breaks the EBML or Matroska rules, for example by overrunning the element that holds it.
    case malformed
    /// An element is well formed but holds something this reader does not handle, named in the string.
    case unsupported(String)
}
