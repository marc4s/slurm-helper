# AGENTS.md — Arbeiten an slurm-helpers

Anweisungen für Coding-Agents (und Menschen) in diesem Repo. Deutsch, weil Code und UI deutsch sind.

## Was hier liegt

Zwei Dateien, sonst nichts:

- `slurm-helpers.bash` — die komplette Suite inkl. TUI (~3360 Zeilen): `slurm-q`, `slurm-me`, `slurm-pending`, `slurm-cancel`, `slurm-gpus`, `slurm-usage`, `slurm-top`, `slurm-last-user-jobs`, `slurm-jobfile`/`slurm-jobpath` (Jobfile zu jeder JobID, auch beendeter/gecancellter Jobs), `slurm-sinfo`, `slurm-requeue-failed`, `slurm-node` (status/drain/resume/undrain/drained/reserve/windows/release) und `slurm-tui` (Dashboard + Menüs), inkl. Bash-Completion. Source't man die Datei, bekommt man Shell-Funktionen; Direktaufruf (Shebang + `BASH_SOURCE[0] == $0`-Guard) startet das TUI.
- `.bashrc` — Muster-bashrc mit der Source-Zeile am Ende:
  `[ -f "$HOME/.slurm-helpers.bash" ] && . "$HOME/.slurm-helpers.bash"`

Hier läuft kein SLURM — alles wird lokal mit Stubs getestet (siehe unten), deployed wird per scp.

## Hartregeln

1. **Nur Bash + SLURM-Tools + Coreutils**: `sinfo/squeue/sacct/scontrol/scancel/sbatch`, `awk/sed/grep/sort/date/getent`, `systemd-run`/`at` optional. **Kein** fzf, jq, python, sonstige Abhängigkeiten.
2. **Defensiv sein**: Vor jedem SLURM-Aufruf `_sh_need <cmd>` (fehlt das Binary → verständliche Meldung, return 1). Leere Ausgabe niemals crashen lassen; `|| true` / `2>/dev/null` dort, wo Tools bei Fehlern nur auf stderr schreiben.
3. **Farben**: nur über die globalen `C_*`-Variablen, nur wenn stdout ein TTY ist, `NO_COLOR` leert alle. Farbschema: grün=idle/completed/ok, rot=down/failed, gelb=drain/pending/cancelled/Warnung, cyan=mixed/COMPLETING, dim=erledigt/sekundär.
4. **Deutsch UI**, Bestätigungs-Prompts `[j/N]` und akzeptieren `y/Y/j/J*`. Jede Schreibaktion bestätigt sich, außer mit `-y`. Ein Menü-Pick zählt als Bestätigung.
5. **`scontrol`-Schreibaktionen** brauchen Root/SlurmAdmin und scheitern auf dem Login-Knoten für normale Nutzer. Immer `_sh_hint_denied` + den exakten Manuel-Befehl ausgeben, return 1.
6. Nach jeder Änderung: `bash -n` auf beide Dateien, dann Smoke-Tests (Checkliste unten).

## Cluster-Fakten

