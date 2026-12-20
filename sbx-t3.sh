#!/usr/bin/env bash
# sbx-t3: run T3 Code in Docker Sandboxes and reach it over Tailscale (on the host only).
#
#   phone/laptop -> Tailscale Serve (https://<host>.ts.net:<tailnet port>)
#                -> 127.0.0.1:<local port>  (sbx port publish)
#                -> t3 serve inside the detached sandbox
#
# Each sandbox is a mountless shell sandbox with T3 Code, Claude Code and Codex installed.
# Ports are assigned automatically and stored in ~/.sbx-t3.conf:
#   local port   = 13773 + n
#   tailnet port =  8443 + n
# Safe to re-run: steps that are already done are skipped.
set -euo pipefail

USER="${USER:-$(id -un)}"   # cron sets LOGNAME, not always USER
CONFIG="${SBX_T3_CONFIG:-$HOME/.sbx-t3.conf}"
LOCAL_PORT_BASE=13773
TS_PORT_BASE=8443
T3_PORT=3773          # t3 serve port inside the sandbox
WORKLOAD="shell"      # plain shell sandbox; Claude Code + Codex come from our kit
DEFAULT_DISK="50g"    # root disk (/) for new sandboxes; sbx's own default is 20g
KIT_DIR="$HOME/.local/share/sbx-t3/t3"   # dir name must match the descriptor name (t3.yaml)
BACKUP_DIR="${SBX_T3_BACKUP_DIR:-$HOME/.local/share/sbx-t3/backups}"

# Paths under the sandbox user's home that --recreate does NOT copy, because the new
# sandbox installs them fresh (tools) or they are just caches.
RECREATE_EXCLUDES=(
  ./.t3/runtime            # T3 binaries (fresh install)
  ./.local/share/claude    # Claude Code binaries (fresh install)
  ./.local/bin/t3 ./.local/bin/claude ./.local/bin/codex   # launchers (fresh install)
  ./.codex/packages        # Codex binaries (fresh install)
  ./.cache ./.npm
  ./t3-serve.log ./t3-serve.log.1
)

# --update: re-run the official installers as the sandbox user (same as the kit's install
# hook). They replace the binaries in ~/.local/bin, which /usr/local/bin links to.
TOOLS_UPDATE='set -eu
HOME="${HOME:-$(getent passwd "$(id -u)" | cut -d: -f6)}"
PATH="$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin:${PATH:-}"
export HOME PATH
cd "$HOME"
fetch() { if command -v curl >/dev/null 2>&1; then curl -fsSL "$1"; else wget -qO- "$1"; fi; }
tmp="$(mktemp -d)"
trap "rm -rf \"$tmp\"" EXIT
failed=""
install() {  # name shell url (one failing installer does not stop the others)
  echo "-- $1"
  { fetch "$3" > "$tmp/install.sh" && "$2" "$tmp/install.sh"; } || failed="$failed $1"
}
install T3 sh https://t3.codes/install.sh
install Claude bash https://claude.ai/install.sh
install Codex sh https://chatgpt.com/codex/install.sh
[ -z "$failed" ] || { echo "failed:$failed" >&2; exit 1; }'
TOOLS_VERSIONS='printf "   t3 %s | claude %s | codex %s\n" "$(t3 --version 2>&1 | head -n 1)" "$(claude --version 2>&1 | head -n 1)" "$(codex --version 2>&1 | head -n 1)"'

