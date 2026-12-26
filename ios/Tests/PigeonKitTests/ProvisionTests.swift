import Foundation
import PigeonKit
import Testing

struct ProvisionTests {
    let expires = Date(timeIntervalSince1970: 1_793_000_000)

    func signed(_ plist: String) -> Data {
        Data([0x30, 0x82, 0x4E, 0x3C, 0x06, 0x09]) + Data(plist.utf8) + Data([0xA0, 0x82, 0x0D, 0x00, 0x3C])
    }

    @Test func readsTheExpirationDateFromTheSignedProfile() {
        let profile = signed(#"""
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>AppIDName</key>
            <string>Pigeon</string>
            <key>ExpirationDate</key>
            <date>2026-10-26T07:33:20Z</date>
            <key>TimeToLive</key>
            <integer>7</integer>
        </dict>
        </plist>
        """#)

        #expect(Provision(profile: profile)?.expires == expires)
    }

    @Test func readsNothingFromAProfileWithoutAnExpirationDate() {
        let profile = signed(#"<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>AppIDName</key><string>Pigeon</string></dict></plist>"#)

        #expect(Provision(profile: profile) == nil)
    }

    @Test func readsNothingFromDataWithoutAPlist() {
        #expect(Provision(profile: Data([0x30, 0x82, 0x4E, 0x3C])) == nil)
    }

    @Test func warnsWithTheDaysLeftRoundedUpWhenThreeOrFewerRemain() {
        let provision = Provision(expires: expires)

        #expect(provision.warning(at: expires - 3 * 86400) == "Expires in 3 days")
        #expect(provision.warning(at: expires - 1.5 * 86400) == "Expires in 2 days")
        #expect(provision.warning(at: expires - 3600) == "Expires in 1 day")
    }

    @Test func staysQuietWhileMoreThanThreeDaysRemain() {
        let provision = Provision(expires: expires)

        #expect(provision.warning(at: expires - 3 * 86400 - 1) == nil)
        #expect(provision.warning(at: expires - 6 * 86400) == nil)
    }
}