- Partitionen = Tiers: `gpuh` = H100 (gpuh01–12), `short` = Default, `gpua` = A100 (gpua01–05), `gpu` = P100 (gpu01–05), CPU: `node*`/`bigmem*`/`msd*`. Geteilter Mount `<shared-mount>`, configless slurmd.
- `_sh_tier_of` mappt Node → Tier: gpuh11/12→H100_4X, gpuh0[1-9]|gpuh10→H100_2X, gpua01→A100_4X, gpua0[2-5]→A100_2X, gpu0[1-5]→P100_2X, node*→CPU_STD, bigmem*→CPU_BIGMEM, msd*→CPU_MSD. `TIER_ORDER` fixiert die Sortierung.
- Tier-Kürzel als Targets: `gpuh` `gpuh4` `gpua` `gpu` `cpu` `all`, dazu Node-Namen, Globs (`bigmem*`) und Hostlists (`gpuh[10-12]`, Expansion via `scontrol show hostnames`).
- Zeit-Parsing (`_sh_parse_when`): `now`, `+2h`, `HH:MM` (morgen, falls vorbei), ISO (`date -d`).
- Fenster (`slurm-node reserve`) in 4 Modi: `soft`, `maint` (MAINT-Flag, killt Jobs zum Start), `drain` (Reservierung + geplanter Drain zum Start), `drain-resume` (+ Auto-Resume zum Ende).
- Fensterdatei: `${XDG_CONFIG_HOME:-$HOME/.config}/slurm-node/windows.tsv`, **tab**-separiert, 10 Spalten: `name mode nodes start end drain_at resume_at sched status created`. `status` ∈ {`geplant`, `freigegeben (resumed)`}, `sched` ∈ {systemd, at, manual}. Scheduling-Kette: `systemd-run --user --on-calendar` → `at` → sonst exakte Manuel-Befehle ausgeben.
- Defaults: Drain-Grund `wartung via slurm-node`, Reservierungsname `maint-<YYYYMMDD>-<Tier des ersten Nodes>`. Konfiguration optional in `~/.config/slurm-helpers.conf` (`key=value`, `#` = Kommentar): `show_command=0` schaltet die Befehlsanzeige in der TUI ab (Default an — jeder `_stui_call` druckt vorher `$ <befehl>`).

## Testen ohne Cluster

Stubs in `/tmp/opencode/stubbin/` (`sinfo scontrol squeue scancel sbatch sacct`), Fake-HOME in `/tmp/opencode/fakehome/` (enthält u. a. `windows.tsv` mit Testfenstern und `mechthild/schuetz/{train,vllm}/` mit je genau einem `*.job` + Logs für die Jobfile-Auflösung von 11991/11990), pty-Treiber `/tmp/opencode/ptydrive.py` für interaktive Menüs.

Standard-Invocation:

```bash
cd /tmp/opencode && HOME=/tmp/opencode/fakehome XDG_CONFIG_HOME=/tmp/opencode/fakehome/.config \
  env PATH="/tmp/opencode/stubbin:$PATH" bash -c '
  source /home/opencode/SLURM-helpers/slurm-helpers.bash
  <zu testender Aufruf>'
```

Interaktive Menüs brauchen ein echtes TTY (`[[ -t 0 ]]`!) — `echo 1 | helper` funktioniert **nicht**. Stattdessen:

```bash
python3 /tmp/opencode/ptydrive.py '<bash -c Befehl>' <Antwort1> [Antwort2 ...]
```

Der Treiber füttert pro ~0,5 s Ausgabestille eine Antwort. Antworten mit Präfix `+` werden **ohne** Newline gesendet (Einzeltasten für Cursor-Menüs), `\e` im Text wird zum ESC-Byte — Pfeil runter ist also `+\e[B`, Enter ist `''`.

Antwort-Arten (verifiziert):

- **Cursor-Menüs** (`_stui_menu`, Nutzer-/JobID-/Node-/Fenster-Pick): Einzeltasten mit `+`-Präfix — Ziffer wählt direkt, `+q` = zurück/Abbruch (im Nutzer-Pick: eigener Nutzer), `+\e[B`/`+\e[A` = Pfeile.
- **Read-Prompts** (`[j/N]`, `_sh_pick_numbers`, Reserve-Wizard, Ziel-eintippen): Antworten **mit** Newline, also ohne `+`; leere Eingabe = `''`. `_stui_pause` nimmt eine Einzeltaste — eine Leereantwort mit Newline funktioniert.

### Stub-Regeln (wichtig!)

