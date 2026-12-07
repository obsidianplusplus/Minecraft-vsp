import Combine
import SwiftUI
import UIKit
import Metal
import QuartzCore
import GameController

// Steam Link's 2D configuration shell, in a visionOS window.
//
// The other half of the front-door pair. The VR half runs
// in an ImmersiveSpace (KleptonCompositor) and cannot draw anything without an
// authorized session; the shell is what *gets* one — it lists the hosts on the
// LAN, takes the PIN, and hands off. On the host that is `kl_view.c`, SDL3 and
// macOS-only, so none of it was available here.
//
// What a flat guest needs from a frontend is small and kl_mono.h is the whole
// of it: the newest presented frame going out, and a pointer and a keyboard
// coming in. Both cross as plain C, and kl_view.c calls the same two functions,
// so there is one description of "what a click is" rather than a host one and a
// device one that will disagree.
//
// **The frame path is the READBACK, deliberately.** The zero-copy route the
// stereo path takes (kl_glfb's eye MTLTextures, sampled by the compositor)
// depends on eye textures keyed by (eye, stage), and a flat guest has none of
// that: no ovrp, no eye textures, no stages. Its picture is the default
// framebuffer of an EGL window surface. At 1280x800 that is 4 MB a frame — a
// real cost, and the right one to pay for a configuration UI that exists for
// about a minute. Giving it a zero-copy route means backing the window surface
// with an EGLImage-bound MTLTexture, which is the same interop the compositor already
// built for the eye textures and is worth doing when the shell is the thing
// being optimised, not before.

// MARK: - the Metal view

/// A `CAMetalLayer` that samples the guest's readback buffer.
///
/// A UIView rather than a SwiftUI `Canvas` or an `Image`: the frame arrives as
/// raw bytes at up to display rate, and rebuilding a `CGImage` per frame to
/// hand SwiftUI is a copy and a decode that a texture upload does not need.
final class KleptonShellView: UIView {
    override class var layerClass: AnyClass { CAMetalLayer.self }
    private var metalLayer: CAMetalLayer { layer as! CAMetalLayer }

    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private var pipeline: MTLRenderPipelineState?
    private var sampler: MTLSamplerState?
    private var texture: MTLTexture?
    private var texW = 0, texH = 0
    private var lastSerial: UInt32 = 0
    private var link: CADisplayLink?
    private var loggedFirstFrame = false

    // The guest's surface size, as the last frame reported it. The pointer
    // scaling below is the whole reason this is kept: a click has to land where
    // the person aimed it, and the view's points are not the guest's pixels.
    private(set) var guestW = 0, guestH = 0

