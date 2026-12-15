import Testing
import Foundation
@testable import ApexAgentCore

// MARK: - Markdown projection for cron schedules

@Suite("CronScheduleMarkdownTests")
struct CronScheduleMarkdownTests {
    @Test func cronScheduleMarkdown() throws {
        let sched = try CronSchedule(expression: "0 9 * * 1-5")
        let md = sched.formatScheduleSummaryMarkdown()
        #expect(md.contains("Weekdays"))
    }
}

// MARK: - Input validation hardening for cron expressions

@Suite("CronScheduleValidationTests")
struct CronScheduleValidationTests {
    @Test func cronValidated() {
        #expect(CronSchedule.validated(expression: "not a cron") == nil)
        #expect(CronSchedule.validated(expression: "0 9 * * 1-5") != nil)
        #expect(CronSchedule.validationMessage(for: "junk").contains("Invalid"))
        #expect(CronSchedule.validationMessage(for: "0 9 * * 1-5").contains("Valid"))
    }
}

@Suite("CronParserTests")
struct CronParserTests {
    @Test("Standard cron parsing")
    func testStandardCronParsing() throws {
        let schedule1 = try CronSchedule(expression: "* * * * *")
        #expect(schedule1.minutes.contains(0))
        #expect(schedule1.minutes.contains(59))
        
        let schedule2 = try CronSchedule(expression: "*/10 * * * *")
        #expect(schedule2.minutes.contains(0))
        #expect(schedule2.minutes.contains(10))
        #expect(schedule2.minutes.contains(50))
        #expect(!schedule2.minutes.contains(5))
        
        let schedule3 = try CronSchedule(expression: "0 9 * * 1-5")
        #expect(schedule3.minutes == [0])
        #expect(schedule3.hours == [9])
        #expect(schedule3.weekdays.contains(2))
        
        let schedule4 = try CronSchedule(expression: "15,45 8-17 * * *")
        #expect(schedule4.minutes == [15, 45])
        #expect(schedule4.hours.contains(8))
        #expect(schedule4.hours.contains(17))
    }
    
    @Test("matches(date:) with a constructed DateComponents")
    func testMatchesDate() throws {
        let schedule = try CronSchedule(expression: "0 9 * * 1-5") // Mon-Fri 9:00
        var components = DateComponents()
        components.year = 2026
        components.month = 8
        components.day = 26 // Wednesday
        components.hour = 9
        components.minute = 0
        
        let calendar = Calendar.current
        let date = calendar.date(from: components)!
        #expect(schedule.matches(date: date))
        
        var badComponents = components
        badComponents.minute = 1
        let badDate = calendar.date(from: badComponents)!
        #expect(!schedule.matches(date: badDate))
    }
    
    @Test("nextDate(after:) returns the correct future minute")
    func testNextDate() throws {
        let schedule = try CronSchedule(expression: "0 9 * * *")
        
        var components = DateComponents()
        components.year = 2026
        components.month = 8
        components.day = 26
        components.hour = 8
        components.minute = 30
        let calendar = Calendar.current
        let date = calendar.date(from: components)!
        
        let nextDate = schedule.nextDate(after: date)
        #expect(nextDate != nil)
        
        let nextComponents = calendar.dateComponents([.hour, .minute], from: nextDate!)
        #expect(nextComponents.hour == 9)
        #expect(nextComponents.minute == 0)
    }
    
    @Test("nextDates(after:count:) returns array of future dates")
    func testNextDates() throws {
        let schedule = try CronSchedule(expression: "*/30 * * * *")
        
        var components = DateComponents()
        components.year = 2026
        components.month = 8
        components.day = 26
        components.hour = 12
        components.minute = 15
        let calendar = Calendar.current
        let date = calendar.date(from: components)!
        
        let dates = schedule.nextDates(after: date, count: 3)
        #expect(dates.count == 3)
        
        let comps0 = calendar.dateComponents([.minute], from: dates[0])
        let comps1 = calendar.dateComponents([.minute], from: dates[1])
        let comps2 = calendar.dateComponents([.minute], from: dates[2])
        
        #expect(comps0.minute == 30)
        #expect(comps1.minute == 0)
        #expect(comps2.minute == 30)
    }
    
    @Test("CronSchedule.isValid(...) for valid and invalid strings")
    func testIsValid() {
        #expect(CronSchedule.isValid("* * * * *"))
        #expect(CronSchedule.isValid("*/10 9-17 * * 1,3,5"))
        #expect(!CronSchedule.isValid("* * *"))
        #expect(!CronSchedule.isValid("60 * * * *"))
        #expect(!CronSchedule.isValid("* 24 * * *"))
        #expect(!CronSchedule.isValid("invalid"))
    }
    
    @Test("Error throwing for malformed expressions")
    func testErrorThrowing() {
        #expect(throws: Error.self) {
            _ = try CronSchedule(expression: "* * *")
        }
        #expect(throws: Error.self) {
            _ = try CronSchedule(expression: "60 * * * *")
        }
    }
}


