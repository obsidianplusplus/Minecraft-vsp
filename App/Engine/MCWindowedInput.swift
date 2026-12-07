import Combine
import Foundation

struct MCWindowedPadSample {
    var leftX: Double = 0, leftY: Double = 0
    var rightX: Double = 0, rightY: Double = 0
    var dpadX: Double = 0, dpadY: Double = 0
    var jump = false, inventory = false, pause = false
    var sprint = false, sneak = false, dropItem = false
    var attack = false, use = false, previousSlot = false, nextSlot = false
}

enum MCPadDirection: Int32 { case right = 262, left = 263, down = 264, up = 265 }
enum MCPadMenuAction: Equatable { case move(MCPadDirection), select, back, previous, next }

struct MCPadMenuState {
    private var direction: MCPadDirection?
    private var untilRepeat = 0.0
    private var previous = MCWindowedPadSample()

    mutating func synchronize(with sample: MCWindowedPadSample) {
        previous = sample
        direction = heading(sample)
        untilRepeat = 0.38
    }

    private func heading(_ s: MCWindowedPadSample) -> MCPadDirection? {
        let dpad = abs(s.dpadX) > 0.45 || abs(s.dpadY) > 0.45
        let x = dpad ? s.dpadX : s.leftX, y = dpad ? s.dpadY : s.leftY
        guard x.isFinite, y.isFinite else { return nil }
        let next: MCPadDirection = abs(x) > abs(y) ? (x > 0 ? .right : .left) : (y > 0 ? .up : .down)
        return max(abs(x), abs(y)) >= (direction == next ? 0.30 : 0.52) ? next : nil
    }

    mutating func step(_ s: MCWindowedPadSample, dt: Double) -> [MCPadMenuAction] {
        var actions: [MCPadMenuAction] = []
        let next = heading(s)
        if next != direction {
            direction = next
            untilRepeat = 0.38
            if let next { actions.append(.move(next)) }
        } else if let next {
            untilRepeat -= MCWindowedPadState.limitedDelta(dt)
            if untilRepeat <= 0 { actions.append(.move(next)); untilRepeat = 0.115 }
        }
        if s.jump && !previous.jump { actions.append(.select) }
        if s.pause && !previous.pause { actions.append(.back) }
        if s.previousSlot && !previous.previousSlot { actions.append(.previous) }
        if s.nextSlot && !previous.nextSlot { actions.append(.next) }
        previous = s
        return actions
    }
}

enum MCWindowedPadEvent: Equatable {
    case key(Int32, Bool), button(Int32, Bool)
    case move(Double, Double), scroll(Double)
}

struct MCWindowedPadState {
    private(set) var keys = Set<Int32>()
    private(set) var buttons = Set<Int32>()
    private var previousSlot = false, nextSlot = false
    private var menu = MCPadMenuState()
    private var menuNeedsFocus = true
    private var lastGrabbed: Bool?
    private var suppressed = MCWindowedPadSample()
    private var suppressMovement = false

    mutating func synchronize(with sample: MCWindowedPadSample, grabbed: Bool) {
        lastGrabbed = grabbed
        suppressed = sample
        suppressMovement = true
        menu.synchronize(with: sample)
    }

    static func limitedDelta(_ dt: Double) -> Double {
        dt.isFinite ? max(0, min(0.05, dt)) : 0
    }
    private func axis(_ value: Double, key: Int32) -> Bool {
        value.isFinite && value > (keys.contains(key) ? 0.18 : 0.28)
    }
    private func look(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        let v = min(1, abs(value))
        guard v > 0.18 else { return 0 }
        return (value < 0 ? -1 : 1) * pow((v - 0.18) / 0.82, 1.5)
    }