# Our own kit on top of the plain "shell" sandbox (Debian, git, Docker engine, no agent):
#   install hooks (once, at create): T3 Code, Claude Code and Codex with their official
#                 installers (standalone binaries, no Node needed), linked into /usr/local/bin
#   startup hook  (every boot: create, stop/start, daemon restart, host reboot): t3 serve
write_kit() {
  mkdir -p "$KIT_DIR"
  cat > "$KIT_DIR/t3.yaml" <<'EOF'
# syntax=docker/sandbox-kit:3
schemaVersion: "3"
kind: mixin
displayName: T3 Code + Claude Code + Codex
description: Installs T3 Code, Claude Code and Codex, and starts t3 serve on every sandbox start.
capabilities:
  - type: com.docker.sandbox/network-policy@1
    config:
      install:
        allow:
          - t3.codes
          - claude.ai
          - downloads.claude.ai
          - chatgpt.com
          - releases.openai.com
          - github.com
          - api.github.com
          - objects.githubusercontent.com
          - release-assets.githubusercontent.com
      runtime:
        allow:
          # Claude Code: API, subscription login, docs, auto-update
          # (https://code.claude.com/docs/en/network-config)
          - api.anthropic.com
          - claude.ai
          - "*.claude.ai"
          - claude.com
          - code.claude.com
          - platform.claude.com
          - mcp-proxy.anthropic.com
          - downloads.claude.ai
          # Codex: API, ChatGPT login, updates
          - api.openai.com
          - chatgpt.com
          - auth.openai.com
          - releases.openai.com
          # GitHub: git push/pull, T3's PR features, raw files
          - github.com
          - api.github.com
          - codeload.github.com
          - raw.githubusercontent.com
          - objects.githubusercontent.com
          - release-assets.githubusercontent.com
          # T3 Code updates
          - t3.codes
  - type: com.docker.sandbox/lifecycle@1
    config:
      install:
        - command: |
            set -eu
            # Hooks may start with a minimal environment: make sure HOME and PATH are sane
            HOME="${HOME:-$(getent passwd "$(id -u)" | cut -d: -f6)}"
            PATH="$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin:${PATH:-}"
            export HOME PATH
            cd "$HOME"
            fetch() { if command -v curl >/dev/null 2>&1; then curl -fsSL "$1"; else wget -qO- "$1"; fi; }
            fetch https://t3.codes/install.sh > /tmp/t3-install.sh
            sh /tmp/t3-install.sh
            fetch https://claude.ai/install.sh > /tmp/claude-install.sh
            bash /tmp/claude-install.sh
            fetch https://chatgpt.com/codex/install.sh > /tmp/codex-install.sh
            sh /tmp/codex-install.sh
            rm -f /tmp/t3-install.sh /tmp/claude-install.sh /tmp/codex-install.sh
            mkdir -p "$HOME/workspace"
          user: "1000"
          description: Install T3 Code, Claude Code and Codex for the agent user (~/.local/bin)
        - command: |
            set -eu
            home="$(getent passwd 1000 | cut -d: -f6)"
            for bin in t3 claude codex; do
              ln -sf "$home/.local/bin/$bin" "/usr/local/bin/$bin"
              "/usr/local/bin/$bin" --version
            done
          user: "0"
          description: Put t3, claude and codex on the default PATH (T3 needs them there)
        - command: |
            set -eu
            cat > /usr/local/bin/t3-serve-up <<'SCRIPT'
            #!/bin/sh
            # Start t3 serve unless it already runs. Its own command line has no
            # "t3 serve" in it, so the pgrep check can't match itself. A lock stops the
            # startup hook and a manual start from launching two servers at once.
            #   t3-serve-up               start detached (for sbx exec)
            #   t3-serve-up --foreground  replace this process (for the startup hook)
            exec 9>/tmp/t3-serve-up.lock
            flock -n 9 || exit 0
            if pgrep -f '[t]3 serve' >/dev/null 2>&1; then exit 0; fi
            HOME="${HOME:-$(getent passwd "$(id -u)" | cut -d: -f6)}"
            export HOME
            mkdir -p "$HOME/workspace"
            cd "$HOME/workspace"
            log="$HOME/t3-serve.log"
            [ -f "$log" ] && mv -f "$log" "$log.1"
            if [ "${1:-}" = "--foreground" ]; then
              exec /usr/local/bin/t3 serve --lan >"$log" 2>&1 </dev/null 9>&-
            fi
            setsid nohup /usr/local/bin/t3 serve --lan >"$log" 2>&1 </dev/null 9>&- &
            SCRIPT
            chmod 755 /usr/local/bin/t3-serve-up
          user: "0"
          description: Install the t3-serve-up helper
      startup:
        - command: /usr/local/bin/t3-serve-up --foreground
          background: true
          description: Start the T3 Code server in the background
EOF
}