- Stubs müssen sich wie die echten Tools verhalten: ein Formatstring = ein Fall im `case`, spezifischeste zuerst. Wenn der Helper ein neues Format benutzt, muss der Stub es kennen — sonst fallen Aufrufe in den `*)`-Fallback und Tests lügen.
- `squeue`-Stub: `JOBS_MAIN` ist die **einzige** Job-Quelle; `-w` und `-u` werden gefiltert, nur RUNNING im Joblisten-Fall. Alle abgeleiteten Fälle leiten daraus ab: `%i|%P|%j|%u|%S|%R` (slurm-pending, PENDING + Startzeit), `%i|%P|%j|%u|%T|%M…` (slurm-cancel/me: `…|%L|%D|%N|%R`), `%i|%u|%N|%j`, `%i|%P|%j|%u|%T` (slurm-q), `%P|%T`, `%T` (Dashboard), `%u` (Nutzer-Pick), `%i` (JobID-Pick).
- `scontrol`-Stub: `show hostnames` exit-t 1 auf Globs (wie echt), expandiert Hostlists; `show node` (status/drain/reserve); `show job` (Metadaten laufender Jobs für Details/`last -j`).
- `scancel`-Stub: echo + exit 0 — Ownership und „läuft überhaupt" prüft der Helper selbst via squeue.
- `sinfo` bedient `%N|%P|%T|%E|%H`, `%N|%T|%E|%H` und `%T %D` (Dashboard). State-Suffixe: `*` = non-responding, `~` = power save.
- `sacct` erkennt Aufrufe am `--format`-String: `AllocTRES` (slurm-usage; `-u`-Filter, kollegin nur per `-a` sichtbar), `NodeList%32,Reason%32` (slurm-me Fails/Drains), `Submit%20` (Fetch Details), `JobID%20,JobName%64,State%24,User%24` (Pick), `DerivedExitCode` (Tabelle), `State%24,End%20` (requeue), `State%24` (Dashboard).

### Smoke-Checkliste (vor jedem Abschluss)

