import Foundation
import PigeonKit
import Testing

struct SessionTests {
    @Test(arguments: [
        (live: true, terminal: false, closable: true),
        (live: false, terminal: false, closable: false),
        (live: true, terminal: true, closable: false),
    ])
    func onlyAnAwakeSessionPigeondRunsCanBeClosed(_ state: (live: Bool, terminal: Bool, closable: Bool)) throws {
        #expect(try session(live: state.live, terminal: state.terminal).closable == state.closable)
    }

    @Test func onlyASessionAtRestPigeondCanPutToSleepCanBeArchived() throws {
        #expect(try session(live: false, terminal: false).archivable)
        #expect(try session(live: true, terminal: false).archivable)
        #expect(try session(live: true, terminal: false, working: true).archivable == false)
        #expect(try session(live: true, terminal: false, dialogs: #"["d"]"#).archivable == false)
        #expect(try session(live: true, terminal: true).archivable == false)
    }

    @Test func aSessionATerminalHoldsCannotBeDeleted() throws {
        #expect(try session(live: true, terminal: true).deletable == false)
        #expect(try session(live: true, terminal: false).deletable)
        #expect(try session(live: false, terminal: false).deletable)
    }

    @Test func aListedSessionOffersArchiveWhileAtRestAndCloseWhileAwakeUnlessATerminalHoldsIt() throws {
        #expect(try session(live: false, terminal: false).actions == [.archive])
        #expect(try session(live: true, terminal: false).actions == [.archive, .close])
        #expect(try session(live: true, terminal: false, working: true).actions == [.close])
        #expect(try session(live: true, terminal: true).actions.isEmpty)
    }

    @Test func anArchivedSessionOffersRestoreAndDeleteUnlessATerminalHoldsIt() throws {
        #expect(try session(live: false, terminal: false, archived: "true").actions == [.restore, .delete])
        #expect(try session(live: true, terminal: false, archived: "true").actions == [.restore, .delete])
        #expect(try session(live: true, terminal: true, archived: "true").actions == [.restore])
    }

    @Test func onlyArchiveAndDeleteReturnTheScreenToTheList() {
        #expect(Session.Action.archive.returnsToTheList)
        #expect(Session.Action.delete.returnsToTheList)
        #expect(!Session.Action.restore.returnsToTheList)
        #expect(!Session.Action.close.returnsToTheList)
    }

    @Test func aSessionIsListedUnarchivedUnlessPigeondSaysOtherwise() throws {
        #expect(try session(live: false, terminal: false).archived == false)
        #expect(try session(live: false, terminal: false, archived: "true").archived)
    }

    @Test func aSessionCarriesTheAgentNameOtherSessionsAddressItBy() throws {
        let json = #"{"id":"s","agent_name":"pigeon-amber-otter","name":"Refactor","live":false,"terminal":false}"#
        let session = try JSONDecoder().decode(Session.self, from: Data(json.utf8))
        #expect(session.agentName == "pigeon-amber-otter")
        #expect(try self.session(live: false, terminal: false).agentName == nil)
    }

    private func session(
        live: Bool, terminal: Bool, working: Bool = false, dialogs: String = "[]", archived: String? = nil
    ) throws -> Session {
        let flag = archived.map { #","archived":\#($0)"# } ?? ""
        let json = #"{"id":"s","live":\#(live),"terminal":\#(terminal),"working":\#(working),"dialogs":\#(dialogs)\#(flag)}"#
        return try JSONDecoder().decode(Session.self, from: Data(json.utf8))
    }
}