usage() {
  cat <<EOF
Usage: $(basename "$0") --init [-n NAME]               set GitHub credentials for one sandbox
                                                 or globally when NAME is omitted
       $(basename "$0") --create -n NAME [-d SIZE] [-m SIZE]
                                                 create a sandbox with T3
       $(basename "$0") -n NAME                       start an existing sandbox
       $(basename "$0") --all                          start every sandbox in the config (e.g. after reboot)
       $(basename "$0") --pair -n NAME                 create a one-time pairing link
       $(basename "$0") --recreate -n NAME [-d SIZE] [-m SIZE]
                                                 fresh sandbox, same name, ports and URL;
                                                 copies the home folder (projects, T3 data,
                                                 logins) over. Also updates T3/Claude/Codex.
       $(basename "$0") --resize -n NAME -d SIZE       same as --recreate with a bigger disk
       $(basename "$0") --update [-n NAME]             update T3, Claude Code and Codex in place and
                                                 restart T3; without -n: every sandbox in the
                                                 config, one after another
       $(basename "$0") --cleanup -n NAME              DELETE the sandbox and all files in it,
                                                 its port, Tailscale route and config entry
       $(basename "$0") --list                         show sandboxes, ports, disk and memory

Options:
  -n, --name NAME     Sandbox name: 2-63 letters, digits, hyphens or periods
  -d, --disk SIZE     Root disk size, e.g. 50g or 100g (default: $DEFAULT_DISK; recreate
                      keeps at least the current size)
  -m, --memory SIZE   Memory limit, e.g. 512m or 8g. Set at creation or on
                      --recreate/--resize. Defaults to the saved value or sbx's default.
  -h, --help          Show this help

Projects live inside the sandbox (no host folder is mounted); push your work regularly.
Ports are assigned automatically (local 13773+n, tailnet 8443+n) and kept in $CONFIG.
EOF
}

log()  { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m!! %s\033[0m\n' "$*"; }
die()  { printf '\033[1;31mxx %s\033[0m\n' "$*" >&2; exit 1; }

# Run a function in a subshell with errexit really on. Bash ignores set -e for
# anything on the left of || or inside an if condition (even in a subshell), so
# this must NOT be called that way: call it plainly, then check $RS.
RS=0
run_strict() {
  set +e
  ( set -e; "$@" )
  RS=$?
  set -e
}

# ---- Config: "name local_port tailnet_port workload disk [memory]" -------------
init_config() {
  [[ -f "$CONFIG" ]] && return
  printf '# sbx-t3: name local_port tailnet_port workload disk [memory]\n' > "$CONFIG"
}
config_lookup() { awk -v n="$1" '!/^#/ && $1 == n {print $2, $3; exit}' "$CONFIG"; }
config_field()  { awk -v n="$1" -v f="$2" '!/^#/ && $1 == n {print $f; exit}' "$CONFIG"; }
config_names()  { awk '!/^#/ && NF >= 3 {print $1}' "$CONFIG"; }
config_save() {  # name local_port tailnet_port workload disk memory (adds or replaces the line)
  local tmp
  tmp="$(mktemp)"
  awk -v n="$1" '
    $0 == "# sbx-t3: name local_port tailnet_port workload disk" { $0 = $0 " [memory]" }
    !/^#/ && $1 == n {next}
    {print}
  ' "$CONFIG" > "$tmp"
  printf '%s %s %s %s %s%s\n' "$1" "$2" "$3" "$4" "$5" "${6:+ $6}" >> "$tmp"
  cat "$tmp" > "$CONFIG"; rm -f "$tmp"
}

port_taken() {
  awk -v p="$1" '!/^#/ && ($2 == p || $3 == p) {f=1} END {exit !f}' "$CONFIG" && return 0
  command -v ss >/dev/null && [[ -n "$(ss -Hltn "sport = :$1" 2>/dev/null)" ]] && return 0
  grep -q "\":$1\"\|:$1\"" <<< "$(tailscale serve status --json 2>/dev/null || true)" && return 0
  return 1
}
free_ports() {  # -> "local_port tailnet_port" (not saved yet)
  local n=0 lp tp
  while :; do
    lp=$((LOCAL_PORT_BASE + n)); tp=$((TS_PORT_BASE + n))
    if ! port_taken "$lp" && ! port_taken "$tp"; then echo "$lp $tp"; return 0; fi
    n=$((n + 1)); (( n < 1000 )) || return 1
  done
}

# ---- Sizes ---------------------------------------------------------------------
valid_size() { [[ "$1" =~ ^[0-9]+[mMgGtT]$ ]]; }
size_mib() {  # 50g -> 51200
  local n="${1%[mMgGtT]}" u="${1: -1}"
  case "$u" in m|M) echo "$n" ;; g|G) echo $((n * 1024)) ;; t|T) echo $((n * 1024 * 1024)) ;; esac
}
max_size() {  # biggest of the arguments that are valid sizes
  local best="" s
  for s in "$@"; do
    valid_size "$s" || continue
    if [[ -z "$best" ]] || (( $(size_mib "$s") > $(size_mib "$best") )); then best="$s"; fi
  done
  echo "${best:-$DEFAULT_DISK}"
}