    mutating func step(_ raw: MCWindowedPadSample, dt: Double, grabbed: Bool,
                       lookScale: Double = 1, invertY: Bool = false) -> [MCWindowedPadEvent] {
        var result: [MCWindowedPadEvent] = []
        if let lastGrabbed, lastGrabbed != grabbed {
            result = release()
            synchronize(with: raw, grabbed: grabbed)
        }
        lastGrabbed = grabbed
        var s = raw
        for control in [\MCWindowedPadSample.jump, \.pause, \.attack, \.use, \.inventory, \.dropItem, \.nextSlot, \.previousSlot, \.sprint, \.sneak] {
            if !raw[keyPath: control] { suppressed[keyPath: control] = false }
            if suppressed[keyPath: control] { s[keyPath: control] = false }
        }
        if max(abs(s.leftX), abs(s.leftY), abs(s.dpadX), abs(s.dpadY)) < 0.25 { suppressMovement = false }
        if suppressMovement { s.leftX = 0; s.leftY = 0; s.dpadX = 0; s.dpadY = 0 }

        if grabbed {
            let wants: [(Int32, Bool)] = [
                (87, axis(s.leftY, key: 87)), (83, axis(-s.leftY, key: 83)),
                (65, axis(-s.leftX, key: 65)), (68, axis(s.leftX, key: 68)),
                (32, s.jump), (69, s.inventory), (256, s.pause),
                (341, s.sprint), (340, s.sneak), (81, s.dropItem)
            ]
            for (key, down) in wants where down != keys.contains(key) {
                if down { keys.insert(key) } else { keys.remove(key) }
                result.append(.key(key, down))
            }
            let slot = (s.previousSlot && !previousSlot ? 1.0 : 0) - (s.nextSlot && !nextSlot ? 1.0 : 0)
            if slot != 0 { result.append(.scroll(slot)) }
        } else {
            for action in menu.step(s, dt: dt) {
                let key: Int32 = switch action {
                case .move(let direction): menuNeedsFocus ? 258 : direction.rawValue
                case .select: 257 // GLFW_KEY_ENTER
                case .back: 256 // GLFW_KEY_ESCAPE
                case .previous: menuNeedsFocus ? 258 : MCPadDirection.up.rawValue
                case .next: 258 // Tab also reaches controls without a spatial neighbour.
                }
                // Use vanilla's Tab to establish a visible focus after mouse input.
                if menuNeedsFocus && action == .select { result += [.key(258, true), .key(258, false)] }
                menuNeedsFocus = false
                result.append(.key(key, true))
                result.append(.key(key, false))
            }
        }
        previousSlot = s.previousSlot
        nextSlot = s.nextSlot
        let speed = grabbed ? 900 * max(0.25, min(2, lookScale)) : 700
        let dx = look(s.rightX) * speed * Self.limitedDelta(dt)
        let dy = (grabbed && invertY ? 1.0 : -1.0) * look(s.rightY) * speed * Self.limitedDelta(dt)
        if dx != 0 || dy != 0 { result.append(.move(dx, dy)); menuNeedsFocus = true }
        for (button, down): (Int32, Bool) in [(0, s.attack), (1, s.use)] where down != buttons.contains(button) {
            if down { buttons.insert(button) } else { buttons.remove(button) }
            result.append(.button(button, down))
            if down { menuNeedsFocus = true }
        }
        return result
    }

    mutating func release() -> [MCWindowedPadEvent] {
        let out = keys.sorted().map { MCWindowedPadEvent.key($0, false) }
            + buttons.sorted().map { MCWindowedPadEvent.button($0, false) }
        self = Self()
        return out
    }
}

#if canImport(GameController)
import GameController

extension MCWindowedPadSample {
    init(gamepad: GCExtendedGamepad) {
        self.init()
        self.leftX = Double(gamepad.leftThumbstick.xAxis.value)
        self.leftY = Double(gamepad.leftThumbstick.yAxis.value)
        self.rightX = Double(gamepad.rightThumbstick.xAxis.value)
        self.rightY = Double(gamepad.rightThumbstick.yAxis.value)
        self.sprint = gamepad.leftThumbstickButton?.isPressed == true
        self.sneak = gamepad.rightThumbstickButton?.isPressed == true
        self.dropItem = gamepad.buttonX.isPressed
        self.jump = gamepad.buttonA.isPressed
        self.inventory = gamepad.buttonY.isPressed
        self.pause = gamepad.buttonB.isPressed || gamepad.buttonMenu.isPressed
        self.attack = gamepad.rightTrigger.isPressed
        self.use = gamepad.leftTrigger.isPressed
        self.previousSlot = gamepad.leftShoulder.isPressed
        self.nextSlot = gamepad.rightShoulder.isPressed
        dpadX = Double(gamepad.dpad.xAxis.value)
        dpadY = Double(gamepad.dpad.yAxis.value)
    }
}
#endif

