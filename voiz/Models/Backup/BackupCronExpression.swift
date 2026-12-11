import Foundation

nonisolated enum BackupCronParseError: Error, LocalizedError, Equatable, Sendable {
    case invalidFieldCount(Int)
    case emptyField(String)
    case invalidStep(String)
    case invalidRange(String)
    case invalidToken(String)
    case outOfBounds(token: String, min: Int, max: Int)

    var errorDescription: String? {
        switch self {
        case .invalidFieldCount(let count):
            return String(localized: "A expressão cron deve ter exatamente 5 campos (minuto hora dia mês dia-da-semana); encontrados \(count).")
        case .emptyField(let field):
            return String(localized: "Campo cron vazio: \(field).")
        case .invalidStep(let token):
            return String(localized: "Passo cron inválido: \(token).")
        case .invalidRange(let token):
            return String(localized: "Intervalo cron inválido: \(token).")
        case .invalidToken(let token):
            return String(localized: "Valor cron inválido: \(token).")
        case .outOfBounds(let token, let min, let max):
            return String(localized: "Valor cron fora da faixa (\(min)–\(max)): \(token).")
        }
    }
}

/// Standard 5-field cron expression (`minute hour day-of-month month day-of-week`)
/// supporting `@hourly`, `@daily`, `@midnight`, `@weekly`, `@monthly`, lists, ranges, steps,
/// named months (`JAN`–`DEC`) and weekdays (`SUN`–`SAT`, with `0` and `7` both representing Sunday).
nonisolated struct BackupCronExpression: Equatable, Sendable {
    struct Field: Equatable, Sendable {
        let values: Set<Int>
        let isWildcard: Bool
    }

    let rawExpression: String
    let minute: Field
    let hour: Field
    let dayOfMonth: Field
    let month: Field
    let dayOfWeek: Field

    private static let monthAliases: [String: Int] = [
        "jan": 1, "feb": 2, "mar": 3, "apr": 4, "may": 5, "jun": 6,
        "jul": 7, "aug": 8, "sep": 9, "oct": 10, "nov": 11, "dec": 12
    ]

    private static let weekdayAliases: [String: Int] = [
        "sun": 0, "mon": 1, "tue": 2, "wed": 3, "thu": 4, "fri": 5, "sat": 6
    ]

    static func parse(_ raw: String) throws -> BackupCronExpression {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let expanded: String
        switch trimmed.lowercased() {
        case "@hourly": expanded = "0 * * * *"
        case "@daily", "@midnight": expanded = "0 0 * * *"
        case "@weekly": expanded = "0 0 * * 0"
        case "@monthly": expanded = "0 0 1 * *"
        default: expanded = trimmed
        }

        let parts = expanded.split(whereSeparator: \.isWhitespace).map(String.init)
        guard parts.count == 5 else {
            throw BackupCronParseError.invalidFieldCount(parts.count)
        }

        let minute = try parseField(parts[0], min: 0, max: 59, aliases: [:], normalizeSunday: false)
        let hour = try parseField(parts[1], min: 0, max: 23, aliases: [:], normalizeSunday: false)
        let dom = try parseField(parts[2], min: 1, max: 31, aliases: [:], normalizeSunday: false)
        let month = try parseField(parts[3], min: 1, max: 12, aliases: monthAliases, normalizeSunday: false)
        let dow = try parseField(parts[4], min: 0, max: 7, aliases: weekdayAliases, normalizeSunday: true)

        return BackupCronExpression(
            rawExpression: trimmed,
            minute: minute,
            hour: hour,
            dayOfMonth: dom,
            month: month,
            dayOfWeek: dow
        )
    }

    private static func parseField(
        _ raw: String,
        min: Int,
        max: Int,
        aliases: [String: Int],
        normalizeSunday: Bool
    ) throws -> Field {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw BackupCronParseError.emptyField(raw) }
        let isWildcard = trimmed == "*"
        var result = Set<Int>()

        for token in trimmed.split(separator: ",", omittingEmptySubsequences: false).map(String.init) {
            guard !token.isEmpty else { throw BackupCronParseError.invalidToken(raw) }
            let stepParts = token.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            guard stepParts.count <= 2 else { throw BackupCronParseError.invalidStep(token) }

            let step: Int
            if stepParts.count == 2 {
                guard let parsedStep = Int(stepParts[1]), parsedStep > 0 else {
                    throw BackupCronParseError.invalidStep(token)
                }
                step = parsedStep
            } else {
                step = 1
            }

            let base = stepParts[0]
            let rangeStart: Int
            let rangeEnd: Int

            if base == "*" {
                rangeStart = min
                rangeEnd = max
            } else if base.contains("-") {
                let bounds = base.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
                guard bounds.count == 2 else { throw BackupCronParseError.invalidRange(token) }
                rangeStart = try parseAtom(bounds[0], min: min, max: max, aliases: aliases)
                rangeEnd = try parseAtom(bounds[1], min: min, max: max, aliases: aliases)
                guard rangeStart <= rangeEnd else { throw BackupCronParseError.invalidRange(token) }
            } else {
                let single = try parseAtom(base, min: min, max: max, aliases: aliases)
                rangeStart = single
                rangeEnd = stepParts.count == 2 ? max : single
            }

            for value in stride(from: rangeStart, through: rangeEnd, by: step) {
                let normalized = (normalizeSunday && value == 7) ? 0 : value
                result.insert(normalized)
            }
        }

        guard !result.isEmpty else { throw BackupCronParseError.invalidToken(raw) }
        return Field(values: result, isWildcard: isWildcard)
    }

    private static func parseAtom(_ raw: String, min: Int, max: Int, aliases: [String: Int]) throws -> Int {
        let lower = raw.lowercased()
        let number: Int
        if let mapped = aliases[lower] {
            number = mapped
        } else if let parsed = Int(lower) {
            number = parsed
        } else {
            throw BackupCronParseError.invalidToken(raw)
        }
        guard (min...max).contains(number) else {
            throw BackupCronParseError.outOfBounds(token: raw, min: min, max: max)
        }
        return number
    }

    func matches(_ date: Date, calendar: Calendar = .current) -> Bool {
        let components = calendar.dateComponents([.minute, .hour, .day, .month, .weekday], from: date)
        guard let minuteValue = components.minute,
              let hourValue = components.hour,
              let dayValue = components.day,
              let monthValue = components.month,
              let weekdayValue = components.weekday else {
            return false
        }
        let cronWeekday = weekdayValue - 1 // Calendar Sunday=1..Saturday=7 -> Cron 0..6
        guard minute.values.contains(minuteValue),
              hour.values.contains(hourValue),
              month.values.contains(monthValue) else {
            return false
        }
        return matchesDay(dayValue: dayValue, cronWeekday: cronWeekday)
    }

    private func matchesDay(dayValue: Int, cronWeekday: Int) -> Bool {
        let domMatches = dayOfMonth.values.contains(dayValue)
        let dowMatches = dayOfWeek.values.contains(cronWeekday)
        // Standard Vixie cron semantics: when both DOM and DOW are restricted, match either.
        if !dayOfMonth.isWildcard && !dayOfWeek.isWildcard {
            return domMatches || dowMatches
        }
        return domMatches && dowMatches
    }

    /// Computes the next matching minute strictly after `date` (truncated to the start of the minute).
    func nextRunDate(after date: Date, calendar: Calendar = .current, maxSearchYears: Int = 4) -> Date? {
        let minuteFloor = floorToMinute(date, calendar: calendar)
        guard var candidate = calendar.date(byAdding: .minute, value: 1, to: minuteFloor) else {
            return nil
        }

        let startYear = calendar.component(.year, from: candidate)
        let maxYear = startYear + max(1, maxSearchYears)
        let sortedMonths = month.values.sorted()
        let sortedHours = hour.values.sorted()
        let sortedMinutes = minute.values.sorted()

        while true {
            let comps = calendar.dateComponents([.year, .month, .day, .hour, .minute, .weekday], from: candidate)
            guard let year = comps.year, year <= maxYear,
                  let curMonth = comps.month,
                  let curDay = comps.day,
                  let curHour = comps.hour,
                  let curMinute = comps.minute,
                  let weekday = comps.weekday else {
                return nil
            }

            if !month.values.contains(curMonth) {
                if let nextMonth = sortedMonths.first(where: { $0 > curMonth }) {
                    guard let jumped = makeDate(year: year, month: nextMonth, day: 1, hour: 0, minute: 0, calendar: calendar) else {
                        return nil
                    }
                    candidate = jumped
                } else {
                    guard let nextMonth = sortedMonths.first,
                          let jumped = makeDate(year: year + 1, month: nextMonth, day: 1, hour: 0, minute: 0, calendar: calendar) else {
                        return nil
                    }
                    candidate = jumped
                }
                continue
            }

            let cronWeekday = weekday - 1
            if !matchesDay(dayValue: curDay, cronWeekday: cronWeekday) {
                guard let startOfDay = calendar.date(bySettingHour: 0, minute: 0, second: 0, of: candidate),
                      let nextDay = calendar.date(byAdding: .day, value: 1, to: startOfDay) else {
                    return nil
                }
                candidate = nextDay
                continue
            }

            if !hour.values.contains(curHour) {
                if let nextHour = sortedHours.first(where: { $0 > curHour }) {
                    guard let firstMin = sortedMinutes.first,
                          let jumped = makeDate(year: year, month: curMonth, day: curDay, hour: nextHour, minute: firstMin, calendar: calendar) else {
                        return nil
                    }
                    candidate = jumped
                } else {
                    guard let startOfDay = calendar.date(bySettingHour: 0, minute: 0, second: 0, of: candidate),
                          let nextDay = calendar.date(byAdding: .day, value: 1, to: startOfDay) else {
                        return nil
                    }
                    candidate = nextDay
                }
                continue
            }

            if !minute.values.contains(curMinute) {
                if let nextMinute = sortedMinutes.first(where: { $0 > curMinute }) {
                    guard let jumped = makeDate(year: year, month: curMonth, day: curDay, hour: curHour, minute: nextMinute, calendar: calendar) else {
                        return nil
                    }
                    candidate = jumped
                } else {
                    guard let startOfHour = makeDate(year: year, month: curMonth, day: curDay, hour: curHour, minute: 0, calendar: calendar),
                          let nextHourDate = calendar.date(byAdding: .hour, value: 1, to: startOfHour) else {
                        return nil
                    }
                    candidate = nextHourDate
                }
                continue
            }

            return candidate
        }
    }

    func nextRunDates(after date: Date, count: Int, calendar: Calendar = .current) -> [Date] {
        guard count > 0 else { return [] }
        var results: [Date] = []
        var cursor = date
        for _ in 0..<count {
            guard let next = nextRunDate(after: cursor, calendar: calendar) else { break }
            results.append(next)
            cursor = next
        }
        return results
    }

    /// Unified next run calculation across all `CloudBackupScheduleMode` cases.
    static func nextRunDate(
        for schedule: CloudBackupSchedule,
        after date: Date,
        lastRunAt: Date?,
        calendar: Calendar = .current
    ) -> Date? {
        switch schedule.mode {
        case .manual:
            return nil
        case .interval:
            let interval = TimeInterval(schedule.clampedIntervalMinutes * 60)
            guard let lastRunAt else { return date }
            let target = lastRunAt.addingTimeInterval(interval)
            return target <= date ? date : target
        case .daily:
            let hour = schedule.clampedDailyHour
            let minute = schedule.clampedDailyMinute
            let expr = try? BackupCronExpression.parse("\(minute) \(hour) * * *")
            return expr?.nextRunDate(after: date, calendar: calendar)
        case .weekly:
            let hour = schedule.clampedDailyHour
            let minute = schedule.clampedDailyMinute
            let cronDays = schedule.normalizedWeeklyDays.map { String($0 - 1) }.joined(separator: ",")
            let expr = try? BackupCronExpression.parse("\(minute) \(hour) * * \(cronDays)")
            return expr?.nextRunDate(after: date, calendar: calendar)
        case .cron:
            guard let expr = try? BackupCronExpression.parse(schedule.cronExpression) else { return nil }
            return expr.nextRunDate(after: date, calendar: calendar)
        }
    }

    private func floorToMinute(_ date: Date, calendar: Calendar) -> Date {
        let comps = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        return calendar.date(from: comps) ?? date
    }

    private func makeDate(year: Int, month: Int, day: Int, hour: Int, minute: Int, calendar: Calendar) -> Date? {
        var comps = DateComponents()
        comps.year = year
        comps.month = month
        comps.day = day
        comps.hour = hour
        comps.minute = minute
        comps.second = 0
        return calendar.date(from: comps)
    }
}