# ---- sbx helpers ---------------------------------------------------------------
sandbox_names() {  # fails (instead of returning nothing) if sbx itself fails
  sbx ls -q 2>/dev/null || sbx ls | awk 'NR>1 {print $1}'
}
sandbox_exists() {
  local names
  names="$(sandbox_names)" || die "'sbx ls' failed. Is sbx running and are you logged in (sbx login)?"
  grep -qxF -- "$1" <<< "$names"
}
create_sandbox() {  # name disk memory -> mountless sandbox with our kit, running detached
  local -a resources=()
  [[ -z "$3" ]] || resources=(--memory "$3")
  write_kit
  # sbx create without a path = no host folder mounted (sbx run would mount the cwd)
  DOCKER_SANDBOXES_ROOT_SIZE="$2" sbx create --name "$1" --kit "$KIT_DIR" "${resources[@]}" "$WORKLOAD" >/dev/null
  sbx run -d --name "$1" >/dev/null
}

port_list() {  # newer CLI: "sbx port ls", older: "sbx ports"
  if sbx port --help >/dev/null 2>&1; then sbx port ls "$1"; else sbx ports "$1"; fi
}
port_publish() {  # name local_port
  local spec="127.0.0.1:$2:$T3_PORT"
  if grep -q "127.0.0.1:$2\b\|:$2->" <<< "$(port_list "$1" 2>/dev/null || true)"; then return 0; fi
  if sbx port --help >/dev/null 2>&1; then sbx port publish "$1" "$spec"; else sbx ports "$1" --publish "$spec"; fi
}

t3_running() { sbx exec "$1" -- sh -c "pgrep -f '[t]3 serve' >/dev/null"; }
t3_stop() {  # stop t3 serve so its data is consistent on disk; fails if it won't die
  sbx exec "$1" -- sh -c "pkill -f '[t]3 serve' 2>/dev/null
    for i in 1 2 3 4 5 6 7 8 9 10; do pgrep -f '[t]3 serve' >/dev/null || exit 0; sleep 1; done
    pkill -9 -f '[t]3 serve'; sleep 1; ! pgrep -f '[t]3 serve' >/dev/null"
}
t3_answers() {  # local_port -> 0 if something answers HTTP on it (any status code)
  local code
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 "http://127.0.0.1:$1/" || true)"
    [[ "$code" != "000" && -n "$code" ]] && return 0
    sleep 2
  done
  return 1
}

# ---- Home-folder backup/restore (for --recreate) --------------------------------
sandbox_home='h=$(getent passwd "$(id -u)" | cut -d: -f6); [ -n "$h" ] && cd "$h" || exit 3'
home_backup() {  # name file -> tar.gz of the sandbox user's home, without RECREATE_EXCLUDES
  local excl="" e rc=0
  for e in "${RECREATE_EXCLUDES[@]}"; do excl+=" --exclude=$e"; done
  sbx exec "$1" -- sh -c "$sandbox_home; tar -czf - --warning=no-file-changed$excl ." > "$2" || rc=$?
  # tar exit 1 = some files changed while reading: fine for a home folder
  (( rc == 0 || rc == 1 )) || return 1
  [[ -s "$2" ]] && tar -tzf "$2" >/dev/null
}
home_restore() {  # name file -> clear old T3 state (keep fresh binaries), then unpack
  sbx exec "$1" -- sh -c "$sandbox_home; find .t3 -mindepth 1 -maxdepth 1 ! -name runtime -exec rm -rf {} + 2>/dev/null; true"
  sbx exec -i "$1" -- sh -c "$sandbox_home; tar -xzf -" < "$2"
}

is_ts_operator() {  # is this user allowed to change Tailscale settings without sudo?
  grep -q "\"OperatorUser\": *\"$USER\"" <<< "$(tailscale debug prefs 2>/dev/null || true)"
}
ts() {  # tailscale without sudo once --operator is set
  if is_ts_operator; then tailscale "$@"; else sudo tailscale "$@"; fi
}
ts_host() { tailscale status --json 2>/dev/null | sed -n 's/.*"DNSName": *"\([^"]*\)\.".*/\1/p' | head -n 1 || true; }

