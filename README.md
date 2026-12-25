# SLURM-Helpers

Komfortfunktionen für einen SLURM-Cluster. Reine Bash-Funktionen um `sinfo`/`squeue`/`sacct`/`scontrol` herum — keine Abhängigkeiten außer SLURM selbst. Darauf aufsetzend `slurm-tui`, das interaktive Menü. Farben nur im Terminal, `NO_COLOR` wird respektiert. Alles steckt in **einer einzigen Datei** (`slurm-helpers.bash`): Sourcen liefert die Shell-Funktionen, Direktaufruf startet das TUI.

## Installation

Auf den Login-Knoten:

```bash
scp slurm-helpers.bash <login-node>:.slurm-helpers.bash
printf '\n[ -f "$HOME/.slurm-helpers.bash" ] && . "$HOME/.slurm-helpers.bash"\n' | ssh <login-node> 'cat >> ~/.bashrc'
ssh <login-node> 'chmod +x ~/.slurm-helpers.bash'   # für TUI-Direktaufruf (scp übernimmt +x nicht zuverlässig)
```

Danach neue Shell (oder `source ~/.bashrc`). Alle Befehle sind Shell-Funktionen; `slurm-node help` zeigt die volle Referenz. Die `.bashrc`-Zeile nur ergänzen, wenn sie fehlt.

## Die Befehle

### `slurm-q [user|all]` — kompakte Job-Liste

Eigene Jobs (Default) oder die eines anderen Nutzers / aller. Farbige States, Laufzeit, Restzeit, Grund bei Pending.

```bash
slurm-q            # meine Jobs
slurm-q all        # alles, was läuft
```

### `slurm-me` — mein Überblick

Kompakte Übersicht der eigenen Situation: laufende und wartende Jobs, fehlgeschlagene Jobs der letzten 24 h (mit Grund) und aktuell gedrain'te Nodes — die Zusammenfassung von `slurm-q`, `slurm-pending`, `slurm-last-user-jobs` und `slurm-node status` in einer Ausgabe.

```bash
slurm-me
```

### `slurm-pending [jobid]` — wartende Jobs

Ohne JobID: alle wartenden Jobs mit Grund, dazu der Backlog je Partition und Grund (woran hängt was und wie viel). Mit JobID: Details zu einem wartenden Job — Grund, geschätzte Startzeit, Priorität, angeforderte Ressourcen.

```bash
slurm-pending
slurm-pending 12010
```

### `slurm-cancel [-y] [jobid…]` — eigene Jobs abbrechen

Ohne JobID: eigene laufende/wartende Jobs auflisten und per Nummer wählen. Mit JobID(s): direkt. Es werden nur eigene Jobs abgebrochen — fremde JobIDs werden mit Meldung abgelehnt, beendete gelten als „nicht abbrechbar". Jeder Abbruch fragt nach (`[j/N]`), `-y` überspringt das (die TUI nutzt das).

```bash
slurm-cancel           # Pick-Menü mit Bestätigung
slurm-cancel 12001     # direkt, mit Bestätigung
slurm-cancel 12001 -y  # direkt, ohne Nachfrage
```

### `slurm-gpus` — GPU-Belegung

Tabelle je GPU-Node: Zustand und belegte/freie GPUs, gruppiert nach Tier, mit Summen je Tier. Für die Frage „wo ist noch eine H100 frei?" bevor man `sbatch` absetzt.

```bash
slurm-gpus
```

### `slurm-usage [user|all] [zeitraum]` — CPU-/GPU-Stunden

Verbrauch aus `sacct`: Jobs, CPU-Stunden und GPU-Stunden je Nutzer. Zeitraum: `<N>h`, `<N>d`, `<N>w` (z. B. `24h`, `7d`, `30d`, `2w`), Default 7d. Ohne Nutzer: alle Nutzer.

```bash
slurm-usage              # alle Nutzer, letzte 7 Tage
slurm-usage schuetz 30d
slurm-usage all 24h
```

### `slurm-top [intervall]` — Live-Dashboard

Nur CLI (bewusst nicht in der TUI): rendert das Dashboard in einer Schleife neu, `q` beendet. Intervall wie oben (`10s`, `2m`, `1h` oder nackte Sekunden), Default 10. Ohne TTY wird genau einmal gerendert.

```bash
slurm-top        # alle 10 s
slurm-top 60     # alle 60 s
```

### `slurm-last-user-jobs [user] [n]` — was war los bei meinen letzten Jobs?

