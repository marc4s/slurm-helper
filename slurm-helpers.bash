# slurm-helpers.bash — SLURM-Komfortfunktionen + TUI
#
# Deployment auf dem Cluster-Login-Knoten:
#   Datei nach ~ kopieren und in die ~/.bashrc aufnehmen:
#     [ -f "$HOME/.slurm-helpers.bash" ] && . "$HOME/.slurm-helpers.bash"
#   Direktaufruf startet das TUI:  bash ~/.slurm-helpers.bash [ansicht]
#
# Enthalten:
#   slurm-q [user|all]                            – kompakte, farbige Job-Liste
#   slurm-cancel [jobid…]                         – eigene Jobs abbrechen (Pick + Bestätigung)
#   slurm-pending [jobid]                         – wartende Jobs: Reason, Startzeit, Backlog
#   slurm-gpus                                    – GPU-Belegung je Tier/Node
#   slurm-me                                      – eigene Jobs + gedrain'te Nodes
#   slurm-usage [user] [zeitraum]                 – CPU/GPU-Stunden via sacct
#   slurm-top [intervall]                         – Live-Dashboard (Watch-Loop)
#   slurm-last-user-jobs [user] [n] | -j <jobid>  – letzte beendete Jobs: wann/warum/jobfile/logfile
#   slurm-jobfile <jobid>                         – Jobfile jedes Jobs (auch beendeter/gecancellter)
#   slurm-jobpath <jobid>                         – Pfad des Jobfiles
#   slurm-sinfo [-q]                              – Tier-Matrix, Partition-Belegung, Problem-Nodes (+Logauszug)
#   slurm-requeue-failed [user]                   – fehlgeschlagene Jobs (24 h) requeuen/resubmiten
#   slurm-node ...                                – drain/resume/reserve, Wartungsfenster, drained
#   slurm-tui [ansicht]                           – Menü-Oberfläche über allem
#
# Nur Bash + sinfo/squeue/sacct/scontrol + awk/sed/getent; keine fzf/jq-Abhängigkeiten.
# Farben respektieren NO_COLOR und werden nur an Terminals gedruckt.

# ---- Farben -----------------------------------------------------------------
if [[ -z "${NO_COLOR:-}" ]]; then
    C_RESET=$'\e[0m'; C_BOLD=$'\e[1m'; C_DIM=$'\e[2m'; C_REVERSE=$'\e[7m'
    C_RED=$'\e[31m'; C_GREEN=$'\e[32m'; C_YELLOW=$'\e[33m'
    C_BLUE=$'\e[34m'; C_MAGENTA=$'\e[35m'; C_CYAN=$'\e[36m'
else
    C_RESET=''; C_BOLD=''; C_DIM=''; C_REVERSE=''
    C_RED=''; C_GREEN=''; C_YELLOW=''
    C_BLUE=''; C_MAGENTA=''; C_CYAN=''
fi

_sh_need() {  # $1.. = benötigte Kommandos; Fehlermeldung + return 1 wenn fehlend
    local c
    for c in "$@"; do
        if ! command -v "$c" >/dev/null 2>&1; then
            echo "  $c nicht gefunden - bitte auf dem Cluster-Login-/Submit-Knoten ausführen." >&2
            return 1
        fi
    done
}

# ---- Tier-Mapping (wie vllm-free-nodes) --------------------------------------
_sh_tier_of() {  # $1 = Node-Name -> Hardware-Tier ("" wenn unbekannt)
    case "$1" in
        gpuh11|gpuh12)     echo "H100_4X"    ;;
        gpuh0[1-9]|gpuh10) echo "H100_2X"    ;;
        gpua01)            echo "A100_4X"    ;;
        gpua0[2-5])        echo "A100_2X"    ;;
        gpu0[1-5])         echo "P100_2X"    ;;
        node*)             echo "CPU_STD"    ;;
        bigmem*)           echo "CPU_BIGMEM" ;;
        msd*)              echo "CPU_MSD"    ;;
        *)                 echo ""           ;;
    esac
}
readonly -a _SH_TIER_ORDER=(H100_4X H100_2X A100_4X A100_2X P100_2X CPU_STD CPU_BIGMEM CPU_MSD)

# ---- State-Klassifikation ----------------------------------------------------
# $1 = roher sinfo-State (z. B. "idle*", "down*", "drain", "allocated~")
# setzt globale Variablen: _SH_BASE (idle|mixed|alloc|down|drain|sonst), _SH_FLAG ("*" wenn nicht antwortend)
_sh_class_state() {
    local s="$1" base
    _SH_FLAG=""
    [[ "$s" == *'*' ]] && _SH_FLAG="*"
    base="${s%%[~#%\$@+*]}"          # Power-/Konfigurations-Flags abtrennen
    case "$base" in
        idle)        _SH_BASE="idle"   ;;
        mixed)       _SH_BASE="mixed"  ;;
        allocated|alloc) _SH_BASE="alloc" ;;
        down)        _SH_BASE="down"   ;;
        drain|drng)  _SH_BASE="drain"  ;;
        *)           _SH_BASE="sonst"  ;;
    esac
}

_sh_state_color() {  # $1 = sinfo-/sacct-State -> ANSI-Farbe
    case "$1" in
        idle|COMPLETED)                     echo "$C_GREEN"  ;;
        mixed|RUNNING)                      echo "$C_CYAN"   ;;
        allocated|alloc)                    echo "$C_BLUE"   ;;
        down*|FAILED|NODE_FAIL|BOOT_FAIL|OUT_OF_MEMORY|DEADLINE)
                                            echo "$C_RED"    ;;
        drain*|TIMEOUT|CANCELLED|PREEMPTED) echo "$C_YELLOW" ;;
        *)                                  echo "$C_DIM"    ;;
    esac
}

# ---- WARUM-Text für beendete Jobs ---------------------------------------------
# $1 = State  $2 = ExitCode  $3 = DerivedExitCode  $4 = NodeList
_sh_warum() {
    local state="$1" exit="$2" derived="$3" nodes="$4" code who name
    case "$state" in
        COMPLETED)     echo "ok" ;;
        OUT_OF_MEMORY) echo "OOM" ;;
        FAILED)
            code="${exit%%:*}"
            if [[ "$derived" == *":125" || "$derived" == *":137" ]]; then
                echo "failed (exit $code, derived $derived - OOM-Verdacht)"
            else
                echo "failed (exit $code)"
            fi ;;
        CANCELLED*)
            who="${state#CANCELLED by }"
            if [[ "$who" != "$state" && "$who" =~ ^[0-9]+$ ]]; then
                name="$(getent passwd "$who" 2>/dev/null | cut -d: -f1)"
                echo "cancel (${name:-uid $who})"
            elif [[ "$state" == "CANCELLED by "* ]]; then
                echo "cancel (${state#CANCELLED by })"
            else
                echo "cancel"
            fi ;;
        TIMEOUT)    echo "timeout" ;;
        NODE_FAIL)  echo "node-fail ${nodes}" ;;
        PREEMPTED)  echo "preempted" ;;
        BOOT_FAIL)  echo "boot-fail" ;;
        DEADLINE)   echo "deadline" ;;
        *)          echo "$(echo "$state" | tr 'A-Z_' 'a-z-')" ;;
    esac
}