#if os(visionOS)
import SwiftUI

// Only borrow gameplay buttons that have system bindings. Restore the exact
// preference on disconnect or whenever the window gives control back to visionOS.
@MainActor
final class MCGamepadGestures {
    private var held: [(GCControllerElement, GCControllerElement.SystemGestureState)] = []

    func claim(_ pad: GCExtendedGamepad?, gameplay: Bool = false) {
        restore()
        guard let pad else { return }
        var controls: [GCControllerElement] = [pad.buttonMenu, pad.buttonA, pad.buttonB, pad.leftShoulder,
                                               pad.rightShoulder, pad.dpad, pad.leftThumbstick]
        if gameplay {
            controls += [pad.rightThumbstick, pad.buttonX, pad.buttonY, pad.leftTrigger, pad.rightTrigger]
            controls += [pad.leftThumbstickButton, pad.rightThumbstickButton].compactMap { $0 }
        }
        for element in controls where element.isBoundToSystemGesture {
            held.append((element, element.preferredSystemGestureState))
            element.preferredSystemGestureState = .disabled
        }
    }
    func restore() {
        for (element, state) in held { element.preferredSystemGestureState = state }
        held.removeAll()
    }
}

@MainActor
final class MCMenuCursor: ObservableObject {
    @Published var position: CGPoint?
}

// One input owner for all windows, with no immersive compositor or ARKit
// session. Inactive/removed windows, disconnects and game exit all release
// held state before the next owner can send anything.
@MainActor
final class MCWindowedInput: ObservableObject {
    static let shared = MCWindowedInput()
    @Published private(set) var controllerName: String?
    let cursor = MCMenuCursor()
    @Published private(set) var inWorld = false
    private var pointerActive = false
    private let gestures = MCGamepadGestures()
    @AppStorage("gamepad.lookScale") private var lookScale: Double = 1
    @AppStorage("gamepad.invertY") private var invertY = false
    private var windows: [UUID: Bool] = [:]
    private var timer: Timer?
    private var observers: [NSObjectProtocol] = []
    private weak var controller: GCController?
    private var state = MCWindowedPadState()
    private var previousTime: TimeInterval?
    private var sending = false

    var hint: String {
        controllerName == nil
            ? "连接 Xbox 手柄后即可操作，捏合可选择菜单项。"
            : inWorld ? "左摇杆移动 · 右摇杆视角 · A 跳跃 · Y 背包 · RT 挖掘 · LT 使用 · 菜单键暂停"
                      : "左摇杆或十字键选项 · A 确认 · B 返回 · 右摇杆指针 · RT 点击"
    }

