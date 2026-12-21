import CoreGraphics
import Foundation
import Testing
@testable import ParachuteKit

@Test func checkedStateRequiresAnExplicitValue() {
    for value in ["1", "true", "ON", "checked", "selected"] { #expect(UIElementInfo.checkedState(value) == true) }
    for value in ["0", "false", "OFF", "unchecked"] { #expect(UIElementInfo.checkedState(value) == false) }
    for value in [nil, "", "mixed", "2"] { #expect(UIElementInfo.checkedState(value) == nil) }
}

@Test func actionRoundTrips() throws {
    let req = ActionRequest(id: 7, action: .click(x: 10, y: 20, button: .left, count: 2), expect: "menu opens", label: "Open menu")
    let data = try JSONEncoder().encode(req)
    #expect(try JSONDecoder().decode(ActionRequest.self, from: data) == req)
}