# ---- Jobfile/Logfile auflösen -------------------------------------------------
# $1 = Command   $2 = WorkDir   -> erster Token, absolut aufgelöst
_sh_resolve_jobfile() {
    # $1 = sacct Command (z.B. "sbatch train.job")  $2 = WorkDir -> Pfad des Jobfiles
    local cmd="$1" workdir="$2" first rest tok
    first="${cmd%% *}"; rest="${cmd#"$first"}"
    [[ -z "$first" ]] && { first="$cmd"; rest=""; }
    # "sbatch script.sh" / "sbatch -x /pfad/job.sh": Script ist das erste
    # Nicht-Options-Argument hinter sbatch
    if [[ "${first##*/}" == "sbatch" ]]; then
        for tok in $rest; do
            [[ "$tok" == -* ]] && continue
            first="$tok"
            break
        done
    fi
    if [[ "$first" == /* ]]; then
        echo "$first"
    else
        echo "${workdir%/}/$first"
    fi
}

# $1 = StdOut-Muster (z. B. .../%j.out)  $2 = JobID  $3 = User  $4 = NodeName  $5 = JobName
_sh_expand_logpattern() {
    local pat="$1"
    pat="${pat//%j/$2}"
    pat="${pat//%u/$3}"
    pat="${pat//%N/$4}"
    pat="${pat//%x/$5}"
    echo "$pat"
}

# $1 = WorkDir  $2 = JobID  -> Fallback: erste Datei im WorkDir mit *<jobid>*
_sh_glob_logfile() {
    local d="$1" id="$2" hit
    [[ -n "$d" && -d "$d" ]] || return 0
    hit="$(compgen -G "$d/*${id}*" 2>/dev/null | head -n1)"
    [[ -n "$hit" ]] && echo "$hit"
}

# $1 = Jobfile  $2 = output|error  -> Pfad aus #SBATCH-Direktiven (--output/-o, --error/-e)
_sh_jobfile_logpath() {
    local f="$1" kind="$2"
    [[ -r "$f" ]] || return 0
    awk -v kind="$kind" '
        /^#SBATCH/ {
            for (i = 2; i <= NF; i++) {
                if (kind == "output") {
                    if ($i ~ /^--output=/) { print substr($i, 10); exit }
                    else if ($i == "--output" && i < NF) { print $(i+1); exit }
                    else if ($i ~ /^-o./ && length($i) > 2) { print substr($i, 3); exit }
                    else if ($i == "-o" && i < NF) { print $(i+1); exit }
                } else {
                    if ($i ~ /^--error=/) { print substr($i, 9); exit }
                    else if ($i == "--error" && i < NF) { print $(i+1); exit }
                    else if ($i ~ /^-e./ && length($i) > 2) { print substr($i, 3); exit }
                    else if ($i == "-e" && i < NF) { print $(i+1); exit }
                }
            }
        }' "$f" 2>/dev/null
}

# $1 = Jobfile  -> Wert von #SBATCH --job-name=<x> / -J <x>, leer wenn nicht gesetzt
_sh_jobfile_jobname() {
    local f="$1"
    [[ -r "$f" ]] || return 0
    awk '
        /^#SBATCH/ {
            for (i = 2; i <= NF; i++) {
                if ($i ~ /^--job-name=/) { print substr($i, 12); exit }
                else if ($i == "--job-name" && i < NF) { print $(i+1); exit }
                else if ($i ~ /^-J./ && length($i) > 2) { print substr($i, 3); exit }
                else if ($i == "-J" && i < NF) { print $(i+1); exit }
            }
        }' "$f" 2>/dev/null
}

# Pfade für Jobfile + Logs eines Jobs auflösen — gemeinsam genutzt von der CLI
# (slurm-jobfile/slurm-jobpath) und der TUI. Setzt _SH_JOB_JOBFILE, _SH_JOB_LOG
# (Output), _SH_JOB_ERR (Error, ggf. == _SH_JOB_LOG) und _SH_JOB_DIAG (Diagnose-
# text für die Fehlermeldung, leer bei Erfolg); rc 1, wenn gar nichts gefunden
# wurde. Reihenfolge: sacct-Feld Command, sonst scontrol-Queue (laufende/
# wartende Jobs), dann WorkDir-Suche mit Bewertung der Kandidaten. Damit
# klappt die Auflösung auch für beendete/gecancelte Jobs, für die
# "scontrol show job" nicht mehr funktioniert.
_sh_job_resolve() {  # $1 = JobID
    local id="$1" row
    _SH_JOB_JOBFILE=""; _SH_JOB_LOG=""; _SH_JOB_ERR=""; _SH_JOB_DIAG=""
    row="$(_slurm_luj_fetch "$id")"
    local jobname="" user="" node="" workdir="" stdout="" stderr=""
    if [[ -n "$row" ]]; then
        _sh_row_map "$(_sh_luj_fields fetch)" "$row"
        jobname="${_SH_ROW[JobName]:-}"; user="${_SH_ROW[User]:-}"
        node="${_SH_ROW[NodeList]%%,*}"; workdir="${_SH_ROW[WorkDir]:-}"
        stdout="${_SH_ROW[StdOut]:-}"; stderr="${_SH_ROW[StdErr]:-}"
        if [[ -n "${_SH_ROW[Command]:-}" ]]; then
            local cmdpath
            cmdpath="$(_sh_resolve_jobfile "${_SH_ROW[Command]}" "$workdir")"
            if [[ -f "$cmdpath" ]]; then
                _SH_JOB_JOBFILE="$cmdpath"
            else
                _SH_JOB_DIAG="Command-Pfad '$cmdpath' (aus sacct) existiert nicht."
            fi
        fi
    else
        local det cmd
        _sh_need scontrol || { _SH_JOB_DIAG="scontrol nicht installiert."; return 1; }
        det="$(scontrol show job "$id" 2>/dev/null)" || det=""
        if [[ -z "$det" ]]; then
            _SH_JOB_DIAG="Job $id weder in der sacct-Historie noch in der Queue (scontrol show job)."
            return 1
        fi
        jobname="$(_sh_sctrl_val "$det" JobName)"
        user="$(_sh_sctrl_val "$det" UserId)"; user="${user%%(*}"
        node="$(_sh_sctrl_val "$det" NodeList)"
        workdir="$(_sh_sctrl_val "$det" WorkDir)"
        stdout="$(_sh_sctrl_val "$det" StdOut)"
        stderr="$(_sh_sctrl_val "$det" StdErr)"
        cmd="$(_sh_sctrl_val "$det" Command)"
        if [[ -n "$cmd" ]]; then
            local cmdpath
            cmdpath="$(_sh_resolve_jobfile "$cmd" "$workdir")"
            if [[ -f "$cmdpath" ]]; then
                _SH_JOB_JOBFILE="$cmdpath"
            else
                _SH_JOB_DIAG="Command-Pfad '$cmdpath' (aus scontrol) existiert nicht."
            fi
        fi
    fi
    # Fallback ohne Command (sacct-Feld nicht unterstützt oder Datei inzwischen
    # gelöscht): WorkDir nach Jobfile-Kandidaten durchsuchen und bewerten:
    #   +4  #SBATCH --job-name=<JobName> passt exakt (stärkstes Signal)
    #   +2  Dateiname enthält JobName (case-insensitiv) oder die JobID
    #   +1  #SBATCH --output-Muster passt zum StdOut-Muster des Jobs
    # Eindeutiger Kandidat wird übernommen, sonst der mit der höchsten
    # Punktzahl (Gleichstand: erster). Ohne jedes Signal bleibt es beim
    # Nichtfinden — _SH_JOB_DIAG meldet dann, was es im WorkDir gab.
    if [[ -z "$_SH_JOB_JOBFILE" && -n "$workdir" && -d "$workdir" ]]; then
        local -a cands=()
        local ext f base score best=0 bestf="" outpat jn
        for ext in job sh sbatch slurm bash; do
            for f in "$workdir"/*."$ext"; do
                [[ -f "$f" ]] || continue
                cands+=("$f")
                score=0
                base="${f##*/}"
                jn="$(_sh_jobfile_jobname "$f")"
                if [[ -n "$jobname" && -n "$jn" && "$jn" == "$jobname" ]]; then
                    score=$(( score + 4 ))
                fi
                if [[ -n "$jobname" && "${base,,}" == *"${jobname,,}"* ]] \
                    || [[ "$base" == *"$id"* ]]; then
                    score=$(( score + 2 ))
                fi
                if [[ -n "$stdout" ]]; then
                    outpat="$(_sh_jobfile_logpath "$f" output)"
                    [[ -n "$outpat" && "$outpat" == "${stdout##*/}" ]] \
                        && score=$(( score + 1 ))
                fi
                if (( score > best )); then best=$score; bestf="$f"; fi
            done
        done
        if (( ${#cands[@]} == 1 )); then
            _SH_JOB_JOBFILE="${cands[0]}"
        elif (( best > 0 )); then
            _SH_JOB_JOBFILE="$bestf"
        elif (( ${#cands[@]} == 0 )); then
            _SH_JOB_DIAG="Keine Jobfile-Kandidaten (*.job/*.sh/*.sbatch/*.slurm/*.bash) in '$workdir'."
        else
            local shown="" cf
            for cf in "${cands[@]:0:6}"; do shown+="${shown:+, }${cf##*/}"; done
            (( ${#cands[@]} > 6 )) && shown+=", …"
            _SH_JOB_DIAG="${#cands[@]} Jobfile-Kandidaten in '$workdir' ($shown) — keiner passt zu JobName '$jobname'."
        fi
    elif [[ -z "$_SH_JOB_JOBFILE" ]]; then
        if [[ -z "$workdir" ]]; then
            _SH_JOB_DIAG="Weder sacct noch Queue liefern ein WorkDir für Job $id."
        else
            _SH_JOB_DIAG="WorkDir '$workdir' (sacct/Queue) existiert nicht."
        fi
    fi
    # Logs: zuerst aus dem Jobfile (#SBATCH --output/--error), sonst sacct/scontrol
    local o="" e=""
    if [[ -n "$_SH_JOB_JOBFILE" && -r "$_SH_JOB_JOBFILE" ]]; then
        o="$(_sh_jobfile_logpath "$_SH_JOB_JOBFILE" output)"
        e="$(_sh_jobfile_logpath "$_SH_JOB_JOBFILE" error)"
        o="$(_sh_expand_logpattern "$o" "$id" "$user" "$node" "$jobname")"
        e="$(_sh_expand_logpattern "$e" "$id" "$user" "$node" "$jobname")"
    fi
    [[ -n "$o" ]] || o="$(_sh_expand_logpattern "$stdout" "$id" "$user" "$node" "$jobname")"
    [[ -n "$e" ]] || e="$(_sh_expand_logpattern "$stderr" "$id" "$user" "$node" "$jobname")"
    # relative Pfade gegen das WorkDir auflösen
    [[ -n "$o" && "$o" != /* && -n "$workdir" ]] && o="$workdir/$o"
    [[ -n "$e" && "$e" != /* && -n "$workdir" ]] && e="$workdir/$e"
    [[ -n "$o" ]] && _SH_JOB_LOG="$o"
    [[ -n "$e" ]] && _SH_JOB_ERR="$e"
    # Fallback: Glob im WorkDir
    if [[ -z "$_SH_JOB_LOG" && -n "$workdir" ]]; then
        _SH_JOB_LOG="$(_sh_glob_logfile "$workdir" "$id")"
    fi
    # Bei Erfolg ist die Diagnose nicht mehr relevant
    [[ -n "$_SH_JOB_JOBFILE" ]] && _SH_JOB_DIAG=""
    [[ -n "$_SH_JOB_JOBFILE" || -n "$_SH_JOB_LOG" || -n "$_SH_JOB_ERR" ]]
}

# ---- kurze Pfaddarstellung ----------------------------------------------------
_sh_base() { echo "${1##*/}"; }

_sh_shortdir() {  # $1 = Pfad -> mit ~ abgekürzt
    local p="$1"
    [[ "$p" == "$HOME"* ]] && p="~${p#$HOME}"
    echo "$p"
}

# =============================================================================
# slurm-q [user|all] - kompakte, farbige Job-Liste (Default: eigene Jobs)
# =============================================================================
slurm-q() {
    _sh_need squeue || return 1
    local user="${1:-$USER}" show_user=0 out
    if [[ "$user" == "all" || "$user" == "-a" ]]; then user=""; show_user=1; fi

    local -a sq=(-h -o '%i|%P|%j|%u|%T|%M|%L|%D|%N|%R')
    [[ -n "$user" ]] && sq+=(-u "$user")
    out="$(squeue "${sq[@]}")" || return 1
    if [[ -z "$out" ]]; then
        echo "keine Jobs${user:+ für $user} in der Queue"
        return 0
    fi

    printf '%s\n' "${C_BOLD}$(printf '%-9s %-8s %-24s %-4s %-9s %-9s %-4s %s' \
        JOBID PART NAME STATE LAUF REST N NODELIST/REASON)${C_RESET}"
    local id part name juser state elapsed left nnodes nodes reason color extra
    while IFS='|' read -r id part name juser state elapsed left nnodes nodes reason; do
        [[ -n "$id" ]] || continue
        part="${part%\*}"
        color="$(_sh_state_color "$state")"
        reason="${reason#\(}"; reason="${reason%\)}"    # %R liefert oft (...)
        if [[ "$state" == "PENDING" ]]; then
            extra="(${reason:-Priority})"
        elif [[ "$state" == "RUNNING" && -n "$reason" && "$reason" != "None" ]]; then
            extra="(${reason})"
        else
            extra="$nodes"
        fi
        printf '%-9s %-8s %-24.24s %s%-4s%s %-9s %-9s %-4s %s\n' \
            "$id" "$part" "$name" "$color" "$state" "$C_RESET" \
            "$elapsed" "$left" "${nnodes:-1}" "$extra"
    done <<< "$out"
}

# =============================================================================
# slurm-last-user-jobs [user] [n]      - Tabelle der letzten beendeten Jobs
# slurm-last-user-jobs -j <jobid>      - Detailansicht eines Jobs
# Defaults: 20 Jobs, lookback 7 Tage.  Ohne Argumente: interaktiver Modus.
# =============================================================================
# sacct-Feld "Command" wird von manchen SLURM-Versionen abgelehnt
# ("Invalid field requested") - einmalig proben und cachen
_SH_SACCT_CMD_OK=""
_sh_sacct_cmd_ok() {
    if [[ -z "$_SH_SACCT_CMD_OK" ]]; then
        local err
        err="$(sacct -P -n -X -S now-1hour --format=Command%128 2>&1 >/dev/null)"
        if [[ "$err" == *"Invalid field"* ]]; then
            _SH_SACCT_CMD_OK=0
        else
            _SH_SACCT_CMD_OK=1
        fi
    fi
    (( _SH_SACCT_CMD_OK == 1 ))
}

# sacct-Format + Feldnamen der luj-Abfragen (ohne Command, falls nicht unterstützt)
_sh_luj_fmt() {  # $1 = fetch|table
    local has_cmd=0
    _sh_sacct_cmd_ok && has_cmd=1
    case "$1" in
        fetch)
            if (( has_cmd )); then
                printf '%s' 'JobID%20,JobName%64,Partition%20,State%24,ExitCode%12,DerivedExitCode%12,Elapsed%12,End%20,Start%20,Submit%20,NNodes%8,NodeList%64,User%24,WorkDir%128,Command%128,StdOut%128,StdErr%128,Reason%64'
            else
                printf '%s' 'JobID%20,JobName%64,Partition%20,State%24,ExitCode%12,DerivedExitCode%12,Elapsed%12,End%20,Start%20,Submit%20,NNodes%8,NodeList%64,User%24,WorkDir%128,StdOut%128,StdErr%128,Reason%64'
            fi ;;
        table)
            if (( has_cmd )); then
                printf '%s' 'JobID%20,JobName%64,Partition%20,State%24,ExitCode%12,DerivedExitCode%12,Elapsed%12,End%20,Start%20,NNodes%8,NodeList%64,User%24,WorkDir%128,Command%128,StdOut%128'
            else
                printf '%s' 'JobID%20,JobName%64,Partition%20,State%24,ExitCode%12,DerivedExitCode%12,Elapsed%12,End%20,Start%20,NNodes%8,NodeList%64,User%24,WorkDir%128,StdOut%128'
            fi ;;
    esac
}
_sh_luj_fields() {  # $1 = fetch|table -> Feldnamen (Reihenfolge = Spalten)
    local has_cmd=0
    _sh_sacct_cmd_ok && has_cmd=1
    case "$1" in
        fetch)
            if (( has_cmd )); then
                printf '%s' 'JobID JobName Partition State ExitCode DerivedExitCode Elapsed End Start Submit NNodes NodeList User WorkDir Command StdOut StdErr Reason'
            else
                printf '%s' 'JobID JobName Partition State ExitCode DerivedExitCode Elapsed End Start Submit NNodes NodeList User WorkDir StdOut StdErr Reason'
            fi ;;
        table)
            if (( has_cmd )); then
                printf '%s' 'JobID JobName Partition State ExitCode DerivedExitCode Elapsed End Start NNodes NodeList User WorkDir Command StdOut'
            else
                printf '%s' 'JobID JobName Partition State ExitCode DerivedExitCode Elapsed End Start NNodes NodeList User WorkDir StdOut'
            fi ;;
    esac
}

# Pipe-Zeile nach Feldnamen parsen -> _SH_ROW[name]=wert
declare -A _SH_ROW=()
_sh_row_map() {  # $1 = Feldnamen (Leerzeichen), $2 = Zeile
    local -a names=() vals=()
    IFS=' ' read -ra names <<< "$1"
    IFS='|' read -ra vals <<< "$2"
    local i
    _SH_ROW=()
    for i in "${!names[@]}"; do _SH_ROW["${names[i]}"]="${vals[i]:-}"; done
}
_SH_LUJ_SHOW=12   # Zeilen im Log-/Jobfile-Auszug

_slurm_luj_usage() {
    cat <<'USAGE'
slurm-last-user-jobs - letzte beendete Jobs (abgeschlossen/fehlgeschlagen)

  slurm-last-user-jobs              interaktiv: Nutzer wählen, Tabelle, Job-Details
  slurm-last-user-jobs <user>       Tabelle der letzten 20 Jobs (7 Tage) von <user>
  slurm-last-user-jobs <user> <n>   letzte <n> Jobs
  slurm-last-user-jobs -j <jobid>   Detailansicht: Metadaten, Jobfile, Logauszug

Tabelle: JOBID · WANN (Ende + Laufzeit) · WARUM (State/ExitCode) · NAME ·
         PART · NODES · JOBFILE · LOGFILE (basenames; Pfade in der Detailansicht)
USAGE
}

# $1 = JobID  -> alle sacct-Felder des (Haupt-)Records als Pipe-Zeile
_slurm_luj_fetch() {
    local id="$1"
    sacct -P -n -X -j "$id" --format="$(_sh_luj_fmt fetch)" 2>/dev/null | head -n1
}

_slurm_luj_table() {
    # $1 = user  $2 = n  -> Tabelle auf stdout
    local user="$1" n="$2"
    local raw
    raw="$(sacct -P -n -X -u "$user" -S now-7days -E now \
            --format="$(_sh_luj_fmt table)" 2>/dev/null \
          | awk -F'|' '$1 !~ /\./' \
          | sort -t'|' -k8,8r | head -n "$n")"
    if [[ -z "$raw" ]]; then
        echo "keine beendeten Jobs von $user in den letzten 7 Tagen (sacct-Historie leer?)"
        return 0
    fi

    printf '%s\n' "${C_BOLD}$(printf '%-8s %-13s %-24s %-22s %-5s %-8s %-20s %-24s' \
        JOBID WANN WARUM NAME PART NODES JOBFILE LOGFILE)${C_RESET}"
    local tfields row
    tfields="$(_sh_luj_fields table)"
    while IFS= read -r row; do
        [[ -n "$row" ]] || continue
        _sh_row_map "$tfields" "$row"
        local color wann warum jobfile logfile
        color="$(_sh_state_color "${_SH_ROW[State]:-}")"
        wann="$(date -d "${_SH_ROW[End]:-}" '+%m-%d %H:%M' 2>/dev/null || echo "${_SH_ROW[End]:-?}")"
        wann="$wann ${_SH_ROW[Elapsed]:-}"
        warum="$(_sh_warum "${_SH_ROW[State]:-}" "${_SH_ROW[ExitCode]:-}" "${_SH_ROW[DerivedExitCode]:-}" "${_SH_ROW[NodeList]:-}")"
        jobfile=""
        [[ -n "${_SH_ROW[Command]:-}" ]] && jobfile="$(_sh_resolve_jobfile "${_SH_ROW[Command]}" "${_SH_ROW[WorkDir]:-}")"
        [[ -n "$jobfile" && -f "$jobfile" ]] || jobfile="${jobfile:+$jobfile?}"
        logfile=""
        if [[ -n "${_SH_ROW[StdOut]:-}" ]]; then
            logfile="$(_sh_expand_logpattern "${_SH_ROW[StdOut]}" "${_SH_ROW[JobID]:-}" "${_SH_ROW[User]:-}" "${_SH_ROW[NodeList]%%,*}" "${_SH_ROW[JobName]:-}")"
        fi
        if [[ -z "$logfile" || ! -f "$logfile" ]]; then
            logfile="$(_sh_glob_logfile "${_SH_ROW[WorkDir]:-}" "${_SH_ROW[JobID]:-}")"
        fi
        if [[ -n "$logfile" && -f "$logfile" ]]; then
            logfile="$(_sh_base "$logfile")"
        elif [[ -n "$logfile" ]]; then
            logfile="$(_sh_base "$logfile")?"
        else
            logfile="-"
        fi
        jobfile="$(_sh_base "$jobfile")"
        printf '%-8s %-13s %s%-24.24s%s %-22.22s %-5.5s %-8.8s %-20.20s %-24.24s\n' \
            "${_SH_ROW[JobID]:-}" "$wann" "$color" "$warum" "$C_RESET" "${_SH_ROW[JobName]:-}" "${_SH_ROW[Partition]:-}" \
            "${_SH_ROW[NodeList]:-1}" "$jobfile" "$logfile"
    done <<< "$raw"
}

_slurm_luj_details() {
    # $1 = JobID -> Kopfblock + Jobfile + Logauszug
    local id="$1" row
    row="$(_slurm_luj_fetch "$id")"
    if [[ -z "$row" ]]; then
        # evtl. laufender Job -> scontrol als Fallback
        if command -v scontrol >/dev/null 2>&1 && scontrol show job "$id" >/dev/null 2>&1; then
            echo "Job $id läuft noch - Metadaten via scontrol:"
            scontrol show job "$id" 2>/dev/null | awk '
                BEGIN {
                    n = split("JobName UserId JobState Reason RunTime TimeLimit SubmitTime StartTime EndTime Partition NodeList NumNodes NumCPUs Command WorkDir StdOut", w, " ")
                    for (i = 1; i <= n; i++) want[w[i]] = 1
                }
                {
                    m = split($0, tok, /[ \t]+/)
                    for (i = 1; i <= m; i++) {
                        if (tok[i] !~ /=/) {           # Wert mit Leerzeichen
                            if (k != "" && want[k]) v = v " " tok[i]
                            continue
                        }
                        if (k != "" && want[k]) printf "  %-16s %s\n", k, v
                        k = tok[i]; sub(/=.*/, "", k)
                        v = tok[i]; sub(/^[^=]*=/, "", v)
                    }
                }
                END { if (k != "" && want[k]) printf "  %-16s %s\n", k, v }'
            return 0
        fi
        echo "Job $id nicht in der sacct-Historie gefunden." >&2
        return 1
    fi

    local -a fields=()
    IFS=' ' read -ra fields <<< "$(_sh_luj_fields fetch)"
    _sh_row_map "$(_sh_luj_fields fetch)" "$row"
    echo "${C_BOLD}── Job $id ─────────────────────────────────────────────${C_RESET}"
    local fn
    for fn in "${fields[@]}"; do
        [[ -n "${_SH_ROW[$fn]:-}" ]] || continue
        case "$fn" in
            WorkDir|Command|StdOut)
                printf '  %-16s %s\n' "$fn" "$(_sh_shortdir "${_SH_ROW[$fn]}")" ;;
            *)
                printf '  %-16s %s\n' "$fn" "${_SH_ROW[$fn]}" ;;
        esac
    done

    # Jobfile
    local jobfile=""
    [[ -n "${_SH_ROW[Command]:-}" ]] && \
        jobfile="$(_sh_resolve_jobfile "${_SH_ROW[Command]}" "${_SH_ROW[WorkDir]:-}")"
    if [[ -n "$jobfile" && -r "$jobfile" ]]; then
        echo "${C_BOLD}── Jobfile: $(_sh_shortdir "$jobfile") ──${C_RESET}"
        sed -n "1,${_SH_LUJ_SHOW}p" "$jobfile" | sed 's/^/  /'
    elif [[ -n "$jobfile" ]]; then
        echo "  (Jobfile nicht lesbar: $(_sh_shortdir "$jobfile"))"
    fi

    # Log
    local logfile
    logfile="$(_sh_expand_logpattern "${_SH_ROW[StdOut]:-}" "$id" "${_SH_ROW[User]:-}" "${_SH_ROW[NodeList]%%,*}" "${_SH_ROW[JobName]:-}")"
    [[ -z "$logfile" || ! -f "$logfile" ]] && logfile="$(_sh_glob_logfile "${_SH_ROW[WorkDir]:-}" "$id")"
    if [[ -n "$logfile" && -r "$logfile" ]]; then
        echo "${C_BOLD}── Log (letzte $_SH_LUJ_SHOW Zeilen): $(_sh_shortdir "$logfile") ──${C_RESET}"
        tail -n "$_SH_LUJ_SHOW" "$logfile" | sed 's/^/  /'
        if [[ "${_SH_ROW[State]:-}" == FAILED* ]]; then
            echo "${C_BOLD}── Fehlermuster im Log ──${C_RESET}"
            grep -nE 'Traceback|CUDA|error|Error|ERROR|out of memory|OOM|Killed|Fatal|FATAL' "$logfile" 2>/dev/null | tail -n 8 | sed 's/^/  /' \
                || echo "  (keine typischen Fehlermuster gefunden)"
        fi
    else
        echo "  (Log nicht lesbar/kein StdOut-Muster bekannt)"
    fi
}

slurm-last-user-jobs() {
    local n=20 user="" jobid=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -h|--help) _slurm_luj_usage; return 0 ;;
            -j|--job)
                [[ -n "${2:-}" ]] || { echo "slurm-last-user-jobs: -j braucht eine JobID" >&2; return 1; }
                jobid="$2"; shift 2 ;;
            -*) echo "unbekannte Option: $1" >&2; _slurm_luj_usage >&2; return 1 ;;
            *)
                if [[ -z "$user" ]]; then user="$1"
                elif [[ "$n" == 20 && "$1" =~ ^[0-9]+$ ]]; then n="$1"
                else echo "überzähliges Argument: $1" >&2; return 1
                fi
                shift ;;
        esac
    done

    _sh_need sacct || return 1

    if [[ -n "$jobid" ]]; then
        _slurm_luj_details "$jobid"
        return $?
    fi

    # interaktiver Modus: Nutzer wählen
    if [[ -z "$user" ]]; then
        _sh_need squeue || return 1
        local -a users=()
        mapfile -t users < <( { squeue -h -o '%u' 2>/dev/null; \
              sacct -P -n -X -S now-7days --format=User%24 2>/dev/null | awk -F'|' '$1!=""{print $1}'; } \
              | sort -u )
        users=("$USER" "${users[@]}")
        local -a uniq=() seen=()
        local u
        for u in "${users[@]}"; do
            [[ " ${seen[*]:-} " == *" $u "* ]] || { seen+=("$u"); uniq+=("$u"); }
        done
        users=("${uniq[@]}")
        if (( ${#users[@]} == 1 )); then
            user="$USER"
        else
            echo "Für welchen Nutzer?"
            select user in "${users[@]}"; do
                [[ -n "$user" ]] && break
            done
            [[ -n "$user" ]] || return 0
        fi
    fi

    _slurm_luj_table "$user" "$n" || return 1

    # interaktive Detailauswahl, wenn Terminal
    if [[ -t 0 ]]; then
        local pick
        while :; do
            read -r -p "JobID für Details (Enter = Ende): " pick
            [[ -z "$pick" ]] && break
            _slurm_luj_details "$pick" || true
            echo
        done
    fi
}

# =============================================================================
# slurm-jobfile <jobid>  - Jobfile eines Jobs ausgeben (cat)
# slurm-jobpath <jobid>  - Pfad des Jobfiles ausgeben
#   Funktioniert für ALLE Job-States: sacct-Historie (auch beendete/gecancelte
#   Jobs), Fallback scontrol-Queue (laufende/wartende), dann WorkDir-Suche mit
#   Bewertung der Kandidaten. Auflösunggeteilt mit der TUI (_sh_job_resolve).
# =============================================================================
_sh_jobfile_usage() {
    cat <<'USAGE'
slurm-jobfile / slurm-jobpath - Jobfile eines beliebigen Jobs finden

  slurm-jobfile <jobid>   Inhalt des Jobfiles ausgeben (cat)
  slurm-jobpath <jobid>   Pfad des Jobfiles ausgeben

Funktioniert für laufende, wartende UND beendete Jobs (scontrol show job
kennzeichnet beendete Jobs nicht mehr - dann hilft sacct bzw. der WorkDir-Fallback).
Auflösungsreihenfolge:
  1. sacct-Feld Command (sofern der Cluster es liefert)
  2. scontrol show job (solange der Job im Controller bekannt ist)
  3. WorkDir-Suche: Kandidaten *.job/*.sh/*.sbatch/*.slurm/*.bash werden
     bewertet (#SBATCH --job-name, Dateiname, --output-Muster); der beste
     Kandidat gewinnt, bei Gleichstand der erste
USAGE
}

slurm-jobpath() {
    local id="" a
    for a in "$@"; do
        case "$a" in
            -h|--help) _sh_jobfile_usage; return 0 ;;
            -*) echo "unbekannte Option: $a" >&2; _sh_jobfile_usage >&2; return 1 ;;
            *) if [[ -z "$id" ]]; then id="$a"; else echo "überzähliges Argument: $a" >&2; return 1; fi ;;
        esac
    done
    [[ -n "$id" ]] || { echo "Usage: slurm-jobpath <jobid>" >&2; return 1; }
    _sh_need sacct || return 1
    _sh_job_resolve "$id" >/dev/null 2>&1 || true
    if [[ -z "$_SH_JOB_JOBFILE" ]]; then
        echo "Kein Jobfile für Job $id gefunden." >&2
        [[ -n "${_SH_JOB_DIAG:-}" ]] && echo "  $_SH_JOB_DIAG" >&2
        return 1
    fi
    printf '%s\n' "$_SH_JOB_JOBFILE"
}

slurm-jobfile() {
    local id="" a
    for a in "$@"; do
        case "$a" in
            -h|--help) _sh_jobfile_usage; return 0 ;;
            -*) echo "unbekannte Option: $a" >&2; _sh_jobfile_usage >&2; return 1 ;;
            *) if [[ -z "$id" ]]; then id="$a"; else echo "überzähliges Argument: $a" >&2; return 1; fi ;;
        esac
    done
    [[ -n "$id" ]] || { echo "Usage: slurm-jobfile <jobid>" >&2; return 1; }
    _sh_need sacct || return 1
    _sh_job_resolve "$id" >/dev/null 2>&1 || true
    if [[ -z "$_SH_JOB_JOBFILE" ]]; then
        echo "Kein Jobfile für Job $id gefunden." >&2
        [[ -n "${_SH_JOB_DIAG:-}" ]] && echo "  $_SH_JOB_DIAG" >&2
        return 1
    fi
    local path="$_SH_JOB_JOBFILE"
    if [[ ! -r "$path" ]]; then
        echo "Jobfile nicht lesbar: $path" >&2
        return 1
    fi
    cat "$path"
}

# =============================================================================
# slurm-sinfo [-q] - Tier-/Zustands-Matrix, Partition-Belegung, Problem-Nodes
#   Block 1: Knoten je Hardware-Tier nach Zustand (idle/mixed/alloc/down+drain/sonst)
#   Block 2: laufende/pending Jobs je Partition (aus squeue)
#   Block 3: Problem-Nodes mit Grund und - wenn lesbar - Logauszug (slurmctld/journalctl)
#   -q  ohne Logauszug
# =============================================================================
_slurm_sinfo_usage() {
    cat <<'USAGE'
slurm-sinfo [-q] - Cluster-Überblick

  Tier-Matrix    Knoten je Hardware-Tier (H100_4X ...) nach Zustand;
                 Spalte "n-antw" = nicht antwortende Knoten (State-Kennzeichnung *)
  Partition      laufende/pending Jobs je Partition (Default-Partition mit *)
  Problem-Nodes  down/drained/sonstige Knoten mit Grund; wenn lesbar (root bzw.
                 Lese-Rechte) automatisch ein Logauszug aus dem slurmctld-Log,
                 sonst nur der Reason-Text.  -q schaltet den Logauszug ab.
USAGE
}

# -> Pfad eines lesbaren slurmctld-Logs oder Rückkehr 1
_sh_ctld_log() {
    local f
    for f in /var/log/slurm/slurmctld.log /var/log/slurmctld.log /var/log/slurm-llnl/slurmctld.log; do
        [[ -r "$f" ]] && { echo "$f"; return 0; }
    done
    for f in /var/log/slurm*/slurmctld.log; do
        [[ -r "$f" ]] && { echo "$f"; return 0; }
    done
    return 1
}

_sh_node_log_excerpt() {  # $1 = Node, $2 = Quelle (grep:<pfad>|journal)
    local node="$1" src="$2"
    case "$src" in
        grep:*)  grep -h -- "$node" "${src#grep:}" 2>/dev/null | tail -n 4 ;;
        journal) journalctl -u slurmctld --no-pager -n 400 2>/dev/null | grep -- "$node" | tail -n 4 ;;
    esac
}

slurm-sinfo() {
    local opt_q=0
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -q|--quiet) opt_q=1; shift ;;
            -h|--help)  _slurm_sinfo_usage; return 0 ;;
            *) echo "unbekannte Option: $1 (-h für Hilfe)" >&2; return 1 ;;
        esac
    done
    _sh_need sinfo || return 1

    local raw
    raw="$(sinfo -N -h -o '%N|%P|%T|%E|%H')" || return 1
    [[ -n "$raw" ]] || { echo "sinfo lieferte keine Nodes."; return 1; }

    # ---- Nodes einsammeln ---------------------------------------------------
    local -A N_BASE=() N_FLAG=() N_PARTS=() N_REASON=() N_SINCE=()
    local name parts state reason since hn
    local -a hnames=()
    while IFS='|' read -r name parts state reason since; do
        [[ -n "$name" ]] || continue
        parts="${parts%\*}"
        _sh_class_state "$state"
        mapfile -t hnames < <(scontrol show hostnames "$name" 2>/dev/null)
        (( ${#hnames[@]} > 0 )) || hnames=("$name")
        for hn in "${hnames[@]}"; do
            if [[ -z "${N_BASE[$hn]+x}" ]]; then
                N_BASE[$hn]="$_SH_BASE"
                N_PARTS[$hn]="$parts"
            elif [[ ",${N_PARTS[$hn]}," != *",$parts,"* ]]; then
                N_PARTS[$hn]="${N_PARTS[$hn]},$parts"
            fi
            [[ -n "$_SH_FLAG" ]] && N_FLAG[$hn]="*"
            N_REASON[$hn]="$reason"
            N_SINCE[$hn]="$since"
        done
    done <<< "$raw"

    # ---- Block 1: Tier-Matrix ------------------------------------------------
    local -A T_N=() T_IDLE=() T_MIXED=() T_ALLOC=() T_DOWN=() T_SONST=() T_FLAG=()
    local -A NODE_TIER=()
    local t n unknown=0
    for n in "${!N_BASE[@]}"; do
        t="$(_sh_tier_of "$n")"
        if [[ -z "$t" ]]; then unknown=$((unknown+1)); continue; fi
        NODE_TIER[$n]="$t"
        (( T_N[$t]++ ))
        case "${N_BASE[$n]}" in
            idle)  (( T_IDLE[$t]++ )) ;;
            mixed) (( T_MIXED[$t]++ )) ;;
            alloc) (( T_ALLOC[$t]++ )) ;;
            down|drain) (( T_DOWN[$t]++ )) ;;
            *)     (( T_SONST[$t]++ )) ;;
        esac
        [[ -n "${N_FLAG[$n]}" ]] && (( T_FLAG[$t]++ ))
    done

    echo "${C_BOLD}Knoten je Tier${C_RESET}"
    printf '%s\n' "${C_BOLD}$(printf '%-10s %3s %5s %6s %6s %7s %6s %7s' \
        TIER N idle mixed alloc down+dr sonst n-antw)${C_RESET}"
    for t in "${_SH_TIER_ORDER[@]}"; do
        [[ -n "${T_N[$t]:-}" ]] || continue
        printf '%-10s %3s %s%5s%s %s%6s%s %s%6s%s %s%7s%s %s%6s%s %s%7s%s\n' \
            "$t" "${T_N[$t]:-0}" \
            "$C_GREEN" "${T_IDLE[$t]:-0}"  "$C_RESET" \
            "$C_CYAN"  "${T_MIXED[$t]:-0}" "$C_RESET" \
            "$C_BLUE"  "${T_ALLOC[$t]:-0}" "$C_RESET" \
            "$C_RED"   "${T_DOWN[$t]:-0}"  "$C_RESET" \
            "$C_YELLOW" "${T_SONST[$t]:-0}" "$C_RESET" \
            "$C_RED"   "${T_FLAG[$t]:-0}"  "$C_RESET"
    done
    (( unknown > 0 )) && echo "${C_DIM}  (+ $unknown Nodes ohne Tier-Mapping)${C_RESET}"
    echo

    # ---- Block 2: Partition-Belegung ----------------------------------------
    if command -v squeue >/dev/null 2>&1; then
        local qraw
        qraw="$(squeue -h -o '%P|%T' 2>/dev/null)"
        if [[ -n "$qraw" ]]; then
            local -A P_RUN=() P_PEND=()
            local p st
            while IFS='|' read -r p st; do
                [[ -n "$p" ]] || continue
                p="${p%\*}"
                case "$st" in
                    RUNNING)  (( P_RUN[$p]++ )) ;;
                    PENDING*) (( P_PEND[$p]++ )) ;;
                esac
            done <<< "$qraw"
            echo "${C_BOLD}Jobs je Partition${C_RESET}"
            printf '%s\n' "${C_BOLD}$(printf '%-12s %8s %8s' PARTITION RUNNING PENDING)${C_RESET}"
            local -a pnames=()
            mapfile -t pnames < <(printf '%s\n' "${!P_RUN[@]}" "${!P_PEND[@]}" | sort -u)
            for p in "${pnames[@]}"; do
                [[ -n "$p" ]] || continue
                printf '%-12s %s%8s%s %s%8s%s\n' \
                    "$p" "$C_CYAN" "${P_RUN[$p]:-0}" "$C_RESET" \
                         "$C_YELLOW" "${P_PEND[$p]:-0}" "$C_RESET"
            done
            echo
        fi
    fi

    # ---- Block 3: Problem-Nodes ---------------------------------------------
    local -a problems=()
    for n in "${!N_BASE[@]}"; do
        case "${N_BASE[$n]}" in
            idle|mixed|alloc) ;;
            *) problems+=("$n") ;;
        esac
    done

    if (( ${#problems[@]} == 0 )); then
        echo "${C_GREEN}keine Problem-Nodes${C_RESET}"
        return 0
    fi
    mapfile -t problems < <(printf '%s\n' "${problems[@]}" | sort)

    # Logquelle nur ermitteln, wenn Auszug gewünscht
    local logsrc="" log
    if (( ! opt_q )); then
        if log="$(_sh_ctld_log)"; then
            logsrc="grep:$log"
        elif command -v journalctl >/dev/null 2>&1 \
             && journalctl -u slurmctld -n 1 --no-pager >/dev/null 2>&1; then
            logsrc="journal"
        fi
    fi

    echo "${C_BOLD}Problem-Nodes${C_RESET}"
    local excerpt since_short
    for n in "${problems[@]}"; do
        t="${NODE_TIER[$n]:-?}"
        printf '  %s%-14s%s %-8s %s%-12s%s %s\n' \
            "${C_BOLD}" "$n${N_FLAG[$n]}" "${C_RESET}" "$t" \
            "$(_sh_state_color "${N_BASE[$n]}")" "${N_BASE[$n]}" "$C_RESET" \
            "${N_PARTS[$n]}"
        if [[ -n "${N_REASON[$n]}" ]]; then
            since_short=""
            [[ -n "${N_SINCE[$n]}" ]] \
                && since_short="$(date -d "${N_SINCE[$n]}" '+%m-%d %H:%M' 2>/dev/null || true)"
            printf '    Grund: %s%s\n' "${N_REASON[$n]}" "${since_short:+ (seit $since_short)}"
        fi
        if [[ -n "$logsrc" ]]; then
            excerpt="$(_sh_node_log_excerpt "$n" "$logsrc")"
            if [[ -n "$excerpt" ]]; then
                echo "    ${C_DIM}Log (letzte Zeilen zu $n):${C_RESET}"
                printf '%s\n' "$excerpt" | sed 's/^/      /'
            fi
        fi
    done
    if (( ! opt_q )) && [[ -z "$logsrc" ]]; then
        echo "  ${C_DIM}(slurmctld-Log nicht lesbar - daher ohne Logauszug; -q unterdrückt den Versuch)${C_RESET}"
    fi
}

# =============================================================================
# slurm-requeue-failed [user] - fehlgeschlagene Jobs der letzten 24 h neu einstellen
#   listet FAILED-Jobs, wählt Nummern, versucht `scontrol requeue`;
#   ohne Rechte/Requeue-Flag Fallback: Resubmit des Jobfiles via sbatch.
# =============================================================================
slurm-requeue-failed() {
    local user="${1:-$USER}"
    _sh_need sacct scontrol || return 1

    local fmt='JobID%20,JobName%64,State%24,End%20,ExitCode%12,WorkDir%128,Command%128'
    _sh_sacct_cmd_ok || fmt='JobID%20,JobName%64,State%24,End%20,ExitCode%12,WorkDir%128'
    local raw
    raw="$(sacct -P -n -X -u "$user" -S now-1day -E now \
            --format="$fmt" 2>/dev/null \
          | awk -F'|' '$1 !~ /\./ && $3 ~ /^FAILED/')"
    if [[ -z "$raw" ]]; then
        printf 'keine fehlgeschlagenen Jobs von %s in den letzten 24 h\n' "$user"
        # Befehlszeile mit ausgeben, damit der Anwender manuell nachjustieren kann
        local _cmd="sacct -P -n -X -u $user -S now-1day -E now --format='$fmt' | awk -F'|' '\$1 !~ /\\./ && \$3 ~ /^FAILED/'"
        printf '%shinweis: selbst pruefen (Nutzer/Zeitraum anpassen):\n  %s%s\n' \
            "${C_DIM:-}" "$_cmd" "${C_RESET:-}"
        return 0
    fi

    echo "${C_BOLD}Fehlgeschlagene Jobs (24 h) von $user:${C_RESET}"
    local -a ids=()
    local i=0 line
    local rfields='JobID JobName State End ExitCode WorkDir'
    _sh_sacct_cmd_ok && rfields+=' Command'
    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        _sh_row_map "$rfields" "$line"
        i=$((i+1)); ids+=("${_SH_ROW[JobID]:-}")
        local jobfile="-"
        [[ -n "${_SH_ROW[Command]:-}" ]] && \
            jobfile="$(_sh_base "$(_sh_resolve_jobfile "${_SH_ROW[Command]}" "${_SH_ROW[WorkDir]:-}")")"
        printf '  %2d) %-9s %-10.10s %-22.22s %s\n' \
            "$i" "${_SH_ROW[JobID]:-}" "$jobfile" \
            "$(date -d "${_SH_ROW[End]:-}" '+%m-%d %H:%M' 2>/dev/null || echo "${_SH_ROW[End]:-?}")"
    done <<< "$raw"

    local pick
    read -r -p "Jobs requeuen (Nummern, 'all', Enter = Abbrechen): " pick
    [[ -z "$pick" ]] && { echo "abgebrochen"; return 0; }

    local -a want=()
    if [[ "$pick" == all ]]; then
        want=("${ids[@]}")
    else
        local num
        for num in $pick; do
            [[ "$num" =~ ^[0-9]+$ ]] && (( num >= 1 && num <= ${#ids[@]} )) && want+=("${ids[$((num-1))]}")
        done
        (( ${#want[@]} == 0 )) && { echo "keine gültige Auswahl"; return 1; }
    fi

    local id jobfile ans
    for id in "${want[@]}"; do
        echo -n "  requeue $id ... "
        if scontrol requeue "$id" >/dev/null 2>&1; then
            echo "${C_GREEN}ok${C_RESET}"
        else
            echo "${C_RED}verweigert${C_RESET} (Requeue-Flag fehlt oder keine Rechte)"
            local cmd workdir
            cmd="$(sacct -P -n -X -j "$id" --format=Command%128 2>/dev/null | head -n1)"
            workdir="$(sacct -P -n -X -j "$id" --format=WorkDir%128 2>/dev/null | head -n1)"
            jobfile=""
            [[ -n "$cmd" ]] && jobfile="$(_sh_resolve_jobfile "$cmd" "$workdir")"
            if [[ -n "$jobfile" && -f "$jobfile" ]]; then
                read -r -p "    Stattdessen resubmit? sbatch $(_sh_shortdir "$jobfile") [j/N] " ans
                if [[ "$ans" == [yYjJ]* ]]; then
                    ( cd "$(dirname "$jobfile")" && sbatch "$(basename "$jobfile")" ) \
                        && echo "    ${C_GREEN}resubmitted${C_RESET}" \
                        || echo "    ${C_RED}sbatch fehlgeschlagen${C_RESET}"
                fi
            else
                echo "    (Jobfile nicht lesbar - kein Resubmit möglich)"
            fi
        fi
    done
}

# =============================================================================
# Bash-Completion: Job-IDs (squeue + sacct) und Subkommandos
# =============================================================================
_sh_jobids() {  # eigene Job-IDs der letzten 7 Tage + Queue
    { squeue -h -o '%i' -u "$USER" 2>/dev/null
      sacct -P -n -X -u "$USER" -S now-7days --format=JobID%20 2>/dev/null \
          | awk -F'|' '$1 !~ /\./'; } | sort -u
}

_sh_users() {  # bekannte Nutzer (Queue + Accounting der letzten 7 Tage)
    { squeue -h -o '%u' 2>/dev/null; \
      sacct -P -n -X -S now-7days --format=User%24 2>/dev/null | awk -F'|' '$1!=""{print $1}'; } \
      | sort -u
}

_slurm_luj_complete() {
    local cur="${COMP_WORDS[COMP_CWORD]}" prev="${COMP_WORDS[COMP_CWORD-1]}"
    if [[ "$cur" == -* ]]; then
        COMPREPLY=($(compgen -W "-j --job -h --help" -- "$cur")); return
    fi
    if [[ "$prev" == "-j" || "$prev" == "--job" ]]; then
        COMPREPLY=($(compgen -W "$(_sh_jobids)" -- "$cur"))
    fi
    # erste Position (Nutzer) bewusst ohne Vorschläge
}

_slurm_q_complete() {
    local cur="${COMP_WORDS[COMP_CWORD]}"
    (( COMP_CWORD != 1 )) && return
    COMPREPLY=($(compgen -W "all $(_sh_users)" -- "$cur"))
}

_slurm_sinfo_complete() {
    local cur="${COMP_WORDS[COMP_CWORD]}"
    (( COMP_CWORD != 1 )) && return
    COMPREPLY=($(compgen -W "-q --quiet -h --help" -- "$cur"))
}

_slurm_requeue_complete() {
    local cur="${COMP_WORDS[COMP_CWORD]}"
    (( COMP_CWORD != 1 )) && return
    COMPREPLY=($(compgen -W "$(_sh_users)" -- "$cur"))
}

_slurm_jobfile_complete() {
    local cur="${COMP_WORDS[COMP_CWORD]}"
    (( COMP_CWORD != 1 )) && return
    COMPREPLY=($(compgen -W "$(_sh_jobids)" -- "$cur"))
}

complete -F _slurm_luj_complete slurm-last-user-jobs 2>/dev/null
complete -F _slurm_q_complete slurm-q 2>/dev/null
complete -F _slurm_sinfo_complete slurm-sinfo 2>/dev/null
complete -F _slurm_requeue_complete slurm-requeue-failed 2>/dev/null
complete -F _slurm_jobfile_complete slurm-jobfile 2>/dev/null
complete -F _slurm_jobfile_complete slurm-jobpath 2>/dev/null

# =============================================================================
# slurm-node - Knoten verwalten: Status, Drain/Resume, Wartungsfenster
#   slurm-node status [targets]       Zustand/Grund/Reservierungen
#   slurm-node drain <targets>        Knoten drainen (mit Job-Check)
#   slurm-node resume <targets>       Drain aufheben (Alias: undrain)
#   slurm-node reserve ...            Wartungsfenster anlegen (Modi: soft/maint/
#                                     drain/drain-resume, -b, sonst Wizard)
#   slurm-node windows                Fenster anzeigen (Countdown/Fälligkeit)
#   slurm-node release <name>         Fenster freigeben (Reservierung/Timer weg,
#                                     optional Resume)
#
#   targets: Komma-/Leerzeichen-getrennt; Tier-Kürzel gpuh gpuh4 gpua gpu cpu all,
#            Node-Namen, Globs (bigmem*) und Hostlists (gpuh[10-12]).  [-y] bestätigt alles vorab.
# =============================================================================
_SH_WIN_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/slurm-node"
_SH_WIN_FILE="$_SH_WIN_DIR/windows.tsv"
_SH_DRAIN_REASON="wartung via slurm-node"

# Konfiguration (optional): ~/.config/slurm-helpers.conf — key=value, # = Kommentar.
#   show_command=0  TUI zeigt den ausgeführten Befehl nicht an (Default: 1 = an)
_SH_SHOW_COMMAND=1
_sh_conf_load() {
    local f="${XDG_CONFIG_HOME:-$HOME/.config}/slurm-helpers.conf"
    local line key val
    [[ -r "$f" ]] || return 0
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%%#*}"
        [[ "$line" == *=* ]] || continue
        key="${line%%=*}"; val="${line#*=}"
        key="${key//[[:space:]]/}"; val="${val//[[:space:]]/}"
        case "$key" in
            show_command) if [[ "$val" == [01] ]]; then _SH_SHOW_COMMAND="$val"; fi ;;
        esac
    done < "$f"
}
_sh_conf_load

_slurm_node_usage() {
    cat <<'USAGE'
slurm-node - Knoten drainen/resumen, Wartungsfenster verwalten

  slurm-node status [targets]      Zustand, Grund, Reservierungen
  slurm-node drain <targets>       drain: neue Jobs werden abgelehnt,
                                   laufende Jobs laufen weiter (mit Job-Check-Menü)
  slurm-node resume <targets>      Drain aufheben (Alias: undrain)
  slurm-node reserve [targets]     Wartungsfenster anlegen; ohne Pflichtangaben Wizard
      -s <start>   jetzt | +2h | HH:MM | YYYY-MM-DDTHH:MM   (Default: jetzt)
      -d <dauer>   2h | 90m | 1d                             (Default: 2h)
      -b <modus>   soft | maint | drain | drain-resume
      -n <name>    Reservierungsname (Default: maint-<datum>-<tier>)
      -r <grund>   Drain-Grund (Default: "wartung via slurm-node")
      -y           alles bestätigt, keine Rückfragen
  slurm-node windows               Fenster mit Countdown und Fälligkeit anzeigen
  slurm-node release <name> [-y]   Fenster freigeben (Reservierung/Timer entfernen,
                                   fragt ob gedrain'te Knoten resumed werden)

  Modi (beim Anlegen eines Fensters):
    soft           Reservierung im Fenster.  Laufende Jobs laufen weiter, neue Jobs
                   können die Knoten im Fenster nicht mehr benutzen.
    maint          Reservierung mit MAINT-Flag.  Zum Fensterstart beendet SLURM
                   laufende Jobs auf diesen Knoten (echtes Kill - vorher warnen!).
    drain          Reservierung + geplanter Drain zum Fensterstart.  Laufende Jobs
                   laufen weiter, neue Jobs werden blockiert; der Drain bleibt,
                   bis jemand resumed.
    drain-resume   wie drain, zusätzlich wird zum Fensterende automatisch resumed.

  targets: Tier-Kürzel (gpuh=gpuh[01-12], gpuh4=gpuh11,gpuh12, gpua, gpu=P100,
           cpu=alle CPU-Knoten, all), Node-Namen, Globs (bigmem*) oder
           Hostlists (gpuh[10-12]).  Komma-/Leerzeichen-getrennt.
  Schreibaktionen brauchen Root-/SlurmAdmin-Rechte; wird das verweigert, gibt es
  einen Hinweis.  Fenster werden in ~/.config/slurm-node/windows.tsv vermerkt;
  geplante Drains laufen via systemd-user-Timer oder at, sonst als Manuell-Hinweis.
USAGE
}

# -> alle bekannten Node-Namen, einer pro Zeile
_sh_all_nodes() {
    local list
    list="$(sinfo -h -o '%N' 2>/dev/null | paste -sd, -)"
    [[ -n "$list" ]] || return 1
    scontrol show hostnames "$list" 2>/dev/null
}

# $1 = Targets-Spezifikation -> expandierte Nodes (eine pro Zeile), sortiert/eindeutig
_sh_expand_targets() {
    local spec="$1" p n t hit
    local -a allnodes=() out=()
    # Exit-Code der Expansion nicht über Prozess-Substitution verlieren (AGENTS.md):
    # erst fangen, dann mapfile.  Scheitert _sh_all_nodes (sinfo weg), bleibt
    # allnodes leer — Node-Namen gehen trotzdem durch (siehe unten), Tier-/Glob-
    # Spezifikationen werden über "leeres out" + return 2 abgefangen.
    local an_out
    an_out="$(_sh_all_nodes 2>/dev/null)" || an_out=""
    if [[ -n "$an_out" ]]; then
        mapfile -t allnodes <<< "$an_out"
    fi
    local IFS=$', \t'   # Komma- ODER Leerzeichen-getrennt
    for p in $spec; do
        [[ -n "$p" ]] || continue
        case "$p" in
            gpuh|gpuh4|gpua|gpu|cpu|all)
                for n in "${allnodes[@]}"; do
                    t="$(_sh_tier_of "$n")"
                    case "$p" in
                        gpuh)  [[ "$t" == H100_* ]] && out+=("$n") ;;
                        gpuh4) [[ "$t" == H100_4X ]] && out+=("$n") ;;
                        gpua)  [[ "$t" == A100_* ]] && out+=("$n") ;;
                        gpu)   [[ "$t" == P100_* ]] && out+=("$n") ;;
                        cpu)   [[ "$t" == CPU_* ]] && out+=("$n") ;;
                        all)   out+=("$n") ;;
                    esac
                done ;;
            *[*]*|*\[*|*\?*)
                # Hostlist-Ausdruck (node[01-05]) über scontrol expandieren —
                # [[ == ]] mit Shell-Glob matcht KEINE mehrstelligen Ranges
                # ([10-12] ist eine Einzelzeichen-Klasse), deshalb hier expandieren
                # und nach out sammeln, nicht direkt auf stdout schreiben
                local hout hn
                hout="$(scontrol show hostnames "$p" 2>/dev/null)" || hout=""
                if [[ -n "$hout" ]]; then
                    while IFS= read -r hn; do [[ -n "$hn" ]] && out+=("$hn"); done <<< "$hout"
                fi
                # ... und/oder Glob gegen die bekannten Nodes (bigmem*)
                for n in "${allnodes[@]}"; do [[ "$n" == $p ]] && out+=("$n"); done ;;
            *)
                # einfacher Node-Name: gegen Node-Liste prüfen, wenn verfügbar
                if (( ${#allnodes[@]} > 0 )); then
                    hit=0
                    for n in "${allnodes[@]}"; do [[ "$n" == "$p" ]] && { hit=1; break; }; done
                    if (( hit )); then out+=("$p")
                    else echo "slurm-node: unbekannter Node '$p' (übersprungen)" >&2; fi
                else
                    out+=("$p")
                fi ;;
        esac
    done
    (( ${#out[@]} == 0 )) && return 2
    printf '%s\n' "${out[@]}" | awk '!seen[$0]++' | sort
}

# $1 = ISO-Zeit -> Sekunden seit Epoch (leer/1 bei Fehler)
_sh_when_epoch() { date -d "$1" +%s 2>/dev/null; }

# $1 = Sekunden -> "2h 15m" / "45m" / "30s"
_sh_humantime() {
    local s="$1" h m
    h=$((s / 3600)); m=$(((s % 3600) / 60))
    if (( s < 0 )); then echo "?"; return; fi
    if (( h > 0 )); then echo "${h}h ${m}m"
    elif (( m > 0 )); then echo "${m}m"
    else echo "${s}s"; fi
}

# $1 = ISO-Zeit -> "in 2h 15m" / "seit 45m" / "jetzt"
_sh_when_rel() {
    local ts="$1" now diff_s
    now=$(date +%s)
    ts=$(_sh_when_epoch "$ts") || { echo "?"; return; }
    diff_s=$(( ts - now ))
    if (( diff_s > 60 )); then echo "in $(_sh_humantime "$diff_s")"
    elif (( diff_s < -60 )); then echo "seit $(_sh_humantime $(( -diff_s )))"
    else echo "jetzt"; fi
}

# $1 = "jetzt"|"+2h"|"HH:MM"|"YYYY-MM-DDTHH:MM[:SS]" -> SLURM-Zeit (ISO)
_sh_parse_when() {
    local w="$1"
    case "$w" in
        now|jetzt) date '+%Y-%m-%dT%H:%M:%S' ;;
        +*)
            local n="${w#+}"
            local unit="${n: -1}" num="${n%?}"
            [[ "$num" =~ ^[0-9]+$ ]] || return 1
            case "$unit" in
                m|min) date -d "now + $num minutes" '+%Y-%m-%dT%H:%M:%S' ;;
                h)     date -d "now + $num hours" '+%Y-%m-%dT%H:%M:%S' ;;
                d)     date -d "now + $num days" '+%Y-%m-%dT%H:%M:%S' ;;
                *) return 1 ;;
            esac ;;
        [0-9][0-9]:[0-9][0-9])
            local t
            t="$(date -d "today $w" '+%Y-%m-%dT%H:%M:%S' 2>/dev/null)" || return 1
            if (( $(date -d "$t" +%s) < $(date +%s) )); then
                t="$(date -d "tomorrow $w" '+%Y-%m-%dT%H:%M:%S')"
            fi
            echo "$t" ;;
        *)
            date -d "$w" '+%Y-%m-%dT%H:%M:%S' 2>/dev/null ;;
    esac
}

