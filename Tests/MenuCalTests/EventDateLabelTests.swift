import SwiftUI
import Testing
@testable import MenuCal

@Test(arguments: ["12/22(화)", "12/30(수)", "7/8(수)", "오늘"])
func 일정_날짜는_요일까지_잘리지_않고_한_줄에_표시된다(_ label: String) {
    let proposal = CGSize(width: 44, height: 110)
    let singleLine = Text(label).font(.caption2.weight(.semibold)).fixedSize()
    let expected = NSHostingController(rootView: singleLine).sizeThatFits(in: proposal)
    let actual = NSHostingController(rootView: EventDateLabel(text: label)).sizeThatFits(in: proposal)

    #expect(actual.height == expected.height)
    #expect(actual.width == max(44, expected.width))
}
