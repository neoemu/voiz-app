import Foundation
import Testing

@Suite("BackupCronExpression — parsing, Vixie semantics and nextRunDate")
struct BackupCronExpressionTests {
    private static var utcCalendar: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        return cal
    }

    private func utcDate(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
        var comps = DateComponents()
        comps.year = year
        comps.month = month
        comps.day = day
        comps.hour = hour
        comps.minute = minute
        comps.second = 0
        return Self.utcCalendar.date(from: comps)!
    }

    @Test("Suporta shorthands, intervalos, listas, faixas e nomes")
    func parsesValidExpressions() throws {
        let hourly = try BackupCronExpression.parse("@hourly")
        #expect(hourly.minute.values == [0])
        #expect(hourly.hour.values == Set(0...23))

        let daily = try BackupCronExpression.parse("@daily")
        #expect(daily.minute.values == [0])
        #expect(daily.hour.values == [0])

        let midnight = try BackupCronExpression.parse("@midnight")
        #expect(midnight.minute == daily.minute)
        #expect(midnight.hour == daily.hour)
        #expect(midnight.dayOfMonth == daily.dayOfMonth)
        #expect(midnight.month == daily.month)
        #expect(midnight.dayOfWeek == daily.dayOfWeek)

        let weekly = try BackupCronExpression.parse("@weekly")
        #expect(weekly.dayOfWeek.values == [0])

        let monthly = try BackupCronExpression.parse("@monthly")
        #expect(monthly.dayOfMonth.values == [1])

        let step = try BackupCronExpression.parse("*/15 9-17/2 1,15 JAN,DEC MON-FRI")
        #expect(step.minute.values == [0, 15, 30, 45])
        #expect(step.hour.values == [9, 11, 13, 15, 17])
        #expect(step.dayOfMonth.values == [1, 15])
        #expect(step.month.values == [1, 12])
        #expect(step.dayOfWeek.values == [1, 2, 3, 4, 5])

        let sundaySeven = try BackupCronExpression.parse("0 12 * * 7")
        #expect(sundaySeven.dayOfWeek.values == [0])
    }

    @Test("Rejeita expressões cron inválidas com erro tipado")
    func rejectsInvalidExpressions() {
        let invalidCases = [
            "",
            "* * *",
            "* * * * * *",
            "60 * * * *",
            "* 24 * * *",
            "* * 0 * *",
            "* * * 13 *",
            "*/0 * * * *",
            "5-2 * * * *",
            "abc * * * *"
        ]
        for raw in invalidCases {
            #expect(throws: BackupCronParseError.self) {
                _ = try BackupCronExpression.parse(raw)
            }
        }
    }

    @Test("Calcula próxima execução atravessando meia-noite, fim de mês e ano bissexto")
    func calculatesNextRunAcrossBoundaries() throws {
        let cal = Self.utcCalendar

        // Midnight rollover
        let nightly = try BackupCronExpression.parse("30 2 * * *")
        let beforeMidnight = utcDate(2026, 5, 10, 23, 45)
        #expect(nightly.nextRunDate(after: beforeMidnight, calendar: cal) == utcDate(2026, 5, 11, 2, 30))

        // Month rollover
        let firstOfMonth = try BackupCronExpression.parse("0 8 1 * *")
        let endOfApril = utcDate(2026, 4, 30, 12, 0)
        #expect(firstOfMonth.nextRunDate(after: endOfApril, calendar: cal) == utcDate(2026, 5, 1, 8, 0))

        // Leap day: from 2026-03-01, next Feb 29 is 2028-02-29
        let leapDay = try BackupCronExpression.parse("0 0 29 2 *")
        let afterMarch2026 = utcDate(2026, 3, 1, 0, 0)
        #expect(leapDay.nextRunDate(after: afterMarch2026, calendar: cal) == utcDate(2028, 2, 29, 0, 0))

        // Impossible date: Feb 31 returns nil without looping forever
        let feb31 = try BackupCronExpression.parse("0 0 31 2 *")
        #expect(feb31.nextRunDate(after: afterMarch2026, calendar: cal) == nil)
    }

    @Test("Respeita semântica Vixie OR quando DOM e DOW são restritos")
    func enforcesVixieDOMAndDOWSemantics() throws {
        let cal = Self.utcCalendar
        // 15th of month OR Monday (weekday 1)
        let expr = try BackupCronExpression.parse("0 10 15 * 1")
        // 2026-06-15 is a Monday; 2026-06-08 is a Monday; 2026-07-15 is a Wednesday
        let june7 = utcDate(2026, 6, 7, 12, 0)
        let next3 = expr.nextRunDates(after: june7, count: 3, calendar: cal)
        #expect(next3 == [
            utcDate(2026, 6, 8, 10, 0),
            utcDate(2026, 6, 15, 10, 0),
            utcDate(2026, 6, 22, 10, 0)
        ])
    }

    @Test("Calcula próxima execução para todos os modos de CloudBackupSchedule")
    func computesUnifiedScheduleNextRunDates() {
        let cal = Self.utcCalendar
        let now = utcDate(2026, 6, 10, 14, 0)

        var manual = CloudBackupSchedule(mode: .manual)
        #expect(BackupCronExpression.nextRunDate(for: manual, after: now, lastRunAt: nil, calendar: cal) == nil)
        manual.mode = .interval
        manual.intervalMinutes = 30
        let last = utcDate(2026, 6, 10, 13, 45)
        #expect(BackupCronExpression.nextRunDate(for: manual, after: now, lastRunAt: last, calendar: cal) == utcDate(2026, 6, 10, 14, 15))
        #expect(BackupCronExpression.nextRunDate(for: manual, after: now, lastRunAt: utcDate(2026, 6, 10, 12, 0), calendar: cal) == now)

        let daily = CloudBackupSchedule(mode: .daily, dailyHour: 22, dailyMinute: 15)
        #expect(BackupCronExpression.nextRunDate(for: daily, after: now, lastRunAt: nil, calendar: cal) == utcDate(2026, 6, 10, 22, 15))

        // 2026-06-10 is Wednesday (Calendar weekday 4); next Friday is weekday 6 (2026-06-12)
        let weekly = CloudBackupSchedule(mode: .weekly, dailyHour: 9, dailyMinute: 0, weeklyDays: [6])
        #expect(BackupCronExpression.nextRunDate(for: weekly, after: now, lastRunAt: nil, calendar: cal) == utcDate(2026, 6, 12, 9, 0))

        let cron = CloudBackupSchedule(mode: .cron, cronExpression: "*/30 * * * *")
        #expect(BackupCronExpression.nextRunDate(for: cron, after: now, lastRunAt: nil, calendar: cal) == utcDate(2026, 6, 10, 14, 30))
    }
}