    init?(frame: CGRect, device: MTLDevice) {
        guard let q = device.makeCommandQueue() else { return nil }
        self.device = device
        self.queue = q
        super.init(frame: frame)

        metalLayer.device = device
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.framebufferOnly = true
        metalLayer.isOpaque = true

        do {
            let lib = try device.makeDefaultLibrary(bundle: .main)
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = lib.makeFunction(name: "shell_v")
            d.fragmentFunction = lib.makeFunction(name: "shell_f")
            d.colorAttachments[0].pixelFormat = .bgra8Unorm
            pipeline = try device.makeRenderPipelineState(descriptor: d)
        } catch {
            NSLog("[shell] pipeline FAILED: \(error)")
        }
        let sd = MTLSamplerDescriptor()
        sd.minFilter = .linear
        sd.magFilter = .linear
        sd.sAddressMode = .clampToEdge
        sd.tAddressMode = .clampToEdge
        sampler = device.makeSamplerState(descriptor: sd)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil, link == nil {
            let l = CADisplayLink(target: self, selector: #selector(tick))
            l.add(to: .main, forMode: .common)
            link = l
        } else if window == nil {
            link?.invalidate()
            link = nil
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // contentScaleFactor, not a screen: visionOS has no UIScreen at all —
        // a window is placed in space and the system decides its backing scale,
        // and there is nothing to ask for a nativeScale.
        let scale = contentScaleFactor
        metalLayer.contentsScale = scale
        metalLayer.drawableSize = CGSize(width: bounds.width * scale,
                                         height: bounds.height * scale)
    }

    @objc private func tick() {
        // Take the frame under kl_mono's lock and let go immediately: the sink
        // that fills it runs INSIDE the guest's frame, so anything held here is
        // guest frame time.
        var rgba: UnsafePointer<UInt8>?
        var w: Int32 = 0, h: Int32 = 0, serial: UInt32 = 0
        guard kl_mono_frame_lock(&rgba, &w, &h, &serial) != 0 else { return }
        defer { kl_mono_frame_unlock() }
        guard let src = rgba, w > 0, h > 0 else { return }

        guestW = Int(w); guestH = Int(h)

        if serial == lastSerial, texture != nil {
            // Nothing new. Still present, because the layer's drawable is not
            // ours to keep and a window that stops presenting goes blank on
            // resize.
            present()
            return
        }
        lastSerial = serial

        if texture == nil || texW != Int(w) || texH != Int(h) {
            let td = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba8Unorm, width: Int(w), height: Int(h), mipmapped: false)
            td.usage = .shaderRead
            td.storageMode = .shared
            texture = device.makeTexture(descriptor: td)
            texW = Int(w); texH = Int(h)
            NSLog("[shell] guest surface \(w)x\(h)")
        }
        guard let tex = texture else { return }
        tex.replace(region: MTLRegionMake2D(0, 0, Int(w), Int(h)),
                    mipmapLevel: 0,
                    withBytes: src,
                    bytesPerRow: Int(w) * 4)
        if !loggedFirstFrame {
            loggedFirstFrame = true
            NSLog("[shell] first guest frame presented (\(w)x\(h))")
        }
        present()
    }

    private func present() {
        guard let pipe = pipeline, let tex = texture, let smp = sampler,
              let drawable = metalLayer.nextDrawable(),
              let cmd = queue.makeCommandBuffer() else { return }

        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = drawable.texture
        rp.colorAttachments[0].loadAction = .clear
        rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1)
        rp.colorAttachments[0].storeAction = .store
        guard let enc = cmd.makeRenderCommandEncoder(descriptor: rp) else { return }
        enc.setRenderPipelineState(pipe)
        enc.setFragmentTexture(tex, index: 0)
        enc.setFragmentSamplerState(smp, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
        cmd.present(drawable)
        cmd.commit()
    }

}

// MARK: - SwiftUI wrapper, and the input half

struct ShellSurface: UIViewRepresentable {
    /// Filled in by makeUIView so the gesture handlers can scale into guest
    /// pixels. A class box because a struct View is recreated constantly.
    final class Box { weak var view: KleptonShellView? }
    let box: Box

    func makeUIView(context: Context) -> UIView {
        guard let device = MTLCreateSystemDefaultDevice(),
              let v = KleptonShellView(frame: .zero, device: device) else {
            NSLog("[shell] no Metal device — the shell window will be empty")
            return UIView()
        }
        box.view = v
        return v
    }

    func updateUIView(_ uiView: UIView, context: Context) {}
}

/// The window's contents while Steam Link's shell is the thing running.
///
/// Pointer and keys go through kl_mono, i.e. the guest's own Android input path
/// (`SDLActivity.onNativeMouse` / `onNativeKeyDown` / `onNativeKeyUp`). Nothing
/// is invented here: we author the Java side, so the events arrive exactly as
/// SDLSurface.onTouch would have sent them and SDL's own Android backend does
/// the translating.
struct ShellWindow: View {
    @State private var box = ShellSurface.Box()
    @State private var typed = ""
    @State private var inputWindowID = UUID()
    @ObservedObject private var padInput = MCWindowedInput.shared
    @Environment(\.scenePhase) private var inputScenePhase
    @State private var showKeyboard = false
    @FocusState private var keyboardFocused: Bool
    // The guest's own surface size once it has presented a frame (build 71):
    // the native guest's flat window is KL_NATIVE_SIZE, 1280x720 by default,
    // where Steam Link's shell was 1280x800. Until the first frame the old
    // shape stands, so the Steam Link shell is unchanged.
    @State private var aspect = CGSize(width: 1280, height: 800)
    private let sizePoll = Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()