Tabelle der letzten beendeten Jobs mit **Wann** und **Warum** (Exit-Code, OOM, Timeout, gecancelled). Mit `-j` gibt es pro Job die Detailansicht inkl. Jobfile und Logfile-Pfad:

```bash
slurm-last-user-jobs                # letzte 20 eigene Jobs
slurm-last-user-jobs kollegin 5
slurm-last-user-jobs -j 11991       # Details zu einem Job
```

### `slurm-jobfile` / `slurm-jobpath` — das Jobfile zu jeder JobID

Zeigt das Jobfile zu einer JobID — **auch für beendete, fehlgeschlagene oder gecancelte Jobs**, für die `scontrol show job` nicht mehr funktioniert. Auflösung in drei Stufen: erst das sacct-`Command`-Feld (sofern der Cluster es liefert), dann die scontrol-Queue (laufende/wartende Jobs), sonst die eindeutige `*.job`/`*.sh`-Datei im WorkDir. Dieselbe Auflösung nutzt die TUI für die Jobfile-/Log-Ansicht.

```bash
slurm-jobfile 11991      # Inhalt des Jobfiles (cat — pipebar)
slurm-jobpath 11991      # nur der Pfad
```

### `slurm-sinfo` — Cluster auf einen Blick

Node-Matrix nach Tier und Zustand (grün idle, rot down, gelb drain, n-antw für non-responding), Belegung je Partition, darunter alle Problem-Nodes mit Grund — bei Node-Fehlern mit Logauszug.

```bash
slurm-sinfo         # voll
slurm-sinfo -q      # ohne Problem-Node-Details
```

### `slurm-requeue-failed [user]` — fehlgeschlagene Jobs weiterreichen

Sammelt FAILED-Jobs der letzten 24 h, zeigt sie nummeriert und requeut (oder resubmittet, wenn das Jobfile gefunden wird) nach Auswahl.

```bash
slurm-requeue-failed
```

### `slurm-node` — Knoten verwalten

```bash
slurm-node status gpuh03            # Zustand, Drain-Grund, Reservierungen
slurm-node drain gpuh03             # drain; warnt vor laufenden Jobs
slurm-node resume gpuh03            # Drain aufheben (Alias: undrain)
slurm-node drained                  # alle gedrain'ten Nodes + Gründe, freigeben per Auswahl
slurm-node windows                  # Wartungsfenster mit Countdown
slurm-node release <name>           # Fenster freigeben (Reservierung + Timer weg)
```

`drained` listet alle Nodes im Drain-Zustand mit Grund; ohne `-y` wählt man daraus Nodes zum Resume (Nummern, `all`, Enter = Abbrechen) — jede Freigabe bestätigt sich wie `resume`.

Ziele: Tier-Kürzel (`gpuh` = alle H100, `gpuh4` = gpuh11+12, `gpua`, `gpu` = P100, `cpu`, `all`), Node-Namen, Globs (`bigmem*`) und Hostlists (`gpuh[10-12]`).

`drain` mit laufenden Jobs fragt nach:

1. **nur drain** — Jobs laufen weiter (drain tötet nie)
2. **drain + scancel** — zusätzlich die aufgelisteten Jobs abbrechen
3. **abbrechen**

### Wartungsfenster: `slurm-node reserve`

Ohne Pflichtangaben startet ein Wizard; sonst direkt:

```bash
slurm-node reserve gpuh4 -s 18:00 -d 2h -b drain
slurm-node reserve "gpuh02 gpuh03" -s +2h -d 90m -b drain-resume
```

Start: `now`, `+2h`, `HH:MM` (morgen, falls vorbei) oder `2026-12-24T18:00`. Optionen: `-s` Start, `-d` Dauer, `-e` Ende statt Dauer, `-n` Name, `-r` Drain-Grund, `-b` Modus, `-y` alles bestätigt.

Die vier Modi:

| Modus | Was passiert |
|---|---|
| `soft` | Reservierung im Fenster — neue Jobs kommen nicht mehr auf die Nodes, laufende laufen weiter |
| `maint` | Reservierung mit MAINT-Flag — **zum Fensterstart beendet SLURM laufende Jobs** (vorher wird gewarnt) |
| `drain` | Reservierung + geplanter Drain zum Start — alles läuft aus, neue Jobs blockiert, bis jemand resumed |
| `drain-resume` | wie `drain`, zum Fensterende wird automatisch resumed |