# ---- Init: host-side credential setup -----------------------------------------
init_github() {
  local name="$1" token
  local -a scope=()
  if [[ -n "$name" ]]; then
    sandbox_exists "$name" || die "Sandbox '$name' does not exist. Create it first with: $(basename "$0") --create -n $name"
    scope=(--sandbox "$name")
    log "[$name] Storing your GitHub token as a sandbox-scoped sbx secret"
  else
    log "Storing your GitHub token as a global sbx secret"
  fi
  command -v gh >/dev/null || die "gh not found. Install the GitHub CLI: https://cli.github.com"
  token="$(gh auth token 2>/dev/null)" && [[ -n "$token" ]] \
    || die "gh is not logged in. Run 'gh auth login' first, then retry."
  sbx secret set github "${scope[@]}" -t "$token" >/dev/null
}
init() {
  command -v sbx >/dev/null || die "sbx not found. Install: sudo apt-get install docker-sbx"
  init_github "$1"
  printf '\033[1;32mGitHub token stored.\033[0m\n'
}

# ---- One sandbox: create/start, T3, port, Tailscale ---------------------------
up() {  # name [disk] [memory] [action] -> sandbox running, T3 up, port published, Tailscale route set
  local name="$1" disk="${2:-$DEFAULT_DISK}" memory="${3:-}" saved_memory ports lp tp
  saved_memory="$(config_field "$name" 6)"
  ports="$(config_lookup "$name")"
  [[ -n "$ports" ]] || ports="$(free_ports)" || die "No free port pair found"
  read -r lp tp <<< "$ports"
  log "[$name] ports: local $lp, tailnet $tp"

  if sandbox_exists "$name"; then
    [[ -z "$memory" || "$memory" == "$saved_memory" ]] \
      || die "[$name] Memory can only be changed by recreating the sandbox: $(basename "$0") --recreate -n $name --memory $memory"
    memory="$saved_memory"
    log "[$name] starting sandbox (detached)"
    sbx run -d --name "$name" >/dev/null
    disk="$(config_field "$name" 5)"; disk="${disk:-?}"
  else
    [[ "${4:-}" == "create" ]] \
      || die "Sandbox '$name' does not exist. Create it with: $(basename "$0") --create -n $name"
    memory="${memory:-$saved_memory}"
    log "[$name] creating mountless $WORKLOAD sandbox (T3 + Claude Code + Codex, disk $disk)"
    create_sandbox "$name" "$disk" "$memory"
  fi
  # Saved only once the sandbox exists, so a failed create leaves no stale entry
  config_save "$name" "$lp" "$tp" "$WORKLOAD" "$disk" "$memory"

  sbx exec "$name" -- sh -c 't3 --version && claude --version && codex --version' >/dev/null \
    || die "[$name] t3, claude or codex not found. Recreate the sandbox (keeps your files):
   $(basename "$0") --recreate -n $name"

  # Normally the kit's startup hook has started it already; this is the fallback.
  log "[$name] ensuring t3 serve is running"
  sbx exec "$name" -- /usr/local/bin/t3-serve-up \
    || die "[$name] t3-serve-up missing. Recreate the sandbox: $(basename "$0") --recreate -n $name"
  sleep 3
  t3_running "$name" \
    || { sbx exec "$name" -- sh -c 'tail -n 30 "$HOME/t3-serve.log" 2>/dev/null || echo "(no log)"' || true
         die "[$name] t3 serve did not start"; }

  log "[$name] publishing sandbox :$T3_PORT -> 127.0.0.1:$lp"
  port_publish "$name" "$lp"
  t3_answers "$lp" || {
    sbx exec "$name" -- sh -c 'tail -n 30 "$HOME/t3-serve.log" 2>/dev/null' || true
    die "[$name] nothing answers on 127.0.0.1:$lp. Is T3 listening on port $T3_PORT? See the log above."; }

  log "[$name] Tailscale Serve https :$tp -> 127.0.0.1:$lp"
  ts serve --bg --https="$tp" "http://127.0.0.1:$lp"

  local host
  host="$(ts_host)"
  printf '\033[1;32m[%s] ready: https://%s:%s\033[0m\n' "$name" "${host:-<host>.ts.net}" "$tp"
}