# $1 = "2h"|"90m"|"1d" -> Sekunden
_sh_parse_dur() {
    local d="$1"
    [[ "$d" =~ ^[0-9]+(h|m|d|s)?$ ]] || return 1
    case "${d: -1}" in
        h) echo $(( ${d%h} * 3600 )) ;;
        m) echo $(( ${d%m} * 60 )) ;;
        d) echo $(( ${d%d} * 86400 )) ;;
        s) echo "${d%s}" ;;
        *) echo "$d" ;;
    esac
}

_sh_hint_denied() {
    echo "  ${C_YELLOW}Hinweis:${C_RESET} scontrol hat das verweigert." >&2
    echo "  Schreibaktionen brauchen root oder SlurmAdmin (z. B. über den Admin-Account)." >&2
}

# windows.tsv schreiben/lesen: name|mode|nodes|start|end|drain_at|resume_at|sched|status|created
# TSV-Zeile splitten mit leeren Feldern erhalten - IFS=$'\t' read kollabiert
# Folgen von Tabs zu einem Trenner (Tab ist IFS-Whitespace), leere Felder
# wuerden verloren gehen und alles ab drain_at eins nach links ruecken.
# $1 = Zeile, Ergebnis in globalem Array _SH_TSV
_SH_TSV=()
_sh_split_tsv() {
    _SH_TSV=()
    local rest="$1"
    while [[ -n "$rest" ]]; do
        _SH_TSV+=("${rest%%$'\t'*}")
        [[ "$rest" == *$'\t'* ]] || break
        rest="${rest#*$'\t'}"
    done
    [[ "$1" == *$'\t' ]] && _SH_TSV+=("")
    return 0
}

