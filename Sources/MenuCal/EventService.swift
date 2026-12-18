import Contacts
import EventKit
import SwiftUI
import Combine

/// 팝오버·달력에 표시할 이벤트의 경량 스냅샷 (EKEvent는 non-Sendable이라 즉시 변환)
nonisolated struct DayEvent: Identifiable {
    let id: String
    let title: String
    let start: Date
    let isAllDay: Bool
    let calendarTitle: String
    let color: Color
}

extension [DayEvent] {
    /// 제목과 시작 시각이 같은 일정은 처음 것 하나만 남긴다.
    /// 연락처 카드가 중복되면 생일 캘린더가 카드마다 일정을 만들고, 그 일정들은 ID가 서로 다르다.
    nonisolated func mergingDuplicates() -> [DayEvent] {
        var seen = Set<String>()
        return filter { e in
            seen.insert("\(e.title)@\(e.start.timeIntervalSince1970)").inserted
        }
    }
}

/// EventKit 래퍼: macOS 캘린더(구글 계정 연동 포함)에서 이벤트를 읽어온다.
/// Google 캘린더는 시스템 설정 > 인터넷 계정에 Google 계정을 추가하면 함께 보인다.
final class EventService: ObservableObject {
    nonisolated enum AuthState {
        case loading, notDetermined, denied, authorized
    }

    @Published private var snapshot = EventSnapshot()
    var authState: AuthState { snapshot.authState }
    var upcoming: [DayEvent] { snapshot.upcoming }
    var recent: [DayEvent] { snapshot.recent }
    var byDay: [DayKey: [DayEvent]] { snapshot.byDay }
    func hasUpcoming(on date: Date) -> Bool {
        !upcoming.isEmpty && snapshot.day == Calendar.current.startOfDay(for: date)
    }

    private let reader: EventReader
    private var request: EventReadRequest
    private var changes: AnyCancellable?
    private var requestedContactAccess = false
    private(set) var refreshTask: Task<Void, Never>?

    init(lookaheadDays: Int, lookbackDays: Int, reader: EventReader = EventReader(),
         notificationCenter: NotificationCenter = .default) {
        self.reader = reader
        request = EventReadRequest(month: CalendarView.firstOfMonth(Date()),
                                   lookaheadDays: lookaheadDays, lookbackDays: lookbackDays)
        changes = notificationCenter.publisher(for: .EKEventStoreChanged)
            .merge(with: notificationCenter.publisher(for: .CNContactStoreDidChange))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] notification in
                if notification.name == .CNContactStoreDidChange {
                    self?.contactsChanged()
                } else {
                    self?.refresh()
                }
            }
        scheduleRead()
    }

    func requestAccess() {
        Task {
            if (try? await EKEventStore().requestFullAccessToEvents()) == true {
                refresh()
            } else {
                refreshTask?.cancel()
                snapshot = EventSnapshot(authState: .denied)
            }
        }
    }

    private func requestContactAccess() {
        guard !requestedContactAccess else { return }
        requestedContactAccess = true
        Task {
            if (try? await CNContactStore().requestAccess(for: .contacts)) == true {
                contactsChanged()
            }
        }
    }

    func setLookahead(_ days: Int) {
        let days = max(1, days)
        guard request.lookaheadDays != days else { return }
        request.lookaheadDays = days
        scheduleRead()
    }

    func setLookback(_ days: Int) {
        let days = max(0, days)
        guard request.lookbackDays != days else { return }
        request.lookbackDays = days
        scheduleRead()
    }

    func focusCalendar(on month: Date) {
        let start = CalendarView.firstOfMonth(month)
        guard request.month != start else { return }
        request.month = start
        scheduleRead()
    }

    func refresh() {
        request.calendarRevision += 1
        scheduleRead()
    }

    private func contactsChanged() {
        request.contactRevision += 1
        scheduleRead()
    }

    private func scheduleRead() {
        refreshTask?.cancel()
        refreshTask = Task { [reader, request, weak self] in
            guard !Task.isCancelled, let result = await reader.read(request), !Task.isCancelled,
                  let self else { return }
            snapshot = result
            if result.needsContactAccess { requestContactAccess() }
        }
    }

    /// 시스템 설정의 캘린더 개인정보 보호 화면 열기 (거부 상태 안내용)
    static func openPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars") {
            NSWorkspace.shared.open(url)
        }
    }
}
