import Testing
@testable import XMPPProtocol

// Whatever part of the journal the server received, a withheld message counts only if the server counted it, is never
// written again and leaves the counts of everything else exact.
@Test(arguments: 0...7) func withheldMessagesLeaveEveryOtherCountExact(received: Int) async throws {
    let journal = ["<message id='g1'/>", "<message id='a'/>", "<iq type='get' id='q'/>", "<message id='g2'/>", "<presence/>",
                   "<message id='b'/>", "<message id='g3'/>"]
    let store = SnapshotStore()
    let first = try await enabledManager(store)
    for xml in journal { try await first.record(xml) }

    await store.withhold(["g1", "g2", "g3"])
    let resumed = StreamManagement(store)
    #expect(try await resumed.restore(accountID: "a@example.org") != nil)
    let replay = try await resumed.acknowledge(UInt32(received), resumed: true)
    let replayable: Set = [journal[1], journal[4], journal[5]]
    #expect(replay.compactMap(\.xml) == journal.dropFirst(received).filter(replayable.contains))

    // The server goes on counting from `received`: first what is written again, then the next message.
    try await resumed.record("<message id='next'/>")
    #expect(try await resumed.acknowledge(UInt32(received + replay.count)).map(\.messageID) == ["next"])
    #expect(try await resumed.acknowledge(UInt32(received + replay.count + 1)).isEmpty)
    let counted = journal.prefix(received).joined()
    #expect(await store.acknowledged.sorted() == (["a", "b", "next"] + ["g1", "g2", "g3"].filter(counted.contains)).sorted())
}