Der Drain/Resume zum Termin wird per systemd-User-Timer (oder `at`) geplant. Geht beides nicht, druckt `windows` die exakten `scontrol`-Befehle zum manuellen Ausführen — nichts geschieht still.

### `slurm-tui [ansicht]` — alles interaktiv

Das Menü über den Helpers: Dashboard mit Node-, Job- und Fensterstatus, darunter Bereiche für Cluster (sinfo/gpus), meine Jobs (Queue/me/pending/cancel), Jobs anderer (Job-Liste/Nutzung), letzte Jobs, Job-Details (inkl. Abbrechen), requeue, Nodes (status/drain/resume/drained) und Wartungsfenster (Liste, Reserve-Wizard, Release). Schreibaktionen bestätigen sich wie direkt aufgerufen. Braucht ein Terminal (TTY); `q` geht zurück, `q` im Hauptmenü beendet.

In den Job-Details zeigt die TUI zu beendeten Jobs die sacct-Daten (Exit-Code, DerivedExitCode, Node, Reason, Submit/Derived-Zeiten); läuft der Job noch, fallen die Metadaten per `scontrol show job` zurück — mit klarem Hinweis, statt leer zu bleiben. Der requeue-Bereich meldet bei leerer Trefferliste „keine fehlgeschlagenen Jobs im Zeitraum X" und zeigt den `sacct`-Aufruf, mit dem man selbst nachsehen kann. In Menüs geht es mit **Esc** oder **Enter** (auf „Zurück") eine Ebene hoch.

Alle Menüs und Auswahl-Listen (Nutzer, JobID, Wartungsfenster) navigieren per Cursortasten: **↑/↓** bewegt die Markierung, **Enter** wählt. Eine **Ziffer** wählt den Eintrag direkt (`0` = Eintrag 10), **q**/**Esc** bricht ab — im Nutzer-Pick fällt `q` auf den eigenen Nutzer zurück. Ohne Farben (`NO_COLOR`) markiert der `▸`-Pfeil die Auswahl; reines Bash (`read -rsn1`), keine fzf/ncurses-Abhängigkeit.

```bash
slurm-tui            # Dashboard + Hauptmenü (Funktion, nach dem Sourcen)
slurm-tui nodes      # direkt in die Node-Verwaltung
```

Eigenständig geht das auch ohne Sourcen — dieselbe Datei ist ausführbar und startet das TUI:

```bash
~/.slurm-helpers.bash        # Direktaufruf (braucht +x)
bash ~/.slurm-helpers.bash   # oder so
```

Ansichten: `cluster`, `mine`, `jobs`, `last`, `details`, `requeue`, `nodes`, `windows` — `help` zeigt alle. Die Bash-Completion für die Ansichten hängt am Funktionsnamen `slurm-tui` und wird beim Sourcen mitregistriert — ein Alias auf die Datei bringt sie nicht mit.

## Wo was liegt

- Konfiguration (optional): `~/.config/slurm-helpers.conf` — `key=value`, Zeilen mit `#` sind Kommentare.
  - `show_command=0` — Die TUI zeigt vor jedem Helper-Aufruf eine Zeile mit dem ausgeführten Befehl (`$ slurm-node drain gpuh03`). Standard: an.
- Fenster: `~/.config/slurm-node/windows.tsv` (einfach löschen, um alles zurückzusetzen) — **tab**-separiert, 10 Spalten: `name mode nodes start end drain_at resume_at sched status created`; `status` ∈ {`geplant`, `freigegeben (resumed)`}, `sched` ∈ {`systemd`, `at`, `manual`}. Leere Felder sind erlaubt (Soft-Modus hat kein `drain_at`/`resume_at`) — beim Parsen `_sh_split_tsv` verwenden, siehe Fallstricke in AGENTS.md.
- Source-Zeilen in der `~/.bashrc`

## Hinweise

- Schreibaktionen (`drain`, `resume`, `reserve`, `release`) brauchen Root-/SlurmAdmin-Rechte. Verweigert `scontrol`, gibt es einen Hinweis samt Manuel-Befehl zum Kopieren.
- Nach `slurm-node reserve` werden Nutzungsbeispiele ausgegeben: Reservierte Nodes laufen nur für Jobs mit `sbatch --reservation=<name>`. Bereits eingereichte Jobs lassen sich nicht nachträglich damit verknüpfen (`ReqNodeNotAvail, May be reserved for other job`) — betroffene Jobs neu einreichen.
- Farbschema: grün = frei/erfolgreich, rot = down/fehlgeschlagen, gelb = drain/pending/gewarnt, cyan = gemischt.
