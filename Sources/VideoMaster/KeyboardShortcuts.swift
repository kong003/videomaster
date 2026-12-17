import AppKit
import SwiftUI
import Carbon.HIToolbox

/// Wiedergabe-Tastenkürzel nach Vorbild von Final Cut Pro.
///
/// Umgesetzt als lokaler NSEvent-Monitor statt SwiftUI-`.keyboardShortcut`, weil
/// - J/K/L gedrückt *gehalten* werden (K+L = Zeitlupe, egal in welcher Reihenfolge), wofür keyUp nötig ist,
/// - die Kürzel unabhängig davon funktionieren sollen, welcher Bereich gerade den Fokus hat.
/// Tasten werden über den physischen keyCode erkannt (wie Final Cut), damit sie auch auf
/// deutscher Tastatur an derselben Stelle liegen. Ausnahme: Zoom (+ / -), dort zählt das Zeichen.
@MainActor
final class KeyboardController {
    private weak var model: AppModel?
    private var monitor: Any?
    private var kHeld = false
    private var heldJL: Set<Int> = []   // aktuell gedrückte J/L-Tasten
    private var slowKey: Int?           // J oder L, mit K zusammen gehalten → Zeitlupe
    private var slowTimer: Timer?

    init(model: AppModel) {
        self.model = model
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
            // Rückgabe als Bool, weil NSEvent nicht Sendable ist (Swift-6-Fehler sonst).
            let handled = MainActor.assumeIsolated { self?.handle(event) ?? false }
            return handled ? nil : event
        }
        // Klick außerhalb eines bearbeiteten Textfelds (Timeline, Video …) beendet die Eingabe,
        // damit die Tastenkürzel wieder greifen. SwiftUI-Flächen übernehmen den Fokus sonst nicht.
        clickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown]) { event in
            MainActor.assumeIsolated { KeyboardController.endEditingIfOutside(event) }
            return event
        }
    }

    private var clickMonitor: Any?

    private static func endEditingIfOutside(_ e: NSEvent) {
        guard let window = e.window,
              let editor = window.firstResponder as? NSTextView, editor.isFieldEditor,
              let field = editor.delegate as? NSView else { return }
        let rect = field.convert(field.bounds, to: nil)
        if !rect.contains(e.locationInWindow) { window.makeFirstResponder(nil) }
    }

    private func startSlow(_ code: Int, _ model: AppModel) {
        slowTimer?.invalidate(); slowTimer = nil
        slowKey = code
        model.setRate(code == kVK_ANSI_L ? 0.5 : -0.5)
    }

    private func endSlow(_ model: AppModel) {
        slowTimer?.invalidate(); slowTimer = nil
        if slowKey != nil { slowKey = nil; model.pause() }
    }

    /// Liefert true, wenn das Ereignis verarbeitet (und damit verschluckt) wurde.
    private func handle(_ e: NSEvent) -> Bool {
        guard let model, model.player.currentItem != nil else { return false }
        // Während in einem Textfeld getippt wird (z. B. Belichtungs-Einstellungen), nichts abfangen.
        if e.window?.firstResponder is NSText { return false }

        let mods = e.modifierFlags.intersection([.command, .option, .control, .shift])
        let code = Int(e.keyCode)

        if e.type == .keyUp {
            if code == kVK_ANSI_K {
                kHeld = false
                endSlow(model)
                return true
            }
            if code == kVK_ANSI_J || code == kVK_ANSI_L {
                heldJL.remove(code)
                if slowKey == code { endSlow(model) }
                return mods.isEmpty
            }
            return false
        }

        switch (code, mods) {
        // Abspielen / Pause
        case (kVK_Space, []):
            if !e.isARepeat { model.togglePlay() }
        // K + J/L in beliebiger Reihenfolge: zusammen gehalten = Zeitlupe (½×),
        // K halten und J/L kurz tippen = ein Bild. Unabhängig von der Tastenwiederholung.
        case (kVK_ANSI_K, []):
            guard !e.isARepeat else { break }
            kHeld = true
            if let jl = heldJL.first { startSlow(jl, model) } else { model.pause() }
        case (kVK_ANSI_L, []), (kVK_ANSI_J, []):
            guard !e.isARepeat else { break }
            heldJL.insert(code)
            let dir = code == kVK_ANSI_L ? 1 : -1
            if kHeld {
                model.step(dir)
                slowTimer?.invalidate()
                slowTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: false) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self, let model = self.model, self.kHeld,
                              self.heldJL.contains(code), self.slowKey == nil else { return }
                        self.startSlow(code, model)
                    }
                }
            } else {
                model.shuttle(dir)
            }

        // Bildweise / sprungweise bewegen
        case (kVK_LeftArrow, []): model.step(-1)
        case (kVK_RightArrow, []): model.step(1)
        case (kVK_LeftArrow, [.shift]): model.step(-10)
        case (kVK_RightArrow, [.shift]): model.step(10)
        case (kVK_LeftArrow, [.option]): model.skip(-5)
        case (kVK_RightArrow, [.option]): model.skip(5)
        case (kVK_Home, []), (kVK_LeftArrow, [.command]): model.seek(0)
        case (kVK_End, []), (kVK_RightArrow, [.command]): model.seek(model.duration)

        // Markierungen (in Final Cut: ↑/↓ = Schnittpunkte, ctrl-; / ctrl-' = Marker)
        case (kVK_UpArrow, []), (kVK_ANSI_Semicolon, [.control]): model.previousMarker()
        case (kVK_DownArrow, []), (kVK_ANSI_Quote, [.control]): model.nextMarker()

        // Schleife
        case (kVK_ANSI_L, [.command]): model.loop.toggle()

        // Timeline-Zoom – hier zählt das Zeichen, nicht die Position: Z liegt auf deutscher
        // Tastatur dort, wo auf US-Tastatur Y ist; „+“ braucht auf US-Tastatur ⇧.
        case (_, [.shift]) where e.charactersIgnoringModifiers?.lowercased() == "z":
            model.fitAll()
        case (_, [.command]) where ["+", "="].contains(e.charactersIgnoringModifiers ?? ""),
             (_, [.command, .shift]) where ["+", "="].contains(e.charactersIgnoringModifiers ?? ""):
            model.zoom(by: 0.5)
        case (_, [.command]) where e.charactersIgnoringModifiers == "-":
            model.zoom(by: 2)

        default:
            return false
        }
        return true
    }
}

