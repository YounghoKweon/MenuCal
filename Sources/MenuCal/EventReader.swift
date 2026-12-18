import Contacts
import EventKit
import SwiftUI

nonisolated protocol EventDataSource {
    var calendarAccess: EKAuthorizationStatus { get }
    var contactAccess: CNAuthorizationStatus { get }
    func events(in range: Range<Date>) -> [DayEvent]
    func contactDates() -> [ContactDate]
}

nonisolated private final class SystemEventDataSource: EventDataSource {
    private lazy var store = EKEventStore()
    private lazy var contacts = CNContactStore()

    var calendarAccess: EKAuthorizationStatus { EKEventStore.authorizationStatus(for: .event) }
    var contactAccess: CNAuthorizationStatus { CNContactStore.authorizationStatus(for: .contacts) }

    func contactDates() -> [ContactDate] { ContactDate.load(from: contacts) }

    func events(in range: Range<Date>) -> [DayEvent] {
        let predicate = store.predicateForEvents(withStart: range.lowerBound, end: range.upperBound, calendars: nil)
        return store.events(matching: predicate).map { event in
            let color = event.calendar?.color.map { Color(nsColor: $0) } ?? .accentColor
            // 반복 일정은 eventIdentifier를 공유하므로 발생 시각까지 ID에 포함한다.
            return DayEvent(id: (event.eventIdentifier ?? UUID().uuidString) + "@\(event.startDate.timeIntervalSince1970)",
                            title: event.title ?? "(제목 없음)", start: event.startDate,
                            isAllDay: event.isAllDay, calendarTitle: event.calendar?.title ?? "", color: color)
        }
    }
}

nonisolated struct EventReadRequest {
    var month: Date
    var lookaheadDays: Int
    var lookbackDays: Int
    var calendarRevision = 0
    var contactRevision = 0
}

nonisolated struct EventSnapshot {
    var authState: EventService.AuthState = .loading
    var day: Date?
    var upcoming: [DayEvent] = []
    var recent: [DayEvent] = []
    var byDay: [DayKey: [DayEvent]] = [:]
    var needsContactAccess = false
}

/// 시스템 저장소와 조회 캐시는 이 액터만 사용한다. UI에는 값으로 복사한 일정만 전달한다.
actor EventReader {
    private final class CachedEvents {
        let events: [DayEvent]
        init(_ events: [DayEvent]) { self.events = events }
    }

    private let source: any EventDataSource
    private let windows = NSCache<NSDateInterval, CachedEvents>()
    private var calendarRevision: Int?
    private var contactRevision: Int?
    private var contactAccess: CNAuthorizationStatus?
    private var contacts: [ContactDate] = []

    init(source: sending any EventDataSource = SystemEventDataSource()) {
        self.source = source
        windows.countLimit = 24
    }

    func read(_ request: EventReadRequest) -> EventSnapshot? {
        guard !Task.isCancelled else { return nil }
        let access = source.calendarAccess
        guard access == .fullAccess else {
            windows.removeAllObjects()
            contacts = []
            contactRevision = nil
            return EventSnapshot(authState: access == .notDetermined ? .notDetermined : .denied)
        }
        if calendarRevision != request.calendarRevision {
            windows.removeAllObjects()
            calendarRevision = request.calendarRevision
        }
        let authorization = source.contactAccess
        if contactRevision != request.contactRevision || contactAccess != authorization {
            switch authorization {
            case .authorized, .limited: contacts = source.contactDates()
            default: contacts = []
            }
            contactRevision = request.contactRevision
            contactAccess = authorization
        }

        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        var result = EventSnapshot(authState: .authorized, day: today, needsContactAccess: authorization == .notDetermined)
        if let end = cal.date(byAdding: .day, value: request.lookaheadDays, to: today) {
            result.upcoming = events(from: today, to: end, calendar: cal)
        }
        if request.lookbackDays > 0, let start = cal.date(byAdding: .day, value: -request.lookbackDays, to: today) {
            result.recent = events(from: start, to: today, calendar: cal)
                .filter { $0.start < today }
                .sorted { $0.start > $1.start }
        }
        if let start = cal.date(byAdding: .month, value: -2, to: request.month),
           let end = cal.date(byAdding: .month, value: 2, to: request.month) {
            result.byDay = Dictionary(grouping: events(from: start, to: end, calendar: cal)) {
                DayKey(date: $0.start, calendar: cal)
            }
        }
        return result
    }

    private func events(from start: Date, to end: Date, calendar: Calendar) -> [DayEvent] {
        guard start < end else { return [] }
        let key = DateInterval(start: start, end: end) as NSDateInterval
        let stored: [DayEvent]
        if let cached = windows.object(forKey: key) {
            stored = cached.events
        } else {
            stored = source.events(in: start..<end)
            windows.setObject(CachedEvents(stored), forKey: key)
        }
        return (stored + contacts.occurrences(from: start, to: end, calendar: calendar))
            .sorted { $0.start < $1.start }
            .mergingDuplicates()
    }
}