1. `bash -n` auf `slurm-helpers.bash` und `.bashrc`
2. Neue Helper CLI: `slurm-me`, `slurm-pending` (+ `slurm-pending 12010`), `slurm-gpus`, `slurm-usage schuetz 7d`, `slurm-top 1` (ohne TTY: genau ein Render), `slurm-cancel 12001 -y` (Erfolg, rc 0), `slurm-cancel 12002 -y` (fremd → ablehnen, rc 1), `slurm-cancel 11991 -y` (nicht in der Queue → „nicht abbrechbar", rc 1)
3. `slurm-q`, `slurm-sinfo`, `slurm-last-user-jobs schuetz 5`, `slurm-last-user-jobs -j 11991`, `slurm-jobfile 11991` (sacct-Pfad), `slurm-jobpath 11990` (Glob-Fallback), `slurm-jobfile 99999` (rc 1 + Meldung), `slurm-jobfile` ohne Argument (Usage, rc 1)
4. `echo all | slurm-requeue-failed`
5. `slurm-node status gpuh03`, `drain gpuh03 -y`, `resume gpuh03 -y`, `slurm-node drained` (Enter = Abbruch), `slurm-node drained -y`
6. `slurm-node reserve "gpuh02 gpuh03" -s 18:00 -e 20:00 -b drain -y`, `windows`, `release maint-… -y`
7. Interaktive Pfade per ptydrive: Drain-Menü (Pfeile `+\e[B` + Enter `''`, oder Ziffern 1/2/3), Reserve-Wizard (Nodes/Start/Dauer/Modus/j)
8. TUI per ptydrive (Hauptmenü: 1 Cluster, 2 Meine Jobs, 3 Jobs anderer, 4 Letzte, 5 Details, 6 Requeue, 7 Nodes, 8 Fenster, 9 Dashboard, 10 Beenden; Ziffer 0 = Eintrag 10): Pfeile hoch/runter (▸ wandert), `q`/Esc bricht ab, `r` aktualisiert das Dashboard; Menüs merken sich die letzte Auswahl (nach Zurück steht ▸ wieder auf dem zuletzt gewählten Eintrag); Home/End/Pg↑/Pg↓ in langen Pick-Listen (Node-Pick: Problem-Nodes down/drain oben); Cluster (1 → Untermenü sinfo/gpus/Zurück; nach Anzeige Folgemenü „Node auswählen …“ → Aktionen), Meine Jobs (2: Queue/me/pending/cancel; nach Queue/me/pending Folgemenü „Job auswählen …“ → Aktionsmenü Details/Wartedetails/Abbrechen, cancel-Pick mit Enter abbrechen), Jobs anderer (3: Nutzer-Pick `+q` = eigener Nutzer, Nutzung; nach Job-Liste Folgemenü „Job auswählen …“ — bei fremden Jobs kein Abbrechen), Letzte (4: Nutzer + Anzahl → Tabelle → Folgemenü „Job auswählen …“ → Details), Details (5: Job-Pick → Details → Aktionsmenü), Requeue (6), Nodes (7→1 Status → Folgemenü „Node auswählen …“, 7→2 drain/resume mit Helper-Bestätigung, 7→4 drained), Fenster (8→1 Liste → Folgemenü „Fenster auswählen …“ → Reservierung/Freigeben, 8→3 direkter Release-Pick), Reserve-Wizard (8→2); auch einmal mit `NO_COLOR=1`; danach `windows.tsv` auf kanonischen Stand prüfen (2 Fenster, 10 Tab-Spalten)
9. Completion-Funktionen direkt aufrufen (COMP_WORDS/COMP_CWORD setzen, leerer Cursor!) und `complete -p` prüfen — auch `_stui_complete`; `slurm-node d` → drain/drained, `slurm-usage` pos2 (24h/7d/30d/2w), `slurm-tui`-Ansichten inkl. `mine`
10. Standalone-CLI: `bash slurm-helpers.bash help` (rc 0), unbekannte Ansicht (rc 1 + Meldung), ohne TTY (rc 1); Sourcen der Datei darf nichts starten (kein Autostart, keine `_stui_*`-Temps übrig)

## Bash-Fallstricke, die hier reingelaufen sind

- `local a="$(cmd)" b="$a"` — alle Wörter expandieren **vor** jeder Zuweisung; `b` sieht das alte/leere `$a`. Splitten in zwei `local`-Statements.
- `${var#pat}` — das Pattern frisst bis zum schließenden `}`; literal `(` im Pattern muss als `#\(` escapet werden (nicht `#\(`-Varianten mit Klammer im Klartext vergessen).
- `var="$(cmd)" || { echo "...$var..." }` — `$var` ist im Fehlerzweig **schon** überschrieben. Für Fehlermeldungen mit der Original-Eingabe einen `local`-Temp verwenden.
- `mapfile -t arr < <(cmd) || { ... }` — der Exit-Code der Prozess-Substitution geht verloren, `mapfile` selbst gibt 0 zurück: der Fehlerzweig feuert **nie** (reingelaufen bei `_sh_expand_targets` → leeres Fenster mit leerem Namen). Erst in eine Variable fangen (`out="$(cmd)" || return 1`), dann `mapfile -t arr <<< "$out"`.
- `[[ "$n" == $p ]]` mit Hostlist-Pattern (`gpuh[10-12]`) — die Klammer ist eine **Einzelzeichen-Klasse** (`[10-12]` = Zeichen `1`, `0`–`2`), matcht nie auf mehrstellige Ranges: `drain 'gpuh[10-12]'` fand „keine Nodes". Hostlists immer über `scontrol show hostnames` expandieren und das Ergebnis nach `out` sammeln (nicht direkt auf stdout schreiben — das umgeht Leere-Check/Dedup); Globs (`bigmem*`) separat gegen die Node-Liste.
- `IFS=$'\t' read -ra arr <<< "$row"` — `read` kollabiert aufeinanderfolgende Tabs: leere Felder (z. B. `drain_at`/`resume_at` im Soft-Modus) rutschen nach links, die Zeile verliert Spalten. Für die Fensterdatei (10 Spalten) immer `_sh_split_tsv` benutzen — schreibt in das globale Array `_SH_TSV`, nicht in `local`.
- Completion-Tests: `"slurm-q "` per Wortsplitting verliert das leere letzte Wort — COMP_WORDS explizit mit `""` als letztem Element bauen.

## Deployment

```bash
scp /home/opencode/SLURM-helpers/slurm-helpers.bash <login-node>:.slurm-helpers.bash
ssh <login-node> 'chmod +x ~/.slurm-helpers.bash'   # für slurm-tui-Direktaufruf (scp übernimmt +x nicht zuverlässig)
# bashrc-Zeile nur ergänzen, wenn sie fehlt
```

Danach neue Shell. Änderungen an diesem Repo sind erst nach dem scp wirksam — bei "geht nicht auf dem Cluster" immer zuerst fragen, ob kopiert wurde.
