import SwiftUI

struct StillPreparationFailure: Error, Sendable { let message: String }

@MainActor @Observable
final class StillStore {
    enum Surface: Sendable { case nowPlaying, playerBar, artistBanner }
    typealias Factory = @Sendable () -> Result<EngineController, StillPreparationFailure>
    private(set) var engine: EngineController?
    private(set) var scenes: [ScenePresentation] = []
    private(set) var selected: String
    private(set) var errorMessage: String?
    private(set) var isPreparing = false
    private(set) var paletteRevision: UInt64 = 0
    private(set) var modulation: StillModulationInput?
    @ObservationIgnored private var modulationDeadline: TimeInterval = 0
    var supportsModulation: Bool { scenes.first(where: { $0.id == selected })?.supportsModulation == true }
    var isModulated: Bool { supportsModulation && modulation != nil && ProcessInfo.processInfo.systemUptime < modulationDeadline }
    @ObservationIgnored private var stopped = false
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var preparation: Task<Void, Never>?
    @ObservationIgnored private let factory: Factory
    @ObservationIgnored private let surface: Surface
    private var palette: [[Float]]?
    // A missing cover is neutral. Auvra never releases into a scene preset.
    var displayPalette: [[Float]] { palette ?? [[0.16,0.16,0.16],[0.22,0.22,0.22],[0.12,0.12,0.12]] }
    var hasPalette: Bool { palette != nil }


    init(surface: Surface = .nowPlaying, factory: Factory? = nil) {
        self.surface = surface
        selected = surface == .artistBanner ? "frost" : "liquid"
        self.factory = factory ?? {
            let controller = EngineController(quality: surface == .nowPlaying ? 0 : 1)
            if let message = controller.initializationError { return .failure(StillPreparationFailure(message: message)) }
            return .success(controller)
        }
    }

    /// Device creation stays off MainActor. Navigation and playback do not depend on it.
    func prepare() {
        guard !stopped, engine == nil, !isPreparing, errorMessage == nil else { return }
        generation &+= 1
        let token = generation
        let factory = self.factory
        isPreparing = true
        preparation = Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated, operation: factory).value
            guard let self, generation == token, !Task.isCancelled else { return }
            preparation = nil; isPreparing = false
            switch result {
            case .failure(let error): errorMessage = error.message
            case .success(let controller):
                controller.onError = { [weak self] message in
                    Task { @MainActor in self?.fail(message, generation: token) }
                }
                scenes = controller.sceneCatalog().scenes
                guard controller.selectScene(selected) else {
                    errorMessage = "The background could not be loaded."
                    return
                }
                if selected == "liquid" {
                    controller.setParameters(LiquidLighting.parameters(compact: surface == .playerBar))
                } else if surface == .artistBanner, selected == "frost" {
                    controller.setParameters([
                        ("frost.brightness", 1.25), ("frost.diffusion", 0.78), ("frost.grain", 0.14),
                        ("frost.light1.x", 0.16), ("frost.light1.y", 0.38), ("frost.light1.width", 1.2), ("frost.light1.rotation", 0),
                        ("frost.light2.x", 0.54), ("frost.light2.y", 0.65), ("frost.light2.width", 1.2), ("frost.light2.rotation", 0),
                        ("frost.light3.x", 0.87), ("frost.light3.y", 0.37), ("frost.light3.width", 1.2), ("frost.light3.power", 0.72)
                    ])
                }
                // Seed the pending palette before publishing a renderable engine.
                applyPalette(to: controller)
                controller.updateModulation(modulation, expiresAt: modulationDeadline)
                engine = controller
            }
        }
    }
    func retry() {
        guard !stopped else { return }
        generation &+= 1
        preparation?.cancel(); preparation = nil
        engine = nil; errorMessage = nil; isPreparing = false
        prepare()
    }
    func shutdown() async {
        modulation = nil; modulationDeadline = 0
        stopped = true; generation &+= 1
        preparation?.cancel(); preparation = nil; isPreparing = false
        let controller = engine; engine = nil
        if let controller {
            await withCheckedContinuation { continuation in controller.close { continuation.resume() } }
        }
    }
    deinit { preparation?.cancel() }
    private func fail(_ message: String, generation token: UInt64) {
        guard generation == token else { return }
        errorMessage = message; engine = nil; isPreparing = false
    }
    func select(_ scene: String) {
        if engine?.selectScene(scene) == true { selected = scene }
    }
    func setModulation(_ input: StillModulationInput?) {
        guard !stopped else { return }
        modulation = input; modulationDeadline = ProcessInfo.processInfo.systemUptime + 0.3
        engine?.updateModulation(input, expiresAt: modulationDeadline)
    }
    func setPalette(_ value: [[Float]]?) {
        guard value == nil || value?.count == 3 && value!.allSatisfy({ $0.count == 3 && $0.allSatisfy { $0.isFinite && (0...1).contains($0) } }) else { return }
        guard palette != value else { return }
        palette = value; applyPalette(); paletteRevision &+= 1
    }
    private func applyPalette(to controller: EngineController? = nil) {
        let controller = controller ?? engine
        controller?.configureAmbientSmoothing(colorSeconds: 0.85, attackSeconds: 0.08, releaseSeconds: 0.45, transformSeconds: 0.85)
        controller?.updateAmbient(colors: displayPalette.map { ($0[0], $0[1], $0[2]) })
    }
}

