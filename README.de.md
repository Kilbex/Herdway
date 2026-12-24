# Herdway

**Finden Sie die Sitzung, die eine Datei geändert hat. Prüfen Sie das verbleibende Kontingent. Führen Sie die Arbeit in einem anderen Agenten fort.**

Herdway ist eine native macOS-App für **Claude Code, Codex, Antigravity, Cursor, OpenCode und Copilot CLI**. Sie liest die Aufzeichnungen, die Ihre Tools ohnehin lokal auf Ihrem Mac speichern. So können Sie projektübergreifend suchen, offene Änderungen prüfen und Konfigurationsprobleme diagnostizieren, ohne ein Herdway-Konto anzulegen.

[![CI](https://github.com/Kilbex/Herdway/actions/workflows/ci.yml/badge.svg)](https://github.com/Kilbex/Herdway/actions/workflows/ci.yml)
[![Aktuelle Version](https://img.shields.io/github/v/release/Kilbex/Herdway?label=Download&color=167963)](https://github.com/Kilbex/Herdway/releases/latest)
[![MIT-Lizenz](https://img.shields.io/badge/license-MIT-167963)](LICENSE)
![macOS 14.5 oder neuer](https://img.shields.io/badge/macOS-14.5%2B-252936)
![Swift 6](https://img.shields.io/badge/Swift-6-e6532c)

[English](README.md) · [简体中文](README.zh-CN.md) · [繁體中文](README.zh-TW.md) · [日本語](README.ja.md) · [한국어](README.ko.md) · [Español](README.es.md) · [Français](README.fr.md) · Deutsch

[Herunterladen](#herunterladen) · [Auf dem Mac erstellen](#auf-dem-mac-erstellen) · [Eine Übergabe ausprobieren](#eine-übergabe-ausprobieren) · [Die App erkunden](#die-app-erkunden) · [Datenschutz](#datenschutz-und-berechtigungen) · [Kommandozeilen-Tools](#kommandozeilen-tools)

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/overview-dark.png">
  <img src="docs/assets/overview-light.png" alt="Herdway-Übersicht mit aktuellen Coding-Sitzungen, verbleibendem Kontingent und einem Konfigurationsproblem" width="100%">
</picture>

*Übersicht mit synthetischen Daten. In diesem Beispiel verbleiben bei Claude Code in einem Zeitfenster noch 12 %, während Codex noch 59 % seines Wochenkontingents frei hat.*

## Eine Übergabe ausprobieren

Angenommen, Claude Code stößt mitten in einer Fehlerbehebung an ein Limit. Die nächste Person oder der nächste Agent muss wissen, welche Dateien geändert wurden und welche Tests noch ausstehen.

1. Öffnen Sie **Sitzungen (Sessions)** und wählen Sie **Am Limit beendet (Ended on a limit)**. Wählen Sie die Konversation aus und prüfen Sie die letzte Antwort, die aufgezeichneten Änderungen und den aktuellen Git-Status.
2. Prüfen Sie unter **Projekte → Gedächtnis & Notizen (Projects → Memory & notes)** für diesen Ordner den Bereich **Was der nächste Agent erhält… (What the next agent gets…)**. Aktivieren Sie bei Bedarf Arbeitsnotizen und verbinden Sie den übernehmenden Agenten.
3. Wählen Sie in der beendeten Sitzung **In Codex fortfahren (Continue in Codex)**. Prüfen Sie den vorgeschlagenen Prompt, ergänzen Sie ausstehende Prüfungen und wählen Sie **Kopieren (Copy)** oder **Im Terminal öffnen (Open in Terminal)**.
4. Wenn Sie Terminal wählen, startet die neue Sitzung im selben Ordner. Bitten Sie den Agenten, die Notiz vor dem Bearbeiten mit dem Arbeitsbaum abzugleichen.

„Fortfahren“ steht für unterstützte Sitzungen zur Verfügung, sobald ein Claude-Code-, Codex- oder Antigravity-Client installiert ist. Um in der ursprünglichen Konversation zu bleiben, nutzen Sie **Im Terminal fortsetzen (Resume in Terminal)**, sofern verfügbar.

## Herunterladen

Laden Sie das universelle macOS-Disk-Image (**Apple Silicon & Intel**, **macOS 14.5 oder neuer**) direkt von [GitHub Releases](https://github.com/Kilbex/Herdway/releases/latest) herunter:

1. Laden Sie **`Herdway-2.3.1.dmg`** und **`SHA256SUMS.txt`** aus dem [aktuellen Release](https://github.com/Kilbex/Herdway/releases/latest) herunter und prüfen Sie optional die Prüfsumme:

   ```sh
   shasum -a 256 -c SHA256SUMS.txt
   ```

2. Öffnen Sie das DMG und ziehen Sie **Herdway** in den Ordner **Applications**.
3. Werfen Sie das Disk-Image aus und starten Sie **Herdway** aus **Applications**.

**Erster Start (Ad-hoc-signiert, nicht von Apple notarisiert):** Eine SHA-256-Prüfsumme verifiziert die heruntergeladenen Bytes, ersetzt jedoch keine Apple-Notarisierung. Wenn macOS die App beim ersten Start blockiert, klicken Sie auf **Fertig (Done)**, öffnen Sie **Systemeinstellungen → Datenschutz & Sicherheit (System Settings → Privacy & Security)**, scrollen Sie zu **Sicherheit (Security)** und klicken Sie auf **Dennoch öffnen (Open Anyway)** (ab macOS 15 Sequoia umgeht `Control-Klick → Öffnen` Gatekeeper nicht mehr). Alternativ können Sie das Quarantäne-Attribut nach der Installation im Terminal entfernen:

```sh
xattr -dr com.apple.quarantine /Applications/Herdway.app
```

Da sich Ad-hoc-Signaturen bei jedem Build ändern, fragt macOS nach einem Update möglicherweise erneut nach dem Zugriff auf Schreibtisch, Dokumente und Downloads; um Ordnerberechtigungen über Updates hinweg beizubehalten, erstellen und signieren Sie die App unten lokal. GitHub-Release-Builds enthalten keinen integrierten Update-Feed – nutzen Sie **Watch → Custom → Releases** für neue Versionen.

## Auf dem Mac erstellen

Herdway läuft auf **macOS 14.5 oder neuer**. Für den Build aus dem Quellcode benötigen Sie **Xcode 27.1**, Git und Python 3.11 oder neuer unter dem Befehl `python3`. Das Xcode-Projekt ist im Repository eingecheckt.

Falls der Swift-Compiler beim Erstellen des arm64-Release-Targets in Xcode 26.6 abstürzt, wechseln Sie zu Xcode 27.1. Mit `xcodebuild -version` prüfen Sie, welche Version Ihr Terminal verwendet.

Klonen Sie alle vier Repositories **nebeneinander** in ein Verzeichnis Ihrer Wahl. Xcode bindet die drei Bibliotheken über relative Pfade ein.

```sh
git clone https://github.com/Kilbex/Herdway.git
git clone https://github.com/Kilbex/MemoPier.git
git clone https://github.com/Kilbex/MCPTare.git
git clone https://github.com/Kilbex/QuotaPier.git

cd Herdway
python3 -B ../MemoPier/tools/prepare-build.py
xcodebuild -project Herdway.xcodeproj -scheme Herdway \
  -configuration Release -derivedDataPath build/DerivedData \
  CODE_SIGN_IDENTITY=- build
open build/DerivedData/Build/Products/Release/Herdway.app
```

Dadurch entsteht eine Ad-hoc-signierte App direkt im Checkout. Sie können sie ausprobieren, ohne etwas in `/Applications` zu installieren. Der Begrüßungsbildschirm erläutert den lokalen Zugriff vor dem ersten Scan.

<details>
<summary>Eigenen Build installieren, signieren oder paketieren</summary>

- Führen Sie `tools/install.sh --restart` aus, um Herdway zu erstellen, in `/Applications` zu installieren und neu zu starten. Das Skript kann eine vorhandene Kopie ersetzen.
- Führen Sie `tools/signing.sh` aus, um verfügbare Signaturidentitäten anzuzeigen. Wenn Sie ein lokales Entwicklerzertifikat besitzen, speichert `tools/signing.sh pin` Ihre Auswahl in der ignorierten Datei `Config/Signing.local.xcconfig`. Eine feste Identität hilft macOS, Ordnerberechtigungen über Neubuilds hinweg beizubehalten.
- Führen Sie `python3 -B tools/memory_release.py check` aus, um MemoPier mit den [fixierten Eingaben](Config/MemoPier.lock.json) abzugleichen. Bei Abweichungen checken Sie vor dem Paketieren die hinterlegte MemoPier-Revision aus.
- `tools/make_dmg.sh` erzeugt ein Disk-Image unter `dist/`. Lokale Ad-hoc-Builds sind nicht von Apple notarisiert.

</details>

## Die App erkunden

Drücken Sie **⌘K**, um direkt zu einer Sitzung, einem Projekt, einem Skill oder einem Befehl zu springen. Drücken Sie **⌘?**, um den integrierten Leitfaden zu öffnen.

| Ansicht | Kurzbefehl | Ein sinnvoller erster Blick |
| --- | --- | --- |
| Übersicht (Overview) | `⌘1` | Öffnen Sie **Kontingente (Quotas)** für Rücksetzzeiten und Aktualität oder **Nutzung (Usage)** für Tageswerte und API-Tarifschätzungen. |
| Diagnose (Doctor) | `⌘2` | Finden Sie fehlende ausführbare Dateien, langsame Hooks oder Skills, die ein Agent nicht erkennt. Prüfen Sie den Änderungsvorschlag vor dem Anwenden. |
| Projekte (Projects) | `⌘3` | Vergleichen Sie den von jedem Agenten aufgezeichneten Startkontext mit Schätzungen für Anweisungen, Skills und MCP-Tools. |
| Sitzungen (Sessions) | `⌘4` | Tippen Sie zum Filtern nach Titel oder Projekt. Drücken Sie die Eingabetaste für die Volltextsuche in Gesprächen. Filtern Sie nach **Nicht committete Änderungen (Edits uncommitted)**, um offene Arbeit wieder aufzunehmen. |
| Live-Laufzeit (Live Runtime) | `⌘5` | Finden Sie laufende Agenten, die auf Eingaben warten, oder MCP-Prozesse, die nach dem Beenden ihres Agenten zurückgeblieben sind. |
| Bestand (Inventory) | `⌘6` | Verfolgen Sie einen Skill, eine Regel, einen Hook, ein Plugin oder einen MCP-Server bis zur konfigurierenden Datei zurück. |
| Agenten (Agents) | `⌘7` | Vergleichen Sie installierte Versionen und konfigurierte Einstellungen mit den in Sitzungen protokollierten Werten. |

<details>
<summary>Sitzungen und Diagnose anhand von Beispielprojekten ansehen</summary>

**Sitzungen (Sessions)** fasst Konversationen über alle Agenten hinweg zusammen. Die Filter unten trennen Limits, Fehler und noch ausstehende Dateiänderungen.

![Sitzungsverlauf über sechs Agenten hinweg mit Filtern für Fehler, Limits und nicht committete Änderungen](docs/assets/sessions-dark.png)

**Diagnose (Doctor)** weist direkt auf konkrete Konfigurationsprobleme hin. Hier beeinträchtigen ein fehlender Serverbefehl und langsame Hooks dasselbe Projekt.

![Diagnose-Ansicht mit einer Skill-Budget-Warnung, einem fehlenden MCP-Befehl und Hook-Laufzeiten](docs/assets/doctor-light.png)

</details>

Die Abdeckung hängt vom jeweiligen Agenten und dessen Version ab. Der Cursor-Desktop-Verlauf unterstützt beispielsweise die Konversationssuche, bietet aber keine Kontingentwerte und keine Terminal-Fortsetzungsbefehle. Git meldet den aktuellen Zustand einer Datei, einschließlich etwaiger Änderungen nach Abschluss der Sitzung. Unvollständige Auslesungen sind gekennzeichnet, und `≈` markiert Schätzwerte.

## Datenschutz und Berechtigungen

- **Lokal auf Ihrem Mac.** Herdway speichert Index, Arbeitsnotizen, optionales Projektgedächtnis und Änderungs-Backups ausschließlich lokal. Es gibt keinerlei Analyse-Telemetrie. Prüfen Sie Notizen, bevor Sie sie mit einem Coding-Agenten teilen, der Kontext an seinen Anbieter senden könnte.
- **Dateiänderungen.** Unterstützte Konfigurationsänderungen zeigen vorab ein Diff, legen ein lokales Backup an und prüfen auf zwischenzeitliche Änderungen. Nutzen Sie **⌘Z** für unterstützte Bearbeitungen oder **Einstellungen → Backups (Settings → Backups)** zur Einsicht gespeicherter Versionen. Git-Prüfungen laufen ohne Remote-Fetch.
- **Aktive Prüfungen.** MCP-Tests können konfigurierte Prozesse starten oder Endpunkte kontaktieren. Prüfen Sie Definitionen aus nicht vertrauenswürdigen Projekten vor einer Freigabe. Nutzungsaktualisierungen für Antigravity können über `agy` den jeweiligen Anbieter kontaktieren. Prüfen Sie automatische Prüfungen unter **Einstellungen → Allgemein → Scans (Settings → General → Scans)**.

Weitere Einzelheiten finden Sie unter [Sicherheit und lokaler Zugriff](SECURITY.md). Nutzen Sie **⇧⌘P** für den Datenschutzmodus und prüfen Sie jeden Screenshot oder Diagnosebericht vor dem Teilen.

## Kommandozeilen-Tools

Jedes Paket funktioniert auch unabhängig von der App und enthält eine Offline-Demo.

| Projekt | Nach der Installation ausprobieren | Swift-Bibliothek |
| --- | --- | --- |
| [MemoPier](https://github.com/Kilbex/MemoPier) | `memopier demo` zeigt eine Entscheidung und eine Übergabe über drei Agenten hinweg. | `MemoPierKit` |
| [MCPTare](https://github.com/Kilbex/MCPTare) | `mcptare demo` vergleicht Tool-Anzahlen, Startzeiten und geschätzte Schema-Tokens. | `MCPTareKit` |
| [QuotaPier](https://github.com/Kilbex/QuotaPier) | `quotapier demo --compact` zeigt eine einzeilige Kontingent-Vorschau für Ihr Terminal. | `QuotaPierKit` |

## Geplante Integration von Vigla

Herdway wird in einem zukünftigen Update eine erweiterte Version von [Vigla](https://github.com/Kilbex/Vigla) integrieren. Vigla führt mehrere Coding-Agenten parallel in jeweils eigenen Git-Worktrees aus und prüft ihre Änderungen vor dem Zusammenführen.

## Lokalisierung

Herdway unterstützt **English (`en`), 简体中文 (`zh-Hans`), 繁體中文 (`zh-Hant`), 日本語 (`ja`), 한국어 (`ko`), Español (`es`), Français (`fr`) und Deutsch (`de`)**. Standardmäßig folgt Herdway den macOS-Spracheinstellungen (oder `HERDWAY_LANG`). Sie können die Sprache jederzeit unter **Einstellungen → Allgemein → Arbeitsbereich → Sprache (Settings → General → Workspace → Language)** wechseln; dabei werden auch die Anzeigebezeichnungen aus `MCPTareKit`, `QuotaPierKit` und `MemoPierKit` synchronisiert. Die Übersetzungen liegen in standardmäßigen Apple String Catalogs unter [Herdway/Resources/Localizable.xcstrings](Herdway/Resources/Localizable.xcstrings) und [Herdway/Resources/InfoPlist.xcstrings](Herdway/Resources/InfoPlist.xcstrings) und lassen sich mit `python3 tools/sync-l10n.py --check` validieren.

## Mitwirken

Beginnen Sie mit dem [Build- und Test-Leitfaden](CONTRIBUTING.md). Für einen gezielten Beitrag reproduzieren Sie am besten eine fehlende Agenten-Aufzeichnung oder einen Konfigurations-Randfall mithilfe synthetischer Dateien. Führen Sie die Fixture-Testsuite ohne laufende Agenten oder Live-MCP-Prüfungen aus:

```sh
xcodebuild -project Herdway.xcodeproj -scheme Herdway \
  -destination 'platform=macOS' -parallel-testing-enabled NO \
  CODE_SIGN_IDENTITY=- test \
  -skip-testing:HerdwayTests/SmokeTests -skip-testing:HerdwayTests/BenchTests
```

[Änderungsprotokoll](CHANGELOG.md) · [Problem melden](https://github.com/Kilbex/Herdway/issues) · [Sicherheit](SECURITY.md) · [MIT-Lizenz](LICENSE) · [Hinweise zu Drittanbietern](NOTICE)
