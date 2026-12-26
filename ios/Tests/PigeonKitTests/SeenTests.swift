import Foundation
import PigeonKit
import Testing

struct SeenTests {
    let morning = try! Date("2026-10-30T08:00:00Z", strategy: .iso8601)
    let noon = try! Date("2026-10-30T12:00:00Z", strategy: .iso8601)

    @Test func activityAfterTheLastLookIsUnseen() throws {
        var seen = Seen(since: morning)
        seen.look(at: "s", at: morning)

        #expect(seen.unseen(try session(activeAt: "2026-10-30T09:00:00.000Z")))
    }

    @Test func lookingAtASessionSeesItsActivity() throws {
        var seen = Seen(since: morning)
        seen.look(at: "s", at: noon)

        #expect(!seen.unseen(try session(activeAt: "2026-10-30T09:00:00.000Z")))
    }

    @Test func aSessionNeverLookedAtIsUnseenForActivitySinceTheFirstLaunch() throws {
        let seen = Seen(since: morning)

        #expect(seen.unseen(try session(activeAt: "2026-10-30T09:00:00.000Z")))
        #expect(!seen.unseen(try session(activeAt: "2026-10-30T07:00:00.000Z")))
    }

    @Test func aWorkingSessionCarriesNoDotUntilItsRunSettles() throws {
        let seen = Seen(since: morning)

        #expect(!seen.unseen(try session(activeAt: "2026-10-30T09:00:00.000Z", working: true)))
    }

    @Test func aQuestionInAWorkingSessionIsUnseen() throws {
        let seen = Seen(since: morning)

        #expect(seen.unseen(try session(activeAt: "2026-10-30T09:00:00.000Z", working: true, dialogs: #"["d1"]"#)))
    }

    @Test func aSessionWithNoActivityIsNeverUnseen() throws {
        #expect(!Seen(since: morning).unseen(try session(activeAt: nil)))
    }

    @Test func keepsWhatWasSeenAcrossLaunches() throws {
        var seen = Seen(since: morning)
        seen.look(at: "s", at: noon)

        let restored = Seen(rawValue: seen.rawValue)

        #expect(restored == seen)
        #expect(restored?.unseen(try session(activeAt: "2026-10-30T11:00:00.000Z")) == false)
    }

    private func session(activeAt: String?, working: Bool = false, dialogs: String = "[]") throws -> Session {
        let active = activeAt.map { #""\#($0)""# } ?? "null"
        let json = #"{"id":"s","name":null,"active_at":\#(active),"live":true,"terminal":false,"working":\#(working),"dialogs":\#(dialogs)}"#
        return try JSONDecoder().decode(Session.self, from: Data(json.utf8))
    }
}
