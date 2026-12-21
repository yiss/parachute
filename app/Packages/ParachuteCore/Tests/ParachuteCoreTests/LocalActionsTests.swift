import CoreTestKit
import Foundation
import ParachuteKit
import Testing

@Suite struct LocalActionsTests {
    func element(_ id: String, _ label: String, _ role: String = "Button", value: String? = nil) -> UIElementInfo {
        UIElementInfo(id: id, role: role, label: label, value: value, frame: CGRect(x: 10, y: 10, width: 100, height: 35),
                      enabled: true, focused: false)
    }

    func window(_ elements: [UIElementInfo], truncated: Bool = false) -> AXSnapshot {
        var s = AXSnapshot(timestamp: .now, app: "Finder", bundleID: "com.apple.finder", pid: 5,
                           windowTitle: "Test", windowFrame: CGRect(x: 0, y: 0, width: 800, height: 600),
                           elements: elements, truncated: truncated)
        s.windowID = "w1"
        return s
    }

    @Test func nativeUniqueUnobstructedTargetsOnly() throws {
        let a = element("a1", "Pause")
        var disabled = a; disabled.enabled = false
        var missingWindow = window([a]); missingWindow.windowID = nil
        let ok = try #require(LocalActionIndex(window([a])).bind(.media("pause")))
        #expect(ok.action == .press(id: "a1"))
        #expect(ok.matches(label: "Play", value: nil, selected: nil))
        #expect(!ok.matches(label: "Pause", value: nil, selected: nil))
        for s in [missingWindow, window([a], truncated: true), window([disabled]), window([element("v1", "Pause")]),
                  window([a, element("a2", "Pause")]), window([a, element("a2", "Play")]),
                  window([a, element("a2", "Export", "Sheet")]), window([a, element("a3", "", "SecureTextField")])] {
            #expect(LocalActionIndex(s).bind(.media("pause")) == nil)
        }
    }

    @Test func exactRequestsAndCorrections() {
        #expect(LocalActionIndex(window([element("a6", "Unmute")])).bind(.media("unmute")) == nil)
        for text in ["Pause then send", "Pause…", "Don't pause", "Pause?", "press Play and share", "", "volume 135%",
                     "Delete", "enable purchases", "turn on dark mode, actually cancel", "set volume to 12", "select Rose and Rose"] {
            #expect(LocalRecipe(text) == nil, "\(text)")
        }
        #expect(LocalRecipe("Please click Pause.")?.steps == [.media("pause")])
        #expect(LocalRecipe("Switch to the Messages tab")?.steps == [.tab("messages")])
        #expect(LocalRecipe("Set volume to 20% then turn on subtitles")?.steps == [.volume(20), .toggle("subtitles", true)])
        #expect(LocalRecipe("Show me where Share is.")?.steps == [.point("share")])
    }

    @Test func symbolicRecipesRebindAndCheckValues() throws {
        let a = element("a1", "Word Wrap", "CheckBox", value: "0")
        var slider = element("a2", "Volume", "Slider", value: "20")
        slider.range = ValueRange(min: 10, max: 110, value: 20)
        let index = LocalActionIndex(window([a, slider]))
        let op = try #require(LocalRecipe("Enable word wrap")?.steps.first)
        let toggle = try #require(index.bind(op))
        #expect(toggle.matches(label: a.label, value: "1", selected: nil))
        #expect(!toggle.matches(label: a.label, value: nil, selected: nil))
        let set = try #require(index.bind(.volume(30)))
        #expect(set.matches(label: slider.label, value: "40", selected: nil))
        #expect(!set.matches(label: slider.label, value: "30", selected: nil))
        #expect(LocalActionIndex(window([slider])).bind(op) == nil)
        var replacement = a; replacement.id = "a5"
        #expect(LocalActionIndex(window([replacement])).bind(op)?.targets.first?.id == "a5")
    }

    @Test func tabsAndSelection() throws {
        let a = element("a1", "Rose", "File"), b = element("a2", "Birch", "File")
        let r = try #require(LocalRecipe("Select Birch and Rose")?.steps.first)
        #expect(LocalActionIndex(window([a,b])).bind(r)?.action == .select(ids: ["a2", "a1"]))
        #expect(LocalActionIndex(window([a])).bind(r) == nil)
        var s = window([a,b]); s.bundleID = "other"
        #expect(LocalActionIndex(s).bind(r) == nil)
        let tabs = LocalActionIndex(window([element("a1", "One", "Tab", value: "selected"), element("a2", "Two", "Tab", value: "0")]))
        #expect(tabs.bind(.tab("next tab"))?.targets.first?.id == "a2")
        #expect(tabs.bind(.tab("previous tab")) == nil)
    }

    @Test func rankerCanOnlySuggestAndRefusesUncertainLanguage() {
        let ranker = IntentRanker.shared
        for phrase in ["Don't mute", "stop", "mute and unmute", "show me how to play", "pause?", "play unknown", "mute the microphone"] {
            #expect(ranker.predict(phrase) == nil)
        }
        #expect(ranker.predict("Please resume the movie now")?.name == "play")
        #expect(LocalRecipe("Please resume the movie now") == nil)
    }

    @Test func workflowIsBoundToWindowPageAndControlIdentity() throws {
        let bold = element("a1", "Bold", "CheckBox", value: "0")
        let italic = element("a2", "Italic", "Switch", value: "0")
        var s = window([bold, italic])
        let recipe = try #require(LocalRecipe("Enable bold then enable italic"))
        let plan = try #require(LocalWorkflow(recipe, in: LocalActionIndex(s)))
        #expect(LocalWorkflow(recipe, in: LocalActionIndex(window([bold]))) == nil)
        s.elements[0].value = "1"
        #expect(plan.rebind(1, in: LocalActionIndex(s))?.targets.first?.id == "a2")
        s.elements[1].id = "a3"
        #expect(plan.rebind(1, in: LocalActionIndex(s)) == nil)
        s.elements[1] = italic; s.windowID = "another"
        #expect(plan.rebind(1, in: LocalActionIndex(s)) == nil)
        s.windowID = "w1"; s.url = "https://example.org/new"
        #expect(plan.rebind(1, in: LocalActionIndex(s)) == nil)
        s.url = nil; s.elements.append(element("a4", "Menu", "Menu"))
        #expect(plan.rebind(1, in: LocalActionIndex(s)) == nil)
    }
}
