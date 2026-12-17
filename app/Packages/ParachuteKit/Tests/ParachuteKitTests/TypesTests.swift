import CoreGraphics
import Foundation
import Testing
@testable import ParachuteKit

@Test func actionRoundTrips() throws {
    let req = ActionRequest(id: 7, action: .click(x: 10, y: 20, button: .left, count: 2), expect: "menu opens", label: "Open menu")
    let data = try JSONEncoder().encode(req)
    #expect(try JSONDecoder().decode(ActionRequest.self, from: data) == req)
}