/// Normalized centers, with radii measured against the short side of the canvas.
/// Keep the middle clear for artwork. The short player bar needs wider pools of light.
enum LiquidLighting {
    static func parameters(compact: Bool) -> [(String, Float)] {
        var values: [(String, Float)] = [
            ("liquid.drops", 5), ("liquid.lights", 6), ("liquid.motion", 0.62),
            ("liquid.fusion", 0.52), ("liquid.refraction", 0.76), ("liquid.depth", 0.36),
            ("liquid.crown", 0.62), ("liquid.waves", 0.24), ("liquid.bursts", 0.14),
            ("liquid.grain", 0.22), ("liquid.mirror", 0.48)
        ]
        func drop(_ slot: Int, x: Float, y: Float, radius: Float, stretch: Float,
                  angle: Float, speed: Float, drift: Float, response: Float, wake: Float) {
            let id = "liquid.drop\(slot)."
            values += [
                (id + "x", x), (id + "y", y), (id + "size", radius),
                (id + "stretch", stretch), (id + "angle", angle), (id + "diagonal", 1),
                (id + "rate", speed), (id + "drift", drift), (id + "response", response),
                (id + "contour", 0.09), (id + "flow", 0.16), (id + "wake", wake),
                (id + "propagation", 0.8), (id + "pulse", 0.42)
            ]
        }
        func lamp(_ slot: Int, x: Float, y: Float, size: Float, width: Float,
                  angle: Float, power: Float, speed: Float, diffusion: Float, response: Float) {
            let id = "liquid.light\(slot)."
            values += [
                (id + "x", x), (id + "y", y), (id + "size", compact ? 1.15 : size),
                (id + "width", compact ? 0.86 : width), (id + "angle", compact ? angle * 0.22 : angle),
                (id + "power", power), (id + "rate", speed), (id + "diffusion", diffusion),
                (id + "response", response), (id + "drift", 0.68), (id + "sweep", 0.012),
                (id + "flag", 0.16), (id + "split", 0), (id + "oval", 0.52), (id + "height", 1)
            ]
        }
        drop(1, x: 0.16, y: compact ? 0.17 : 0.39, radius: compact ? 0.46 : 0.151, stretch: 1.13,
             angle: -36, speed: 0.84, drift: 0.92, response: 0.48, wake: 0.42)
        drop(2, x: 0.82, y: compact ? 0.86 : 0.58, radius: compact ? 0.44 : 0.127, stretch: 1.09,
             angle: 28, speed: 1.10, drift: 0.86, response: 0.62, wake: 0.32)
        drop(3, x: compact ? 0.61 : 0.72, y: 0.17, radius: compact ? 0.31 : 0.064, stretch: 1.08,
             angle: 16, speed: 1.32, drift: 1, response: 0.72, wake: 0.18)
        drop(4, x: compact ? 0.38 : 0.26, y: 0.71, radius: compact ? 0.26 : 0.046, stretch: 1.06,
             angle: -12, speed: 1.48, drift: 0.98, response: 0.81, wake: 0.12)
        drop(5, x: 0.94, y: 0.31, radius: compact ? 0.13 : 0.032, stretch: 1.04,
             angle: -26, speed: 1.16, drift: 0.90, response: 0.68, wake: 0.08)
        // Each palette entry drives a pair of independently moving lamps.
        lamp(1, x: 0.10, y: 0.25, size: 0.47, width: 0.46, angle: -36, power: 1.16, speed: 0.94, diffusion: 0.38, response: 0.55)
        lamp(2, x: 0.89, y: 0.66, size: 0.41, width: 0.54, angle: 28, power: 1.04, speed: 1.12, diffusion: 0.32, response: 0.64)
        lamp(3, x: 0.42, y: 0.60, size: 0.86, width: 1.12, angle: -18, power: 0.45, speed: 0.62, diffusion: 0.92, response: 0.28)
        lamp(4, x: 0.74, y: 0.12, size: 0.38, width: 0.38, angle: 24, power: 0.84, speed: 1.26, diffusion: 0.27, response: 0.48)
        lamp(5, x: 0.26, y: 0.74, size: 0.32, width: 0.66, angle: 12, power: 0.78, speed: 0.86, diffusion: 0.53, response: 0.44)
        lamp(6, x: 0.58, y: 0.33, size: 0.54, width: 0.62, angle: -30, power: 0.55, speed: 0.74, diffusion: 0.65, response: 0.36)
        return values
    }
}