    private init() {
        let center = NotificationCenter.default
        for name in [Notification.Name.GCControllerDidConnect, .GCControllerDidDisconnect] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                let disconnected = notification.name == .GCControllerDidDisconnect
                    ? (notification.object as? GCController).map(ObjectIdentifier.init) : nil
                Task { @MainActor in self?.chooseController(excluding: disconnected) }
            })
        }
    }

    func window(_ id: UUID, active: Bool) {
        windows[id] = active
        if !active { release(force: true) }
        updatePump()
    }
    func removeWindow(_ id: UUID) {
        windows.removeValue(forKey: id)
        release(force: true)
        updatePump()
    }
    private func updatePump() {
        guard windows.values.contains(true) else {
            timer?.invalidate(); timer = nil
            release(force: true)
            gestures.restore()
            controller = nil
            controllerName = nil
            return
        }
        guard timer == nil else { return }
        chooseController()
        previousTime = nil
        let t = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        timer = t
        RunLoop.main.add(t, forMode: .common)
    }
    private func chooseController(excluding disconnected: ObjectIdentifier? = nil) {
        guard windows.values.contains(true) else { return }
        let candidates = GCController.controllers().filter {
            if ObjectIdentifier($0) == disconnected { return false }
            guard $0.extendedGamepad != nil else { return false }
            if #available(visionOS 26.0, *), $0.productCategory == GCProductCategorySpatialController { return false }
            let name = ($0.vendorName ?? "").lowercased()
            return !name.contains("psvr2") && !name.contains("ps vr2")
        }
        if let controller, candidates.contains(where: { $0 === controller }) { return }
        release()
        controller = candidates.first
        gestures.claim(controller?.extendedGamepad, gameplay: true)
        controllerName = controller?.vendorName ?? (controller == nil ? nil : "Game controller")
    }
    private func tick() {
        guard windows.values.contains(true), kl_app_native_windowed_ready() != 0,
              let gamepad = controller?.extendedGamepad else {
            if sending { release() }
            return
        }
        let initial = !sending
        sending = true
        let now = ProcessInfo.processInfo.systemUptime
        let dt = previousTime.map { now - $0 } ?? (1.0 / 60.0)
        previousTime = now
        // Resume after a delayed main thread with releases, rather than a
        // backlog of look or held inputs from before focus was lost.
        if dt > 0.25 { release(); previousTime = now; return }
        let sample = MCWindowedPadSample(gamepad: gamepad)
        let mode = kl_app_native_windowed_cursor_mode()
        // Both shims start at zero until the game first explicitly grabs or releases the cursor.
        let grabbed = mode == 0x34003 // GLFW_CURSOR_DISABLED, including SDL relative mouse mode.
        if initial { state.synchronize(with: sample, grabbed: grabbed) }
        if inWorld != grabbed { inWorld = grabbed }
        for event in state.step(sample, dt: dt, grabbed: grabbed,
                                lookScale: lookScale, invertY: invertY) {
            send(event)
            switch event {
            case .move, .button(_, true): pointerActive = !grabbed
            case .key(_, true): pointerActive = false
            default: break
            }
        }
        var x = 0.0, y = 0.0
        let position = !grabbed && pointerActive && kl_app_native_windowed_pointer_fraction(&x, &y) != 0 ? CGPoint(x: x, y: y) : nil
        if cursor.position != position { cursor.position = position }
    }
    private func send(_ event: MCWindowedPadEvent) {
        switch event {
        case let .key(key, down): kl_app_native_windowed_key(key, down ? 1 : 0)
        case let .button(button, down): kl_app_native_windowed_button(button, down ? 1 : 0)
        case let .move(x, y): kl_app_native_windowed_move(x, y)
        case let .scroll(y): kl_app_native_windowed_scroll(y)
        }
    }
    private func release(force: Bool = false) {
        for event in state.release() { send(event) }
        if sending || force { kl_app_native_windowed_release_all() }
        sending = false
        pointerActive = false
        if cursor.position != nil { cursor.position = nil }
        previousTime = nil
    }
}
@MainActor
private final class LauncherControllerSampler {
    private var navigation = MCPadMenuState()
    private weak var controller: GCController?
    private let gestures = MCGamepadGestures()
    private var lastTime: TimeInterval?

    func actions() -> [MCPadMenuAction] {
        let available = GCController.controllers().filter {
            $0.extendedGamepad != nil && $0.productCategory != GCProductCategorySpatialController
        }
        let current = controller.flatMap { previous in available.first { $0 === previous } } ?? available.first
        guard let current, let gamepad = current.extendedGamepad else { reset(); return [] }
        let now = ProcessInfo.processInfo.systemUptime
        let sample = MCWindowedPadSample(gamepad: gamepad)
        let delta = lastTime.map { now - $0 }
        lastTime = now
        if controller !== current || delta == nil || (delta ?? 0) > 0.25 {
            if controller !== current { gestures.claim(gamepad); controller = current }
            navigation.synchronize(with: sample)
            return []
        }
        return navigation.step(sample, dt: delta ?? 0)
    }

    func reset() {
        gestures.restore()
        controller = nil
        lastTime = nil
        navigation = MCPadMenuState()
    }
}

// Sheets and system authentication continue to use their own input contexts.
struct LauncherPadInput: ViewModifier {
    let active: Bool
    let exclusive: Bool
    let perform: (MCPadMenuAction) -> Void
    @Environment(\.scenePhase) private var scenePhase
    @State private var sampler = LauncherControllerSampler()
    private var enabled: Bool { active && scenePhase == .active }

    func body(content: Content) -> some View {
        content
            .handlesGameControllerEvents(matching: enabled ? .gamepad : [], withOptions: .receivesEventsInView(!exclusive))
            .task(id: enabled) {
                guard enabled else { return }
                defer { sampler.reset() }
                while !Task.isCancelled {
                    for action in sampler.actions() { perform(action) }
                    try? await Task.sleep(for: .milliseconds(22))
                }
            }
    }
}
#endif