/// Eine Zeile der Kürzel-Übersicht.
struct ShortcutInfo: Identifiable {
    let keys: String
    let action: String
    var id: String { keys }

    static let all: [(String, [ShortcutInfo])] = [
        ("Abspielen", [
            .init(keys: "Leertaste", action: "Abspielen / Pause"),
            .init(keys: "L", action: "Vorwärts abspielen – mehrfach drücken: 2×, 4×, 8×, 16×, 32×"),
            .init(keys: "J", action: "Rückwärts abspielen – mehrfach drücken: schneller"),
            .init(keys: "K", action: "Stopp"),
            .init(keys: "K + L / K + J halten", action: "Zeitlupe (½×) vorwärts / rückwärts"),
            .init(keys: "K halten, L / J tippen", action: "Ein Bild vor / zurück"),
            .init(keys: "⌘L", action: "Schleife ein/aus"),
        ]),
        ("Navigieren", [
            .init(keys: "← / →", action: "Ein Bild zurück / vor"),
            .init(keys: "⇧← / ⇧→", action: "10 Bilder zurück / vor"),
            .init(keys: "⌥← / ⌥→", action: "5 Sekunden zurück / vor"),
            .init(keys: "Pos1 / Ende  (fn← / fn→)", action: "Anfang / Ende"),
            .init(keys: "↑ / ↓", action: "Vorherige / nächste Markierung"),
            .init(keys: "⌃Ö / ⌃Ä", action: "Vorherige / nächste Markierung (Final-Cut-Belegung)"),
        ]),
        ("Timeline", [
            .init(keys: "⌘+ / ⌘−", action: "Hineinzoomen / Herauszoomen"),
            .init(keys: "⇧Z", action: "Ganze Länge anzeigen"),
        ]),
    ]
}

struct ShortcutsPopover: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Tastenkürzel (wie Final Cut Pro)").font(.headline)
            ForEach(ShortcutInfo.all, id: \.0) { group, items in
                Text(group).font(.caption.bold()).foregroundStyle(.secondary).padding(.top, 4)
                ForEach(items) { s in
                    HStack(alignment: .top, spacing: 8) {
                        Text(s.keys).font(.callout.monospaced().bold()).frame(width: 170, alignment: .leading)
                        Text(s.action).font(.callout).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .padding(14).frame(width: 470)
    }
}