_sh_win_load() {  # füllt globales Array _SH_WIN_ROWS
    _SH_WIN_ROWS=()
    [[ -r "$_SH_WIN_FILE" ]] || return 0
    mapfile -t _SH_WIN_ROWS < <(grep -v '^#' "$_SH_WIN_FILE" 2>/dev/null | grep -v '^$')
}

_sh_win_save_row() {  # $1 = name, $2 = neue Status-Spalte (Zeile muss existieren)
    local name="$1" newstatus="$2" row out=() found=0
    mkdir -p "$_SH_WIN_DIR"
    _sh_win_load
    for row in "${_SH_WIN_ROWS[@]}"; do
        if [[ "${row%%$'\t'*}" == "$name" ]]; then
            _sh_split_tsv "$row"
            local -a f=("${_SH_TSV[@]}")
            while (( ${#f[@]} < 10 )); do f+=(""); done
            f[8]="$newstatus"
            row="$(IFS=$'\t'; echo "${f[*]}")"
            found=1
        fi
        out+=("$row")
    done
    [[ $found -eq 1 ]] && printf '%s\n' "${out[@]}" > "$_SH_WIN_FILE"
}

_sh_win_append() {  # $1..$9 = Spalten name mode nodes start end drain_at resume_at sched status created
    mkdir -p "$_SH_WIN_DIR"
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$@" >> "$_SH_WIN_FILE"
}

# geplanten Job anlegen: $1 = ISO-Zeit  $2 = Unit-Name  $3 = Kommando
# setzt _SH_SCHED (systemd|at|manual)
_sh_schedule_when() {
    local when="$1" unit="$2" cmd="$3"
    if command -v systemd-run >/dev/null 2>&1 \
       && systemctl --user show-environment >/dev/null 2>&1; then
        if systemd-run --user --on-calendar="$when" --unit="$unit" --quiet \
               bash -c "$cmd" >/dev/null 2>&1; then
            _SH_SCHED=systemd; return 0
        fi
    fi
    if command -v at >/dev/null 2>&1; then
        if printf '%s\n' "$cmd" | at "$(date -d "$when" '+%H:%M %Y-%m-%d')" >/dev/null 2>&1; then
            _SH_SCHED=at; return 0
        fi
    fi
    _SH_SCHED=manual; return 1
}

_sh_unschedule() {  # $1 = Unit-Name
    if command -v systemctl >/dev/null 2>&1; then
        systemctl --user stop "$1.timer" "$1.service" 2>/dev/null
        systemctl --user reset-failed "$1.timer" "$1.service" 2>/dev/null
    fi
}

# -----------------------------------------------------------------------------
# slurm-node status [targets]
# -----------------------------------------------------------------------------
_slurm_node_status() {
    local targets="${1:-all}"
    _sh_need sinfo || return 1
    local out
    out="$(_sh_expand_targets "$targets")" || { echo "keine Nodes für '$targets'"; return 1; }
    local -a nodes=()
    mapfile -t nodes <<< "$out"

    # Grund/Zeit je Node einsammeln
    local -A R_REASON=() R_SINCE=() R_STATE=()
    local raw name state reason since hn
    local -a hnames=()
    raw="$(sinfo -N -h -o '%N|%T|%E|%H' 2>/dev/null)"
    while IFS='|' read -r name state reason since; do
        [[ -n "$name" ]] || continue
        mapfile -t hnames < <(scontrol show hostnames "$name" 2>/dev/null)
        (( ${#hnames[@]} > 0 )) || hnames=("$name")
        for hn in "${hnames[@]}"; do
            R_STATE[$hn]="$state"; R_REASON[$hn]="$reason"; R_SINCE[$hn]="$since"
        done
    done <<< "$raw"

    echo "${C_BOLD}NODE           TIER       STATE      GRUND (seit)${C_RESET}"
    local n t st color grund
    for n in "${nodes[@]}"; do
        t="$(_sh_tier_of "$n")"; [[ -n "$t" ]] || t="?"
        st="${R_STATE[$n]:-?}"
        _sh_class_state "$st"
        color="$(_sh_state_color "${_SH_BASE}")"
        grund="${R_REASON[$n]:-}"
        [[ -z "$grund" || "$grund" == "(null)" ]] && grund="-"
        printf '%-14s %-10s %s%-10s%s %s' "$n" "$t" "$color" "$st" "$C_RESET" "$grund"
        if [[ -n "${R_SINCE[$n]:-}" && "$grund" != "-" ]]; then
            printf ' %s(%s)%s' "$C_DIM" "$(date -d "${R_SINCE[$n]}" '+%m-%d %H:%M' 2>/dev/null || echo "${R_SINCE[$n]}")" "$C_RESET"
        fi
        printf '\n'
    done

    # Reservierungen
    if command -v scontrol >/dev/null 2>&1; then
        local res
        res="$(scontrol show res -o 2>/dev/null | awk -F'[ =]' '
            { nm=""; st=""; et=""; nd=""
              for (i=1; i<NF; i++) {
                  if ($i=="ReservationName") { nm=$(i+1) }
                  else if ($i=="StartTime")  { st=$(i+1) }
                  else if ($i=="EndTime")    { et=$(i+1) }
                  else if ($i=="Nodes")      { nd=$(i+1) }
              }
              if (nm!="") print nm "|" st "|" et "|" nd }')"
        if [[ -n "$res" ]]; then
            echo
            echo "${C_BOLD}RESERVIERUNG   START              ENDE               NODES${C_RESET}"
            local nmp stp etp ndp
            while IFS='|' read -r nmp stp etp ndp; do
                printf '%-14s %-18s %-18s %s\n' "$nmp" "$stp" "$etp" "$ndp"
            done <<< "$res"
        fi
    fi
}

# -----------------------------------------------------------------------------
# slurm-node drain <targets> [-r grund] [-y]
# -----------------------------------------------------------------------------
_slurm_node_drain() {
    local spec="" reason="$_SH_DRAIN_REASON" opt_y=0
    local -a pos=()
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -r|--reason) reason="$2"; shift 2 ;;
            -y|--yes) opt_y=1; shift ;;
            -h|--help) _slurm_node_usage; return 0 ;;
            *) pos+=("$1"); shift ;;
        esac
    done
    spec="${pos[*]:-}"
    [[ -n "$spec" ]] || { echo "slurm-node drain: targets fehlen (z. B. slurm-node drain gpuh03)" >&2; return 1; }

    local out
    out="$(_sh_expand_targets "$spec")" \
        || { echo "keine Nodes für '$spec' gefunden"; return 1; }
    local -a nodes=()
    mapfile -t nodes <<< "$out"
    local nodeexpr
    nodeexpr="$(IFS=,; echo "${nodes[*]}")"

    # laufende Jobs auf diesen Nodes
    local jobs nj=0 nu=0
    if command -v squeue >/dev/null 2>&1; then
        jobs="$(squeue -h -t R -w "$nodeexpr" -o '%i|%u|%N|%j' 2>/dev/null)"
        nj="$(printf '%s\n' "$jobs" | grep -c .)"
        nu="$(printf '%s\n' "$jobs" | awk -F'|' '{print $2}' | sort -u | grep -c .)"
    fi

    echo "Drain für ${#nodes[@]} Node(s): ${nodeexpr}"
    local jobtxt="laufende Jobs"
    (( nj == 1 )) && jobtxt="laufender Job"
    if (( nj > 0 )); then
        echo "${C_YELLOW}$nj $jobtxt (${nu} Nutzer):${C_RESET}"
        printf '%s\n' "$jobs" | sed 's/^/  /'
    else
        echo "keine laufenden Jobs auf diesen Nodes"
    fi

    local cancel=0
    if (( nj > 0 )) && [[ -t 0 ]] && (( ! opt_y )); then
        echo
        local candtxt="zusätzlich die $nj $jobtxt oben abbrechen"
        (( nj == 1 )) && candtxt="zusätzlich den laufenden Job oben abbrechen"
        echo "  1) ${C_BOLD}nur drain${C_RESET}         laufende Jobs laufen weiter (drain tötet nie)"
        echo "  2) ${C_BOLD}drain + scancel${C_RESET}   $candtxt"
        echo "  3) ${C_BOLD}abbrechen${C_RESET}"
        local pick
        read -r -p "Auswahl [1-3]: " pick
        case "$pick" in
            1) : ;;
            2) cancel=1 ;;
            *) echo "abgebrochen"; return 0 ;;
        esac
    elif (( ! opt_y )); then
        local ans
        read -r -p "drain ausführen? [j/N] " ans
        [[ "$ans" == [yYjJ]* ]] || { echo "abgebrochen"; return 0; }
    fi

    if ! scontrol update nodename="$nodeexpr" state=drain reason="$reason" 2>/dev/null; then
        _sh_hint_denied
        echo "  Manuell: scontrol update nodename=$nodeexpr state=drain reason=\"$reason\"" >&2
        return 1
    fi
    echo "${C_GREEN}ok${C_RESET} - drain gesetzt (Grund: $reason)"

    if (( cancel )); then
        local jid
        printf '%s\n' "$jobs" | awk -F'|' '{print $1}' | while read -r jid; do
            [[ -n "$jid" ]] || continue
            if scancel "$jid" 2>/dev/null; then
                echo "  scancel $jid ${C_GREEN}ok${C_RESET}"
            else
                echo "  scancel $jid ${C_RED}fehlgeschlagen${C_RESET}"
            fi
        done
    fi
}

# -----------------------------------------------------------------------------
# slurm-node resume <targets> [-y]   (Alias: undrain)
# -----------------------------------------------------------------------------
_slurm_node_resume() {
    local -a pos=()
    local opt_y=0
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -y|--yes) opt_y=1; shift ;;
            -h|--help) _slurm_node_usage; return 0 ;;
            *) pos+=("$1"); shift ;;
        esac
    done
    local spec="${pos[*]:-}"
    [[ -n "$spec" ]] || { echo "slurm-node resume: targets fehlen" >&2; return 1; }

    local out
    out="$(_sh_expand_targets "$spec")" \
        || { echo "keine Nodes für '$spec' gefunden"; return 1; }
    local -a nodes=()
    mapfile -t nodes <<< "$out"
    local nodeexpr
    nodeexpr="$(IFS=,; echo "${nodes[*]}")"

    if (( ! opt_y )); then
        local ans
        read -r -p "resume für $nodeexpr ausführen? [j/N] " ans
        [[ "$ans" == [yYjJ]* ]] || { echo "abgebrochen"; return 0; }
    fi

    if ! scontrol update nodename="$nodeexpr" state=resume 2>/dev/null; then
        _sh_hint_denied
        echo "  Manuell: scontrol update nodename=$nodeexpr state=resume" >&2
        return 1
    fi
    scontrol update nodename="$nodeexpr" reason='' 2>/dev/null || true
    echo "${C_GREEN}ok${C_RESET} - $nodeexpr resumed"
}

# -----------------------------------------------------------------------------
# slurm-node reserve [targets] [-n name] [-s start] [-d dauer] [-e ende] \
#                    [-b modus] [-r grund] [-y]
# -----------------------------------------------------------------------------
_slurm_reserve_wizard() {  # setzt _SH_WZ_*-Variablen
    echo "${C_BOLD}Wartungsfenster anlegen${C_RESET}"
    echo "${C_DIM}Tier-Kürzel: gpuh (gpuh[01-12]), gpuh4 (gpuh11,gpuh12), gpua, gpu (P100), cpu, all${C_RESET}"
    echo "${C_DIM}Mehrere Nodes: Komma oder Leerzeichen getrennt; Globs (bigmem*), Hostlists (gpuh[10-12])${C_RESET}"
    local ans
    read -r -p "Nodes [$_SH_WZ_SPEC]: " ans; ans="${ans:-$_SH_WZ_SPEC}"
    local wz_out
    wz_out="$(_sh_expand_targets "$ans")" || { echo "keine Nodes für '$ans'"; return 1; }
    mapfile -t _SH_WZ_NODES <<< "$wz_out"
    _SH_WZ_SPEC="$ans"
    echo "  -> $(IFS=,; echo "${_SH_WZ_NODES[*]}")"

    read -r -p "Start [jetzt | +2h | HH:MM | 2026-12-24T18:00]: " ans
    _SH_WZ_START="$(_sh_parse_when "${ans:-now}")" || { echo "Start nicht verstanden"; return 1; }

    read -r -p "Dauer [2h]: " ans; ans="${ans:-2h}"
    _SH_WZ_DUR="$(_sh_parse_dur "$ans")" || { echo "Dauer nicht verstanden"; return 1; }

    echo
    echo "Was soll passieren?"
    echo "  1) ${C_BOLD}soft${C_RESET}           Reservierung im Fenster.  Laufende Jobs laufen weiter,"
    echo "                  neue Jobs können die Knoten im Fenster nicht benutzen."
    echo "  2) ${C_BOLD}maint${C_RESET}          Reservierung mit MAINT-Flag.  Zum Fensterstart beendet"
    echo "                  SLURM laufende Jobs auf diesen Knoten (echtes Kill)."
    echo "  3) ${C_BOLD}drain${C_RESET}          Reservierung + geplanter Drain zum Start.  Laufende Jobs"
    echo "                  laufen weiter, neue Jobs werden blockiert - bis zum Resume."
    echo "  4) ${C_BOLD}drain-resume${C_RESET}   wie drain, zum Fensterende wird automatisch resumed."
    read -r -p "Modus [1-4]: " ans
    case "$ans" in
        1|soft)          _SH_WZ_MODE=soft ;;
        2|maint)         _SH_WZ_MODE=maint ;;
        3|drain)         _SH_WZ_MODE=drain ;;
        4|drain-resume)  _SH_WZ_MODE=drain-resume ;;
        *) echo "ungültiger Modus"; return 1 ;;
    esac
    if [[ "$_SH_WZ_MODE" == maint ]]; then
        local nj
        nj="$(squeue -h -t R -w "$(IFS=,; echo "${_SH_WZ_NODES[*]}")" -o '%i|%u|%N|%j' 2>/dev/null | grep -c . || true)"
        if (( nj > 0 )); then
            local jw="laufende Jobs"; (( nj == 1 )) && jw="laufender Job"
            echo "${C_YELLOW}Achtung: $nj $jw auf diesen Nodes - MAINT beendet sie beim Start!${C_RESET}"
        fi
    fi
    return 0
}

