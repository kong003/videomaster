# VideoMaster – Notizen für Agents

macOS-Mastering-Videoplayer (SwiftUI + AVFoundation, Swift Package, macOS 14+). Bauen mit `./build_app.sh` (nur Command Line Tools). Überblick siehe README.md.

## Struktur
- `AppModel.swift` – zentrales Modell, AVPlayer, Wiedergabe-Funktionen (`togglePlay`, `pause`, `shuttle`, `setRate`, `seek`, `step`, `skip`, Marker-Sprünge, Zoom), Analysen.
- `Playback` (in AppModel.swift) – separat beobachteter Wiedergabezustand (Zeit, isPlaying, rate), damit 30-Hz-Updates nicht alles neu zeichnen.
- `KeyboardShortcuts.swift` – alle Wiedergabe-Tastenkürzel + Übersicht (`ShortcutInfo`, `ShortcutsPopover`).
- `ContentView.swift` – Layout, Toolbar, TransportBar, Popovers (u. a. `NormalizePopover`).
- `Normalizer.swift` – Lautheit normalisieren: `NormalizePlan`, Export (`Normalizer.export`), Verstärker + True-Peak-Limiter (`AudioGainProcessor`), `IntegratedMeter` für die Limiter-Simulation.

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

### Lautheit normalisieren (Dez. 2026)
- Wunsch des Nutzers: Video auf Knopfdruck auf den eingestellten Zielwert (Preset bzw. „Ziel (LUFS)“) normalisieren.
- Toolbar-Button „Normalisieren“ → Popover zeigt Ziel, Messwert, nötige Verstärkung und ob der Limiter greift → „Normalisiertes Video speichern …“ → Sicherungsdialog. Danach wird die neue Datei automatisch nachgemessen (Ergebnis im Popover, Buttons „Öffnen“ / „Im Finder zeigen“).
- **Immer neue Datei**, Original wird nie überschrieben (gleicher Pfad wird abgelehnt). Vorschlag: `<Name> (-14 LUFS).<ext>` im Ordner des Originals.
- **Bild wird nicht neu kodiert** (AVAssetReader/-Writer mit Passthrough, Pakete bitgenau gleich – mit ffmpeg-MD5 geprüft). Container bleibt (.mov/.mp4/.m4v). Nur Video- und Audiospuren werden übernommen (Untertitel/Timecode-Spuren entfallen).
- Ton: PCM im .mov bleibt PCM mit gleicher Bittiefe; sonst AAC (Stereo 320 kbit/s, Mono 160, mehrkanalig 128 je Kanal). Jede Audiospur wird einzeln mit derselben Verstärkung bearbeitet, Kanallayout bleibt erhalten.
- True Peak: Würde die Verstärkung das True-Peak-Limit des Presets überschreiten, arbeitet ein **True-Peak-Limiter** (4× Oversampling wie die Messung, 5 ms Lookahead, 80 ms Release, Kanäle gekoppelt). Ceiling = Limit − 0,5 dB bei PCM bzw. − 0,8 dB bei AAC (AAC erzeugt beim Kodieren eigene Überschwinger; mit 0,3 dB lag PCM laut ffmpeg genau auf dem Limit).
- Weil der Limiter Lautheit kostet, wird vor dem Export simuliert und die Verstärkung nachgeregelt (`Normalizer.solveGain`, bis ±0,05 LU, max. 6 Durchläufe). Ohne Limiter ist es reine Verstärkung (Ziel − gemessen).
- Getestet (Headless, Stand 19.12.2026): MP4/AAC und MOV/ProRes+PCM, Ziel −14 und −23 LUFS, leiser und lauter → Ergebnis ±0,06 LU, ffmpeg `ebur128` bestätigt −14,0 / −23,0 LUFS, True Peak unter dem Limit; Bild/Ton starten synchron bei 0. Headless-Test: `VIDEOMASTER_NORMALIZE=in.mp4 VIDEOMASTER_OUT=out.mp4 VIDEOMASTER_TARGET=-14 VIDEOMASTER_TP=-1 .build/release/VideoMaster`.
- Popover und Sicherungsdialog in der echten App angesehen; der Export über den Dialog selbst wurde nur headless geprüft, nicht per Klick in der App.
