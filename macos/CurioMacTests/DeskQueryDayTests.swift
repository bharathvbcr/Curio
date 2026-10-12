import Foundation
import Testing
@testable import Curio

/// `before:` and `after:` dates are UTC days whatever zone the Mac is in. The zone is process-wide,
/// so the cases that change it run inside one serialized suite and restore it afterwards.
@Suite(.serialized) struct DeskQueryDayTests {
    @Test func realDaysParseToUTCMidnight() {
        #expect(DeskQuery.day("2026-03-05") == 1_772_668_800_000)
        #expect(DeskQuery.day("2028-02-29") == 1_835_395_200_000)
        #expect(DeskQuery.day("2026-3-5") == 1_772_668_800_000)
    }

    @Test func impossibleDaysAreRejected() {
        #expect(DeskQuery.day("2026-02-30") == nil)
        #expect(DeskQuery.day("2026-13-05") == nil)
        #expect(DeskQuery.day("2026-00-10") == nil)
        #expect(DeskQuery.day("2026-04-31") == nil)
        #expect(DeskQuery.day("2027-02-29") == nil)
        #expect(DeskQuery.day("0000-01-01") == nil)
        #expect(DeskQuery.day("2026-03") == nil)
        #expect(DeskQuery.day("2026-03-05-01") == nil)
        #expect(DeskQuery.day("2026-+3-05") == nil)
        #expect(DeskQuery.day("not-a-date") == nil)
    }

    @Test func theLocalTimeZoneDoesNotChangeTheDay() {
        let saved = NSTimeZone.default
        defer { NSTimeZone.default = saved }
        for name in ["UTC", "America/Chicago", "Pacific/Honolulu", "Pacific/Kiritimati", "Asia/Kolkata"] {
            guard let zone = TimeZone(identifier: name) else {
                Issue.record("unknown time zone \(name)")
                continue
            }
            NSTimeZone.default = zone
            let probe = Date(timeIntervalSince1970: 1_772_668_800)
            #expect(
                Calendar(identifier: .gregorian).timeZone.secondsFromGMT(for: probe) == zone.secondsFromGMT(for: probe),
                "the ambient zone was not applied: \(name)"
            )
            #expect(DeskQuery.day("2026-03-05") == 1_772_668_800_000, "in \(name)")
            #expect(DeskQuery.day("2028-02-29") == 1_835_395_200_000, "in \(name)")
            #expect(DeskQuery.day("2026-13-05") == nil, "in \(name)")
        }
    }
}