_slurm_node_reserve() {
    local spec="" name="" start_arg="" dur_arg="" end_arg="" mode="" opt_y=0
    local -a pos=()
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -n|--name) name="$2"; shift 2 ;;
            -s|--start) start_arg="$2"; shift 2 ;;
            -d|--duration) dur_arg="$2"; shift 2 ;;
            -e|--end) end_arg="$2"; shift 2 ;;
            -b|--mode) mode="$2"; shift 2 ;;
            -r|--reason) _SH_RES_REASON="$2"; shift 2 ;;
            -y|--yes) opt_y=1; shift ;;
            -h|--help) _slurm_node_usage; return 0 ;;
            *) pos+=("$1"); shift ;;
        esac
    done
    spec="${pos[*]:-}"
    _sh_need scontrol || return 1

    _SH_WZ_SPEC="${spec:-gpuh}" _SH_WZ_START="" _SH_WZ_DUR=7200 _SH_WZ_MODE="${mode:-}"
    _SH_RES_REASON="${_SH_RES_REASON:-$_SH_DRAIN_REASON}"
    local nodes_spec="$spec"
    local -a nodes=()

    # Wizard, wenn Pflichtangaben fehlen
    if [[ -z "$spec" || -z "$start_arg" || -z "$mode" ]] && [[ -t 0 ]]; then
        _slurm_reserve_wizard || return 1
        nodes_spec="$_SH_WZ_SPEC"
        local wout
        wout="$(_sh_expand_targets "$nodes_spec")" || return 1
        mapfile -t nodes <<< "$wout"
        start_arg="${start_arg:-$_SH_WZ_START}"
        start_arg="$(date -d "$start_arg" '+%Y-%m-%dT%H:%M:%S')"
        [[ -n "$mode" ]] || mode="$_SH_WZ_MODE"
        # dur_arg bleibt leer, wenn nicht per CLI gegeben; _SH_WZ_DUR hält die Wizard-Sekunden
    else
        [[ -n "$spec" ]] || { echo "slurm-node reserve: targets fehlen (-h)" >&2; return 1; }
        [[ -n "$mode" ]] || mode=soft
        case "$mode" in soft|maint|drain|drain-resume) ;; *) echo "unbekannter Modus: $mode (soft|maint|drain|drain-resume)" >&2; return 1 ;; esac
        local cout
        cout="$(_sh_expand_targets "$spec")" \
            || { echo "keine Nodes für '$spec' gefunden"; return 1; }
        mapfile -t nodes <<< "$cout"
        [[ -n "$start_arg" ]] || start_arg=now
        local parsed_start
        parsed_start="$(_sh_parse_when "$start_arg")" \
            || { echo "Start '$start_arg' nicht verstanden" >&2; return 1; }
        start_arg="$parsed_start"
        [[ -n "$dur_arg" ]] || dur_arg=2h
    fi
    (( ${#nodes[@]} > 0 )) || { echo "slurm-node reserve: keine gültigen Nodes" >&2; return 1; }
    if [[ -n "$dur_arg" ]]; then
        _SH_WZ_DUR="$(_sh_parse_dur "$dur_arg")" || { echo "Dauer '$dur_arg' nicht verstanden" >&2; return 1; }
    fi

    local start_s end start_iso
    start_s="$(_sh_when_epoch "$start_arg")"
    if [[ -n "$end_arg" ]]; then
        end="$(_sh_parse_when "$end_arg")" || { echo "Ende '$end_arg' nicht verstanden" >&2; return 1; }
    else
        end="$(date -d "@$(( start_s + _SH_WZ_DUR ))" '+%Y-%m-%dT%H:%M:%S')"
    fi
    start_iso="$start_arg"

    local nodeexpr
    nodeexpr="$(IFS=,; echo "${nodes[*]}")"
    if [[ -z "$name" ]]; then
        local ntier; ntier="$(_sh_tier_of "${nodes[0]}")"
        [[ -n "$ntier" ]] || ntier="${nodes[0]}"
        name="maint-$(date +%Y%m%d)-$ntier"
    fi

    # Zusammenfassung + Bestätigung
    echo
    echo "  Fenster : $name ($mode)"
    echo "  Nodes   : $nodeexpr"
    echo "  Zeitraum: $start_iso  bis  $end   ($(_sh_when_rel "$start_iso"))"
    echo "  Grund   : $_SH_RES_REASON"
    if (( ! opt_y )); then
        local ans
        read -r -p "anlegen? [j/N] " ans
        [[ "$ans" == [yYjJ]* ]] || { echo "abgebrochen"; return 0; }
    fi

    # Reservierung — kanonische scontrol-Syntax, der Manuel-Fallback ist 1:1 kopierbar
    local rflags="Flags=IGNORE_JOBS"
    [[ "$mode" == maint ]] && rflags="Flags=MAINT"
    local res_cmd="scontrol create reservation ReservationName=$name StartTime=$start_iso EndTime=$end Nodes=$nodeexpr $rflags"
    if scontrol create reservation "ReservationName=$name" "StartTime=$start_iso" "EndTime=$end" \
           "Nodes=$nodeexpr" "$rflags" 2>/dev/null; then
        echo "${C_GREEN}Reservierung $name angelegt${C_RESET}"
    else
        _sh_hint_denied
        echo "  Manuell: $res_cmd" >&2
    fi

    # Drain-Planung für drain/drain-resume
    local drain_at="-" resume_at="-" sched="-" unit="slurm-node-$name"
    local drain_cmd resume_cmd
    drain_cmd="scontrol update nodename=$nodeexpr state=drain reason='$_SH_RES_REASON'"
    resume_cmd="scontrol update nodename=$nodeexpr state=resume"

    if [[ "$mode" == drain || "$mode" == drain-resume ]]; then
        if _sh_schedule_when "$start_iso" "$unit-drain" "$drain_cmd"; then
            drain_at="$start_iso"
            sched="$_SH_SCHED"
            echo "geplanter Drain: ${C_GREEN}$_SH_SCHED${C_RESET} zum Start ($(_sh_when_rel "$start_iso"))"
            [[ "$_SH_SCHED" == systemd ]] \
                && echo "${C_DIM}  (systemd-User-Timer läuft nur solange eine Session des Users aktiv ist)${C_RESET}"
        else
            drain_at="$start_iso"   # manuell fällig zum Start
            sched=manual
            echo "${C_YELLOW}Drain konnte nicht automatisch geplant werden.${C_RESET}"
            echo "  Fällig zum Start - dann manuell ausführen:"
            echo "    $drain_cmd"
        fi
    fi
    if [[ "$mode" == drain-resume ]]; then
        if _sh_schedule_when "$end" "$unit-resume" "$resume_cmd"; then
            resume_at="$end"
            echo "geplanter Resume: ${C_GREEN}$_SH_SCHED${C_RESET} zum Ende ($(_sh_when_rel "$end"))"
        else
            resume_at="$end"   # manuell fällig zum Ende
            echo "${C_YELLOW}Resume konnte nicht automatisch geplant werden.${C_RESET}"
            echo "  Fällig zum Ende - dann manuell ausführen:"
            echo "    $resume_cmd"
        fi
    fi

    _sh_win_append "$name" "$mode" "$nodeexpr" "$start_iso" "$end" \
        "$drain_at" "$resume_at" "$sched" "geplant" "$(date '+%Y-%m-%dT%H:%M:%S')"
    echo "vermerkt in $_SH_WIN_FILE"

    # Nutzungsbeispiele: eine Reservierung blockt ihre Nodes für ALLE anderen Jobs —
    # gerade das ist die häufigste Stolperfalle (ReqNodeNotAvail), deshalb hier erklären
    echo
    echo "${C_BOLD}Reservierung $name verwenden:${C_RESET}"
    echo "  Job damit einreichen:   sbatch --reservation=$name <job.sh>"
    echo "                          (oder im Skript: #SBATCH --reservation=$name)"
    echo "  Interaktiv:             salloc --reservation=$name -p <partition> --gres=gpu:N"
    echo "  Status prüfen:          scontrol show reservation $name   (sollte ACTIVE sein)"
    echo "${C_YELLOW}  Hinweis: Nur Jobs mit --reservation=$name laufen auf den reservierten Nodes."
    echo "  Andere Jobs (auch bereits eingereichte, eigene) bleiben dort wartend:"
    echo "  ReqNodeNotAvail, May be reserved for other job.  Eine Reservierung lässt sich"
    echo "  nicht nachträglich an einen eingereichten Job anhängen — betroffenen Job neu"
    echo "  einreichen (scancel + sbatch mit --reservation).${C_RESET}"
}

# -----------------------------------------------------------------------------
# slurm-node windows - gespeicherte Fenster mit Countdown/Fälligkeit
# -----------------------------------------------------------------------------
_slurm_node_windows() {
    _sh_win_load
    if (( ${#_SH_WIN_ROWS[@]} == 0 )); then
        echo "keine Wartungsfenster vermerkt (${_SH_WIN_FILE})"
        echo "anlegen: slurm-node reserve [targets] -s <start> -d <dauer> -b <modus>"
        return 0
    fi

    echo "${C_BOLD}NAME               MODUS        IN         START             ENDE             STATUS${C_RESET}"
    local row name mode nodes start end drain_at resume_at sched status created
    local now_s start_s end_s
    now_s="$(date +%s)"
    for row in "${_SH_WIN_ROWS[@]}"; do
        _sh_split_tsv "$row"
        name="${_SH_TSV[0]:-}" mode="${_SH_TSV[1]:-}" nodes="${_SH_TSV[2]:-}" start="${_SH_TSV[3]:-}" end="${_SH_TSV[4]:-}"
        drain_at="${_SH_TSV[5]:-}" resume_at="${_SH_TSV[6]:-}" sched="${_SH_TSV[7]:-}" status="${_SH_TSV[8]:-}" created="${_SH_TSV[9]:-}"
        start_s="$(_sh_when_epoch "$start" 2>/dev/null || echo 0)"
        end_s="$(_sh_when_epoch "$end" 2>/dev/null || echo 0)"
        local color="$C_DIM" status_txt="$status"
        if [[ "$status" == freigegeben* ]]; then
            color="$C_GREEN"
            status_txt="$status"
        elif (( end_s && now_s > end_s )); then
            color="$C_DIM"
            status_txt="Fenster vorbei"
            if [[ "$mode" == drain* && "$status" != freigegeben* ]]; then
                status_txt="${C_YELLOW}Fenster vorbei - Nodes evtl. noch gedrain't (resume!)${C_RESET}"
            fi
        elif (( start_s && now_s >= start_s )); then
            color="$C_GREEN"
            status_txt="AKTIV (bis $(_sh_when_rel "$end"))"
            if [[ "$mode" == drain* && -n "$drain_at" && "$drain_at" != "-" \
                  && "$sched" == manual && "$status" == geplant ]]; then
                status_txt="${C_YELLOW}Drain manuell fällig: scontrol update nodename=$nodes state=drain${C_RESET}"
            fi
        else
            color="$C_CYAN"
            status_txt="geplant ($(_sh_when_rel "$start"))"
        fi
        printf '%-18s %-12s %-10s %-16s %-16s %b\n' \
            "$name" "$mode" "$(_sh_when_rel "$start")" "${start:0:16}" "${end:0:16}" "$status_txt"
        if [[ "$mode" == drain* && "$drain_at" != "-" && "$status" == geplant ]]; then
            printf '%s  Drain: %s%s\n' "$C_DIM" "$sched" "$C_RESET"
        fi
        if [[ "$mode" == drain-resume && "$resume_at" != "-" && "$status" == geplant ]]; then
            printf '%s  Resume: %s%s\n' "$C_DIM" "$sched" "$C_RESET"
        fi
    done
    echo
    echo "${C_DIM}Jobs auf reservierten Nodes nur mit --reservation=<name> starten — an bereits eingereichte Jobs nicht nachträglich anhängbar (sonst: neu einreichen).${C_RESET}"
}

# -----------------------------------------------------------------------------
# slurm-node release <name> [-y]
# -----------------------------------------------------------------------------
_slurm_node_release() {
    local name="" opt_y=0
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -y|--yes) opt_y=1; shift ;;
            -h|--help) _slurm_node_usage; return 0 ;;
            *) name="${name:+$name }$1"; shift ;;
        esac
    done
    [[ -n "$name" ]] || { echo "slurm-node release: Fenstername fehlt (siehe slurm-node windows)" >&2; return 1; }

    _sh_win_load
    local row found="" mode nodes start end drain_at resume_at sched status created
    for row in "${_SH_WIN_ROWS[@]}"; do
        [[ "${row%%$'\t'*}" == "$name" ]] && { found="$row"; break; }
    done
    if [[ -z "$found" ]]; then
        echo "Fenster '$name' nicht in $_SH_WIN_FILE gefunden" >&2
        return 1
    fi
    _sh_split_tsv "$found"
    name="${_SH_TSV[0]:-}" mode="${_SH_TSV[1]:-}" nodes="${_SH_TSV[2]:-}" start="${_SH_TSV[3]:-}" end="${_SH_TSV[4]:-}"
    drain_at="${_SH_TSV[5]:-}" resume_at="${_SH_TSV[6]:-}" sched="${_SH_TSV[7]:-}" status="${_SH_TSV[8]:-}" created="${_SH_TSV[9]:-}"

    if (( ! opt_y )); then
        local ans
        read -r -p "Fenster '$name' freigeben (Reservierung/Timer entfernen)? [j/N] " ans
        [[ "$ans" == [yYjJ]* ]] || { echo "abgebrochen"; return 0; }
    fi

    if scontrol delete reservationname="$name" 2>/dev/null; then
        echo "${C_GREEN}Reservierung $name gelöscht${C_RESET}"
    else
        echo "${C_DIM}Reservierung $name nicht löschbar (existiert nicht oder verweigert)${C_RESET}"
    fi
    _sh_unschedule "slurm-node-$name-drain" 2>/dev/null
    _sh_unschedule "slurm-node-$name-resume" 2>/dev/null

    if [[ "$mode" == drain* ]]; then
        local ans=y
        if (( ! opt_y )); then
            read -r -p "Nodes $nodes sind evtl. gedrain't - jetzt resume? [Y/n] " ans
            ans="${ans:-y}"
        fi
        if [[ "$ans" != [nN]* ]]; then
            if scontrol update nodename="$nodes" state=resume 2>/dev/null; then
                scontrol update nodename="$nodes" reason='' 2>/dev/null || true
                echo "${C_GREEN}ok${C_RESET} - $nodes resumed"
                _sh_win_save_row "$name" "freigegeben (resumed)"
            else
                _sh_hint_denied
                _sh_win_save_row "$name" "freigegeben (resume offen!)"
            fi
        else
            _sh_win_save_row "$name" "freigegeben (drain blieb)"
        fi
    else
        _sh_win_save_row "$name" "freigegeben"
    fi
}

# -----------------------------------------------------------------------------
# slurm-node drained - gedrain'te Nodes auflisten + Resume anbieten
# -----------------------------------------------------------------------------
# füllt globale Arrays: _SH_DRAINED_N (Node), _SH_DRAINED_S (State), _SH_DRAINED_E (Grund)
# rc 0 wenn mindestens ein Node, rc 1 wenn keine Drains
_slurm_node_drained_fill() {
    _SH_DRAINED_N=(); _SH_DRAINED_S=(); _SH_DRAINED_E=()
    local out node state reason h base
    out="$(sinfo -h -o '%N|%T|%E|%H' 2>/dev/null)" || out=""
    while IFS='|' read -r node state reason _; do
        [[ -z "$node" ]] && continue
        _sh_class_state "$state"
        case "$_SH_BASE" in drain) ;; *) continue ;; esac
        for h in $(scontrol show hostnames "$node" 2>/dev/null || echo "$node"); do
            _SH_DRAINED_N+=("$h"); _SH_DRAINED_S+=("$state")
            [[ -z "$reason" || "$reason" == "None" ]] && reason="(kein Grund)"
            _SH_DRAINED_E+=("$reason")
        done
    done <<< "$out"
    (( ${#_SH_DRAINED_N[@]} > 0 ))
}

# $1 = Zeilenpräfix (Standard "")
_slurm_node_drained_print() {
    local pre="${1:-}" i
    printf '%s%-9s %-9s %s\n' "$pre" "NODE" "STATE" "GRUND"
    for i in "${!_SH_DRAINED_N[@]}"; do
        printf '%s %-9s %s%-9s%s %s\n' "$pre" "${_SH_DRAINED_N[i]}" \
            "$C_YELLOW" "${_SH_DRAINED_S[i]}" "${C_RESET:-}" "${_SH_DRAINED_E[i]}"
    done
}

_slurm_node_drained() {  # Liste + optionales Resume
    _sh_need sinfo || return 1
    _slurm_node_drained_fill || { echo "keine gedrain'ten Nodes"; return 0; }
    local -a want=()
    if [[ "${1:-}" == "-y" ]]; then
        want=("${_SH_DRAINED_N[@]}")
    else
        _slurm_node_drained_print ""
        echo
        if ! _sh_pick_numbers "Nodes resume'n (Nummern, all, Enter = Abbrechen)" \
                "${_SH_DRAINED_N[@]}"; then
            return 0
        fi
        want=("${_SH_PICK[@]}")
    fi
    _slurm_node_resume "${want[@]}" -y
}

# -----------------------------------------------------------------------------
# slurm-node - Dispatch
# -----------------------------------------------------------------------------
slurm-node() {
    local cmd="${1:-}"; [[ $# -gt 0 ]] && shift
    case "$cmd" in
        status)                _slurm_node_status "$@" ;;
        drain)                 _slurm_node_drain "$@" ;;
        resume|undrain)        _slurm_node_resume "$@" ;;
        reserve|window)        _slurm_node_reserve "$@" ;;
        windows)               _slurm_node_windows "$@" ;;
        release)               _slurm_node_release "$@" ;;
        drained)               _slurm_node_drained "$@" ;;
        -h|--help|help|"")     _slurm_node_usage ;;
        *) echo "unbekanntes Subkommando: $cmd (-h für Hilfe)" >&2; _slurm_node_usage >&2; return 1 ;;
    esac
}

_slurm_node_complete() {
    local cur="${COMP_WORDS[COMP_CWORD]}" prev="${COMP_WORDS[COMP_CWORD-1]}"
    if (( COMP_CWORD == 1 )); then
        COMPREPLY=($(compgen -W "status drain resume undrain reserve windows release drained help" -- "$cur"))
        return
    fi
    case "$prev" in
        -b|--mode) COMPREPLY=($(compgen -W "soft maint drain drain-resume" -- "$cur")) ;;
        -s|--start) COMPREPLY=($(compgen -W "now +1h +2h +4h tomorrow" -- "$cur")) ;;
        -d|--duration) COMPREPLY=($(compgen -W "1h 2h 4h 8h 30m" -- "$cur")) ;;
        -r|--reason) COMPREPLY=() ;;
        release) _sh_win_names_complete ;;
        *) COMPREPLY=($(compgen -W "gpuh gpuh4 gpua gpu cpu all" -- "$cur")) ;;
    esac
}
_sh_win_names_complete() {
    local names=""
    [[ -r "$_SH_WIN_FILE" ]] && names="$(cut -f1 "$_SH_WIN_FILE" 2>/dev/null | grep -v '^#' | tr '\n' ' ')"
    COMPREPLY=($(compgen -W "$names" -- "${COMP_WORDS[COMP_CWORD]}"))
}
complete -F _slurm_node_complete slurm-node 2>/dev/null

# ==============================================================================
# slurm-cancel / slurm-pending / slurm-gpus / slurm-me / slurm-usage / slurm-top
# ==============================================================================

# $1 = Gres-/GresUsed-Wert ("gpu:h100:4,shard:1", "(null)") -> Anzahl GPUs
_sh_gres_gpu_count() {
    local spec="$1" part n sum=0
    [[ "$spec" == *gpu* ]] || { echo 0; return 0; }
    spec="${spec%%(*}"                       # "(S:0-1)"-Zuordnung abtrennen
    local -a parts=()
    IFS=',' read -ra parts <<< "$spec"
    for part in "${parts[@]}"; do
        [[ "$part" == *gpu* ]] || continue
        n="${part##*:}"
        if [[ "$n" =~ ^[0-9]+$ ]]; then sum=$((sum + n)); else sum=$((sum + 1)); fi
    done
    echo "$sum"
}