extension CronParserTests {
    @Test("Cancellation stops lookup before yielding a date")
    func cancelledSearch() async throws {
        let schedule = try CronSchedule(expression: "* * * * *")
        let dates = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return schedule.nextDates(after: Date(timeIntervalSince1970: 0), count: 1)
        }.value
        #expect(dates.isEmpty)
    }

    @Test("Repeated fall-back minutes stay in absolute time order")
    func repeatedHour() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/New_York"))
        let schedule = try CronSchedule(expression: "30 1 * * *")
        let first = try Date("2024-11-03T05:30:00Z", strategy: .iso8601)
        let second = try Date("2024-11-03T06:30:00Z", strategy: .iso8601)
        let tomorrow = try Date("2024-11-04T06:30:00Z", strategy: .iso8601)
        #expect(schedule.nextDates(after: first.addingTimeInterval(-1), count: 2, calendar: calendar) == [first, second])
        #expect(schedule.nextDate(after: second, calendar: calendar) == tomorrow)
    }
}

extension CronParserTests {
    @Test("Impossible dates and leap days stay within a calendar-day search budget")
    func sparseDates() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let start = try Date("2025-01-01T00:00:00Z", strategy: .iso8601)
        let impossible = try CronSchedule(expression: "0 0 31 2 *")
        let result = impossible.search(after: start, count: 1, calendar: calendar)
        #expect(result.dates.isEmpty)
        #expect(result.steps > 0 && result.steps <= 5 * (11 + 29))

        let leap = try CronSchedule(expression: "0 0 29 2 *")
        let expected = try Date("2028-02-29T00:00:00Z", strategy: .iso8601)
        #expect(leap.nextDates(after: start, count: 2, calendar: calendar) == [expected])
        #expect(leap.nextDates(after: start, count: 0, calendar: calendar).isEmpty)
        let century = try Date("2097-01-01T00:00:00Z", strategy: .iso8601)
        #expect(leap.nextDate(after: century, calendar: calendar) == nil)
    }

    @Test("Day and weekday must both match, Sunday accepts zero and seven")
    func weekdayIntersection() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let start = try Date("2025-01-01T00:00:00Z", strategy: .iso8601)
        let expected = try Date("2025-06-01T09:00:00Z", strategy: .iso8601)
        for weekday in [0, 7] {
            let schedule = try CronSchedule(expression: "0 9 1 * \(weekday)")
            #expect(schedule.nextDate(after: start, calendar: calendar) == expected)
        }
    }

    @Test("Spring gap skips missing local time and a half-hour fold repeats it")
    func transitions() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/New_York"))
        let gap = try CronSchedule(expression: "30 2 * * *")
        let start = try Date("2024-03-10T06:59:59Z", strategy: .iso8601)
        let tomorrow = try Date("2024-03-11T06:30:00Z", strategy: .iso8601)
        #expect(gap.nextDate(after: start, calendar: calendar) == tomorrow)

        calendar.timeZone = try #require(TimeZone(identifier: "Australia/Lord_Howe"))
        let fold = try CronSchedule(expression: "45 1 * * *")
        let first = try Date("2024-04-06T14:45:00Z", strategy: .iso8601)
        let second = try Date("2024-04-06T15:15:00Z", strategy: .iso8601)
        #expect(fold.nextDate(after: first, calendar: calendar) == second)
    }

    @Test("An impossible schedule leaves a due job available")
    func sparseAndDue() async throws {
        let scheduler = ExactCronScheduler()
        let sparse = try await scheduler.register(name: "sparse", expression: "0 0 31 2 *") {}
        let due = try await scheduler.register(name: "due", expression: "* * * * *") {}
        #expect(await scheduler.job(id: sparse)?.nextRunDate == nil)
        let next = try #require(await scheduler.nextScheduledDate())
        #expect(await scheduler.evaluateDueJobs(at: next) == 1)
        #expect(await scheduler.job(id: due)?.runCount == 1)
        #expect(await scheduler.job(id: sparse)?.runCount == 0)
    }
}

extension CronParserTests {
    @Test("The five-year limit is exclusive and the supplied calendar defines month boundaries")
    func calendarAndHorizon() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let start = try Date("2025-01-01T00:00:00Z", strategy: .iso8601)
        let tuesday = try CronSchedule(expression: "0 0 1 1 2")
        let boundary = try Date("2030-01-01T00:00:00Z", strategy: .iso8601)
        #expect(tuesday.nextDate(after: start, calendar: calendar) == nil)
        #expect(tuesday.nextDate(after: start.addingTimeInterval(1), calendar: calendar) == boundary)

        var islamic = Calendar(identifier: .islamicCivil)
        islamic.timeZone = .gmt
        let first = try #require(islamic.date(from: DateComponents(year: 1446, month: 1, day: 1)))
        let third = try #require(islamic.date(from: DateComponents(year: 1446, month: 3, day: 1)))
        let schedule = try CronSchedule(expression: "0 0 1 3 *")
        #expect(schedule.nextDate(after: first, calendar: islamic) == third)
    }
}