struct StillView: View {
    let still: StillStore
    var compact = false
    var allowsNeutralPalette = false
    @AppStorage("AuvraAnimateSpaces") private var animateSpaces = true
    @AppStorage("AuvraStillFrameRate") private var frameRate = 60
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        Group {
            if shouldPrepare, let engine = still.engine {
                let tone = still.displayPalette[0]
                let placeholder = CGColor(srgbRed: CGFloat(tone[0]), green: CGFloat(tone[1]), blue: CGFloat(tone[2]), alpha: 1)
                MetalCanvas(engine: engine, frameRatePreference: compact ? 30 : (frameRate == 0 ? 0 : 60), powerPolicy: 0,
                            activity: {}, becameInactive: {}, contentRevision: still.paletteRevision, placeholderColor: placeholder)
                    .id(ObjectIdentifier(engine)).accessibilityHidden(true)
            } else {
                let colors = still.displayPalette.map { Color(red: Double($0[0]), green: Double($0[1]), blue: Double($0[2])) }
                Group {
                    if compact {
                        ZStack {
                            ForEach(colors.indices, id: \.self) { index in
                                RadialGradient(colors: [colors[index], .clear],
                                               center: UnitPoint(x: 0.15 + Double(index) * 0.35, y: index == 1 ? 0.8 : 0.2),
                                               startRadius: 12, endRadius: 220)
                            }
                        }
                    } else {
                        LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing)
                    }
                }.id(still.paletteRevision).transition(.opacity).accessibilityHidden(true)
            }
        }.animation(reduceMotion ? nil : .easeInOut(duration: 0.85), value: still.paletteRevision)
            .onChange(of: shouldPrepare, initial: true) { _, ready in if ready { still.prepare() } }
    }

    private var shouldPrepare: Bool {
        animateSpaces && !reduceMotion && (!compact || allowsNeutralPalette || still.hasPalette)
    }
}