# ---- Update: new T3/Claude/Codex in place, then restart T3 --------------------
update() {  # name -> tools updated, T3 restarted and answering (T3 is restarted even on failure)
  local name="$1" lp="" rc=0
  sandbox_exists "$name" || die "Sandbox '$name' does not exist"
  read -r lp _ <<< "$(config_lookup "$name")"
  log "[$name] updating T3 Code, Claude Code and Codex (open T3 sessions will reconnect)"
  sbx run -d --name "$name" >/dev/null   # it must run for exec
  echo "   before:"; sbx exec "$name" -- sh -c "$TOOLS_VERSIONS" || true

  # Stop T3 first, so the installers never replace a binary that is in use
  t3_stop "$name" || die "[$name] T3 would not stop, nothing was updated"
  sbx exec "$name" -- sh -c "$TOOLS_UPDATE" || rc=$?
  (( rc == 0 )) || warn "[$name] an installer failed (exit $rc); restarting T3 anyway"

  log "[$name] restarting T3"
  sbx exec "$name" -- /usr/local/bin/t3-serve-up \
    || die "[$name] t3-serve-up missing. Recreate the sandbox: $(basename "$0") --recreate -n $name"
  sleep 3
  t3_running "$name" \
    || { sbx exec "$name" -- sh -c 'tail -n 30 "$HOME/t3-serve.log" 2>/dev/null || echo "(no log)"' || true
         die "[$name] t3 serve did not start after the update"; }
  if [[ -n "$lp" ]]; then
    t3_answers "$lp" || die "[$name] T3 runs but nothing answers on 127.0.0.1:$lp"
  else
    warn "[$name] not in $CONFIG, skipping the port check"
  fi
  echo "   after:"; sbx exec "$name" -- sh -c "$TOOLS_VERSIONS" || true
  (( rc == 0 )) || die "[$name] update incomplete (see above); T3 is running again"
  printf '\033[1;32m[%s] updated, T3 restarted\033[0m\n' "$name"
}

# ---- Recreate: fresh sandbox, same name/ports, home folder copied over ---------
recreate() {  # name requested_disk requested_memory
  local name="$1" disk memory backup old_disk had_t3=0
  sandbox_exists "$name" || die "Sandbox '$name' does not exist"
  [[ -n "$(config_lookup "$name")" ]] || die "'$name' not in $CONFIG (ports unknown)"
  old_disk="$(config_field "$name" 5)"
  disk="$(max_size "$2" "$old_disk")"
  memory="${3:-$(config_field "$name" 6)}"
  [[ -n "$2" ]] && valid_size "$old_disk" && (( $(size_mib "$2") < $(size_mib "$old_disk") )) \
    && warn "Requested $2 is smaller than the current $old_disk; keeping $old_disk"

  umask 077   # backups hold logins and tokens
  mkdir -p "$BACKUP_DIR"
  backup="$BACKUP_DIR/$name-$(date +%Y%m%d-%H%M%S).tgz"

  log "[$name] recreating: new sandbox, same name, ports and URL (disk $disk)"
  warn "Copied: the sandbox user's home folder (projects, T3 data and pairings, Claude/Codex
   logins and settings, git config). Not copied: apt packages, Docker images/volumes,
   files outside the home folder, sandbox-scoped sbx secrets. Tools are installed fresh."

  sbx run -d --name "$name" >/dev/null   # it must run for exec
  sbx exec "$name" -- sh -c "$sandbox_home; test -d .t3/userdata" && had_t3=1

  log "[$name] stopping T3 and backing up the home folder to $backup"
  t3_stop "$name" || die "[$name] T3 would not stop, nothing was removed"
  home_backup "$name" "$backup" || die "[$name] backup failed, nothing was removed"
  if (( had_t3 )); then
    grep -q '^\./\.t3/userdata/' <<< "$(tar -tzf "$backup")" \
      || die "[$name] backup has no T3 data (~/.t3/userdata), nothing was removed. Backup: $backup"
  fi
  log "[$name] backup OK: $(du -h "$backup" | cut -f1), $(tar -tzf "$backup" | wc -l) entries"

  log "[$name] removing the old sandbox (the backup stays on the host)"
  sbx stop "$name" >/dev/null 2>&1 || true
  sbx rm --force "$name" >/dev/null

  local restore_cmd="sbx exec -i $name -- sh -c 'cd /home/agent && tar -xzf -' < $backup"
  log "[$name] creating the new sandbox"
  run_strict create_sandbox "$name" "$disk" "$memory"
  (( RS == 0 )) || die "[$name] creating the new sandbox failed. Your data is safe in $backup.
   Fix the problem, then: $(basename "$0") --create -n $name -d $disk${memory:+ --memory $memory}
   and restore with:   $restore_cmd"
  config_save "$name" "$(config_field "$name" 2)" "$(config_field "$name" 3)" "$WORKLOAD" "$disk" "$memory"

  log "[$name] restoring the home folder"
  t3_stop "$name" || die "[$name] could not stop the fresh T3. Data is safe in $backup. Restore: $restore_cmd"
  home_restore "$name" "$backup" || die "[$name] restore failed. Data is safe in $backup. Retry: $restore_cmd"

  log "[$name] starting T3 with the restored data"
  run_strict up "$name" "$disk"
  (( RS == 0 )) || die "[$name] T3 did not come up. Data is safe in $backup."
  sbx exec "$name" -- df -h / | tail -n 1 | awk '{print "   root disk: " $2 " total, " $4 " free"}' || true
  echo "   Backup kept at $backup (delete it once everything works)."
  echo "   Sandbox-scoped secrets are gone with the old sandbox; set them again if you used any."
}