# Nummern-Auswahl à la requeue-failed: $1 = Prompt, Rest = Einträge.
# Ergebnis (die gewählten Einträge) in globalem Array _SH_PICK; rc 1 = Abbruch.
_SH_PICK=()
_sh_pick_numbers() {
    _SH_PICK=()
    local -a items=("${@:2}")
    (( ${#items[@]} > 0 )) || return 1
    local pick num
    read -r -p "$1" pick || return 1
    [[ -z "$pick" ]] && return 1
    if [[ "$pick" == all || "$pick" == alle ]]; then
        _SH_PICK=("${items[@]}")
        return 0
    fi
    for num in $pick; do
        if [[ "$num" =~ ^[0-9]+$ ]] && (( num >= 1 && num <= ${#items[@]} )); then
            _SH_PICK+=("${items[$((num-1))]}")
        fi
    done
    if (( ${#_SH_PICK[@]} == 0 )); then echo "keine gültige Auswahl"; return 1; fi
    return 0
}

slurm-cancel() {  # eigene Jobs abbrechen (Pick + Bestätigung, nur eigene)
    _sh_need squeue scancel || return 1
    local me="${USER:-$(id -un)}" opt_y=0
    local -a given=()
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -y|--yes) opt_y=1 ;;
            -h|--help)
                echo "usage: slurm-cancel [-y] [jobid…]"
                echo "  Ohne JobID: eigene laufende/wartende Jobs auflisten und wählen."
                return 0 ;;
            -*) echo "slurm-cancel: unbekannte Option $1 (-h für Hilfe)" >&2; return 1 ;;
            *) given+=("$1") ;;
        esac
        shift
    done

    # Queue holen (gleiches Format wie slurm-q), abbrechbare States behalten
    local raw id part name juser state elapsed left nnodes nodes reason
    raw="$(squeue -h -o '%i|%P|%j|%u|%T|%M|%L|%D|%N|%R' 2>/dev/null)" || raw=""
    local -a q_id=() q_name=() q_state=() q_node=() q_own=()
    while IFS='|' read -r id part name juser state elapsed left nnodes nodes reason; do
        [[ -n "$id" ]] || continue
        case "$state" in RUNNING|PENDING|COMPLETING|CONFIGURING) ;; *) continue ;; esac
        q_id+=("$id"); q_name+=("$name"); q_state+=("$state")
        if [[ "$state" == PENDING && -n "$reason" ]]; then
            q_node+=("$reason")
        else
            q_node+=("$nodes")
        fi
        q_own+=("$juser")
    done <<< "$raw"

    local -a want=() sel
    if (( ${#given[@]} > 0 )); then
        for sel in "${given[@]}"; do
            local found=-1 i
            for i in "${!q_id[@]}"; do [[ "${q_id[i]}" == "$sel" ]] && { found=$i; break; }; done
            if (( found < 0 )); then
                printf '  %s%s: nicht abbrechbar%s (läuft nicht mehr oder existiert nicht)\n' \
                    "$C_YELLOW" "$sel" "${C_RESET:-}"
            elif [[ "${q_own[found]}" != "$me" ]]; then
                printf '  %s%s gehört %s%s — nur eigene Jobs.\n' \
                    "$C_YELLOW" "$sel" "${q_own[found]}" "${C_RESET:-}"
            else
                want+=("$sel")
            fi
        done
        (( ${#want[@]} > 0 )) || return 1
    else
        local -a my_ids=() my_name=() my_state=() my_node=()
        local i
        for i in "${!q_id[@]}"; do
            [[ "${q_own[i]}" == "$me" ]] || continue
            my_ids+=("${q_id[i]}"); my_name+=("${q_name[i]}")
            my_state+=("${q_state[i]}"); my_node+=("${q_node[i]}")
        done
        if (( ${#my_ids[@]} == 0 )); then
            echo "keine abbrechbaren Jobs von $me in der Queue"
            return 0
        fi
        printf '%s\n' "${C_BOLD}$(printf ' %-4s %-9s %-9s %-24s %s' \
            Nr JOBID STATE NAME NODE/REASON)${C_RESET}"
        local n
        for n in "${!my_ids[@]}"; do
            printf ' %-4s %s %-9s %-24s %s\n' "$((n+1))" "${my_ids[n]}" \
                "$(_sh_state_color "${my_state[n]}")${my_state[n]}${C_RESET:-}" \
                "${my_name[n]}" "${my_node[n]}"
        done
        _sh_pick_numbers "Jobs abbrechen (Nummern, 'all', Enter = Abbrechen): " \
            "${my_ids[@]}" || return 0
        want=("${_SH_PICK[@]}")
    fi

    if (( ! opt_y )); then
        local ans
        read -r -p "Diese ${#want[@]} Job(s) abbrechen (${want[*]})? [j/N] " ans
        [[ "$ans" == [yYjJ]* ]] || { echo "abgebrochen"; return 0; }
    fi

    local rc=0
    for sel in "${want[@]}"; do
        echo -n "  scancel $sel ... "
        if scancel "$sel" >/dev/null 2>&1; then
            echo "${C_GREEN}Abbruchsignal gesendet${C_RESET}"
        else
            echo "${C_RED}verweigert${C_RESET}"; rc=1
        fi
    done
    return $rc
}
_slurm_cancel_complete() {
    local cur="${COMP_WORDS[COMP_CWORD]}" prev="${COMP_WORDS[COMP_CWORD-1]}"
    if [[ "$cur" == -* ]]; then
        COMPREPLY=($(compgen -W "-y --yes -h --help" -- "$cur")); return
    fi
    (( COMP_CWORD >= 1 )) && COMPREPLY=($(compgen -W "$(_sh_jobids)" -- "$cur"))
}
complete -F _slurm_cancel_complete slurm-cancel 2>/dev/null

# $1 = scontrol-Ausgabe, $2 = Feldname -> erster Wert von "Feld=Wert"
_sh_sctrl_val() {
    printf '%s\n' "$1" | grep -oE "(^|[[:space:]])$2=[^ ]*" | head -1 | sed "s/^.*$2=//"
}

slurm-pending() {  # wartende Jobs: Grund, Startzeit, Backlog
    _sh_need squeue || return 1
    local jobid="${1:-}" out
    [[ "$jobid" == -h || "$jobid" == --help ]] && {
        echo "usage: slurm-pending [jobid]"
        echo "  Ohne JobID: alle wartenden Jobs + Backlog je Partition/Grund."
        echo "  Mit JobID:  Details (Grund, Startzeit, Priorität, Ressourcen)."
        return 0
    }
    out="$(squeue -h -t PENDING -o '%i|%P|%j|%u|%S|%R' 2>/dev/null)" || out=""

    if [[ -n "$jobid" ]]; then
        local row="" line
        while IFS= read -r line; do
            [[ "${line%%|*}" == "$jobid" ]] && { row="$line"; break; }
        done <<< "$out"
        if [[ -z "$row" ]]; then
            echo "Job $jobid: wartet nicht (läuft, ist beendet oder unbekannt)"
            return 1
        fi
        local id part name juser start reason
        IFS='|' read -r id part name juser start reason <<< "$row"
        local det
        det="$(scontrol show job "$jobid" 2>/dev/null)" || det=""
        reason="${reason#\(}"; reason="${reason%\)}"
        printf '%sJob %s — %s%s\n' "$C_BOLD" "$jobid" "$name" "${C_RESET:-}"
        printf '  Nutzer:      %s\n' "$juser"
        printf '  Partition:   %s\n' "${part%\*}"
        if [[ -n "$det" ]]; then
            local r2; r2="$(_sh_sctrl_val "$det" Reason)"
            r2="${r2#\(}"; r2="${r2%\)}"
            [[ -n "$r2" ]] && reason="$r2"
        fi
        printf '  Grund:       %s%s%s\n' "$(_sh_state_color PENDING)" \
            "${reason:-?}" "${C_RESET:-}"
        if [[ -n "$start" && "$start" != "Unknown" && "$start" != "N/A" ]]; then
            printf '  Start:       %s (%s)\n' \
                "$(_sh_when_rel "$start" 2>/dev/null || echo "?")" "$start"
        else
            printf '  Start:       %sunbekannt%s (wartet auf Ressourcen/Priorität)\n' \
                "${C_DIM}" "${C_RESET:-}"
        fi
        if [[ -n "$det" ]]; then
            local prio nnodes ncpus gres
            prio="$(_sh_sctrl_val "$det" Priority)"
            nnodes="$(_sh_sctrl_val "$det" NumNodes)"
            ncpus="$(_sh_sctrl_val "$det" NumCPUs)"
            gres="$(_sh_sctrl_val "$det" Gres)"
            [[ -n "$prio" ]] && printf '  Priorität:   %s\n' "$prio"
            local res=""
            [[ -n "$nnodes" ]] && res+="$nnodes Nodes"
            [[ -n "$ncpus" ]] && res+="${res:+ · }$ncpus CPUs"
            [[ -n "$gres" && "$gres" != "(null)" ]] && res+="${res:+ · }$gres"
            [[ -n "$res" ]] && printf '  Ressourcen:  %s\n' "$res"
        fi
        return 0
    fi

    if [[ -z "$out" ]]; then
        echo "keine wartenden Jobs in der Queue"
        return 0
    fi

    printf '%s\n' "${C_BOLD}$(printf ' %-9s %-8s %-24s %-10s %-14s %s' \
        JOBID PART NAME NUTZER START GRUND)${C_RESET}"
    local id part name juser start reason color
    local -a lines=()
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        lines+=("$line")
        IFS='|' read -r id part name juser start reason <<< "$line"
        reason="${reason#\(}"; reason="${reason%\)}"
        part="${part%\*}"
        if [[ -z "$start" || "$start" == "Unknown" || "$start" == "N/A" ]]; then
            start="${C_DIM}?${C_RESET}"
        else
            start="$(_sh_when_rel "$start" 2>/dev/null || echo "?")"
        fi
        printf ' %-9s %-8s %-24.24s %-10s %-14.14s %s\n' \
            "$id" "$part" "$name" "$juser" "$start" "$reason"
    done <<< "$out"

    local n="${#lines[@]}"
    printf '%sBacklog%s: %d Job(s)' "$C_BOLD" "${C_RESET:-}" "$n"
    printf ' · %s' "$(printf '%s\n' "${lines[@]}" \
        | awk -F'|' '{sub(/\*.*/,"",$2); c[$2]++} END {r=""; for (p in c) r=r (r?", ":"") p " " c[p]; print r}')"
    printf ' · Grund: %s\n' "$(printf '%s\n' "${lines[@]}" \
        | awk -F'|' '{r=$6; sub(/^\(/,"",r); sub(/\).*$/,"",r); if (r=="") r="Priority"; c[r]++} END {res=""; for (g in c) res=res (res?", ":"") g " " c[g]; print res}')"
}
_slurm_pending_complete() {
    local cur="${COMP_WORDS[COMP_CWORD]}" prev="${COMP_WORDS[COMP_CWORD-1]}"
    if [[ "$cur" == -* ]]; then
        COMPREPLY=($(compgen -W "-h --help" -- "$cur")); return
    fi
    (( COMP_CWORD >= 1 )) && COMPREPLY=($(compgen -W "$(_sh_jobids)" -- "$cur"))
}
complete -F _slurm_pending_complete slurm-pending 2>/dev/null

slurm-gpus() {  # GPU-Belegung je Node und Tier
    _sh_need sinfo scontrol || return 1
    local out node h tier rank det line
    out="$(sinfo -h -o '%N|%T|%E|%H' 2>/dev/null)" || out=""

    # Zeilen: tier-rank|tier|node|state|belegt|gesamt
    local -a rows=()
    while IFS='|' read -r node state _ _; do
        [[ -z "$node" ]] && continue
        for h in $(scontrol show hostnames "$node" 2>/dev/null || echo "$node"); do
            tier="$(_sh_tier_of "$h")"
            case "$tier" in H100_*|A100_*|P100_*) ;; *) continue ;; esac
            rank=0
            local t
            for t in "${_SH_TIER_ORDER[@]}"; do
                [[ "$t" == "$tier" ]] && break
                rank=$((rank + 1))
            done
            det="$(scontrol show node "$h" 2>/dev/null)" || det=""
            rows+=("$rank|$tier|$h|$state|$(_sh_gres_gpu_count "$(_sh_sctrl_val "$det" GresUsed)")|$(_sh_gres_gpu_count "$(_sh_sctrl_val "$det" Gres)")")
        done
    done <<< "$out"

    if (( ${#rows[@]} == 0 )); then
        echo "keine GPU-Nodes gefunden"
        return 0
    fi

    printf '%s\n' "${C_BOLD}$(printf ' %-8s %-9s %-11s %s' \
        TIER NODE STATE 'GPU BELEGT/FREI')${C_RESET}"
    local r rank2 tn n st used total
    while IFS= read -r r; do
        [[ -z "$r" ]] && continue
        IFS='|' read -r rank2 tn n st used total <<< "$r"
        if (( total > 0 )); then
            printf ' %-8s %-9s %s%-11s%s %s/%s\n' "$tn" "$n" \
                "$(_sh_state_color "$st")" "$st" "${C_RESET:-}" "$used" "$((total - used))"
        else
            printf ' %-8s %-9s %s%-11s%s %s/?\n' "$tn" "$n" \
                "$(_sh_state_color "$st")" "$st" "${C_RESET:-}" "$used"
        fi
    done < <(printf '%s\n' "${rows[@]}" | sort -t'|' -k1,1n -k3,3V)

    local sums
    sums="$(printf '%s\n' "${rows[@]}" | sort -t'|' -k1,1n -k3,3V \
        | awk -F'|' '
            { u[$2]+=$5; t[$2]+=$6; if (!s[$2]++) o[++k]=$2 }
            END { line=""; for (i=1;i<=k;i++) { n=o[i]
                  line=line (line?" · ":"") n " " u[n] "/" t[n] }
                  print line }')"
    printf '%sSummen%s    %s %s(belegt/gesamt)%s\n' \
        "$C_BOLD" "${C_RESET:-}" "$sums" "$C_DIM" "${C_RESET:-}"
}

slurm-me() {  # eigener Überblick: laufende/pending Jobs, Fails (24 h), Drains
    _sh_need squeue || return 1
    local me="${USER:-$(id -un)}"
    printf '%sslurm-me · %s · %s%s\n' "$C_BOLD" "$me" \
        "$(date '+%a %d. %b, %H:%M')" "${C_RESET:-}"

    local out id part name juser state elapsed left nnodes nodes reason i
    local -a r_id=() r_part=() r_name=() r_time=() r_node=()
    local -a p_id=() p_part=() p_name=() p_reason=()
    out="$(squeue -h -u "$me" -o '%i|%P|%j|%u|%T|%M|%L|%D|%N|%R' 2>/dev/null)" || out=""
    while IFS='|' read -r id part name juser state elapsed left nnodes nodes reason; do
        [[ -z "$id" ]] && continue
        case "$state" in
            RUNNING)
                r_id+=("$id"); r_part+=("${part%\*}"); r_name+=("$name")
                r_time+=("$elapsed"); r_node+=("$nodes") ;;
            PENDING)
                p_id+=("$id"); p_part+=("${part%\*}"); p_name+=("$name")
                reason="${reason#\(}"; reason="${reason%\)}"
                p_reason+=("${reason:-Priority}") ;;
        esac
    done <<< "$out"

    printf '\n %sLaufend (%d)%s\n' "$C_BOLD" "${#r_id[@]}" "${C_RESET:-}"
    if (( ${#r_id[@]} == 0 )); then
        printf '   %s— nichts%s\n' "$C_DIM" "${C_RESET:-}"
    else
        for i in "${!r_id[@]}"; do
            printf '   %-9s %-8s %-28.28s %-9s %s\n' \
                "${r_id[i]}" "${r_part[i]}" "${r_name[i]}" "${r_time[i]}" "${r_node[i]}"
        done
    fi

    printf '\n %sPending (%d)%s\n' "$C_BOLD" "${#p_id[@]}" "${C_RESET:-}"
    if (( ${#p_id[@]} == 0 )); then
        printf '   %s— nichts%s\n' "$C_DIM" "${C_RESET:-}"
    else
        for i in "${!p_id[@]}"; do
            printf '   %-9s %-8s %-28.28s %s%s%s\n' \
                "${p_id[i]}" "${p_part[i]}" "${p_name[i]}" \
                "$(_sh_state_color PENDING)" "${p_reason[i]}" "${C_RESET:-}"
        done
    fi

    printf '\n %sFehlgeschlagen (24 h)%s\n' "$C_BOLD" "${C_RESET:-}"
    if command -v sacct >/dev/null 2>&1; then
        local f_id f_state f_end f_nodes f_reason shown=0
        while IFS='|' read -r f_id f_state f_end f_nodes f_reason; do
            [[ -z "$f_id" ]] && continue
            case "$f_state" in
                FAILED*|NODE_FAIL*|OUT_OF*|BOOT_FAIL*|TIMEOUT*|DEADLINE*|CANCELLED*) ;;
                *) continue ;;
            esac
            shown=1
            printf '   %-9s %s%-14s%s %-8s %s\n' "${f_id%%.*}" \
                "$(_sh_state_color "$f_state")" "$f_state" "${C_RESET:-}" \
                "$(date -d "$f_end" '+%H:%M' 2>/dev/null || echo '?')" \
                "${f_reason:-${f_nodes:-?}}"
        done < <(sacct -P -n -X -u "$me" -S now-1day \
                    --format=JobID%20,State%24,End%20,NodeList%32,Reason%32 2>/dev/null)
        (( shown )) || printf '   %s— nichts%s\n' "$C_DIM" "${C_RESET:-}"
    else
        printf '   %s— sacct nicht gefunden%s\n' "$C_DIM" "${C_RESET:-}"
    fi

    printf '\n %sDrains%s\n' "$C_BOLD" "${C_RESET:-}"
    if _slurm_node_drained_fill; then
        _slurm_node_drained_print '   '
    else
        printf '   %s— nichts%s\n' "$C_DIM" "${C_RESET:-}"
    fi
}

slurm-usage() {  # CPU-/GPU-Stunden je Nutzer aus sacct
    _sh_need sacct || return 1
    local user="" period="7d" a
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -h|--help)
                echo "usage: slurm-usage [user|all] [zeitraum]"
                echo "  zeitraum: <N>h | <N>d | <N>w  (z. B. 24h, 7d, 30d, 2w); Default 7d"
                echo "  Ohne Nutzer: alle Nutzer (-a)."
                return 0 ;;
            all|-a) user="all" ;;
            -*) echo "slurm-usage: unbekannte Option $1 (-h für Hilfe)" >&2; return 1 ;;
            *) if [[ "$1" =~ ^[0-9]+(h|d|w)$ ]]; then period="$1"; else user="$1"; fi ;;
        esac
        shift
    done

    local n="${period%[hdw]}" unit="${period: -1}" since
    case "$unit" in
        h) since="now-${n}hour";   (( n > 1 )) && since="now-${n}hours" ;;
        d) since="now-${n}day";    (( n > 1 )) && since="now-${n}days" ;;
        w) local dw=$((n * 7))
           since="now-${dw}day";   (( dw > 1 )) && since="now-${dw}days" ;;
    esac

    local -a sa=(-P -n -X -S "$since"
                 --format=JobID%20,User%24,Elapsed%12,AllocTRES%80)
    if [[ -n "$user" && "$user" != "all" ]]; then
        sa+=(-u "$user")
    else
        sa+=(-a)
        user=""
    fi

    local raw
    raw="$(sacct "${sa[@]}" 2>/dev/null)" || raw=""
    if [[ -z "$raw" ]]; then
        echo "keine Jobdaten ${user:+für $user }im Zeitraum $period"
        return 0
    fi

    # pro Nutzer: Jobs, CPU-Sekunden, GPU-Sekunden (Elapsed kennt "d-HH:MM:SS")
    local lines
    lines="$(printf '%s\n' "$raw" | awk -F'|' '
        function els(e,   d,t) {
            if (e == "" || e == "Unknown" || e == "UNLIMITED" || e == "Invalid") return 0
            d = 0
            if (index(e, "-")) { split(e, t, "-"); d = t[1] + 0; e = t[2] }
            split(e, t, ":")
            if (length(t) == 3) return d * 86400 + t[1] * 3600 + t[2] * 60 + t[3]
            if (length(t) == 2) return d * 86400 + t[1] * 60 + t[2]
            return d * 86400
        }
        function tres(s, want,   n, i, p, key, val) {
            if (s == "") return 0
            n = split(s, p, ",")
            for (i = 1; i <= n; i++) {
                key = p[i]; val = key
                sub(/^[^=]*=/, "", val); sub(/=.*/, "", key)
                if (want == "cpu" && key == "cpu") return val + 0
                if (want == "gpu" && index(key, "gres/gpu") == 1) return val + 0
            }
            return 0
        }
        $1 !~ /\./ && $1 != "" {
            sec = els($3)
            u = $2; if (u == "") u = "(unbekannt)"
            j[u]++; cs[u] += sec * tres($4, "cpu"); gs[u] += sec * tres($4, "gpu")
        }
        END {
            for (x in j)
                printf "%s\t%d\t%.1f\t%.1f\n", x, j[x], cs[x] / 3600, gs[x] / 3600
        }')"
    if [[ -z "$lines" ]]; then
        echo "keine Jobdaten ${user:+für $user }im Zeitraum $period"
        return 0
    fi

    printf '%sNutzung (%s) — %s%s\n' "$C_BOLD" "$period" \
        "${user:-alle Nutzer}" "${C_RESET:-}"
    printf ' %-12s %6s %13s %12s\n' NUTZER JOBS CPU-STUNDEN GPU-STUNDEN
    printf '%s\n' "$lines" | sort | {
        local u j c g
        while IFS=$'\t' read -r u j c g; do
            printf ' %-12s %6s %13s %12s\n' "$u" "$j" "$c" "$g"
        done
    }
    printf '%s\n' "$lines" | awk -F'\t' '
        { j += $2; c += $3; g += $4 }
        END { printf " %-12s %6d %13.1f %12.1f\n", "Summe", j, c, g }'
}
_slurm_usage_complete() {
    local cur="${COMP_WORDS[COMP_CWORD]}" prev="${COMP_WORDS[COMP_CWORD-1]}"
    if (( COMP_CWORD == 1 )); then
        local users
        users="$(_sh_users 2>/dev/null) all"
        COMPREPLY=($(compgen -W "$users 24h 7d 30d" -- "$cur"))
    elif (( COMP_CWORD == 2 )); then
        COMPREPLY=($(compgen -W "24h 7d 30d 2w" -- "$cur"))
    else
        COMPREPLY=()
    fi
}
complete -F _slurm_usage_complete slurm-usage 2>/dev/null

slurm-top() {  # Live-Dashboard: alle <Intervall> Sekunden neu (q beendet)
    _sh_need sinfo || return 1
    local interval=10 a arg
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -h|--help)
                echo "usage: slurm-top [intervall]"
                echo "  Intervall: <N>s | <N>m | <N>h | Sekunden (Default 10); q beendet."
                return 0 ;;
            *) arg="$1"; interval="$1" ;;
        esac
        shift
    done
    interval="$(_sh_parse_dur "$interval")" \
        || { echo "slurm-top: Intervall nicht verstanden (${arg:-})" >&2; return 1; }
    (( interval >= 1 )) || interval=1
    local rc
    while true; do
        _stui_clear
        printf '%sslurm-top · Aktualisierung alle %ds · %s%s%s\n' \
            "$C_BOLD" "$interval" "$C_DIM" "$(date '+%H:%M:%S')" "${C_RESET:-}"
        printf '%sq beendet%s\n' "$C_DIM" "${C_RESET:-}"
        _stui_dashboard
        if [[ -t 0 ]]; then
            read -t "$interval" -n 1 -s k; rc=$?
            (( rc == 1 )) && break          # EOF: Ende, kein Busy-Loop
            [[ "$k" == "q" || "$k" == "Q" ]] && break
        else
            break   # ohne TTY: nur ein Render
        fi
    done
}

# ==============================================================================
# slurm-tui — zentrale Oberfläche für alle Helper
# ==============================================================================
_STUI_W=74

# ---- private Helfer ---------------------------------------------------------

_stui_has() { command -v "$1" >/dev/null 2>&1; }

_stui_rule() {
    local i line=""
    for ((i = 0; i < _STUI_W; i++)); do line+="─"; done
    printf '%s%s%s\n' "${C_DIM:-}" "$line" "${C_RESET:-}"
}

_stui_clear() { printf '\033[H\033[2J'; }

_stui_pause() {
    local k
    while true; do
        read -r -s -n 1 k || return 0
        # Enter oder Esc (q auch) -> zurück ins Menü; andere Tasten ignorieren
        [[ "$k" == "" || "$k" == $'\x1b' || "$k" == "q" || "$k" == "Q" ]] && break
    done
    printf '\n'
}

# ---- Cursor-Menü -------------------------------------------------------------
#   _stui_menu TITEL EINTRAG …
# Rendert die Einträge als Menü, Navigation mit ↑/↓ (Home/End/Pg↑/Pg↓), Enter
# bestätigt, Ziffer wählt direkt (0 = Eintrag 10), q/Esc bricht ab. Gewählter
# Index in _STUI_MENU_SEL (0-basiert), Return 0 = gewählt, 1 = abgebrochen,
# 2 = "r" (nur wenn _STUI_MENU_REFRESH gesetzt, z. B. Hauptmenü-Aktualisierung).
# Menüs merken sich die letzte Cursorposition (Schlüssel = Inhalt des Menüs),
# so bleibt z. B. im Hauptmenü der zuletzt gewählte Eintrag stehen. Reines
# Bash (read -rsn1), kein fzf.

_STUI_MENU_SEL=0
_STUI_MENU_REFRESH=0
declare -A _STUI_MENU_MEM=()

# Zeichnet die Menüzeilen neu; Cursor muss am Ende der letzten Zeile stehen.
# Markierung: inverse Video-Leiste über dem Eintrag, OHNE führenden Pfeil —
# alle Textspalten bleiben dadurch identisch (kein Sprung beim Bewegen).
# Ohne Farben (C_REVERSE leer) wandert stattdessen ▸ in einer reservierten
# Spalte (2 Leerzeichen + Pfeil + Leerzeichen = 4 Zeichen wie der Einzug).
# Viewport: Ab _STUI_VIEW_H Einträgen scrollt das Menü; oben/unten deutet eine
# dim-Zeile "⋮ (k darüber/darunter)" auf weitere Einträge hin. Die Nummern
# bleiben absolut (Ziffern-Direktwahl funktioniert seitenübergreifend).
# _STUI_VIEW_H wird aus der Terminalhöhe abgeleitet (s. _stui_view_height).
_STUI_VIEW_H=10
_STUI_MENU_TOP=0
_STUI_MENU_DRAWN=0
_STUI_PICK_MAX=50   # max. Einträge in Job-/Nutzer-Picks (danach Freieingabe)

# Viewport-Höhe an die Terminalhöhe anpassen (mind. 5, höchstens 25 Einträge)
_stui_view_height() {
    local h="${LINES:-24}"
    [[ "$h" =~ ^[0-9]+$ ]] || h=24
    h=$(( h - 6 ))
    (( h < 5 )) && h=5
    (( h > 25 )) && h=25
    _STUI_VIEW_H=$h
}

_stui_menu_render() {
    local n=${#_STUI_MENU_ITEMS[@]} i lbl plain c
    local win=$(( n < _STUI_VIEW_H ? n : _STUI_VIEW_H ))
    (( _STUI_MENU_TOP + win > n )) && _STUI_MENU_TOP=$(( n - win ))
    (( _STUI_MENU_TOP < 0 )) && _STUI_MENU_TOP=0
    local top=$_STUI_MENU_TOP
    local end=$(( top + win - 1 ))   # eigenes local: $top muss schon gesetzt sein
    local -a out=()

    if (( top > 0 )); then
        out+=("$(printf '\r\033[K  %s⋮ (%d darüber)%s' "${C_DIM:-}" "$top" "${C_RESET:-}")")
    fi
    for (( i = top; i <= end; i++ )); do
        lbl="${_STUI_MENU_ITEMS[i]}"
        if (( i == _STUI_MENU_SEL )) && [[ -n "${C_REVERSE:-}" ]]; then
            # Eingebettete C_*-Codes entfernen (Nullzeichen fürs Layout, aber
            # sie beenden den Balken) — ausgewählt darf die Zeile schlicht sein
            plain="$lbl"
            for c in "${C_RESET:-}" "${C_BOLD:-}" "${C_DIM:-}" "${C_GREEN:-}" \
                     "${C_RED:-}" "${C_YELLOW:-}" "${C_CYAN:-}" "${C_REVERSE:-}"; do
                [[ -n "$c" ]] && plain="${plain//"$c"/}"
            done
            out+=("$(printf '\r\033[K    %s%d) %s %s' "$C_REVERSE" \
                "$((i + 1))" "$plain" "${C_RESET:-}")")
        elif (( i == _STUI_MENU_SEL )); then
            out+=("$(printf '\r\033[K  ▸ %d) %s' "$((i + 1))" "$lbl")")
        else
            out+=("$(printf '\r\033[K    %d) %s' "$((i + 1))" "$lbl")")
        fi
    done
    if (( end < n - 1 )); then
        out+=("$(printf '\r\033[K  %s⋮ (%d darunter)%s' "${C_DIM:-}" \
            "$((n - end - 1))" "${C_RESET:-}")")
    fi

    local line printed=0
    for line in "${out[@]}"; do
        (( printed )) && printf '\n'
        printf '%s' "$line"
        printed=$(( printed + 1 ))
    done
    _STUI_MENU_DRAWN=$printed
    printf '\033[J'   # Reste alter Zeilen löschen, falls das Fenster schrumpfte
}

_stui_menu() {  # $1 = Hinweiszeile ("" = keine), $2.. = Einträge
    local titel="${1:-}"; shift
    local -a items=("$@")
    local n=${#items[@]} key seq c win mem_key mi
    if (( n == 0 )); then
        return 1
    fi
    # Gedächtnis: Cursorposition je Menüinhalt merken (Haupt-/Untermenüs sind
    # konstant, Pick-Listen mit dynamischen Einträgen bekommen einen neuen Schlüssel)
    mem_key=""
    for mi in "${items[@]}"; do mem_key+="${#mi}|$mi"$'\x1f'; done
    _STUI_MENU_SEL="${_STUI_MENU_MEM[$mem_key]:-0}"
    (( _STUI_MENU_SEL < 0 || _STUI_MENU_SEL >= n )) && _STUI_MENU_SEL=0
    _STUI_MENU_ITEMS=("${items[@]}")   # wird von _stui_menu_render gelesen
    _stui_view_height
    win=$(( n < _STUI_VIEW_H ? n : _STUI_VIEW_H ))
    _STUI_MENU_TOP=0
    (( _STUI_MENU_SEL >= win )) && _STUI_MENU_TOP=$(( _STUI_MENU_SEL - win + 1 ))
    [[ -n "$titel" ]] && printf '  %s%s%s\n' "$C_DIM" "$titel" "${C_RESET:-}"
    _stui_menu_render
    while true; do
        key=""
        IFS= read -r -s -n 1 key || { _STUI_MENU_MEM[$mem_key]=$_STUI_MENU_SEL; printf '\n'; return 1; }
        case "$key" in
            "")       _STUI_MENU_MEM[$mem_key]=$_STUI_MENU_SEL; printf '\n'; return 0 ;;  # Enter
            q|Q)      _STUI_MENU_MEM[$mem_key]=$_STUI_MENU_SEL; printf '\n'; return 1 ;;
            r|R)      if (( _STUI_MENU_REFRESH )); then            # nur Hauptmenü
                          _STUI_MENU_MEM[$mem_key]=$_STUI_MENU_SEL; printf '\n'; return 2
                      fi ;;
            $'\x1b')
                      # Folgesequenz GENAU lesen (keine Bytes des nächsten
                      # Tastendrucks mitnehmen — sonst bricht schnelles
                      # Scrollen das Menü ab): "[" + Taste, bei 1/4/5/6 noch "~"
                      seq=""
                      if IFS= read -r -s -n 1 -t 0.2 c && [[ -n "$c" ]]; then
                          seq="$c"
                          if [[ "$c" == "[" ]] \
                             && IFS= read -r -s -n 1 -t 0.2 c && [[ -n "$c" ]]; then
                              seq+="$c"
                              case "$c" in
                                  1|4|5|6)
                                      IFS= read -r -s -n 1 -t 0.2 c && seq+="$c" ;;
                              esac
                          fi
                      fi
                      case "$seq" in
                          '[A') (( _STUI_MENU_SEL = (_STUI_MENU_SEL + n - 1) % n )) || : ;;
                          '[B') (( _STUI_MENU_SEL = (_STUI_MENU_SEL + 1) % n )) || : ;;
                          '[H'|'[1'|'[1~') _STUI_MENU_SEL=0 ;;
                          '[F'|'[4'|'[4~') _STUI_MENU_SEL=$((n - 1)) ;;
                          '[5'|'[5~') _STUI_MENU_SEL=$(( _STUI_MENU_SEL - win ))
                                 (( _STUI_MENU_SEL < 0 )) && _STUI_MENU_SEL=0 ;;
                          '[6'|'[6~') _STUI_MENU_SEL=$(( _STUI_MENU_SEL + win ))
                                 (( _STUI_MENU_SEL >= n )) && _STUI_MENU_SEL=$((n - 1)) ;;
                          "") _STUI_MENU_MEM[$mem_key]=$_STUI_MENU_SEL; printf '\n'; return 1 ;;  # Esc allein
                          *)  : ;;   # Alt-Taste o. ä. ignorieren
                      esac ;;
            [0-9])    if (( key == 0 && n >= 10 )); then           # 0 = Eintrag 10
                          _STUI_MENU_SEL=9
                          _STUI_MENU_MEM[$mem_key]=$_STUI_MENU_SEL; printf '\n'; return 0
                      fi
                      if (( key >= 1 && key <= n )); then          # Direktwahl
                          _STUI_MENU_SEL=$((key - 1))
                          _STUI_MENU_MEM[$mem_key]=$_STUI_MENU_SEL; printf '\n'; return 0
                      fi ;;
            *)        : ;;
        esac
        # Auswahl ggf. in den Viewport scrollen, dann neu zeichnen
        if (( _STUI_MENU_SEL < _STUI_MENU_TOP )); then
            _STUI_MENU_TOP=$_STUI_MENU_SEL
        elif (( _STUI_MENU_SEL >= _STUI_MENU_TOP + win )); then
            _STUI_MENU_TOP=$(( _STUI_MENU_SEL - win + 1 ))
        fi
        printf '\033[%dA' "$((_STUI_MENU_DRAWN - 1))"
        _stui_menu_render
    done
}

