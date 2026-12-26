import Foundation
import PigeonKit
import Testing

struct AddressTests {
    @Test func takesAHostAndAddsTheDefaultPort() {
        #expect(URL(pigeond: " 100.101.102.103 ")?.absoluteString == "ws://100.101.102.103:8780")
    }

    @Test func keepsTheSchemeAndPortItIsGiven() {
        #expect(URL(pigeond: "100.101.102.103:9000")?.absoluteString == "ws://100.101.102.103:9000")
        #expect(URL(pigeond: "wss://desktop.example.ts.net")?.absoluteString == "wss://desktop.example.ts.net:8780")
    }

    @Test func refusesAnythingButAWebSocketToAHost() {
        #expect(URL(pigeond: "http://100.101.102.103") == nil)
        #expect(URL(pigeond: "") == nil)
        #expect(URL(pigeond: "ws://") == nil)
    }
}
