import Foundation
import MessageStore
@testable import MessagingCore
import Testing

@Test func loggedCausesKeepCasesAndNumbersButNoPathOrEntry() {
    let path = "/private/avatars/juliet%40capulet%2Elit/0a1b"
    let copy = CocoaError(.fileWriteOutOfSpace, userInfo: [NSFilePathErrorKey: path])
    #expect(loggedCause(copy) == "NSCocoaErrorDomain 640")
    #expect(loggedCause(copy as NSError) == "NSCocoaErrorDomain 640")
    let entry = TransferArchiveError.invalidManifest("missing keychain/push/juliet%40capulet%2Elit")
    #expect(loggedCause(entry) == "MessagingCore.TransferArchiveError.invalidManifest")
    #expect(loggedCause(TransferArchiveError.damaged) == "MessagingCore.TransferArchiveError.damaged")
    #expect(loggedCause(TransferArchiveError.newerFormat(3)) == "MessagingCore.TransferArchiveError.newerFormat(3)")
    #expect(loggedCause(TransferArchiveError.newerSchema(found: 9, supported: 8)) == "MessagingCore.TransferArchiveError.newerSchema(9, 8)")
    #expect(loggedCause(MessageStoreError.database(code: 13, message: "database or disk is full")).contains("13"))
}