# ---- Parse parameters ---------------------------------------------------------
ACTION="up"; NAME=""; DISK=""; MEMORY=""
need_arg() { [[ $# -ge 2 && -n "$2" && "$2" != -* ]] || { echo "Missing value for $1" >&2; usage; exit 2; }; }
while [[ $# -gt 0 ]]; do
  case "$1" in
    -n|--name)      need_arg "$@"; NAME="$2"; shift 2 ;;
    -d|--disk)      need_arg "$@"; DISK="$2"; shift 2 ;;
    -m|--memory)    need_arg "$@"; MEMORY="$2"; shift 2 ;;
    --create)       ACTION="create"; shift ;;
    --resize)       ACTION="resize"; shift ;;
    --recreate)     ACTION="recreate"; shift ;;
    --update)       ACTION="update"; shift ;;
    --all)          ACTION="all"; shift ;;
    init|--init)    ACTION="init"; shift ;;
    --pair)         ACTION="pair"; shift ;;
    --cleanup)      ACTION="cleanup"; shift ;;
    --list)         ACTION="list"; shift ;;
    -h|--help)      usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage; exit 2 ;;
  esac
done
if [[ -n "$MEMORY" ]]; then
  case "$ACTION" in
    create|recreate|resize) ;;
    *) echo "--memory requires creating or recreating a sandbox" >&2; exit 2 ;;
  esac
  if ! valid_size "$MEMORY" || ! awk -v size="$MEMORY" 'BEGIN {
    unit = tolower(substr(size, length(size)))
    amount = substr(size, 1, length(size) - 1) + 0
    exit !(amount >= (unit == "m" ? 512 : 1))
  }'; then
    echo "Invalid memory size: $MEMORY (minimum 512m, use e.g. 8g)" >&2
    exit 2
  fi
fi
init_config

case "$ACTION" in
  init)
    if [[ -z "$NAME" ]]; then
      init ""
      exit 0
    fi ;;
  list)
    printf '%-20s %-11s %-13s %-9s %-8s %s\n' NAME LOCAL_PORT TAILNET_PORT WORKLOAD DISK MEMORY
    awk '!/^#/ && NF >= 3 {printf "%-20s %-11s %-13s %-9s %-8s %s\n", $1, $2, $3, ($4 ? $4 : "-"), ($5 ? $5 : "-"), ($6 ? $6 : "-")}' "$CONFIG"
    exit 0 ;;
  all)
    rc=0
    for n in $(config_names); do run_strict up "$n"; (( RS == 0 )) || { warn "[$n] failed"; rc=1; }; done
    exit "$rc" ;;
  update)
    if [[ -z "$NAME" ]]; then   # rolling: one sandbox at a time, keep going on failure
      rc=0; names="$(config_names)"
      [[ -n "$names" ]] || die "No sandboxes in $CONFIG"
      for n in $names; do run_strict update "$n"; (( RS == 0 )) || { warn "[$n] update failed"; rc=1; }; done
      exit "$rc"
    fi ;;
esac

