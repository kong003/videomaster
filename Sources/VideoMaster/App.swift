import SwiftUI
import AppKit

@main
struct VideoMasterApp: App {
    @StateObject private var model = AppModel()

    init() {
        NSApplication.shared.setActivationPolicy(.regular)
        if let path = ProcessInfo.processInfo.environment["VIDEOMASTER_RENDER"] {
            Task { @MainActor in await VideoMasterApp.renderTest(URL(fileURLWithPath: path), out: ProcessInfo.processInfo.environment["VIDEOMASTER_OUT"] ?? "/tmp/tl.png"); exit(0) }
        }
        if let path = ProcessInfo.processInfo.environment["VIDEOMASTER_NORMALIZE"] {
            let env = ProcessInfo.processInfo.environment
            Task {
                await VideoMasterApp.normalizeTest(URL(fileURLWithPath: path), out: URL(fileURLWithPath: env["VIDEOMASTER_OUT"] ?? "/tmp/normalized.mov"),
                                                   target: Double(env["VIDEOMASTER_TARGET"] ?? "") ?? -14,
                                                   truePeak: Double(env["VIDEOMASTER_TP"] ?? "") ?? -1)
                exit(0)
            }
        }
        if let path = ProcessInfo.processInfo.environment["VIDEOMASTER_SELFTEST"] {
            Task { await VideoMasterApp.selfTest(URL(fileURLWithPath: path)); exit(0) }
        }
    }

    var body: some Scene {
        // Ein einziges Fenster: alle Ansichten teilen sich ein AppModel. Mit WindowGroup öffnete
        // jedes „Öffnen mit…“ / jeder Neustart mit Datei ein weiteres Fenster.
        Window("VideoMaster", id: "main") {
            ContentView()
                .environmentObject(model)
                .environmentObject(model.playback)
                .preferredColorScheme(.dark)
                .frame(minWidth: 1100, minHeight: 700)
                .onAppear {
                    NSApp.activate(ignoringOtherApps: true)
                    let args = CommandLine.arguments.dropFirst().filter { !$0.hasPrefix("-") }
                    if let first = args.first, FileManager.default.fileExists(atPath: first), model.url == nil {
                        model.load(URL(fileURLWithPath: first))
                    }
                }
                .onOpenURL { model.load($0) }
        }
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Video öffnen…") { model.showImporter = true }
                    .keyboardShortcut("o")
            }
        }
    }
}

extension VideoMasterApp {
    @MainActor static func renderTest(_ url: URL, out: String) async {
        let model = AppModel()
        model.load(url)
        while model.audioStatus != .done || model.exposureStatus != .done { try? await Task.sleep(nanoseconds: 200_000_000) }
        let view = TimelinePane().environmentObject(model).environmentObject(model.playback)
            .frame(width: 1200, height: 210).background(Color(white: 0.13)).environment(\.colorScheme, .dark)
        let r = ImageRenderer(content: view); r.scale = 1
        if let img = r.cgImage {
            let rep = NSBitmapImageRep(cgImage: img)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out))
        }
    }

    /// Headless-Test Normalisieren:
    /// VIDEOMASTER_NORMALIZE=/pfad/in.mp4 VIDEOMASTER_OUT=/pfad/out.mp4 VIDEOMASTER_TARGET=-14 VIDEOMASTER_TP=-1 .../VideoMaster
    static func normalizeTest(_ url: URL, out: URL, target: Double, truePeak: Double) async {
        do {
            guard let a = try await LoudnessAnalyzer.analyze(url: url, progress: { _ in }) else { print("Kein Ton"); return }
            let lossy = await Normalizer.isLossy(source: url, destExtension: out.pathExtension)
            guard let plan = NormalizePlan.make(analysis: a, target: target, truePeakLimit: truePeak, lossy: lossy) else { print("Stille"); return }
            print(String(format: "Vorher  %.2f LUFS, TP %.2f dBTP → Gain %+.2f dB, Limiter %@ (Ceiling %.1f, %@)",
                         a.integrated, a.truePeak, plan.gain, plan.needsLimiter ? "an" : "aus", plan.ceiling, lossy ? "AAC" : "PCM"))
            let t0 = Date()
            let gain = try await Normalizer.solveGain(source: url, plan: plan, target: target)
            print(String(format: "Gain nach Limiter-Simulation %+.2f dB (%.1f s)", gain, Date().timeIntervalSince(t0)))
            try await Normalizer.export(source: url, dest: out, gainDB: gain, limiter: plan.needsLimiter, ceilingDB: plan.ceiling) { _ in }
            print(String(format: "Export %.1f s", Date().timeIntervalSince(t0)))
            if let b = try await LoudnessAnalyzer.analyze(url: out, progress: { _ in }) {
                print(String(format: "Nachher %.2f LUFS, TP %.2f dBTP, Dauer %.3f s (vorher %.3f s)", b.integrated, b.truePeak, b.duration, a.duration))
            }
        } catch { print("Fehler:", error) }
    }

    /// Headless-Test: VIDEOMASTER_SELFTEST=/pfad/video.mp4 .../VideoMaster
    static func selfTest(_ url: URL) async {
        do {
            if let a = try await LoudnessAnalyzer.analyze(url: url, progress: { _ in }) {
                print(String(format: "Integrated %.2f LUFS, LRA %.1f, TruePeak %.2f dBTP, SamplePeak %.2f dBFS", a.integrated, a.lra, a.truePeak, a.samplePeak))
                for t in [5.0, 20.0, 35.0] { print(String(format: "t=%.0f s  S=%.1f  M=%.1f", t, a.shortTerm[Int(t * 10)], a.momentary[Int(t * 10)])) }
            }
            if let e = try await ExposureAnalyzer.scan(url: url, progress: { _ in }) {
                if ProcessInfo.processInfo.environment["VM_DEBUG"] != nil {
                    for (i, t) in e.times.enumerated() { print(String(format: "  t=%.1f mean=%.3f", t, e.mean[i])) }
                }
                for m in ExposureAnalyzer.markers(data: e, settings: ExposureSettings()) {
                    print(String(format: "Marker %@ %.1f–%.1f s", m.label, m.start, m.end))
                }
            }
        } catch { print("Fehler:", error) }
    }
}
