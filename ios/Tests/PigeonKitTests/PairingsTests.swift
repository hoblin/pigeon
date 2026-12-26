import Foundation
import PigeonKit
import Testing

struct PairingsTests {
    let desktop = Computer(pairing: URL(string: "pigeon://pair?address=100.101.102.103%3A8780&name=desktop")!)!
    let laptop = Computer(pairing: URL(string: "pigeon://pair?address=100.101.102.104:8780&name=laptop")!)!

    @Test func readsTheComputerFromThePairingLinkPigeondDraws() {
        #expect(desktop.name == "desktop")
        #expect(desktop.url.absoluteString == "ws://100.101.102.103:8780")
        #expect(desktop.address == "100.101.102.103:8780")
    }

    @Test func readsANameWithSpacesAndSymbolsAsPigeondFormEncodesIt() {
        let computer = Computer(pairing: URL(string: "pigeon://pair?address=127.0.0.1%3A8780&name=ada%27s+mac+%26+pc")!)

        #expect(computer?.name == "ada's mac & pc")
    }

    @Test func namesAComputerByItsHostWhenTheLinkCarriesNoName() {
        let computer = Computer(pairing: URL(string: "pigeon://pair?address=100.101.102.103")!)

        #expect(computer?.name == "100.101.102.103")
        #expect(computer?.url.absoluteString == "ws://100.101.102.103:8780")
    }

    @Test func refusesALinkThatIsNotAPairing() {
        #expect(Computer(pairing: URL(string: "https://pair?address=100.101.102.103")!) == nil)
        #expect(Computer(pairing: URL(string: "pigeon://open?address=100.101.102.103")!) == nil)
        #expect(Computer(pairing: URL(string: "pigeon://pair?name=desktop")!) == nil)
    }

    @Test func startsWithNoComputer() {
        #expect(Pairings().current == nil)
    }

    @Test func connectsToTheComputerItJustPaired() {
        var pairings = Pairings()

        pairings.pair(desktop)
        pairings.pair(laptop)

        #expect(pairings.computers == [desktop, laptop])
        #expect(pairings.current == laptop)
    }

    @Test func pairingAComputerAgainKeepsOneEntryUnderItsNewName() {
        var pairings = Pairings()
        pairings.pair(desktop)
        pairings.pair(laptop)
        var renamed = desktop
        renamed.name = "desk"

        pairings.pair(renamed)

        #expect(pairings.computers == [renamed, laptop])
        #expect(pairings.current == renamed)
    }

    @Test func scanningAComputerTypedWithATrailingSlashKeepsOneEntry() {
        var pairings = Pairings()
        pairings.pair(Computer(address: "ws://100.101.102.103:8780/")!)

        pairings.pair(desktop)

        #expect(pairings.computers == [desktop])
    }

    @Test func followingALinkToAKnownComputerSwitchesToItWithoutAsking() {
        var pairings = Pairings()
        pairings.pair(Computer(address: "ws://100.101.102.103:8780/")!)
        pairings.pair(laptop)

        #expect(pairings.follow(desktop) == nil)
        #expect(pairings.current == desktop)
    }

    @Test func followingALinkToAStrangerChangesNothingAndAsksAboutIt() {
        var pairings = Pairings()
        pairings.pair(desktop)

        #expect(pairings.follow(laptop) == laptop)
        #expect(pairings.computers == [desktop])
        #expect(pairings.current == desktop)
    }

    @Test func forgettingTheCurrentComputerFallsBackToTheFirstLeft() {
        var pairings = Pairings()
        pairings.pair(desktop)
        pairings.pair(laptop)

        pairings.forget(laptop)

        #expect(pairings.computers == [desktop])
        #expect(pairings.current == desktop)
    }

    @Test func keepsTheComputersAndTheChoiceAcrossLaunches() {
        var pairings = Pairings()
        pairings.pair(desktop)
        pairings.pair(laptop)
        pairings.select(desktop)

        let restored = Pairings(rawValue: pairings.rawValue)

        #expect(restored == pairings)
        #expect(restored?.current == desktop)
    }
}
