import AppKit
import CoreTestKit
import ParachuteKit

/// A separate AppKit process. No application other than this child is ever queried or controlled.
@MainActor final class AXFixture {
    static let title = "Parachute latency test"
    static func serve(_ controls: [String: String]) -> Never {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let window = NSWindow(contentRect: NSRect(x: 30, y: 40, width: 240, height: 330),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.title = title
        for (i, name) in controls.values.sorted().enumerated() {
            let control: NSControl
            if name == "Volume" {
                control = NSSlider(value: 0, minValue: 0, maxValue: 100, target: nil, action: nil)
                control.setAccessibilityLabel(name)
            } else {
                control = NSButton(checkboxWithTitle: name, target: nil, action: nil)
            }
            control.frame = NSRect(x: 12, y: 10 + i * 35, width: 210, height: 28)
            window.contentView?.addSubview(control)
        }
        window.orderBack(nil)
        window.makeKey()
        // A crashed/interrupted parent closes stdin. Do not leave the fixture running.
        FileHandle.standardInput.readabilityHandler = { input in
            if input.availableData.isEmpty { exit(0) }
        }
        withExtendedLifetime(window) { app.run() }
        exit(0)
    }

    let child = Process()
    private let lifetime = Pipe()
    private let ax: AXSnapshotter
    private let executor: Executor
    private var index: LocalActionIndex?
    private var reset: LocalOperation?
    private(set) var lastDispatchMs = 0.0

    init() throws {
        guard AXIsProcessTrusted() else { throw Failure.accessibilityRequired }
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        child.arguments = ["--control-fixture"]
        child.standardInput = lifetime
        try child.run()
        let pid = child.processIdentifier
        ax = AXSnapshotter { NSRunningApplication(processIdentifier: pid) }
        executor = Executor(ax: ax)
    }

    enum Failure: Error { case accessibilityRequired, missingControls, resetFailed }

    func prepare() async throws {
        let deadline = HostClock.now() + 3
        repeat {
            if let snap = await ax.snapshot(), snap.pid == child.processIdentifier, snap.windowTitle == Self.title,
               snap.elements.contains(where: { $0.label == "Bold" }) {
                index = LocalActionIndex(snap)
                return
            }
            try await Task.sleep(for: .milliseconds(25))
        } while child.isRunning && HostClock.now() < deadline
        throw Failure.missingControls
    }

    func restore() async throws {
        guard let reset else { return }
        guard child.isRunning, let index, let binding = index.bind(reset),
              await ax.evidence(binding, in: index.snapshot, before: true) == false,
              executor.dispatchLocal(binding) == .success,
              await ax.evidence(binding, in: index.snapshot, before: false) == true else { throw Failure.resetFailed }
        self.reset = nil
    }

    func apply(_ text: String, expectedLabel: String) async -> Bool {
        guard child.isRunning, let index, index.snapshot.pid == child.processIdentifier,
              let recipe = LocalRecipe(text), recipe.steps.count == 1,
              let plan = LocalWorkflow(recipe, in: index), let binding = plan.rebind(0, in: index),
              let target = binding.targets.first, target.label == expectedLabel else { return false }
        let undo: LocalOperation
        switch binding.evidence {
        case .checked(true): undo = .toggle(LocalRecipe.normalize(expectedLabel), false)
        case .number(let v, _) where v == 50: undo = .volume(0)
        default: return false
        }
        guard await ax.evidence(binding, in: index.snapshot, before: true) == false, child.isRunning else { return false }
        let start = HostClock.now()
        let status = executor.dispatchLocal(binding)
        lastDispatchMs = (HostClock.now() - start) * 1000
        guard status == .success || status == .cannotComplete else { return false }
        let deadline = HostClock.now() + 0.18
        repeat {
            if await ax.evidence(binding, in: index.snapshot, before: false) == true {
                reset = undo
                return true
            }
            try? await Task.sleep(for: .milliseconds(16))
        } while HostClock.now() < deadline && child.isRunning
        return false
    }
}