[[ -n "$NAME" ]] || { echo "Missing required option: --name" >&2; usage; exit 2; }
[[ ${#NAME} -ge 2 && ${#NAME} -le 63 && "$NAME" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?(\.[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?)*$ && "$NAME" != "default" ]] \
  || { echo "Invalid name: $NAME (2-63 letters, digits, hyphens, periods; not 'default')" >&2; exit 2; }
if [[ -n "$DISK" ]] && ! valid_size "$DISK"; then echo "Invalid disk size: $DISK (use e.g. 50g)" >&2; exit 2; fi

case "$ACTION" in
  init)
    init "$NAME"
    exit 0 ;;
  pair)
    sandbox_exists "$NAME" || die "Sandbox '$NAME' does not exist"
    read -r _ tp <<< "$(config_lookup "$NAME")"
    echo "If the link shows an internal address, add the environment in T3 as: https://$(ts_host):${tp:-?}"
    exec sbx exec -it "$NAME" -- bash -c 't3 pair' ;;
  update)
    update "$NAME"
    exit 0 ;;
  recreate|resize)
    [[ "$ACTION" == "resize" && -z "$DISK" ]] && { echo "--resize needs --disk SIZE, e.g. -d 100g" >&2; exit 2; }
    recreate "$NAME" "$DISK" "$MEMORY"
    exit 0 ;;
  cleanup)
    if sandbox_exists "$NAME"; then
      warn "This deletes the sandbox '$NAME' and ALL files in it: projects, T3 data, logins.
   Push anything you want to keep first."
      read -r -p "Type the sandbox name to confirm: " answer || die "No input, nothing changed"
      [[ "$answer" == "$NAME" ]] || die "Not confirmed, nothing changed"
    fi
    log "Cleaning up '$NAME'"
    ports="$(config_lookup "$NAME")"
    if [[ -n "$ports" ]]; then
      read -r lp tp <<< "$ports"
      log "Removing Tailscale Serve route :$tp"
      ts serve --https="$tp" off >/dev/null 2>&1 || warn "No Tailscale route on :$tp"
    else
      warn "'$NAME' not in $CONFIG, skipping Tailscale route"
    fi
    if sandbox_exists "$NAME"; then
      log "Stopping and removing sandbox '$NAME' (this also releases its published ports)"
      sbx stop "$NAME" >/dev/null 2>&1 || true
      sbx rm --force "$NAME" >/dev/null
    else
      warn "Sandbox '$NAME' does not exist"
    fi
    sed -i "/^$NAME /d" "$CONFIG"
    echo "Done. Create a new sandbox with: $(basename "$0") --create -n $NAME"
    exit 0 ;;
esac

# ---- up: prerequisites, then the sandbox --------------------------------------
log "Checking prerequisites"
command -v sbx >/dev/null        || die "sbx not found. Install: sudo apt-get install docker-sbx"
command -v tailscale >/dev/null  || die "tailscale not found. Install from tailscale.com/download"
command -v curl >/dev/null       || die "curl not found: sudo apt-get install -y curl"
grep -q kvm <<< "$(lsmod)"       || die "KVM not loaded. Enable virtualization in the BIOS."
grep -qw kvm <<< "$(id -nG)"     || die "User not in kvm group: sudo usermod -aG kvm \$USER, then log in again"
tailscale status >/dev/null 2>&1 || die "Tailscale not connected: sudo tailscale up"
if ! is_ts_operator; then
  log "Allowing $USER to manage Tailscale Serve without sudo (one-time)"
  sudo tailscale set --operator="$USER"
fi

up "$NAME" "${DISK:-$DEFAULT_DISK}" "$MEMORY" "$ACTION"

cat <<EOF

Next steps:
  1. Pair a device:       $(basename "$0") --pair -n $NAME
  2. Log in from T3:      agent accounts (Settings -> Providers) and GitHub
                          (Settings -> Source control). Both are stored in the sandbox:
                          they survive stop/start and --recreate, not --cleanup.
  3. If git push/clone fails (git uses its own credentials, not T3's token),
     set a GitHub token for this sandbox through the sbx proxy:
       $(basename "$0") --init -n $NAME
  4. After a host reboot: the kit's startup hook restarts T3 when the sandbox boots.
     If your sandboxes don't come back by themselves, run: $(basename "$0") --all
     (or add to crontab: @reboot sleep 60 && $(realpath "$0") --all >> ~/sbx-t3.log 2>&1)
EOF
