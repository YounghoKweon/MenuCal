import Contacts
import EventKit
import Foundation
import SwiftUI
import Synchronization
import Testing
@testable import MenuCal

nonisolated private final class RecordingEventSource: EventDataSource, Sendable {
    struct Reads {
        var windows: [Range<Date>] = []
        var contacts = 0
        var ranOnMain = false
        var onNextQuery: (@Sendable () -> Void)?
        var calendarAccess: EKAuthorizationStatus = .fullAccess
        var contactAccess: CNAuthorizationStatus = .authorized
    }

    let reads = Mutex(Reads())
    var calendarAccess: EKAuthorizationStatus { reads.withLock { $0.calendarAccess } }
    var contactAccess: CNAuthorizationStatus { reads.withLock { $0.contactAccess } }

    func events(in range: Range<Date>) -> [DayEvent] {
        let (number, onQuery) = reads.withLock { reads in
            reads.ranOnMain = reads.ranOnMain || Thread.isMainThread
            reads.windows.append(range)
            let onQuery = reads.onNextQuery
            reads.onNextQuery = nil
            return (reads.windows.count, onQuery)
        }
        onQuery?()
        let date = range.lowerBound
        return [DayEvent(id: "event-\(number)", title: "일정 \(number)", start: date,
                         isAllDay: true, calendarTitle: "", color: .blue)]
    }

    func contactDates() -> [ContactDate] {
        let count = reads.withLock { reads in
            reads.ranOnMain = reads.ranOnMain || Thread.isMainThread
            reads.contacts += 1
            return reads.contacts
        }
        let today = Calendar.current.dateComponents([.month, .day], from: Date())
        return [ContactDate(name: "연락처 \(count)", label: "기념일", date: today)]
    }
}

private func afterNotificationDelivery() async {
    await withCheckedContinuation { continuation in
        DispatchQueue.main.async { continuation.resume() }
    }
}

@Test func 같은_달을_열거나_돌아오면_이미_읽은_일정을_쓴다() async throws {
    let source = RecordingEventSource()
    let service = EventService(lookaheadDays: 7, lookbackDays: 3, reader: EventReader(source: source))
    await service.refreshTask?.value
    let now = Date()
    let original = service.byDay
    #expect(source.reads.withLock { $0.windows.count } == 3)

    service.focusCalendar(on: now)
    await service.refreshTask?.value
    #expect(source.reads.withLock { $0.windows.count } == 3)

    let next = try #require(Calendar.current.date(byAdding: .month, value: 1, to: now))
    service.focusCalendar(on: next)
    await service.refreshTask?.value
    #expect(source.reads.withLock { $0.windows.count } == 4)
    service.focusCalendar(on: now)
    await service.refreshTask?.value
    #expect(source.reads.withLock { $0.windows.count } == 4)
    #expect(source.reads.withLock { $0.contacts } == 1)
    #expect(service.byDay.mapValues { $0.map(\.id) } == original.mapValues { $0.map(\.id) })
}

@Test func 변경_알림은_바뀐_저장소만_다시_읽는다() async {
    let source = RecordingEventSource()
    let center = NotificationCenter()
    let service = EventService(lookaheadDays: 7, lookbackDays: 3, reader: EventReader(source: source),
                               notificationCenter: center)
    await service.refreshTask?.value
    #expect(service.upcoming.contains { $0.title == "연락처 1 기념일" })

    center.post(name: .EKEventStoreChanged, object: nil)
    await afterNotificationDelivery()
    await service.refreshTask?.value
    #expect(source.reads.withLock { $0.windows.count } == 6)
    #expect(source.reads.withLock { $0.contacts } == 1)
    #expect(service.upcoming.contains { $0.id == "event-4" })

    await Task.detached { center.post(name: .CNContactStoreDidChange, object: nil) }.value
    await afterNotificationDelivery()
    await service.refreshTask?.value
    #expect(source.reads.withLock { $0.contacts } == 2)
    #expect(source.reads.withLock { $0.windows.count } == 6)
    #expect(service.upcoming.contains { $0.title == "연락처 2 기념일" })
    #expect(!service.upcoming.contains { $0.title == "연락처 1 기념일" })
    #expect(!source.reads.withLock { $0.ranOnMain })
}

@Test func 갱신이_막혀도_기존_일정을_읽고_다른_달로_이동한다() async throws {
    let source = RecordingEventSource()
    let service = EventService(lookaheadDays: 7, lookbackDays: 3, reader: EventReader(source: source))
    await service.refreshTask?.value
    let previous = service.upcoming.map(\.id)
    let started = DispatchSemaphore(value: 0)
    let resume = DispatchSemaphore(value: 0)
    source.reads.withLock { reads in
        reads.onNextQuery = {
            started.signal()
            #expect(resume.wait(timeout: .now() + 5) == .success)
        }
    }
    service.refresh()
    let didStart = await withCheckedContinuation { continuation in
        DispatchQueue.global().async {
            continuation.resume(returning: started.wait(timeout: .now() + 5) == .success)
        }
    }
    try #require(didStart)
    #expect(service.upcoming.map(\.id) == previous)
    let later = try #require(Calendar.current.date(byAdding: .month, value: 8, to: Date()))
    service.focusCalendar(on: later)
    resume.signal()
    await service.refreshTask?.value
    let anchor = try #require(CalendarView.cal.dateInterval(of: .month, for: later)?.start)
    let start = try #require(Calendar.current.date(byAdding: .month, value: -2, to: anchor))
    #expect(service.byDay[DayKey(date: start, calendar: .current)] != nil)
    #expect(!source.reads.withLock { $0.ranOnMain })
}

@Test func 조회_기간을_바꾸면_해당_기간만_읽고_어제_조회한_일정으로_오늘_알림을_켜지_않는다() async throws {
    let source = RecordingEventSource()
    let service = EventService(lookaheadDays: 7, lookbackDays: 3, reader: EventReader(source: source))
    await service.refreshTask?.value
    let today = Date()
    let tomorrow = try #require(Calendar.current.date(byAdding: .day, value: 1, to: today))
    #expect(service.hasUpcoming(on: today))
    #expect(!service.hasUpcoming(on: tomorrow))
    service.setLookahead(14)
    await service.refreshTask?.value
    #expect(source.reads.withLock { $0.windows.count } == 4)
    service.setLookback(0)
    await service.refreshTask?.value
    #expect(service.recent.isEmpty)
    #expect(source.reads.withLock { $0.windows.count } == 4)
    #expect(source.reads.withLock { $0.contacts } == 1)
}

@Test func 권한이_바뀌면_보관한_일정도_접근_범위에_맞춘다() async {
    let source = RecordingEventSource()
    let service = EventService(lookaheadDays: 7, lookbackDays: 3, reader: EventReader(source: source))
    await service.refreshTask?.value
    source.reads.withLock { $0.contactAccess = .denied }
    service.refresh()
    await service.refreshTask?.value
    #expect(!service.upcoming.isEmpty)
    #expect(!service.upcoming.contains { $0.title.hasSuffix("기념일") })
    source.reads.withLock { $0.calendarAccess = .denied }
    service.refresh()
    await service.refreshTask?.value
    #expect(service.authState == .denied)
    #expect(service.upcoming.isEmpty && service.recent.isEmpty && service.byDay.isEmpty)
    source.reads.withLock {
        $0.calendarAccess = .fullAccess
        $0.contactAccess = .authorized
    }
    service.refresh()
    await service.refreshTask?.value
    #expect(service.authState == .authorized)
    #expect(service.upcoming.contains { $0.title == "연락처 2 기념일" })
}
