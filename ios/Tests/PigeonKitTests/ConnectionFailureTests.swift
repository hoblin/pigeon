import Foundation
import PigeonKit
import Testing

struct ConnectionFailureTests {
    let url = URL(string: "ws://100.101.102.103:8780")!
    let blocked = NSError(
        domain: NSURLErrorDomain,
        code: -1022,
        userInfo: [NSLocalizedDescriptionKey: "The resource could not be loaded because the App Transport Security policy requires the use of a secure connection."]
    )

    @Test func namesTheAddressAndTheErrorWhenNoHandshakeWasAnswered() {
        let failure = ConnectionFailure(url: url, status: nil, error: blocked)

        #expect(failure.errorDescription == "Connecting to ws://100.101.102.103:8780 failed before the WebSocket handshake: The resource could not be loaded because the App Transport Security policy requires the use of a secure connection. (NSURLErrorDomain -1022)")
    }

    @Test func namesTheStatusPigeondRefusedTheHandshakeWith() {
        let failure = ConnectionFailure(url: url, status: 403, error: blocked)

        #expect(failure.errorDescription == "ws://100.101.102.103:8780 refused the WebSocket handshake with HTTP 403.")
    }

    @Test func saysTheConnectionDroppedAfterTheHandshake() {
        let reset = NSError(domain: NSPOSIXErrorDomain, code: 54, userInfo: [NSLocalizedDescriptionKey: "Connection reset by peer"])

        let failure = ConnectionFailure(url: url, status: 101, error: reset)

        #expect(failure.errorDescription == "The connection to ws://100.101.102.103:8780 dropped: Connection reset by peer (NSPOSIXErrorDomain 54)")
    }
}