# Zugangspunkt für alle Helper-Aufrufe: fehlt das SLURM-Tool, verständlich enden
_stui_call() {  # $1 = tool, $2.. = Helper + Argumente
    local tool="$1"; shift
    if ! _sh_need "$tool" 2>/dev/null; then
        _sh_need "$tool"
        _stui_pause
        return 1
    fi
    # ausgeführten Befehl anzeigen (abschaltbar: show_command=0 in slurm-helpers.conf)
    (( _SH_SHOW_COMMAND )) && printf '%s  $ %s%s\n' "$C_DIM" "$*" "$C_RESET"
    "$@"
}

# Dashboard des Hauptmenüs: Nodes / eigene Jobs / Fehlgeschlagene / Fenster
_stui_dashboard() {
    local s letters
    local n_total=0 n_idle=0 n_mixed=0 n_alloc=0 n_down=0 n_drain=0 n_antw=0
    local j_run=0 j_pend=0 j_else=0 j_fail=0

    printf '\n'

    # --- Nodes ---
    if _stui_has sinfo; then
        # %D = Nodezahl je Zeile (sinfo fasst gleiche States zusammen)
        while IFS=' ' read -r s d; do
            [[ -z "$s" ]] && continue
            d="${d//[!0-9]/}"
            (( d > 0 )) || d=1
            ((n_total += d))
            [[ "$s" == *"*" ]] && ((n_antw += d))
            letters="${s//[^A-Za-z]/}"
            letters="${letters^^}"
            case "$letters" in
                DRAIN*|MAINT*)  ((n_drain += d)) ;;
                IDLE*)          ((n_idle += d)) ;;
                MIXED*)         ((n_mixed += d)) ;;
                ALLOCATED*)     ((n_alloc += d)) ;;
                DOWN*)          ((n_down += d)) ;;
                *) : ;;
            esac
        done < <(sinfo -h -o '%T %D' 2>/dev/null)
        printf ' %sNodes%s     %d gesamt · %s%d frei%s · %d gemischt · %d belegt' \
            "$C_BOLD" "$C_RESET" "$n_total" "$C_GREEN" "$n_idle" "$C_RESET" \
            "$n_mixed" "$n_alloc"
        if (( n_down > 0 )); then
            printf ' · %s%d down%s' "$C_RED" "$n_down" "$C_RESET"
        else
            printf ' · 0 down'
        fi
        if (( n_drain > 0 )); then
            printf ' · %s%d drain%s' "$C_YELLOW" "$n_drain" "$C_RESET"
        fi
        if (( n_antw > 0 )); then
            printf ' · %s%d n-antw%s' "$C_YELLOW" "$n_antw" "$C_RESET"
        fi
        printf '\n'
    else
        printf ' %sNodes%s     %ssinfo nicht gefunden%s\n' "$C_BOLD" "$C_RESET" "$C_RED" "$C_RESET"
    fi

    # --- eigene Jobs ---
    if _stui_has squeue; then
        while IFS= read -r s; do
            case "$s" in
                RUNNING) ((j_run++)) ;;
                PENDING) ((j_pend++)) ;;
                *)       ((j_else++)) ;;
            esac
        done < <(squeue -h -u "${USER:-$(id -un)}" -o '%T' 2>/dev/null)
        printf ' %sJobs%s      ' "$C_BOLD" "$C_RESET"
        if (( j_run + j_pend + j_else == 0 )); then
            printf 'keine eigenen Jobs in der Queue'
        else
            printf '%s%d laufen%s · %s%d pending%s' \
                "$C_GREEN" "$j_run" "$C_RESET" "$C_YELLOW" "$j_pend" "$C_RESET"
            (( j_else > 0 )) && printf ' · %d sonst' "$j_else"
        fi
    else
        printf ' %sJobs%s      %ssqueue nicht gefunden%s' "$C_BOLD" "$C_RESET" "$C_RED" "$C_RESET"
    fi

    # --- fehlgeschlagene Jobs (24 h) ---
    if _stui_has sacct; then
        j_fail=$(sacct -P -n -X -S now-1day --format=State%24 2>/dev/null \
                 | awk '$1 ~ /^FAILED/ {n++} END {print n+0}')
        if (( j_fail > 0 )); then
            printf ' · %s%d fehlgeschlagen (24 h)%s' "$C_RED" "$j_fail" "$C_RESET"
        fi
    fi
    printf '\n'

    # --- Wartungsfenster ---
    printf ' %sFenster%s   ' "$C_BOLD" "$C_RESET"
    _sh_win_load
    if (( ${#_SH_WIN_ROWS[@]} == 0 )); then
        printf 'keine Wartungsfenster'
    else
        local row name mode nodes start status planned=0 best="" best_name="" best_mode=""
        for row in "${_SH_WIN_ROWS[@]}"; do
            _sh_split_tsv "$row"
            name="${_SH_TSV[0]:-}" mode="${_SH_TSV[1]:-}" start="${_SH_TSV[3]:-}" status="${_SH_TSV[8]:-}"
            if [[ "$status" == geplant* ]]; then
                ((planned++))
                if [[ -z "$best" ]] \
                   || (( $(_sh_when_epoch "$start" 2>/dev/null || echo 0)
                         < $(_sh_when_epoch "$best" 2>/dev/null || echo 0) )); then
                    best="$start"; best_name="$name"; best_mode="$mode"
                fi
            fi
        done
        if (( planned == 0 )); then
            printf '%d Fenster, keins geplant' "${#_SH_WIN_ROWS[@]}"
        else
            printf '%s%d von %d geplant%s · als nächstes %s%s%s, %s, ab %s (%s)' \
                "$C_YELLOW" "$planned" "${#_SH_WIN_ROWS[@]}" "$C_RESET" \
                "$C_BOLD" "$best_name" "$C_RESET" \
                "$(_sh_when_rel "$best" 2>/dev/null || echo "?")" "$best" "$best_mode"
        fi
    fi
    printf '\n'
}

# ---- Hauptmenü --------------------------------------------------------------

_stui_main_menu() {
    _stui_clear
    _stui_rule
    printf ' %sslurm-tui%s · %s\n' \
        "$C_BOLD" "$C_RESET" "$(date '+%a %d. %b, %H:%M')"
    _stui_rule
    _stui_dashboard
    _stui_rule
}

# ---- Views: lesen -----------------------------------------------------------

_stui_view_cluster() {
    while true; do
        _stui_clear
        _stui_rule
        printf ' %sslurm-tui%s · Cluster\n' "$C_BOLD" "$C_RESET"
        _stui_rule
        if ! _stui_menu "Auswahl: ↑/↓ + Enter · Ziffer direkt · q = zurück" \
            "Partitionen / Nodes     (slurm-sinfo)" \
            "GPU-Belegung            (slurm-gpus)" \
            "Zurück"; then
            return
        fi
        case "$_STUI_MENU_SEL" in
            0) _stui_call sinfo slurm-sinfo;    _stui_follow_node ;;
            1) _stui_call scontrol slurm-gpus; _stui_follow_node ;;
            2) return ;;
        esac
    done
}

# Meine Jobs: Queue, Übersicht, wartende Jobs, Abbrechen
_stui_view_mine() {
    while true; do
        _stui_clear
        _stui_rule
        printf ' %sslurm-tui%s · Meine Jobs\n' "$C_BOLD" "$C_RESET"
        _stui_rule
        if ! _stui_menu "Auswahl: ↑/↓ + Enter · Ziffer direkt · q = zurück" \
            "Meine Queue             (slurm-q)" \
            "Meine Übersicht         (slurm-me)" \
            "Wartende Jobs           (slurm-pending)" \
            "Jobs abbrechen          (slurm-cancel)" \
            "Zurück"; then
            return
        fi
        case "$_STUI_MENU_SEL" in
            0) _stui_call squeue slurm-q;   _stui_follow_job ;;
            1) _stui_call squeue slurm-me;  _stui_follow_job ;;
            2) _stui_call squeue slurm-pending; _stui_follow_job ;;
            3) _stui_call scancel slurm-cancel; _stui_pause ;;
            4) return ;;
        esac
    done
}

