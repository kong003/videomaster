# VideoMaster – Notizen für Agents

macOS-Mastering-Videoplayer (SwiftUI + AVFoundation, Swift Package, macOS 14+). Bauen mit `./build_app.sh` (nur Command Line Tools). Überblick siehe README.md.

## Struktur
- `AppModel.swift` – zentrales Modell, AVPlayer, Wiedergabe-Funktionen (`togglePlay`, `pause`, `shuttle`, `setRate`, `seek`, `step`, `skip`, Marker-Sprünge, Zoom), Analysen.
- `Playback` (in AppModel.swift) – separat beobachteter Wiedergabezustand (Zeit, isPlaying, rate), damit 30-Hz-Updates nicht alles neu zeichnen.
- `KeyboardShortcuts.swift` – alle Wiedergabe-Tastenkürzel + Übersicht (`ShortcutInfo`, `ShortcutsPopover`).
- `ContentView.swift` – Layout, Toolbar, TransportBar, Popovers.

## Entscheidungen

### Tastenkürzel nach Final Cut Pro (Dez. 2026)
- Wunsch des Nutzers: Playback-Shortcuts wie in Final Cut (J/K/L, Leertaste usw.).
- Umgesetzt als **lokaler `NSEvent`-Monitor** (`KeyboardController`), nicht mit SwiftUI `.keyboardShortcut`: J/K/L brauchen keyUp und Key-Repeat (K+L halten = Zeitlupe, K halten + L tippen = Einzelbild), und die Kürzel sollen unabhängig vom Fokus gelten. Die bisherigen `.keyboardShortcut`-Modifier an den Transport-Buttons wurden deshalb entfernt (sonst doppelte Auslösung); Buttons haben stattdessen Tooltips mit der Taste.
- Tasten werden über den **physischen keyCode** erkannt (wie Final Cut), damit sie auf deutscher Tastatur an gleicher Stelle liegen (⌃; / ⌃' → ⌃Ö / ⌃Ä). Ausnahme Zoom: dort zählt das Zeichen (`+`, `=`, `-`, `Z`) – sonst läge ⇧Z auf deutscher Tastatur auf der Y-Taste; ⌘+ wird auch mit ⇧ akzeptiert (US-Tastatur).
- Ist ein Textfeld fokussiert (`firstResponder is NSText`), werden keine Tasten abgefangen.
- J/L-Logik: erster Druck 1×, jeder weitere verdoppelt bis 32×; Druck in Gegenrichtung startet mit 1× in die andere Richtung. `setRate` begrenzt auf `canPlayReverse/FastReverse/SlowReverse/FastForward/SlowForward` des AVPlayerItem.
- K + J/L: Reihenfolge egal (Nutzerwunsch, wie Final Cut). Gehaltene J/L-Tasten werden selbst mitgeführt, nicht über Key-Repeat (der wiederholt nur die zuletzt gedrückte Taste). K zuerst + J/L: 1 Bild, nach 0,2 s weiter gehalten → Zeitlupe ½×. Loslassen einer der Tasten → Pause.
- Ton: `audioTimePitchAlgorithm = .spectral` für Zeitlupe/schnell. Rückwärts ist der Ton **stumm** (`player.isMuted = rate < 0`), weil AVPlayer ihn rückwärts nur knackend wiedergibt (auch mit .spectral, vom Nutzer gehört).
- ↑/↓ springen zu Markierungen (in Final Cut sind das Schnittpunkte – die gibt es hier nicht, Markierungen sind das nächstliegende Pendant).
- Option+←/→ = 5 s blieb wie vorher (kein FCP-Standard, aber bestehende Belegung).
- Neu: Schleife (`AppModel.loop`, ⌘L, Toggle im Transport), Geschwindigkeitsanzeige neben dem Timecode bei ≠ 1×, Toolbar-Popover „Tastenkürzel“.
- Stand: im Cloud-Container ohne Swift-Compiler geschrieben – **auf dem Mac noch nicht gebaut/getestet**.