    var body: some View {
        ShellSurface(box: box)
            .onAppear {
                guard kl_app_target_is_native() != 0 else { return }
                padInput.window(inputWindowID, active: inputScenePhase == .active && !showKeyboard)
            }
            .onChange(of: inputScenePhase) { _, phase in
                guard kl_app_target_is_native() != 0 else { return }
                padInput.window(inputWindowID, active: phase == .active && !showKeyboard)
            }
            .onChange(of: showKeyboard) { _, open in
                padInput.window(inputWindowID, active: inputScenePhase == .active && !open)
            }
            .onDisappear { padInput.removeWindow(inputWindowID) }
            .overlay { ShellMenuCursor(cursor: padInput.cursor) }
            .overlay(alignment: .top) {
                if kl_app_target_is_native() != 0 {
                    Text(padInput.hint)
                        .font(.caption2)
                        .foregroundStyle(.white)
                        .padding(6)
                        .background(.black.opacity(0.65))
                        .allowsHitTesting(false)
                }
            }
            .aspectRatio(aspect, contentMode: .fit)
            .onReceive(sizePoll) { _ in
                guard let v = box.view, v.guestW > 0, v.guestH > 0 else { return }
                let s = CGSize(width: v.guestW, height: v.guestH)
                if s != aspect { aspect = s }
            }
            // A drag with zero movement is still a tap here, which is what makes
            // one recogniser enough for both: visionOS delivers an indirect
            // pinch as a drag whose location is where the person was looking.
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { g in send(g.location, phase: .down) }
                    .onEnded   { g in send(g.location, phase: .up) }
            )
            .handlesGameControllerEvents(matching: .gamepad)
            .ornament(attachmentAnchor: .scene(.bottom)) {
                HStack {
                    Button("输入文字", systemImage: "keyboard") { typed = ""; showKeyboard = true }
                    Button("暂停 / 返回", systemImage: "pause.fill") { tapKey(256) }
                }.padding(8).glassBackgroundEffect()
            }
            .sheet(isPresented: $showKeyboard) {
                VStack(alignment: .leading, spacing: 18) {
                    Text("游戏文字输入").font(.title.bold())
                    Text("先选中游戏内的输入框，再将文字发送到游戏。").foregroundStyle(.secondary)
                    TextField("输入文字", text: $typed).textFieldStyle(.roundedBorder).focused($keyboardFocused)
                        .onSubmit { commitText() }
                    HStack {
                        Button("取消") { showKeyboard = false }
                        Button("退格") { tapKey(259) }
                        Button("回车") { tapKey(257); showKeyboard = false }
                        Button("发送文字") { commitText() }.buttonStyle(.borderedProminent).disabled(typed.isEmpty)
                    }
                }.padding(28).frame(width: 520).onAppear { keyboardFocused = true }
            }
            .background(.black)
    }

    private enum Phase { case down, up }

    private func send(_ p: CGPoint, phase: Phase) {
        guard let v = box.view, v.guestW > 0, v.guestH > 0 else { return }
        let s = v.bounds.size
        guard s.width > 0, s.height > 0 else { return }
        let x = Float(p.x / s.width) * Float(v.guestW)
        let y = Float(p.y / s.height) * Float(v.guestH)
        switch phase {
        case .down:
            // Hover first, then press. Qt decides what a press lands on from
            // where the pointer already is, so a press with no hover before it
            // is a click the widget under it never sees (measured on the host —
            // the button took its highlight and nothing else).
            kl_mono_pointer(0, KL_MONO_HOVER_MOVE, x, y)
            kl_mono_pointer(Int32(KL_MONO_BTN_PRIMARY), KL_MONO_DOWN, x, y)
        case .up:
            kl_mono_pointer(0, KL_MONO_UP, x, y)
        }
    }

    private func commitText() {
        let characters = Array(typed.unicodeScalars.prefix(1024))
        showKeyboard = false
        Task { @MainActor in
            // Let the game consume long text pastes without filling the input ring.
            for (index, scalar) in characters.enumerated() {
                if index % 12 == 0 { try? await Task.sleep(for: .milliseconds(35)) }
                guard kl_app_native_windowed_ready() != 0 else { break }
                vsp_insert_character(scalar.value)
            }
        }
    }

    private func tapKey(_ key: Int32) {
        kl_app_native_windowed_key(key, 1)
        kl_app_native_windowed_key(key, 0)
    }
}

private struct ShellMenuCursor: View {
    @ObservedObject var cursor: MCMenuCursor
    var body: some View {
        if let point = cursor.position {
            GeometryReader { geometry in
                ZStack {
                    Circle().stroke(.black, lineWidth: 5)
                    Circle().stroke(.white, lineWidth: 2)
                    Circle().fill(.white).frame(width: 3, height: 3)
                }
                .frame(width: 15, height: 15)
                .position(x: point.x * geometry.size.width, y: point.y * geometry.size.height)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}