# Nutzer-Auswahl: Liste per Cursor, oder per Name eintippen; Abbruch = eigene
_stui_pick_user() {
    local -a users=() items=()
    local u pick
    while IFS= read -r u; do
        [[ -n "$u" ]] && users+=("$u")
    done < <(_sh_users 2>/dev/null)
    if (( ${#users[@]} == 0 )); then
        read -r -p "  Nutzer [leer = ${USER:-$(id -un)}]: " pick || return 1
        _STUI_PICK="${pick:-${USER:-$(id -un)}}"
        return 0
    fi
    local -a names=()
    for u in "${users[@]:0:$_STUI_PICK_MAX}"; do
        names+=("$u")
        if [[ "$u" == "${USER:-}" ]]; then
            items+=("$u  $(printf '%s(eigener Nutzer)%s' "$C_DIM" "${C_RESET:-}")")
        else
            items+=("$u")
        fi
    done
    items+=("… Nutzer per Name eintippen (z. B. all)")
    _stui_menu "Nutzer: ↑/↓ + Enter · q = eigener Nutzer (${USER:-$(id -un)})" \
        "${items[@]}" || { _STUI_PICK="${USER:-$(id -un)}"; return 0; }
    if (( _STUI_MENU_SEL == ${#items[@]} - 1 )); then
        read -r -p "  Nutzer [leer = ${USER:-$(id -un)}]: " pick || return 1
        _STUI_PICK="${pick:-${USER:-$(id -un)}}"
    else
        _STUI_PICK="${names[_STUI_MENU_SEL]}"
    fi
    return 0
}

_stui_view_jobs() {
    local have_u=0 u
    while true; do
        if (( ! have_u )); then
            if ! _stui_pick_user; then
                return
            fi
            u="$_STUI_PICK"
            [[ "$u" == -a ]] && u="all"
            have_u=1
        fi
        if ! _stui_menu "Nutzer $u: ↑/↓ + Enter · q = zurück" \
            "Job-Liste anzeigen      (slurm-q)" \
            "Nutzung im Zeitraum     (slurm-usage)" \
            "Anderer Nutzer …" \
            "Zurück"; then
            return
        fi
        case "$_STUI_MENU_SEL" in
            0) if [[ "$u" == all ]]; then
                   _stui_call squeue slurm-q all
               else
                   _stui_call squeue slurm-q "$u"
               fi
               _stui_follow_job "$u" ;;
            1) _stui_call sacct slurm-usage "$u"; _stui_pause ;;
            2) have_u=0 ;;  # Anderer Nutzer: neu picken
            3) return ;;
        esac
    done
}

_stui_view_last() {
    local n
    if _stui_pick_user; then
        read -r -p "  Wie viele Jobs? [20]: " n || n=""
        n="${n//[!0-9]/}"
        # Nutzer immer explizit übergeben (ohne Arg promptet der Helper selbst);
        # stdin zuhalten, damit seine Detail-Schleife (Ansicht 5 übernimmt das) still bleibt
        if [[ -n "$n" ]]; then
            _stui_call sacct slurm-last-user-jobs "$_STUI_PICK" "$n" < /dev/null
        else
            _stui_call sacct slurm-last-user-jobs "$_STUI_PICK" < /dev/null
        fi
        _stui_follow_job "$_STUI_PICK"
    fi
}

# Job-ID-Auswahl: laufende Jobs aus squeue, beendete aus sacct — mit Status,
# Partition und Name; Cursor-Menü + Freieingabe. Ergebnis in _STUI_PICK,
# dazu _STUI_PICK_STATE (RUNNING/PENDING/… oder "" bei Freieingabe) und
# _STUI_PICK_OWN (1 = eigener Job, sonst 0). $1 = Nutzer (Default: eigener,
# "all" = alle Nutzer).
_stui_pick_jobid() {
    local user="${1:-${USER:-$(id -un)}}"
    local -a ids=() states=() owners=() items=()
    local row id part name juser state pick j dup
    local -a uf=()
    [[ "$user" != all ]] && uf=(-u "$user")
    if _stui_has squeue; then
        while IFS='|' read -r id part name juser state; do
            [[ -n "$id" ]] || continue
            ids+=("$id"); states+=("$state"); owners+=("$juser")
            items+=("$(printf '%-9s %-11s %-6.6s %s' "$id" "$state" "$part" "$name")")
        done < <(squeue -h "${uf[@]}" -o '%i|%P|%j|%u|%T' 2>/dev/null | head -n "$_STUI_PICK_MAX")
    fi
    if _stui_has sacct; then
        while IFS='|' read -r id name state juser; do
            [[ -n "$id" ]] || continue
            dup=0
            for j in "${ids[@]}"; do [[ "$j" == "$id" ]] && { dup=1; break; }; done
            (( dup )) && continue
            ids+=("$id"); states+=("$state"); owners+=("$juser")
            items+=("$(printf '%-9s %-11s %-6.6s %s' "$id" "$state" "-" "$name")")
        done < <(sacct -P -n -X "${uf[@]}" -S now-7days \
                 --format='JobID%20,JobName%64,State%24,User%24' 2>/dev/null | head -n "$_STUI_PICK_MAX")
    fi
    if (( ${#ids[@]} == 0 )); then
        printf '  %s(keine Jobs von %s gefunden)%s\n' "$C_DIM" "$user" "${C_RESET:-}"
        read -r -p "  JobID (leer = abbrechen): " pick || return 1
        _STUI_PICK="$pick"; _STUI_PICK_STATE=""; _STUI_PICK_OWN=1   # Helper prüft Ownership
        [[ -n "$_STUI_PICK" ]]
        return
    fi
    items+=("… JobID eintippen")
    _stui_menu "Job: ↑/↓ + Enter · q = abbrechen" "${items[@]}" || return 1
    if (( _STUI_MENU_SEL == ${#items[@]} - 1 )); then
        read -r -p "  JobID: " pick || return 1
        _STUI_PICK="$pick"; _STUI_PICK_STATE=""; _STUI_PICK_OWN=1
    else
        _STUI_PICK="${ids[_STUI_MENU_SEL]}"
        _STUI_PICK_STATE="${states[_STUI_MENU_SEL]}"
        _STUI_PICK_OWN=0
        [[ "${owners[_STUI_MENU_SEL]}" == "${USER:-$(id -un)}" ]] && _STUI_PICK_OWN=1
    fi
    [[ -n "$_STUI_PICK" ]]
}

# Datei im TUI durchblättern (20 Zeilen pro Seite, Enter = weiter, q = Ende).
# $1 = Pfad  $2 = Titel  $3 = start|end (Logs ab Ende, Jobfile ab Anfang)
_stui_show_file() {
    local f="$1" title="$2" dir="${3:-start}" n=0 lo hi ans
    [[ -r "$f" ]] || { printf '  %s%s nicht lesbar%s\n' "$C_RED" "$f" "${C_RESET:-}"; return 1; }
    n="$(wc -l < "$f" 2>/dev/null || echo 0)"
    if (( n == 0 )); then
        printf '  %s%s ist leer%s\n' "$C_DIM" "$(_sh_shortdir "$f")" "${C_RESET:-}"
        return 0
    fi
    printf '%s%s: %s (%s Zeilen)%s\n' "$C_BOLD" "$title" "$(_sh_shortdir "$f")" "$n" "${C_RESET:-}"
    local page=20
    if [[ "$dir" == end ]]; then
        hi=$n; lo=$(( hi - page + 1 )); (( lo < 1 )) && lo=1
        while :; do
            sed -n "${lo},${hi}p" "$f" | sed 's/^/  /'
            (( lo <= 1 )) && break
            read -r -p "  [Enter] ältere Zeilen · [q] abbrechen · Zeile $(( lo - 1 ))/$n: " ans || break
            [[ "$ans" == [qQ]* ]] && break
            hi=$(( lo - 1 )); lo=$(( hi - page + 1 )); (( lo < 1 )) && lo=1
        done
    else
        lo=1; hi=$(( lo + page - 1 )); (( hi > n )) && hi=$n
        while :; do
            sed -n "${lo},${hi}p" "$f" | sed 's/^/  /'
            (( hi >= n )) && break
            read -r -p "  [Enter] weiter · [q] abbrechen · Zeile $(( hi + 1 ))/$n: " ans || break
            [[ "$ans" == [qQ]* ]] && break
            lo=$(( hi + 1 )); hi=$(( lo + page - 1 )); (( hi > n )) && hi=$n
        done
    fi
    printf '\n'
}

# Aktionen auf einen gewaehlten Job — angebotene Aktionen haengen am State
# und an der Ownership (_STUI_PICK_STATE/_STUI_PICK_OWN aus _stui_pick_jobid).
# $1 = JobID, $2 = 1 wenn Details schon gezeigt wurden
_stui_job_actions() {
    local id="$1" shown="${2:-0}" have_paths=0
    _sh_job_resolve "$id" && have_paths=1
    while true; do
        local -a acts=() actids=()
        (( shown )) || { acts+=("Details anzeigen        (slurm-last-user-jobs -j)"); actids+=("details"); }
        [[ "${_STUI_PICK_STATE:-}" == PENDING ]] \
            && { acts+=("Wartedetails         (slurm-pending)"); actids+=("pending"); }
        if (( have_paths )); then
            [[ -n "${_SH_JOB_JOBFILE:-}" ]] \
                && { acts+=("Jobfile anzeigen       (sbatch-Skript)"); actids+=("jobfile"); }
            [[ -n "${_SH_JOB_LOG:-}" ]] \
                && { acts+=("Log anzeigen           (Output)"); actids+=("log"); }
            if [[ -n "${_SH_JOB_ERR:-}" && "${_SH_JOB_ERR}" != "${_SH_JOB_LOG:-}" ]]; then
                acts+=("Fehler-Log anzeigen    (Error)"); actids+=("errlog")
            fi
        fi
        [[ "${_STUI_PICK_OWN:-0}" == 1 ]] \
            && { acts+=("Job abbrechen         (slurm-cancel)"); actids+=("cancel"); }
        acts+=("Zurück"); actids+=("back")
        if ! _stui_menu "Job $id: Aktion wählen · q = zurück" "${acts[@]}"; then
            return
        fi
        case "${actids[_STUI_MENU_SEL]}" in
            details) _stui_call sacct slurm-last-user-jobs -j "$id"; _stui_pause ;;
            pending) _stui_call squeue slurm-pending "$id"; _stui_pause ;;
            jobfile) _stui_show_file "$_SH_JOB_JOBFILE" "Jobfile" start ;;
            log)     _stui_show_file "$_SH_JOB_LOG" "Log" end ;;
            errlog)  _stui_show_file "$_SH_JOB_ERR" "Fehler-Log" end ;;
            cancel)
                local ans
                read -r -p "  Job $id abbrechen? [j/N] " ans || ans=""
                if [[ "$ans" == [yYjJ]* ]]; then
                    _stui_call scancel slurm-cancel "$id" -y
                    _stui_pause
                fi
                return ;;   # Job ist weg oder abgelehnt — Menü verlassen
            back) return ;;
        esac
    done
}

# Nach der Anzeige einer Job-Liste: direkt auf einen der gezeigten Jobs handeln.
# $1 = Nutzer (Default: eigener)
_stui_follow_job() {
    if ! _stui_menu "Auswahl: ↑/↓ + Enter · q = zurück" \
        "Job auswählen …" \
        "Zurück"; then
        return
    fi
    (( _STUI_MENU_SEL == 1 )) && return
    if _stui_pick_jobid "${1:-}"; then
        _stui_job_actions "$_STUI_PICK"
    fi
}

# Nach der Anzeige einer Node-Liste: direkt auf einen der gezeigten Nodes handeln.
_stui_follow_node() {
    if ! _stui_menu "Auswahl: ↑/↓ + Enter · q = zurück" \
        "Node auswählen …" \
        "Zurück"; then
        return
    fi
    (( _STUI_MENU_SEL == 1 )) && return
    _stui_pick_node && _stui_node_actions
}

_stui_view_details() {
    if _stui_pick_jobid; then
        _stui_call sacct slurm-last-user-jobs -j "$_STUI_PICK"
        _stui_pause
        _stui_job_actions "$_STUI_PICK" 1   # Details schon gezeigt
    fi
}

_stui_view_requeue() {
    _stui_call sacct slurm-requeue-failed
    _stui_pause
}

# ---- Views: steuern ---------------------------------------------------------

_stui_ask_target() {
    local t
    printf '  Ziel: Tier-Kürzel (%sgpuh gpuh4 gpua gpu cpu all%s),\n' "$C_BOLD" "$C_RESET"
    printf '        Node-Name, Glob (%sbigmem*%s) oder Hostlist (%sgpuh[10-12]%s)\n' \
        "$C_BOLD" "$C_RESET" "$C_BOLD" "$C_RESET"
    read -r -p "  Ziel [leer = abbrechen]: " t || return 1
    [[ -n "$t" ]] && { _STUI_TARGET="$t"; return 0; }
    return 1
}

# Node-Auswahl: Liste aus sinfo (per Node, Hostlisten expandiert), Cursor-Menü
# mit Viewport; bei vielen Nodes erst Tier wählen. Ergebnis in _STUI_TARGET.
_stui_pick_node() {
    _STUI_TARGET=""
    if ! _stui_has sinfo; then
        printf '  %ssinfo nicht gefunden%s\n' "$C_RED" "${C_RESET:-}"
        _stui_ask_target
        [[ -n "${_STUI_TARGET:-}" ]]
        return
    fi
    local -a nodes=() states=()
    local node st reason
    while IFS='|' read -r node st reason; do
        [[ -n "$node" ]] || continue
        # Hostlisten expandieren (Globs scheitern wie beim echten scontrol)
        local -a hosts=()
        local hout
        hout="$(scontrol show hostnames "$node" 2>/dev/null)" || hout=""
        if [[ -n "$hout" ]]; then
            mapfile -t hosts <<< "$hout"
        fi
        (( ${#hosts[@]} )) || hosts=("$node")
        for node in "${hosts[@]}"; do
            nodes+=("$node"); states+=("$st")
        done
    done < <(sinfo -N -h -o '%N|%T|%E|%H' 2>/dev/null)
    if (( ${#nodes[@]} == 0 )); then
        printf '  %s(sinfo liefert keine Nodes)%s\n' "$C_YELLOW" "${C_RESET:-}"
        _stui_ask_target
        [[ -n "${_STUI_TARGET:-}" ]]
        return
    fi

    # Problem-Nodes zuerst (down/drain vor mixed/alloc/idle), sonst sinfo-Reihenfolge
    local -a order=() i
    for (( i = 0; i < ${#nodes[@]}; i++ )); do
        _sh_class_state "${states[i]}"
        local rank=5
        case "$_SH_BASE" in
            down)  rank=0 ;;
            drain) rank=1 ;;
            mixed) rank=2 ;;
            alloc) rank=3 ;;
            idle)  rank=4 ;;
        esac
        order+=("$rank|$i")
    done
    if (( ${#order[@]} > 1 )); then
        local -a sorted=() sn=() ss=() j
        mapfile -t sorted < <(printf '%s\n' "${order[@]}" | sort -t'|' -k1,1n -k2,2n)
        for j in "${sorted[@]}"; do
            local idx="${j##*|}"
            sn+=("${nodes[idx]}"); ss+=("${states[idx]}")
        done
        nodes=("${sn[@]}"); states=("${ss[@]}")
    fi

    # Tier je Node zaehlen (fuer die Zwischenebene bei langen Listen)
    _stui_view_height
    local -A tcount=()
    local t tier2
    for node in "${nodes[@]}"; do
        t="$(_sh_tier_of "$node")"; [[ -n "$t" ]] || t="Sonstige"
        tcount[$t]=$(( ${tcount[$t]:-0} + 1 ))
    done
    if (( ${#nodes[@]} > _STUI_VIEW_H )); then
        local -a tiers=() titems=()
        for t in "${_SH_TIER_ORDER[@]}" "Sonstige"; do
            [[ -n "${tcount[$t]:-}" ]] || continue
            tiers+=("$t")
            titems+=("$(printf '%-10s %d Nodes' "$t" "${tcount[$t]}")")
        done
        titems+=("alle Nodes in einer Liste")
        titems+=("Node-Namen eintippen")
        _stui_menu "Node-Auswahl, erst Tier: ↑/↓ + Enter · q = abbrechen" \
            "${titems[@]}" || return 1
        local sel=$_STUI_MENU_SEL nt=${#tiers[@]}
        if (( sel == nt )); then              # alle Nodes: nichts filtern
            :
        elif (( sel == nt + 1 )); then        # Freieingabe
            _stui_ask_target
            [[ -n "${_STUI_TARGET:-}" ]]
            return
        else                                  # Nodes des gewaehlten Tiers
            t="${tiers[sel]}"
            local -a tn=() ts=() idx=0
            for node in "${nodes[@]}"; do
                tier2="$(_sh_tier_of "$node")"; [[ -n "$tier2" ]] || tier2="Sonstige"
                if [[ "$tier2" == "$t" ]]; then
                    tn+=("$node"); ts+=("${states[idx]}")
                fi
                idx=$(( idx + 1 ))
            done
            nodes=("${tn[@]}"); states=("${ts[@]}")
        fi
    fi

    local -a items=()
    local i
    for (( i = 0; i < ${#nodes[@]}; i++ )); do
        items+=("$(printf '%-12s %s' "${nodes[i]}" "${states[i]}")")
    done
    items+=("… Node-Namen eintippen")
    _stui_menu "Node: ↑/↓ + Enter · q = abbrechen" "${items[@]}" || return 1
    if (( _STUI_MENU_SEL == ${#nodes[@]} )); then
        _stui_ask_target
        [[ -n "${_STUI_TARGET:-}" ]]
        return
    fi
    _STUI_TARGET="${nodes[_STUI_MENU_SEL]}"
    return 0
}

# Aktionen fuer einen gewaehlten Node (Bestaetigung kommt vom Helper selbst)
_stui_node_actions() {
    local t="$_STUI_TARGET"
    while true; do
        if ! _stui_menu "Node $t: Aktion wählen · q = zurück" \
            "Status anzeigen           (slurm-node status)" \
            "Drain                     (slurm-node drain)" \
            "Drain aufheben           (slurm-node resume)" \
            "Zurück"; then
            return
        fi
        case "$_STUI_MENU_SEL" in
            0) _stui_call scontrol slurm-node status "$t"; _stui_pause ;;
            1) _stui_call scontrol slurm-node drain "$t";  _stui_pause ;;
            2) _stui_call scontrol slurm-node resume "$t"; _stui_pause ;;
            3) return ;;
        esac
    done
}

_stui_view_nodes() {
    while true; do
        _stui_clear
        _stui_rule
        printf ' %sslurm-tui%s · Nodes verwalten\n' "$C_BOLD" "$C_RESET"
        _stui_rule
        if ! _stui_menu "Auswahl: ↑/↓ + Enter · Ziffer direkt · q = zurück" \
            "Status anzeigen          (alle Nodes)" \
            "Node auswählen …         (Status / Drain / Resume)" \
            "Ziel eintippen …         (Tier, Glob, Hostlist)" \
            "Gedrain'te Nodes …       (ansehen / freigeben)" \
            "Zurück"; then
            return
        fi
        case "$_STUI_MENU_SEL" in
            0) _stui_call scontrol slurm-node status all; _stui_follow_node ;;
            1) _stui_pick_node && _stui_node_actions ;;
            2) _stui_ask_target && { _stui_call scontrol slurm-node status "$_STUI_TARGET"
                                     _stui_pause; _stui_node_actions; } ;;
            3) _stui_call scontrol slurm-node drained; _stui_pause ;;
            4) return ;;
        esac
    done
}

# Fenster aus windows.tsv auswählen -> Name in _STUI_PICK (Cursor-Menü)
_stui_pick_window() {
    _sh_win_load
    if (( ${#_SH_WIN_ROWS[@]} == 0 )); then
        printf '  %sKeine Wartungsfenster angelegt.%s\n' "$C_YELLOW" "$C_RESET"
        return 1
    fi
    local -a items=() names=()
    local row name mode start end status
    for row in "${_SH_WIN_ROWS[@]}"; do
        _sh_split_tsv "$row"
        name="${_SH_TSV[0]:-}" mode="${_SH_TSV[1]:-}" start="${_SH_TSV[3]:-}" end="${_SH_TSV[4]:-}" status="${_SH_TSV[8]:-}"
        names+=("$name")
        items+=("$(printf '%s%-18s%s %-12s %s → %s  %s' \
            "$C_BOLD" "$name" "${C_RESET:-}" "$mode" "$start" "$end" "$status")")
    done
    _stui_menu "Fenster: ↑/↓ + Enter · q = abbrechen" "${items[@]}" || return 1
    _STUI_PICK="${names[_STUI_MENU_SEL]}"
    return 0
}

# Aktionen auf ein gewaehltes Wartungsfenster
_stui_window_actions() {  # $1 = Fenstername
    local name="$1"
    while true; do
        if ! _stui_menu "Fenster $name: Aktion wählen · q = zurück" \
            "Reservierung anzeigen   (scontrol show reservation)" \
            "Fenster freigeben       (slurm-node release -y)" \
            "Zurück"; then
            return
        fi
        case "$_STUI_MENU_SEL" in
            0) _stui_call scontrol scontrol show reservation "$name"; _stui_pause ;;
            1) _stui_call scontrol slurm-node release "$name" -y; _stui_pause ;;
            2) return ;;
        esac
    done
}

# Nach der Anzeige der Fensterliste: direkt auf eines der gezeigten Fenster handeln.
_stui_follow_window() {
    if ! _stui_menu "Auswahl: ↑/↓ + Enter · q = zurück" \
        "Fenster auswählen …" \
        "Zurück"; then
        return
    fi
    (( _STUI_MENU_SEL == 1 )) && return
    if _stui_pick_window; then
        _stui_window_actions "$_STUI_PICK"
    fi
}

_stui_view_windows() {
    while true; do
        _stui_clear
        _stui_rule
        printf ' %sslurm-tui%s · Wartungsfenster\n' "$C_BOLD" "$C_RESET"
        _stui_rule
        if ! _stui_menu "Auswahl: ↑/↓ + Enter · Ziffer direkt · q = zurück" \
            "Fenster anzeigen         (slurm-node windows)" \
            "Neues Fenster            (Wizard: slurm-node reserve)" \
            "Fenster freigeben        (slurm-node release <name>)" \
            "Zurück"; then
            return
        fi
        case "$_STUI_MENU_SEL" in
            0) _stui_call scontrol slurm-node windows; _stui_follow_window ;;
            1) _stui_call scontrol slurm-node reserve; _stui_pause ;;
            2) if _stui_pick_window; then
                   # Menü-Pick zählt als Bestätigung
                   _stui_call scontrol slurm-node release "$_STUI_PICK" -y
               fi
               _stui_pause ;;
            3) return ;;
        esac
    done
}

# ---- Hauptloop / Einstieg ---------------------------------------------------

_stui_help() {
    cat <<'EOF'
slurm-tui — zentrale TUI für slurm-helpers

  slurm-tui [ansicht]

Ansichten:
  cluster   Cluster-Übersicht (sinfo, GPU-Belegung)
  mine      eigene Jobs (Queue, Übersicht, wartende, Abbrechen)
  jobs      Jobs anderer Nutzer / alle + Nutzung (slurm-usage)
  last      letzte beendete Jobs (slurm-last-user-jobs)
  details   Details zu einer JobID (-j), dort auch Abbrechen
  requeue   fehlgeschlagene Jobs neu einstellen
  nodes     Nodes verwalten (status/drain/resume, gedrain'te)
  windows   Wartungsfenster (reserve/windows/release)
  help      diese Hilfe

Ohne Argument: Hauptmenü mit Dashboard (Nodes, eigene Jobs,
fehlgeschlagene Jobs, Wartungsfenster). Menüs per Cursortasten
(↑/↓ + Enter, Home/End/Pg↑/Pg↓ springen), Ziffer = Direktwahl,
q/Esc = zurück/beenden, r = Dashboard aktualisieren. Menüs merken
sich die letzte Auswahl. Nach jeder Anzeige (Job-Liste, Node-Status,
Fenster) bietet ein Folgemenü direkt das Handeln auf die gezeigten
Einträge an (Job auswählen → Details/Wartedetails/Abbrechen, Node
auswählen → Status/Drain/Resume, Fenster → Reservierung/Freigeben).
Alle Bestätigungen der Helper ([j/N], Menüs) bleiben aktiv.

Konfiguration (optional): ~/.config/slurm-helpers.conf  (key=value, # = Kommentar)
  show_command=0   Die Zeile mit dem ausgeführten Befehl („$ ...“) vor jedem
                   Aufruf in der TUI unterdrücken.  Default: an — jeder
                   Helper-Aufruf wird vorher als Befehlszeile angezeigt.
EOF
}

_stui_need_tty() {
    if [[ ! -t 0 ]]; then
        echo "slurm-tui braucht ein Terminal (TTY)." >&2
        return 1
    fi
}

slurm-tui() {
    local ansicht="${1:-}"
    case "$ansicht" in
        ""|cluster|mine|jobs|last|details|requeue|nodes|windows|help|-h|--help) ;;
        *)
            printf 'slurm-tui: unbekannte Ansicht „%s“ — siehe slurm-tui help\n' "$ansicht" >&2
            return 1 ;;
    esac
    case "$ansicht" in
        help|-h|--help) _stui_help; return 0 ;;
        cluster) _stui_need_tty && _stui_view_cluster; return ;;
        mine)    _stui_need_tty && _stui_view_mine; return ;;
        jobs)    _stui_need_tty && _stui_view_jobs; return ;;
        last)    _stui_need_tty && _stui_view_last; return ;;
        details) _stui_need_tty && _stui_view_details; return ;;
        requeue) _stui_need_tty && _stui_view_requeue; return ;;
        nodes)   _stui_need_tty && _stui_view_nodes; return ;;
        windows) _stui_need_tty && _stui_view_windows; return ;;
    esac

    if ! _stui_need_tty; then
        echo "  Für Skripte bitte die Helper direkt nutzen." >&2
        return 1
    fi
    declare -F slurm-q >/dev/null 2>&1 || {
        echo "slurm-tui: slurm-helpers.bash nicht geladen (slurm-q fehlt)." >&2
        return 1
    }

    local rc
    while true; do
        _stui_main_menu
        _STUI_MENU_REFRESH=1
        _stui_menu "Auswahl: ↑/↓ + Enter · Ziffer direkt · r = aktualisieren · q = beenden" \
            "Cluster-Übersicht        (sinfo / gpus)" \
            "Meine Jobs               (Queue / me / pending / cancel)" \
            "Jobs anderer / alle      (slurm-q / slurm-usage)" \
            "Letzte beendete Jobs     (slurm-last-user-jobs)" \
            "Job-Details              (-j <jobid>)" \
            "Fehlgeschlagene Jobs     (requeue / resubmit)" \
            "Nodes verwalten          (status / drain / resume)" \
            "Wartungsfenster          (reserve / windows / release)" \
            "Dashboard aktualisieren" \
            "Beenden"
        rc=$?
        _STUI_MENU_REFRESH=0
        if (( rc == 2 )); then
            continue
        elif (( rc != 0 )); then
            printf '  Bis bald!\n'
            return 0
        fi
        case "$_STUI_MENU_SEL" in
            0) _stui_view_cluster ;;
            1) _stui_view_mine ;;
            2) _stui_view_jobs ;;
            3) _stui_view_last ;;
            4) _stui_view_details ;;
            5) _stui_view_requeue ;;
            6) _stui_view_nodes ;;
            7) _stui_view_windows ;;
            8) : ;;
            9) printf '  Bis bald!\n'; return 0 ;;
        esac
    done
}

# ---- Completion ---------------------------------------------------------------

_stui_complete() {
    local cur="${COMP_WORDS[COMP_CWORD]}"
    (( COMP_CWORD != 1 )) && return
    COMPREPLY=($(compgen -W "cluster mine jobs last details requeue nodes windows help" -- "$cur"))
}
complete -F _stui_complete slurm-tui 2>/dev/null

# ---- Direktaufruf: eigenständiges CLI ---------------------------------------
#   bash ~/.slurm-helpers.bash [ansicht]   bzw.   ./slurm-helpers.bash [ansicht]
# Beim Sourcen (bashrc) passiert hier nichts — dann liefert nur die Funktion.
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    slurm-tui "$@"
    exit $?
fi
