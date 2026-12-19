#!/usr/bin/env bash
#===============================================================================
#  PSMPINST.sh - CyberArk PSM for SSH (PSMP) install / upgrade / repair toolkit
#
#  Author   : Max Karpenko
#  Version  : 1.6.0 (2026-08-28)
#  Targets  : RHEL 8, RHEL 9, Rocky Linux 8, SLES 15   (x86_64)
#  License  : MIT. Provided "as-is", without warranty. Test before production use.
#
#  Purpose  : Interactive / unattended INSTALLATION, UPGRADE and REPAIR of the
#             CyberArk PSM for SSH component from the official RPM package.
#             Air-gap friendly: no outbound internet access is required, the
#             only network traffic is TCP 1858 towards the Vault.
#
#             Run with no arguments to get the installation wizard:
#                 bash ./PSMPINST.sh
#
#  Flow implemented per CyberArk PAM Self-Hosted docs (14.6+ / 15.x):
#    prereq  -> rpm -i CARKpsmp-*.rpm
#            -> /opt/CARKpsmp/bin/createcredfile user.cred
#            -> /opt/CARKpsmp/bin/psmp_setup.sh --finalize --vault-ini ... --credfile ...
#
#  Docs:
#    https://docs.cyberark.com/pam-self-hosted/latest/en/content/pas%20inst/before-installing-psmp.htm
#    https://docs.cyberark.com/pam-self-hosted/latest/en/content/pas%20inst/installing-the-psmp.htm
#    https://docs.cyberark.com/pam-self-hosted/latest/en/content/pasref/psmp%20installation%20file.htm
#===============================================================================

# Must run under bash (sh/dash lack mapfile, [[ ]], read -n1).
if [ -z "${BASH_VERSION:-}" ]; then
  exec bash "$0" "$@"
fi
# A file transferred from Windows with CRLF breaks on the first line - catch it now.
if head -1 "$0" | grep -q $'\r'; then
  printf 'File has CRLF (Windows) line endings. Run: sed -i "s/\\r$//" %s\n' "$0" >&2
  exit 1
fi

set -o pipefail
umask 077

SCRIPT_VERSION="1.6.0"
SCRIPT_NAME="$(basename "$0")"
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

#--- CyberArk fixed paths ------------------------------------------------------
PSMP_HOME="/opt/CARKpsmp"
PSMP_BIN="${PSMP_HOME}/bin"
PSMP_ETC="/etc/opt/CARKpsmp"
PSMP_VAR="/var/opt/CARKpsmp"
VAULT_INI_LIVE="${PSMP_ETC}/vault/vault.ini"
VAULT_INI_SAMPLE="${PSMP_HOME}/doc/examples/vault.ini"
CREATECRED="${PSMP_BIN}/createcredfile"
PSMP_SETUP="${PSMP_BIN}/psmp_setup.sh"
PSMPPARMS_LIVE="/var/tmp/psmpparms"
CONSOLE_LOG="${PSMP_VAR}/logs/PSMPConsole.log"
SETUP_LOG="${PSMP_VAR}/temp/psmp_setup.log"
ENVMGR_LOG="${PSMP_VAR}/temp/EnvManager.log"
INSTALL_LOG="/var/tmp/psmp_install.log"
ADB_HOME="/opt/CARKpsmpadb"
ADB_VAR="/var/opt/CARKpsmpadb"
VAULT_PORT="1858"
PSMP_PORTS=(18923 19923)

#--- defaults ------------------------------------------------------------------
MODE=""
RPM_VER_NUM=0
PKG_DIR=""
VAULT_IP=""
VAULT_INI_SRC=""
CRED_FILE=""
VAULT_USER=""
CRED_MODE="pty"          # pty | args | interactive
OPT_APPUSER=""
OPT_GWUSER=""
OPT_UPDCRED=""
OPT_SUFFIX=""
OPT_ADBUSER=""
VAULT_NAME_MAXLEN=28
OPT_MACHDOMAIN=""
VAULT_PASS=""
OPT_ADBRIDGE=""
OPT_REST=""
OPT_HARDENING="Yes"
OPT_ENVRETRY=""
OPT_ENVCLIENTS=""
ASSUME_YES=0
OFFLINE=0
WIZARD=0
INPUT_FD=0
DRY_RUN=0
SKIP_PREREQ=0
FORCE_OS=0
KEEP_CRED=0
USE_COLOR=1
BACKUP_ROOT="/var/tmp/psmpinst-backup"
STAMP="$(date +%Y%m%d-%H%M%S)"
LOGFILE="/var/tmp/PSMPINST-${STAMP}.log"

WARN_COUNT=0
ERR_COUNT=0

#--- colors --------------------------------------------------------------------
init_colors() {
  if [[ $USE_COLOR -eq 1 && -t 1 ]]; then
    C_RED=$'\033[0;31m'; C_GRN=$'\033[0;32m'; C_YEL=$'\033[0;33m'
    C_BLU=$'\033[0;36m'; C_BLD=$'\033[1m';   C_RST=$'\033[0m'
  else
    C_RED=""; C_GRN=""; C_YEL=""; C_BLU=""; C_BLD=""; C_RST=""
  fi
}

#--- logging -------------------------------------------------------------------
_ts() { date '+%Y-%m-%d %H:%M:%S'; }
_raw() { printf '%s\n' "$*" | sed -r 's/\x1B\[[0-9;]*[mK]//g' >> "$LOGFILE"; }

info()  { printf '%s\n' "$*";                     _raw "[INFO ] $(_ts) $*"; }
ok()    { printf '%s[+]%s %s\n' "$C_GRN" "$C_RST" "$*"; _raw "[ OK  ] $(_ts) $*"; }
warn()  { printf '%s[!]%s %s\n' "$C_YEL" "$C_RST" "$*"; _raw "[WARN ] $(_ts) $*"; WARN_COUNT=$((WARN_COUNT+1)); }
err()   { printf '%s[-]%s %s\n' "$C_RED" "$C_RST" "$*"; _raw "[ERROR] $(_ts) $*"; ERR_COUNT=$((ERR_COUNT+1)); }
inval() { printf '%s[-]%s %s\n' "$C_RED" "$C_RST" "$*"; _raw "[INPUT] $(_ts) $*"; }
step()  { printf '\n%s==>%s %s%s%s\n' "$C_BLU" "$C_RST" "$C_BLD" "$*" "$C_RST"; _raw "[STEP ] $(_ts) $*"; }
die()   { err "$*"; info "Log: ${LOGFILE}"; exit 1; }

banner() {
  cat <<'EOF'
   ____  ____  __  __ ____    ___ _   _ ____ _____
  |  _ \/ ___||  \/  |  _ \  |_ _| \ | / ___|_   _|
  | |_) \___ \| |\/| | |_) |  | ||  \| \___ \ | |
  |  __/ ___) | |  | |  __/   | || |\  |___) || |
  |_|   |____/|_|  |_|_|     |___|_| \_|____/ |_|
EOF
  printf '  PSMP install / upgrade toolkit  v%s\n' "$SCRIPT_VERSION"
  printf '  Max Karpenko\n\n'
}

usage() {
  cat <<EOF
${SCRIPT_NAME} v${SCRIPT_VERSION} - install / upgrade CyberArk PSM for SSH (PSMP)

USAGE:
  ${SCRIPT_NAME} <mode> [options]

MODES:
  prereq      Pre-flight checks and OS preparation only (nscd, SELinux, packages)
  install     Clean PSMP installation (rpm -i + createcredfile + psmp_setup.sh)
  upgrade     Upgrade an existing installation (rpm -Uvh + re-finalize)
  repair      Reinstall the same build (rpm -Uvh --force + re-finalize)
  finalize    Vault registration only (createcredfile + psmp_setup.sh --finalize)
  verify      Post-checks: services, Vault, sshd_config, nsswitch, SELinux
  collect     Collect logs into an archive for the vendor
  uninstall   Remove the CARKpsmp package (with confirmation)

OPTIONS:
  -d, --pkg-dir DIR      Directory holding CARKpsmp-*.rpm, psmpparms.sample, RPM-GPG-KEY-CyberArk
      --vault-ip IP      Vault IP (use "10.0.0.1,10.0.0.2" for HA/DR)
      --vault-ini FILE   Ready-made vault.ini (instead of generating from --vault-ip)
      --cred FILE        Ready-made user.cred (skip creation)
      --vault-user NAME  Vault user for registration (password is prompted, masked)
      --cred-mode MODE   pty (default, password never reaches ps/argv)
                         | args (password on the createcredfile command line - visible in ps!)
                         | interactive (native createcredfile dialog)
      --adbridge yes|no  EnableADBridge in psmpparms
      --rest yes|no      EnablePSMPRestService in psmpparms
      --hardening yes|no Hardening in psmpparms (default Yes)
      --app-user NAME    PSMPAppUser - Vault application user name
                         (vendor default is PSMPApp_<hostname>)
      --gw-user NAME     PSMPGWUser - Vault gateway user name
                         (vendor default is PSMPGW_<hostname>)
      --adb-user NAME    ADBridgeUser - Vault AD Bridge user name
                         (vendor default is PSMP_ADB_<hostname>)
      --instance SUFFIX  Set both at once: PSMPApp_<SUFFIX> and PSMPGW_<SUFFIX>
      --suffix N         Append N to the default names:
                         PSMPApp_<hostname>N and PSMPGW_<hostname>N
      --update-credfile yes|no|inferred
                         UpdateCredFile. WARNING: yes re-issues credentials of an
                         EXISTING Vault user - if that user belongs to another PSMP,
                         that PSMP will lose its Vault connection.
      --machine-domain X PSMPMachineDomainName (FQDN/IP of this machine)
      --env-retry N      PSMPCreateEnvRetryTimeout, seconds
      --env-clients N    PSMPCreateEnvClientsCount
  -y, --yes              Assume yes (except the password prompt)
      --dry-run          Show what would be done, change nothing
      --offline          Air-gap: no yum/dnf, local RPMs from <pkg-dir>/prereq only
      --skip-prereq      Skip blocking pre-flight checks (NOT recommended)
      --force-os         Continue on an unsupported OS (e.g. Rocky 9)
      --keep-cred        Do not delete user.cred after registration
      --no-color         Disable ANSI colors
      --log FILE         Log file path (default ${LOGFILE})
  -h, --help             This help

EXAMPLES:
  ${SCRIPT_NAME} prereq  -d /opt/install/psmp
  ${SCRIPT_NAME} install -d /opt/install/psmp --vault-ip 10.0.0.10 \\
                 --vault-user Administrator --adbridge no --rest yes -y
  ${SCRIPT_NAME} install -d . --vault-ip 10.0.0.10 --vault-user Administrator --suffix 3
  ${SCRIPT_NAME} upgrade -d /opt/install/psmp-14.6.4
  ${SCRIPT_NAME} verify
  ${SCRIPT_NAME} collect
EOF
}

#--- guard against Cyrillic look-alikes in arguments ---------------------------
check_homoglyphs() {
  local arg bad=0
  for arg in "$@"; do
    if printf '%s' "$arg" | LC_ALL=C grep -qP '[^\x00-\x7F]' 2>/dev/null; then
      inval "Non-ASCII characters found in argument (Cyrillic look-alikes?): '${arg}'"
      printf '%s' "$arg" | LC_ALL=C grep -oP '[^\x00-\x7F]+' | while read -r c; do
        printf '    suspicious: %s\n' "$c"
      done
      bad=1
    fi
  done
  [[ $bad -eq 1 ]] && { inval "Please retype the value using Latin characters."; return 1; }
  return 0
}

confirm() {
  local prompt="$1" ans
  [[ $ASSUME_YES -eq 1 ]] && { _raw "[ASK  ] $prompt -> auto-yes"; return 0; }
  printf '%s [y/N]: ' "$prompt"
  IFS= read -r ans <&"$INPUT_FD"
  _raw "[ASK  ] $prompt -> ${ans:-N}"
  [[ "${ans,,}" == "y" || "${ans,,}" == "yes" ]]
}

run() {
  if [[ $DRY_RUN -eq 1 ]]; then
    printf '%s[dry-run]%s %s\n' "$C_YEL" "$C_RST" "$*"
    _raw "[DRY  ] $*"
    return 0
  fi
  _raw "[EXEC ] $*"
  "$@" 2>&1 | tee -a "$LOGFILE"
  return "${PIPESTATUS[0]}"
}

parse_args() {
  if [[ $# -eq 0 ]]; then MODE="install"; WIZARD=1; return 0; fi
  case "$1" in
    prereq|install|upgrade|repair|finalize|verify|collect|uninstall) MODE="$1"; shift ;;
    -h|--help) usage; exit 0 ;;
    *) usage; exit 1 ;;
  esac

  while [[ $# -gt 0 ]]; do
    case "$1" in
      -d|--pkg-dir)   PKG_DIR="$2"; shift 2 ;;
      --vault-ip)     VAULT_IP="$2"; shift 2 ;;
      --vault-ini)    VAULT_INI_SRC="$2"; shift 2 ;;
      --cred)         CRED_FILE="$2"; shift 2 ;;
      --vault-user)   VAULT_USER="$2"; shift 2 ;;
      --cred-mode)    CRED_MODE="${2,,}"; shift 2 ;;
      --adbridge)     OPT_ADBRIDGE="$2"; shift 2 ;;
      --rest)         OPT_REST="$2"; shift 2 ;;
      --hardening)    OPT_HARDENING="$2"; shift 2 ;;
      --app-user)     OPT_APPUSER="$2"; shift 2 ;;
      --gw-user)      OPT_GWUSER="$2"; shift 2 ;;
      --adb-user)     OPT_ADBUSER="$2"; shift 2 ;;
      --instance)     OPT_APPUSER="PSMPApp_$2"; OPT_GWUSER="PSMPGW_$2"; OPT_ADBUSER="PSMP_ADB_$2"; shift 2 ;;
      --suffix)       OPT_SUFFIX="$2"; shift 2 ;;
      --update-credfile) OPT_UPDCRED="${2,,}"; shift 2 ;;
      --machine-domain)  OPT_MACHDOMAIN="$2"; shift 2 ;;
      --env-retry)    OPT_ENVRETRY="$2"; shift 2 ;;
      --env-clients)  OPT_ENVCLIENTS="$2"; shift 2 ;;
      -y|--yes)       ASSUME_YES=1; shift ;;
      --dry-run)      DRY_RUN=1; shift ;;
      --offline)      OFFLINE=1; shift ;;
      --skip-prereq)  SKIP_PREREQ=1; shift ;;
      --force-os)     FORCE_OS=1; shift ;;
      --keep-cred)    KEEP_CRED=1; shift ;;
      --no-color)     USE_COLOR=0; shift ;;
      --log)          LOGFILE="$2"; shift 2 ;;
      -h|--help)      usage; exit 0 ;;
      *) err "Unknown option: $1"; usage; exit 1 ;;
    esac
  done

  # yes/no normalisation
  norm_yn() { case "${1,,}" in y|yes|true|1) echo "Yes" ;; n|no|false|0) echo "No" ;; "") echo "" ;; *) echo "INVALID" ;; esac; }
  OPT_ADBRIDGE="$(norm_yn "$OPT_ADBRIDGE")"
  OPT_REST="$(norm_yn "$OPT_REST")"
  OPT_HARDENING="$(norm_yn "$OPT_HARDENING")"
  for v in "$OPT_ADBRIDGE" "$OPT_REST" "$OPT_HARDENING"; do
    [[ "$v" == "INVALID" ]] && die "Value must be yes or no."
  done
  case "$CRED_MODE" in
    pty|args|interactive) ;;
    *) die "--cred-mode must be pty, args or interactive." ;;
  esac
  if [[ -n "$OPT_SUFFIX" ]]; then
    _sh="$(uname -n 2>/dev/null | cut -d. -f1)"
    [[ -z "$OPT_APPUSER" ]] && OPT_APPUSER="PSMPApp_${_sh}${OPT_SUFFIX}"
    [[ -z "$OPT_GWUSER"  ]] && OPT_GWUSER="PSMPGW_${_sh}${OPT_SUFFIX}"
    [[ -z "$OPT_ADBUSER" ]] && OPT_ADBUSER="PSMP_ADB_${_sh}${OPT_SUFFIX}"
  fi
  case "$OPT_UPDCRED" in
    ""|yes|no|inferred) ;;
    *) die "--update-credfile must be yes, no or inferred." ;;
  esac
}

#===============================================================================
#  INPUT (terminal or stdin) AND ENVIRONMENT CHECKS
#===============================================================================

open_input() {
  if { exec 3< /dev/tty; } 2>/dev/null; then INPUT_FD=3; else INPUT_FD=0; fi
}

_read_line() { IFS= read -r "$1" <&"$INPUT_FD"; }

_ask() {  # _ask <variable> <text> [default]
  local __var="$1" __txt="$2" __def="${3:-}" __ans=""
  if [[ -n "$__def" ]]; then printf '%s [%s]: ' "$__txt" "$__def"; else printf '%s: ' "$__txt"; fi
  _read_line __ans
  # when reading from a file/pipe the terminal does not echo - print it ourselves
  [[ "$INPUT_FD" == "0" ]] && printf '%s\n' "${__ans:-$__def}"
  [[ -z "$__ans" ]] && __ans="$__def"
  printf -v "$__var" '%s' "$__ans"
  _raw "[ASK  ] ${__txt} -> ${__ans}"
}

# Masked password input. Backspace supported, never written to the log.
read_masked() {
  local prompt="$1" pw="" ch
  printf '%s' "$prompt" >&2
  while IFS= read -r -s -n1 ch <&"$INPUT_FD"; do
    [[ -z "$ch" ]] && break
    if [[ "$ch" == $'\177' || "$ch" == $'\b' ]]; then
      if [[ -n "$pw" ]]; then pw="${pw%?}"; printf '\b \b' >&2; fi
    else
      pw+="$ch"; printf '*' >&2
    fi
  done
  printf '\n' >&2
  printf '%s' "$pw"
}

# Bare server: make sure everything we rely on actually exists.
TOOLING_CHECKED=0
check_tooling() {
  [[ $TOOLING_CHECKED -eq 1 ]] && return 0
  TOOLING_CHECKED=1
  step "Checking required tooling"
  local miss=() opt_miss=() c
  for c in rpm systemctl awk sed grep find sort head tail tr cut date chmod install mktemp uname df nproc getent; do
    command -v "$c" >/dev/null 2>&1 || miss+=("$c")
  done
  for c in tar gzip python3 ss nc ausearch sshd ssh shred; do
    command -v "$c" >/dev/null 2>&1 || opt_miss+=("$c")
  done

  if [[ ${#miss[@]} -gt 0 ]]; then
    err "Missing mandatory utilities: ${miss[*]}"
    info "Install them: yum install -y coreutils util-linux rpm systemd gawk sed grep findutils"
    return 1
  fi
  ok "Mandatory utilities present (bash ${BASH_VERSINFO[0]}.${BASH_VERSINFO[1]})."

  if [[ ${#opt_miss[@]} -gt 0 ]]; then
    warn "Optional utilities missing: ${opt_miss[*]}"
    printf '%s' " ${opt_miss[*]} " | grep -q ' python3 ' && \
      warn "  without python3 the pty cred mode (masked password) is unavailable - native dialog will be used"
    printf '%s' " ${opt_miss[*]} " | grep -q ' nc ' && \
      info "  bash /dev/tcp is used instead of nc for the Vault check - that is fine"
    printf '%s' " ${opt_miss[*]} " | grep -q ' tar ' && \
      warn "  without tar the collect mode and the /etc/opt/CARKpsmp backup will not work"
    printf '%s' " ${opt_miss[*]} " | grep -q ' ss ' && \
      warn "  without ss/netstat the 18923/19923 port usage cannot be checked"
  fi
  return 0
}

#===============================================================================
#  INSTALL WIZARD (run with no arguments)
#===============================================================================

run_wizard() {
  banner
  info "PSMP installation wizard. Press Ctrl+C to abort."
  info "Session log: ${LOGFILE}"

  check_tooling || die "Install the missing utilities and run again."

  # --- OS ---
  if ! check_os_supported_quiet; then
    err "OS is not on the PSMP supported list: ${OS_PRETTY}"
    [[ "$OS_ID" == "rocky" && "$OS_MAJOR" == "9" ]] && \
      warn "Rocky Linux 9 is not vendor-supported (only Rocky 8 / RHEL 8 / RHEL 9)."
    confirm "Continue anyway (lab only, vendor support will be refused)?" || die "Aborted."
    FORCE_OS=1
  else
    ok "Supported OS: ${OS_PRETTY}"
  fi

  # --- air-gap ---
  if ! rpm -q policycoreutils-python-utils >/dev/null 2>&1; then
    warn "policycoreutils-python-utils is not installed (required for the PSMP SELinux policy)."
    if [[ -d "${PKG_DIR:-$SCRIPT_DIR}/prereq" ]]; then
      info "Found a prereq directory - it will be installed from there, no network needed."
    elif confirm "Is this machine air-gapped (no access to yum repositories)?"; then
      OFFLINE=1
      warn "Put the RPM into <package dir>/prereq/ - otherwise this step will be skipped."
    fi
  fi

  # --- already installed? ---
  check_existing_install
  if [[ -n "$PSMP_INSTALLED_PKG" ]]; then
    local a2
    warn "${PSMP_INSTALLED_PKG} is already installed on this machine."
    info "  1) upgrade - upgrade to the version in the package"
    info "  2) repair  - reinstall the same build (rpm -Uvh --force)"
    info "  3) exit"
    _ask a2 "Choose an action" "1"
    case "$a2" in
      1) MODE="upgrade" ;;
      2) MODE="repair" ;;
      *) die "Exit requested by user." ;;
    esac
    ok "Mode: ${MODE}"
  fi

  # --- package directory ---
  local def_dir="$SCRIPT_DIR"
  while :; do
    _ask PKG_DIR "Directory with the PSMP package" "$def_dir"
    check_homoglyphs "$PKG_DIR" || continue
    if [[ -d "$PKG_DIR" ]] && find "$PKG_DIR" -maxdepth 4 -type f -name 'CARKpsmp-*.rpm' 2>/dev/null | grep -q .; then
      break
    fi
    inval "No CARKpsmp-*.rpm found in '${PKG_DIR}' - extract the full vendor package there."
  done

  # --- Vault ---
  while :; do
    _ask VAULT_IP "Vault IP (comma-separated for HA/DR)" ""
    check_homoglyphs "$VAULT_IP" || continue
    [[ -n "$VAULT_IP" ]] && break
    inval "Vault address is mandatory."
  done
  while :; do
    _ask VAULT_USER "Vault user for registration" ""
    check_homoglyphs "$VAULT_USER" || continue
    [[ -n "$VAULT_USER" ]] && break
    inval "User name is mandatory."
  done

  # --- Vault user names ---
  ask_vault_user_names

  # --- psmpparms parameters ---
  local a
  _ask a "Enable ADBridge? (yes/no)"            "no";  OPT_ADBRIDGE="$(_yn "$a")"
  _ask a "Enable PSMP REST Service? (yes/no)"   "yes"; OPT_REST="$(_yn "$a")"
  _ask a "Apply Hardening? (yes/no)"            "yes"; OPT_HARDENING="$(_yn "$a")"

  # --- EULA ---
  info ""
  info "The EULA ships with the installation package. Installation cannot proceed without accepting it."
  confirm "Do you accept the CyberArk EULA (AcceptCyberArkEULA=Yes)?" || die "EULA not accepted."

  # --- summary ---
  printf '\n%s--- Installation summary ---%s\n' "$C_BLD" "$C_RST"
  printf '  Package dir:      %s\n' "$PKG_DIR"
  printf '  Vault:            %s\n' "$VAULT_IP"
  printf '  Vault user:       %s\n' "$VAULT_USER"
  printf '  ADBridge:        %s\n' "$OPT_ADBRIDGE"
  printf '  REST Service:    %s\n' "$OPT_REST"
  printf '  Hardening:       %s\n' "$OPT_HARDENING"
  printf '  App user:         %s\n' "${OPT_APPUSER:-PSMPApp_<hostname>}"
  printf '  GW user:          %s\n' "${OPT_GWUSER:-PSMPGW_<hostname>}"
  printf '  Password mode:    %s\n\n' "$CRED_MODE"
  confirm "Start the installation?" || die "Cancelled by user."

  # no more questions from here - everything has been collected
  ASSUME_YES=1
}

# Vault user name rules enforced by envmanager:
#   - at most 28 characters
#   - must not contain  \ / : * ? " < > | .
# The vendor derives the defaults from `hostname`; on a domain-joined machine that
# is the FQDN, which alone exceeds 28 characters. We pin short names explicitly.
_valid_vault_name() {
  local n="$1"
  if [[ -z "$n" ]]; then printf 'name is empty'; return 1; fi
  if [[ ${#n} -gt $VAULT_NAME_MAXLEN ]]; then
    printf 'length %s > %s' "${#n}" "$VAULT_NAME_MAXLEN"; return 1
  fi
  case "$n" in
    *[\\/:\*\?\"\<\>\|.]*) printf 'contains a forbidden character'; return 1 ;;
  esac
  return 0
}

_check_three_names() {
  local bad=0 why pair
  for pair in "App:${1}" "GW:${2}" "ADBridge:${3}"; do
    if ! why="$(_valid_vault_name "${pair#*:}")"; then
      inval "${pair%%:*} user [${pair#*:}] is invalid: ${why}"
      bad=1
    fi
  done
  return $bad
}

# Vault user names: show the vendor defaults and let the operator keep them,
# append a suffix, replace the base name, or type all three by hand.
ask_vault_user_names() {
  local full_host short_host base def_app def_gw def_adb choice sfx
  full_host="$(uname -n 2>/dev/null)"
  short_host="${full_host%%.*}"

  # names given on the command line win - validate them and do not ask
  if [[ -n "$OPT_APPUSER" || -n "$OPT_GWUSER" || -n "$OPT_ADBUSER" ]]; then
    [[ -z "$OPT_APPUSER" ]] && OPT_APPUSER="PSMPApp_${short_host}"
    [[ -z "$OPT_GWUSER"  ]] && OPT_GWUSER="PSMPGW_${short_host}"
    [[ -z "$OPT_ADBUSER" ]] && OPT_ADBUSER="PSMP_ADB_${short_host}"
    _check_three_names "$OPT_APPUSER" "$OPT_GWUSER" "$OPT_ADBUSER" \
      || die "Fix the names passed on the command line and run again."
    ok "Vault user names taken from the command line:"
    _show_three_names
    return 0
  fi

  base="$short_host"
  if [[ "$full_host" != "$short_host" ]]; then
    info ""
    warn "Machine name is an FQDN (${full_host}); only the short part is used as the base."
  fi

  while :; do
    def_app="PSMPApp_${base}"; def_gw="PSMPGW_${base}"; def_adb="PSMP_ADB_${base}"
    info ""
    info "Vault user names. Defaults for this machine:"
    info "    App user      : ${def_app}"
    info "    GW  user      : ${def_gw}"
    info "    ADBridge user : ${def_adb}"
    info "psmp_setup.sh validates all three even when ADBridge is disabled, and refuses"
    info "a name longer than ${VAULT_NAME_MAXLEN} characters or containing  \\ / : * ? \" < > | ."
    info "It also refuses a name that already exists in the Vault."
    info ""
    info "  1) Keep these names"
    info "  2) Add a suffix          -> ${def_app}<suffix>"
    info "  3) Replace the base name -> PSMPApp_<base>, PSMPGW_<base>, PSMP_ADB_<base>"
    info "  4) Type all three names manually"
    _ask choice "Choose" "1"

    case "$choice" in
      1)
        OPT_APPUSER="$def_app"; OPT_GWUSER="$def_gw"; OPT_ADBUSER="$def_adb"
        ;;
      2)
        _ask sfx "Suffix (for example 1, 3, 5)" ""
        sfx="$(printf '%s' "$sfx" | tr -d '[:space:]')"
        check_homoglyphs "$sfx" || continue
        [[ -n "$sfx" ]] || { inval "Suffix must not be empty."; continue; }
        OPT_APPUSER="${def_app}${sfx}"; OPT_GWUSER="${def_gw}${sfx}"; OPT_ADBUSER="${def_adb}${sfx}"
        ;;
      3)
        _ask base "Base name to use instead of the hostname" "$base"
        base="$(printf '%s' "$base" | tr -d '[:space:]')"
        check_homoglyphs "$base" || { base="$short_host"; continue; }
        [[ -n "$base" ]] || { inval "Base name must not be empty."; base="$short_host"; continue; }
        OPT_APPUSER="PSMPApp_${base}"; OPT_GWUSER="PSMPGW_${base}"; OPT_ADBUSER="PSMP_ADB_${base}"
        ;;
      4)
        _ask OPT_APPUSER "App user name (PSMPAppUser)"      "$def_app"
        _ask OPT_GWUSER  "GW user name (PSMPGWUser)"        "$def_gw"
        _ask OPT_ADBUSER "ADBridge user name (ADBridgeUser)" "$def_adb"
        check_homoglyphs "$OPT_APPUSER" "$OPT_GWUSER" "$OPT_ADBUSER" || continue
        ;;
      *)
        inval "Enter 1, 2, 3 or 4."
        continue
        ;;
    esac

    if ! _check_three_names "$OPT_APPUSER" "$OPT_GWUSER" "$OPT_ADBUSER"; then
      warn "These names would be rejected by psmp_setup.sh - pick again."
      OPT_APPUSER=""; OPT_GWUSER=""; OPT_ADBUSER=""
      continue
    fi

    info "The following Vault users will be used:"
    _show_three_names
    if confirm "Use these names?"; then
      ok "PSMPAppUser=${OPT_APPUSER}, PSMPGWUser=${OPT_GWUSER}, ADBridgeUser=${OPT_ADBUSER}"
      return 0
    fi
    OPT_APPUSER=""; OPT_GWUSER=""; OPT_ADBUSER=""
  done
}

_show_three_names() {
  info "    App user      : ${OPT_APPUSER}  (${#OPT_APPUSER} chars)"
  info "    GW  user      : ${OPT_GWUSER}  (${#OPT_GWUSER} chars)"
  info "    ADBridge user : ${OPT_ADBUSER}  (${#OPT_ADBUSER} chars)"
}


_yn() { case "${1,,}" in y|yes|true|1) echo "Yes" ;; *) echo "No" ;; esac; }


#===============================================================================
#  PRE-FLIGHT CHECKS
#===============================================================================

require_root() {
  [[ "$(id -u)" -eq 0 ]] || die "This script must be run as root."
}

detect_os() {
  OS_ID=""; OS_VER=""; OS_PRETTY=""
  [[ -r /etc/os-release ]] || die "/etc/os-release not found - cannot detect the OS."
  # shellcheck disable=SC1091
  . /etc/os-release
  OS_ID="${ID:-unknown}"
  OS_VER="${VERSION_ID:-0}"
  OS_PRETTY="${PRETTY_NAME:-$OS_ID $OS_VER}"
  OS_MAJOR="${OS_VER%%.*}"
  info "OS: ${OS_PRETTY}"
}

# PSMP support matrix (docs.cyberark.com, System Requirements - PSMP, 15.2):
#   RHEL 8.x, RHEL 9.x, Rocky Linux 8.x, SLES 15, Ubuntu 22.04/24.04
# NOTE: Rocky Linux 9 is NOT on the list.
check_os_supported_quiet() {
  local supported=1
  case "${OS_ID}" in
    rhel|redhat)  [[ "$OS_MAJOR" == "8" || "$OS_MAJOR" == "9" ]] || supported=0 ;;
    rocky)        [[ "$OS_MAJOR" == "8" ]] || supported=0 ;;
    almalinux|centos)
                  supported=0 ;;
    sles|sled)    [[ "$OS_MAJOR" == "15" ]] || supported=0 ;;
    ubuntu)       supported=0 ;;
    *)            supported=0 ;;
  esac
  [[ $supported -eq 1 ]]
}

check_os_supported() {
  step "Checking OS support"
  if check_os_supported_quiet; then
    ok "Supported OS: ${OS_PRETTY}"
    return 0
  fi

  [[ "$OS_ID" == "ubuntu" ]] && err "Ubuntu is installed with dpkg -i; this script handles RPM."
  err "OS is NOT on the PSMP supported list: ${OS_PRETTY}"
  if [[ "$OS_ID" == "rocky" && "$OS_MAJOR" == "9" ]]; then
    warn "Rocky Linux 9 is officially NOT supported by PSMP (only Rocky 8 is;"
    warn "RHEL 9 is supported). The vendor will refuse a case. For a lab use --force-os."
  fi
  [[ $FORCE_OS -eq 1 ]] && { warn "--force-os: continuing at your own risk."; return 0; }
  die "Aborted. Use RHEL 8/9 or Rocky 8, or pass --force-os."
}

check_resources() {
  step "Checking resources (minimum: 4 vCPU / 8 GB RAM / 10 GB on /opt + 40 GB workspace)"
  local cpu mem_kb mem_gb free_opt free_var
  cpu="$(nproc 2>/dev/null || echo 0)"
  mem_kb="$(awk '/MemTotal/{print $2}' /proc/meminfo 2>/dev/null || echo 0)"
  mem_gb=$(( mem_kb / 1024 / 1024 ))
  free_opt="$(df -BG --output=avail /opt 2>/dev/null | tail -1 | tr -dc '0-9')"
  free_var="$(df -BG --output=avail /var 2>/dev/null | tail -1 | tr -dc '0-9')"

  if [[ "$cpu" -ge 4 ]]; then ok "CPU: ${cpu}"; else warn "CPU: ${cpu} (4 recommended)"; fi
  if [[ "$mem_gb" -ge 8 ]]; then ok "RAM: ${mem_gb} GB"; else warn "RAM: ${mem_gb} GB (8 recommended)"; fi
  if [[ "${free_opt:-0}" -ge 10 ]]; then ok "/opt free: ${free_opt} GB"; else warn "/opt free: ${free_opt:-0} GB (10 required)"; fi
  if [[ "${free_var:-0}" -ge 10 ]]; then ok "/var free: ${free_var} GB"; else warn "/var free: ${free_var:-0} GB"; fi
}

check_hostname() {
  step "Checking hostname"
  local hn; hn="$(uname -n 2>/dev/null)"
  if [[ -z "$hn" || "${hn,,}" == *localhost* ]]; then
    warn "Hostname '${hn}' looks like a default. PSMP registers in the Vault by machine name -"
    warn "set a unique one: hostnamectl set-hostname psmp01.domain.local"
  else
    ok "Hostname: ${hn}"
  fi
  if ! getent hosts "$hn" >/dev/null 2>&1; then
    warn "Hostname '${hn}' does not resolve (absent from /etc/hosts and DNS)."
  fi
}

check_openssh() {
  step "Checking OpenSSH"
  local raw ver
  raw="$(ssh -V 2>&1)"
  ver="$(printf '%s' "$raw" | sed -nr 's/^OpenSSH_([0-9]+\.[0-9]+).*/\1/p')"
  if [[ -z "$ver" ]]; then
    warn "Could not determine the OpenSSH version: ${raw}"
    return 0
  fi
  info "OpenSSH: ${ver}  (${raw})"
  # PSMP runs in integrated mode with the native sshd; vendor requirement: 7.7+ (PAM-SH),
  # full feature set is tested in the 7.8 - 9.2 range (Privilege Cloud prerequisites).
  if awk -v v="$ver" 'BEGIN{exit !(v < 7.7)}'; then
    err "OpenSSH ${ver} < 7.7 - not supported by PSMP."
    return 1
  fi
  if awk -v v="$ver" 'BEGIN{exit !(v > 9.2)}'; then
    warn "OpenSSH ${ver} > 9.2 - outside the vendor-tested range (7.8-9.2)."
  else
    ok "OpenSSH version is acceptable."
  fi
  return 0
}

check_ports() {
  step "Checking local PSMP ports (${PSMP_PORTS[*]})"
  local p busy=0 who
  if ! command -v ss >/dev/null 2>&1 && ! command -v netstat >/dev/null 2>&1; then
    warn "Neither ss nor netstat present - cannot check ports ${PSMP_PORTS[*]}."
    return 0
  fi
  for p in "${PSMP_PORTS[@]}"; do
    if command -v ss >/dev/null 2>&1; then
      who="$(ss -lntp 2>/dev/null | awk -v pp=":${p}" '$4 ~ pp"$" {print $0}')"
    else
      who="$(netstat -lntp 2>/dev/null | awk -v pp=":${p}" '$4 ~ pp"$" {print $0}')"
    fi
    if [[ -n "$who" ]]; then
      if printf '%s' "$who" | grep -qi 'psmp'; then
        ok "Port ${p} is used by PSMP itself."
      else
        err "Port ${p} is taken by a foreign process:"
        info "    ${who}"
        busy=1
      fi
    else
      ok "Port ${p} is free."
    fi
  done
  return $busy
}

check_vault_conn() {
  local addr="$1" ip rc=0
  [[ -z "$addr" ]] && return 0
  step "Checking Vault connectivity (TCP ${VAULT_PORT})"
  local _ips; IFS="," read -r -a _ips <<< "$addr"
  for ip in "${_ips[@]}"; do
    ip="$(printf '%s' "$ip" | tr -d '[:space:]')"
    [[ -z "$ip" ]] && continue
    if command -v nc >/dev/null 2>&1; then
      if nc -z -w 5 "$ip" "$VAULT_PORT" >/dev/null 2>&1; then
        ok "${ip}:${VAULT_PORT} - reachable."
      else
        err "${ip}:${VAULT_PORT} - NOT reachable."; rc=1
      fi
    else
      if timeout 5 bash -c ">/dev/tcp/${ip}/${VAULT_PORT}" 2>/dev/null; then
        ok "${ip}:${VAULT_PORT} - reachable (bash /dev/tcp)."
      else
        err "${ip}:${VAULT_PORT} - NOT reachable."; rc=1
      fi
    fi
  done
  return $rc
}

# NSCD must be stopped and disabled - docs: "Disable NSCD"
handle_nscd() {
  step "Checking NSCD"
  if ! systemctl list-unit-files 2>/dev/null | grep -q '^nscd\.'; then
    ok "NSCD is not installed."
    return 0
  fi
  if systemctl is-active --quiet nscd 2>/dev/null || systemctl is-active --quiet nscd.socket 2>/dev/null; then
    warn "NSCD is active - the vendor requires it disabled (name service cache breaks PSMP NSS)."
    if confirm "Stop and disable nscd.service and nscd.socket?"; then
      run systemctl stop nscd.service nscd.socket
      run systemctl disable nscd.service nscd.socket
      ok "NSCD stopped and disabled."
    else
      warn "NSCD left enabled - behaviour may be unpredictable."
    fi
  else
    ok "NSCD is not running."
  fi
}

# policycoreutils-python-utils is required so the PSMP SELinux policy applies correctly
# (docs: "Enable SELinux on the PSM for SSH server").
handle_selinux() {
  step "Checking SELinux"
  if ! command -v getenforce >/dev/null 2>&1; then
    warn "SELinux utilities are not installed. The vendor recommends SELinux enabled BEFORE installation."
    return 0
  fi
  local mode; mode="$(getenforce 2>/dev/null)"
  info "SELinux: ${mode}"
  case "${mode,,}" in
    enforcing)  ok "SELinux is enforcing - the PSMP policy will be applied during installation." ;;
    permissive) warn "SELinux is permissive. Enforcing is recommended BEFORE installing PSMP." ;;
    disabled)   warn "SELinux is disabled. Enabling it AFTER installation requires manual post-install tasks." ;;
  esac

  if [[ "${mode,,}" != "disabled" ]]; then
    if rpm -q policycoreutils-python-utils >/dev/null 2>&1; then
      ok "policycoreutils-python-utils is installed."
    else
      warn "policycoreutils-python-utils is NOT installed - mandatory on RHEL/Rocky 8+."
      install_prereq_rpm "policycoreutils-python-utils"
    fi
  fi
}

# Air-gap friendly dependency installation:
#   1) local RPMs in <pkg-dir>/prereq
#   2) dnf/yum from already configured repositories (if any)
install_prereq_rpm() {
  local pkg="$1" local_rpm=""
  if [[ -n "$PKG_DIR" && -d "${PKG_DIR}/prereq" ]]; then
    local_rpm="$(find "${PKG_DIR}/prereq" -maxdepth 1 -name "${pkg}*.rpm" 2>/dev/null | head -1)"
  fi
  if [[ -n "$local_rpm" ]]; then
    info "Local package found: ${local_rpm}"
    if confirm "Install ${pkg} from the local RPM (no network)?"; then
      run rpm -Uvh "${PKG_DIR}/prereq/"*.rpm && { ok "${pkg} installed."; return 0; }
    fi
  fi
  if [[ $OFFLINE -eq 1 ]]; then
    warn "--offline mode: no network access, yum/dnf will not be called."
  elif command -v dnf >/dev/null 2>&1 || command -v yum >/dev/null 2>&1; then
    warn "No local RPM. A configured repository could be tried (this is the only place"
    warn "in the whole script where network access is possible)."
    if confirm "Run: yum install -y ${pkg} ?"; then
      info "Limiting it to 240 seconds so we do not hang on an unreachable repo."
      if run timeout 240 yum install -y "$pkg"; then
        ok "${pkg} installed."; return 0
      fi
      err "Failed to install ${pkg} (no repositories / no network / timeout)."
    fi
  fi
  err "Continuing without ${pkg} - the PSMP SELinux policy may not be applied."
  warn "Put the RPM into ${PKG_DIR:-<pkg-dir>}/prereq/ and re-run the prereq mode."
  return 1
}

check_existing_install() {
  PSMP_INSTALLED_PKG="$(rpm -qa 2>/dev/null | grep -i '^CARKpsmp' | grep -vi infra | head -1)"
  PSMP_INSTALLED_VER=""
  if [[ -n "$PSMP_INSTALLED_PKG" ]]; then
    PSMP_INSTALLED_VER="$(printf '%s' "$PSMP_INSTALLED_PKG" | sed -nr 's/^CARKpsmp-([0-9]+\.[0-9]+\.[0-9]+).*/\1/p')"
    info "Installed package: ${PSMP_INSTALLED_PKG} (version ${PSMP_INSTALLED_VER:-?})"
  else
    info "PSMP is not present on this machine."
  fi
}

# Validate the three Vault user names early, before rpm and before the password
# prompt, so a bad name fails in seconds instead of at the very last step.
check_vault_names() {
  step "Checking Vault user names"
  local sh; sh="$(uname -n 2>/dev/null | cut -d. -f1)"
  [[ -z "$OPT_APPUSER" ]] && OPT_APPUSER="PSMPApp_${sh}"
  [[ -z "$OPT_GWUSER"  ]] && OPT_GWUSER="PSMPGW_${sh}"
  [[ -z "$OPT_ADBUSER" ]] && OPT_ADBUSER="PSMP_ADB_${sh}"
  if _check_three_names "$OPT_APPUSER" "$OPT_GWUSER" "$OPT_ADBUSER"; then
    ok "Vault user names are valid:"
    _show_three_names
    return 0
  fi
  err "psmp_setup.sh would reject these names."
  info "Pass your own with --app-user / --gw-user / --adb-user, or --suffix N,"
  info "or run the wizard (no arguments) and choose option 3 to replace the base name."
  return 1
}

run_preflight() {
  local rc=0
  check_tooling || rc=1
  check_vault_names || rc=1
  check_os_supported
  check_resources
  check_hostname
  check_openssh || rc=1
  check_ports   || rc=1
  handle_nscd
  handle_selinux
  check_existing_install
  if [[ $rc -ne 0 ]]; then
    if [[ $SKIP_PREREQ -eq 1 ]]; then
      warn "Blocking issues found, but --skip-prereq was given."
    else
      die "Pre-flight checks failed. Fix the issues or run with --skip-prereq."
    fi
  fi
  return 0
}

#===============================================================================
#  PACKAGE HANDLING
#===============================================================================

discover_package() {
  step "Locating installation files"
  [[ -n "$PKG_DIR" ]] || die "--pkg-dir with the extracted PSMP package was not provided."
  [[ -d "$PKG_DIR" ]] || die "Directory not found: ${PKG_DIR}"
  PKG_DIR="$(cd "$PKG_DIR" && pwd)"

  mapfile -t _rpms < <(find "$PKG_DIR" -maxdepth 4 -type f -name 'CARKpsmp-*.rpm' ! -iname '*infra*' 2>/dev/null | sort)
  [[ ${#_rpms[@]} -gt 0 ]] || die "No CARKpsmp-*.rpm found in ${PKG_DIR}"

  if [[ ${#_rpms[@]} -gt 1 ]]; then
    warn "Several RPMs found:"
    local i=1; for r in "${_rpms[@]}"; do printf '    %d) %s\n' "$i" "$r"; i=$((i+1)); done
    if [[ $ASSUME_YES -eq 1 ]]; then
      RPM_FILE="${_rpms[-1]}"
      warn "--yes: taking the last one by sort order: ${RPM_FILE}"
    else
      printf 'Number of the RPM to use [1-%s]: ' "${#_rpms[@]}"
      IFS= read -r _n <&"$INPUT_FD"
      [[ "$_n" =~ ^[0-9]+$ ]] && [[ "$_n" -ge 1 && "$_n" -le ${#_rpms[@]} ]] || die "Invalid choice."
      RPM_FILE="${_rpms[$((_n-1))]}"
    fi
  else
    RPM_FILE="${_rpms[0]}"
  fi

  RPM_BASE="$(basename "$RPM_FILE")"
  RPM_VER="$(printf '%s' "$RPM_BASE" | sed -nr 's/^CARKpsmp-([0-9]+\.[0-9]+\.[0-9]+).*/\1/p')"
  # CyberArk zero-pads the minor: 11.04.1 = 11.4.1, 14.06.0000 = 14.6.
  # So we do not compare as a float (14.06 < 14.6 would be a false match)
  # but as an integer major*1000+minor.
  local _maj _min
  _maj="$(printf '%s' "$RPM_VER" | cut -d. -f1)"
  _min="$(printf '%s' "$RPM_VER" | cut -d. -f2)"
  [[ "$_maj" =~ ^[0-9]+$ ]] || _maj=0
  [[ "$_min" =~ ^[0-9]+$ ]] || _min=0
  RPM_VER_NUM=$(( 10#$_maj * 1000 + 10#$_min ))
  RPM_SHORT="$(( 10#$_maj )).$(( 10#$_min ))"
  ok "Package: ${RPM_BASE} (version ${RPM_VER:-?}, branch ${RPM_SHORT:-?})"

  GPG_KEY="$(find "$PKG_DIR" -maxdepth 4 -type f -name 'RPM-GPG-KEY-CyberArk' 2>/dev/null | head -1)"
  PARMS_SAMPLE="$(find "$PKG_DIR" -maxdepth 4 -type f -name 'psmpparms.sample' 2>/dev/null | head -1)"
  if [[ -n "$GPG_KEY" ]]; then ok "GPG key: ${GPG_KEY}"; else warn "RPM-GPG-KEY-CyberArk not found - signature cannot be verified."; fi
  if [[ -n "$PARMS_SAMPLE" ]]; then ok "psmpparms.sample: ${PARMS_SAMPLE}"
  else die "psmpparms.sample not found - installation cannot proceed without it."; fi
}

verify_signature() {
  step "Verifying the RPM signature"
  if [[ -z "$GPG_KEY" ]]; then
    warn "Skipped: no RPM-GPG-KEY-CyberArk."
    return 0
  fi
  run rpm --import "$GPG_KEY" || warn "rpm --import returned an error (the key may already be imported)."
  local out
  out="$(rpm -K -v "$RPM_FILE" 2>&1)"
  _raw "$out"
  printf '%s\n' "$out" | sed 's/^/    /'
  if printf '%s' "$out" | grep -qiE 'signature.*OK|signatures OK'; then
    ok "Signature is valid."
    return 0
  fi
  err "Signature NOT verified - the package may be corrupted or tampered with."
  [[ $ASSUME_YES -eq 1 ]] && die "Aborted at signature verification (fatal in -y mode)."
  confirm "Continue anyway?" || die "Aborted at signature verification."
}

# psmpparms is mandatory and must live exactly at /var/tmp/psmpparms
build_psmpparms() {
  step "Building ${PSMPPARMS_LIVE}"
  local tmp; tmp="$(mktemp)"
  cp -f "$PARMS_SAMPLE" "$tmp"

  # AcceptCyberArkEULA is mandatory
  if [[ $ASSUME_YES -ne 1 && $WIZARD -ne 1 ]]; then
    info "The EULA ships with the installation package. Installation will not proceed without it."
    confirm "Accept the CyberArk EULA (AcceptCyberArkEULA=Yes)?" || die "EULA not accepted."
  fi
  _set_parm "$tmp" "AcceptCyberArkEULA" "Yes"

  [[ -n "$OPT_HARDENING"   ]] && _set_parm "$tmp" "Hardening"                 "$OPT_HARDENING"
  [[ -n "$OPT_ADBRIDGE"    ]] && _set_parm "$tmp" "EnableADBridge"            "$OPT_ADBRIDGE"
  [[ -n "$OPT_REST"        ]] && _set_parm "$tmp" "EnablePSMPRestService"     "$OPT_REST"
  [[ -n "$OPT_ENVRETRY"    ]] && _set_parm "$tmp" "PSMPCreateEnvRetryTimeout" "$OPT_ENVRETRY"
  [[ -n "$OPT_ENVCLIENTS"  ]] && _set_parm "$tmp" "PSMPCreateEnvClientsCount" "$OPT_ENVCLIENTS"
  # Pin all three Vault user names explicitly. Left empty, envmanager derives them
  # from `hostname`; on a domain-joined machine that is the FQDN, which breaks the
  # 28-character limit and aborts psmp_setup.sh before it ever reaches the Vault.
  # ADBridgeUser is validated even when EnableADBridge=No - no user is created,
  # but an invalid value still stops the run.
  local _sh2; _sh2="$(uname -n 2>/dev/null | cut -d. -f1)"
  [[ -z "$OPT_APPUSER" ]] && OPT_APPUSER="PSMPApp_${_sh2}"
  [[ -z "$OPT_GWUSER"  ]] && OPT_GWUSER="PSMPGW_${_sh2}"
  [[ -z "$OPT_ADBUSER" ]] && OPT_ADBUSER="PSMP_ADB_${_sh2}"
  if ! _check_three_names "$OPT_APPUSER" "$OPT_GWUSER" "$OPT_ADBUSER"; then
    die "Vault user names are invalid. Use --app-user/--gw-user/--adb-user or --suffix."
  fi
  _set_parm "$tmp" "PSMPAppUser"  "$OPT_APPUSER"
  _set_parm "$tmp" "PSMPGWUser"   "$OPT_GWUSER"
  _set_parm "$tmp" "ADBridgeUser" "$OPT_ADBUSER"
  [[ -n "$OPT_MACHDOMAIN"  ]] && _set_parm "$tmp" "PSMPMachineDomainName"     "$OPT_MACHDOMAIN"
  if [[ -n "$OPT_UPDCRED" ]]; then
    local _u="${OPT_UPDCRED^}"
    _set_parm "$tmp" "UpdateCredFile" "$_u"
    [[ "$OPT_UPDCRED" == "yes" ]] && warn "UpdateCredFile=Yes - credentials of the existing Vault user will be re-issued."
  fi

  # Legacy parameters for versions < 14.6 (old flow with CreateCredFile before rpm)
  if [[ -n "${RPM_VER_NUM:-}" ]] && (( RPM_VER_NUM > 0 && RPM_VER_NUM < 14006 )); then
    warn "Version ${RPM_SHORT} < 14.6 - legacy installation flow (CreateCredFile BEFORE rpm)."
    _set_parm "$tmp" "InstallationFolder"     "${PKG_DIR}"
    _set_parm "$tmp" "CreateVaultEnvironment" "Yes"
  fi

  info "Effective parameters:"
  grep -vE '^\s*(#|$)' "$tmp" | sed 's/^/    /' | tee -a "$LOGFILE"

  if [[ $DRY_RUN -eq 1 ]]; then
    printf '%s[dry-run]%s psmpparms not written\n' "$C_YEL" "$C_RST"
    rm -f "$tmp"; return 0
  fi
  [[ -f "$PSMPPARMS_LIVE" ]] && cp -f "$PSMPPARMS_LIVE" "${PSMPPARMS_LIVE}.bak-${STAMP}"
  install -m 0600 "$tmp" "$PSMPPARMS_LIVE"
  rm -f "$tmp"
  ok "Written ${PSMPPARMS_LIVE}"
}

# Sets a parameter whether or not it is commented out in the sample
_set_parm() {
  local file="$1" key="$2" val="$3"
  if grep -qE "^\s*#?\s*${key}=" "$file"; then
    sed -i -r "s|^\s*#?\s*${key}=.*|${key}=${val}|" "$file"
  else
    printf '%s=%s\n' "$key" "$val" >> "$file"
  fi
}

backup_configs() {
  step "Backing up configuration files"
  local dst="${BACKUP_ROOT}/${STAMP}"
  if [[ $DRY_RUN -eq 1 ]]; then
    printf '%s[dry-run]%s backup -> %s\n' "$C_YEL" "$C_RST" "$dst"; return 0
  fi
  mkdir -p "$dst"
  local f
  for f in /etc/ssh/sshd_config /etc/nsswitch.conf /etc/pam.d/sshd "$VAULT_INI_LIVE"; do
    [[ -e "$f" ]] && cp -a "$f" "${dst}/$(printf '%s' "$f" | tr '/' '_')" 2>/dev/null
  done
  [[ -d /etc/ssh/sshd_config.d ]] && cp -a /etc/ssh/sshd_config.d "${dst}/sshd_config.d" 2>/dev/null
  [[ -d "${PSMP_ETC}" ]] && tar czf "${dst}/CARKpsmp-etc.tgz" -C /etc/opt CARKpsmp 2>/dev/null
  ok "Backup: ${dst}"
}

prepare_vault_ini() {
  step "Preparing vault.ini"
  VAULT_INI_WORK="${PKG_DIR:-/var/tmp}/vault.ini"

  if [[ -n "$VAULT_INI_SRC" ]]; then
    [[ -f "$VAULT_INI_SRC" ]] || die "File not found: ${VAULT_INI_SRC}"
    cp -f "$VAULT_INI_SRC" "$VAULT_INI_WORK"
    ok "Using the supplied vault.ini: ${VAULT_INI_SRC}"
  elif [[ -f "$VAULT_INI_LIVE" ]]; then
    cp -f "$VAULT_INI_LIVE" "$VAULT_INI_WORK"
    ok "Using the live ${VAULT_INI_LIVE}"
  elif [[ -f "$VAULT_INI_SAMPLE" ]]; then
    cp -f "$VAULT_INI_SAMPLE" "$VAULT_INI_WORK"
    ok "Using the sample ${VAULT_INI_SAMPLE}"
  else
    die "vault.ini not found. Pass --vault-ini or install the package first."
  fi

  if [[ -n "$VAULT_IP" ]]; then
    # the key is spelled ADDRESS= in vault.ini - keep the original spelling and
    # replace the value only; if the key is missing entirely, append it.
    if grep -qiE '^\s*#?\s*Address\s*=' "$VAULT_INI_WORK"; then
      sed -i -r "s|^(\s*)#?\s*([Aa][Dd][Dd][Rr][Ee][Ss][Ss])\s*=.*|\1\2=${VAULT_IP}|" "$VAULT_INI_WORK"
    else
      printf 'ADDRESS=%s\n' "$VAULT_IP" >> "$VAULT_INI_WORK"
    fi
    ok "ADDRESS=${VAULT_IP}"
  fi

  local addr; addr="$(grep -iE '^\s*Address=' "$VAULT_INI_WORK" | head -1 | cut -d= -f2- | tr -d '[:space:]')"
  [[ -n "$addr" ]] || die "No Address is set in vault.ini."
  info "Vault Address: ${addr}"
  check_vault_conn "$addr" || warn "No TCP connectivity to the Vault - registration will fail."
  if [[ $ASSUME_YES -ne 1 ]]; then
    confirm "Is the Vault address '${addr}' correct?" || die "Fix --vault-ip or ${VAULT_INI_WORK}."
  fi
}

do_rpm_install() {
  local rpm_opts=("$@")
  step "Installing the package: rpm ${rpm_opts[*]} ${RPM_BASE}"
  [[ -f "$INSTALL_LOG" ]] && mv -f "$INSTALL_LOG" "${INSTALL_LOG}.${STAMP}" 2>/dev/null
  if ! run rpm "${rpm_opts[@]}" "$RPM_FILE"; then
    err "rpm exited with an error."
    [[ -f "$INSTALL_LOG" ]] && { info "Last lines of ${INSTALL_LOG}:"; tail -30 "$INSTALL_LOG" | sed 's/^/    /'; }
    die "Package installation failed."
  fi
  if [[ -f "$INSTALL_LOG" ]] && grep -qiE '\[ERROR\]|failed|completed with errors' "$INSTALL_LOG"; then
    warn "Errors present in ${INSTALL_LOG}:"
    grep -iE '\[ERROR\]|failed|completed with errors' "$INSTALL_LOG" | tail -20 | sed 's/^/    /'
  fi
  ok "Package installed."
}

#===============================================================================
#  MASKED PASSWORD INPUT + NON-INTERACTIVE createcredfile
#===============================================================================

# Collect user/password ONCE at the very beginning, before the long operations,
# so the rest of the installation runs without stopping.
prompt_credentials() {
  [[ -n "$CRED_FILE" ]] && return 0
  [[ "$CRED_MODE" == "interactive" ]] && return 0
  [[ -n "$VAULT_PASS" ]] && return 0

  step "Vault user credentials (for instance registration)"
  info "Required rights: Add Safes, Audit Users, Add/Update Users, Manage Server File Categories,"
  info "owner of PVWAConfig (List/Retrieve accounts, View Owners, Manage Safe Owners)."

  if [[ -z "$VAULT_USER" ]]; then
    _ask VAULT_USER "Vault user" ""
  else
    info "Vault user: ${VAULT_USER}"
  fi
  [[ -n "$VAULT_USER" ]] || die "User name was not provided."

  local p1 p2
  p1="$(read_masked "Password: ")"
  p2="$(read_masked "Repeat password: ")"
  [[ "$p1" == "$p2" ]] || die "Passwords do not match."
  [[ -n "$p1" ]] || die "Empty password."
  VAULT_PASS="$p1"
  ok "Credentials accepted (they never reach the log or ps)."
}

# Pseudo-terminal driver: answers the createcredfile prompts.
# The password is passed through the child process environment, NOT through argv,
# so it is invisible in `ps -ef` and in the execve audit log.
_write_pty_driver() {
  PTY_DRIVER="$(mktemp /var/tmp/.psmpcred-XXXXXX.py)"
  chmod 600 "$PTY_DRIVER"
  cat > "$PTY_DRIVER" <<'PYDRIVER'
import os, sys, select, re, time

exe, target, workdir = sys.argv[1], sys.argv[2], sys.argv[3]
user    = os.environ.pop("CA_CRED_USER", "")
pw      = os.environ.pop("CA_CRED_PASS", "")
entropy = os.environ.pop("CA_CRED_ENTROPY", "yes")

# The real createcredfile asks ~17 questions, each ending with "==>".
# We answer the three that matter and send an empty line (= default) to the rest.
PROMPT_END = re.compile(r"(==>|=>|:|\?)\s*$")
RE_USER    = re.compile(r"(user\s*name|username|login)[^\n]*(==>|=>|:)\s*$")
RE_PASS    = re.compile(r"pass\s*word[^\n]*(==>|=>|:)\s*$")
RE_ENTROPY = re.compile(r"entropy[^\n]*(==>|=>|:)\s*$")

pid, fd = os.forkpty()
if pid == 0:
    try:
        os.chdir(workdir)
        os.execv(exe, [exe, target])
    except Exception as e:
        sys.stderr.write("exec failed: %s\n" % e)
    os._exit(127)

buf, transcript = "", []
sent = set()
generic = 0
GENERIC_MAX = 40
deadline  = time.time() + 180
last_data = time.time()
alive = True

def send(text, tag):
    global buf
    os.write(fd, (text + "\n").encode())
    if tag:
        sent.add(tag)
    buf = ""

while time.time() < deadline:
    try:
        r, _, _ = select.select([fd], [], [], 0.5)
    except (OSError, ValueError):
        break
    if r:
        try:
            data = os.read(fd, 4096)
        except OSError:
            alive = False
            break
        if not data:
            alive = False
            break
        chunk = data.decode("utf-8", "ignore")
        transcript.append(chunk)
        buf += chunk
        last_data = time.time()

    tail = buf[-500:].lower()
    if tail.strip() and PROMPT_END.search(tail):
        if RE_USER.search(tail) and "user" not in sent:
            send(user, "user")
        elif RE_PASS.search(tail) and "pass" not in sent:
            send(pw, "pass")
        elif RE_ENTROPY.search(tail) and "entropy" not in sent:
            send(entropy, "entropy")
        elif "user" in sent and "pass" in sent and generic < GENERIC_MAX:
            # any other question - accept the default value
            generic += 1
            send("", None)

    idle = time.time() - last_data
    if len(sent) >= 3 and idle > 20:
        break
    if idle > 45:
        break

try:
    _, status = os.waitpid(pid, 0 if not alive else os.WNOHANG)
    rc = os.WEXITSTATUS(status) if (not alive and os.WIFEXITED(status)) else 0
except OSError:
    rc = 1

out = "".join(transcript)
if pw:
    out = out.replace(pw, "********")
if "user" not in sent or "pass" not in sent:
    out += "\n[driver] could not recognise the createcredfile prompts - " \
           "use --cred-mode interactive\n"
    rc = rc or 1
elif "entropy" not in sent:
    out += "\n[driver] the Entropy File question never appeared - check whether .entropy was created\n"
sys.stderr.write(out)
sys.exit(rc)
PYDRIVER
}

_find_python() {
  local c
  for c in python3 /usr/libexec/platform-python /usr/bin/python3; do
    command -v "$c" >/dev/null 2>&1 && { printf '%s' "$c"; return 0; }
    [[ -x "$c" ]] && { printf '%s' "$c"; return 0; }
  done
  return 1
}

#===============================================================================
#  VAULT REGISTRATION
#===============================================================================

make_cred_file() {
  step "Creating user.cred"
  local workdir="${PKG_DIR:-/var/tmp}"
  CRED_WORK="${workdir}/user.cred"

  if [[ -n "$CRED_FILE" ]]; then
    [[ -f "$CRED_FILE" ]] || die "File not found: ${CRED_FILE}"
    cp -f "$CRED_FILE" "$CRED_WORK"
    [[ -f "${CRED_FILE}.entropy" ]] && cp -f "${CRED_FILE}.entropy" "${CRED_WORK}.entropy"
    chmod 600 "$CRED_WORK" 2>/dev/null
    ok "Using the supplied ${CRED_FILE}"
    return 0
  fi

  [[ -x "$CREATECRED" ]] || die "${CREATECRED} not found. The rpm step must run first."

  if [[ $DRY_RUN -eq 1 ]]; then
    printf '%s[dry-run]%s %s user.cred (mode %s)\n' "$C_YEL" "$C_RST" "$CREATECRED" "$CRED_MODE"
    return 0
  fi

  rm -f "$CRED_WORK" "${CRED_WORK}.entropy" 2>/dev/null

  case "$CRED_MODE" in
    interactive) _cred_interactive ;;
    args)        _cred_args ;;
    pty)         _cred_pty || { warn "pty mode did not work, falling back to the native dialog."; _cred_interactive ; } ;;
  esac

  [[ -f "$CRED_WORK" ]] || die "user.cred was not created."
  chmod 600 "$CRED_WORK" 2>/dev/null
  [[ -f "${CRED_WORK}.entropy" ]] && chmod 600 "${CRED_WORK}.entropy"
  ok "Created ${CRED_WORK}"
  if [[ -f "${CRED_WORK}.entropy" ]]; then ok "Created ${CRED_WORK}.entropy"
  else warn "Entropy file was not created - check the answer to the Restrict to Entropy File question."; fi
}

# 1) The native createcredfile dialog (as documented)
_cred_interactive() {
  info "Starting the native createcredfile dialog."
  printf '%s[!] Answer yes to the "Restrict to Entropy File" question%s\n' "$C_YEL" "$C_RST"
  _raw "[EXEC ] ${CREATECRED} user.cred (interactive)"
  ( cd "${PKG_DIR:-/var/tmp}" && "$CREATECRED" user.cred )
}

# 2) Masked password -> feed createcredfile through a pseudo-terminal.
#    The password never appears in argv or in `ps -ef`.
_cred_pty() {
  local py; py="$(_find_python)" || { warn "python3 not found - pty mode is unavailable."; return 1; }
  _write_pty_driver
  _raw "[EXEC ] ${CREATECRED} user.cred (pty driver, user=${VAULT_USER})"
  info "Creating the credential file for '${VAULT_USER}' (password is not shown and not logged)."

  local out rc
  out="$(CA_CRED_USER="$VAULT_USER" CA_CRED_PASS="$VAULT_PASS" CA_CRED_ENTROPY="yes" \
        "$py" "$PTY_DRIVER" "$CREATECRED" "user.cred" "${PKG_DIR:-/var/tmp}" 2>&1 >/dev/null)"
  rc=$?
  rm -f "$PTY_DRIVER"

  printf '%s\n' "$out" | sed 's/^/    /'
  _raw "$out"
  [[ $rc -eq 0 ]] || { err "createcredfile returned code ${rc}."; return 1; }
  [[ -f "$CRED_WORK" ]] || return 1
  return 0
}

# 3) Parameterised call. Documented syntax, BUT the password goes into argv:
#    visible in `ps -ef` and in the execve audit log. Only with an explicit --cred-mode args.
_cred_args() {
  warn "args mode: the password will be visible in 'ps -ef' while the command runs."
  confirm "Are you sure you want to continue in this mode?" || die "Cancelled. Use --cred-mode pty."
  _raw "[EXEC ] ${CREATECRED} user.cred Password -Username ${VAULT_USER} -Password *** -EntropyFile"
  ( cd "${PKG_DIR:-/var/tmp}" && "$CREATECRED" user.cred Password \
      -Username "$VAULT_USER" -Password "$VAULT_PASS" -EntropyFile ) >/dev/null 2>&1
  local rc=$?
  [[ $rc -eq 0 ]] || err "createcredfile returned code ${rc}."
  return $rc
}

run_finalize() {
  step "Registering the instance in the Vault (psmp_setup.sh --finalize)"
  [[ -x "$PSMP_SETUP" ]] || die "${PSMP_SETUP} not found - the package is not installed."

  local args=(--finalize --credfile "$CRED_WORK")
  # On upgrade vault.ini may be omitted: /etc/opt/CARKpsmp/vault/vault.ini is used
  if [[ -n "${VAULT_INI_WORK:-}" && -f "${VAULT_INI_WORK:-}" ]]; then
    args=(--finalize --vault-ini "$VAULT_INI_WORK" --credfile "$CRED_WORK")
  fi

  [[ -f "$SETUP_LOG" ]] && mv -f "$SETUP_LOG" "${SETUP_LOG}.${STAMP}" 2>/dev/null
  chmod 0755 "$PSMP_SETUP" 2>/dev/null

  local out rc
  if [[ $DRY_RUN -eq 1 ]]; then
    printf '%s[dry-run]%s %s %s\n' "$C_YEL" "$C_RST" "$PSMP_SETUP" "${args[*]}"; return 0
  fi
  out="$("$PSMP_SETUP" "${args[@]}" 2>&1)"; rc=$?
  printf '%s\n' "$out" | sed 's/^/    /'
  _raw "$out"

  if printf '%s' "$out" | grep -qi 'All configuration tasks were completed successfully'; then
    ok "Instance registered in the Vault."
  elif [[ $rc -ne 0 ]] || printf '%s' "$out" | grep -qiE '\[ERROR\]|completed with errors'; then
    err "Registration finished with errors (code ${rc})."
    if printf '%s' "$out" | grep -q 'Invalid value .* for parameter'; then
      local _badparm
      _badparm="$(printf '%s' "$out" | sed -nr 's/.*for parameter \[([^]]+)\].*/\1/p' | sort -u | tr '\n' ' ')"
      warn "psmp_setup.sh rejected parameter value(s): ${_badparm}"
      info "It validates every name in the effective parmfile - including ADBridgeUser -"
      info "even when EnableADBridge=No. No AD Bridge user is created in that case; the"
      info "value just has to be legal (<= ${VAULT_NAME_MAXLEN} chars, no  \\ / : * ? \" < > | . )."
      info "Fix it in ${PSMP_ETC}/conf/psmpparms.setup and re-run:"
      info "     ${SCRIPT_NAME} finalize -d ${PKG_DIR:-<pkg-dir>} --vault-user <user>"
    fi
    if printf '%s' "$out" | grep -qiE 'license|licence'; then
      warn "The output mentions licensing. PSMP consumes a PSMPServer licence per instance;"
      warn "if every seat is taken, registration fails until one is freed in the Vault."
    fi
    if printf '%s' "$out" | grep -q 'already exists in the Vault'; then
      local _busy
      _busy="$(printf '%s' "$out" | sed -nr 's/.*User \[([^]]+)\] already exists in the Vault.*/\1/p' | sort -u | tr '\n' ' ')"
      warn "These Vault users are already taken: ${_busy}"
      info "Reason: default names are built as PSMPApp_<hostname>/PSMPGW_<hostname>,"
      info "and those users already exist (another PSMP or a previous attempt)."
      info "Options:"
      info "  1) Set your own names and re-run the registration:"
      info "     sed -i 's|^#\\?PSMPAppUser=.*|PSMPAppUser=PSMPApp_psmp3|' ${PSMP_ETC}/conf/psmpparms.setup"
      info "     sed -i 's|^#\\?PSMPGWUser=.*|PSMPGWUser=PSMPGW_psmp3|'  ${PSMP_ETC}/conf/psmpparms.setup"
      info "     ${SCRIPT_NAME} finalize -d ${PKG_DIR:-<pkg-dir>} --vault-user <user>"
      info "  2) Reinstall from scratch with --instance psmp3 (or --app-user/--gw-user)."
      warn "  3) UpdateCredFile=Yes takes over the EXISTING user and re-issues its credentials."
      warn "     If that user belongs to a production PSMP, production will break. Do this only"
      warn "     when you are certain you are migrating that very same instance."
    fi
    [[ -f "$SETUP_LOG" ]] && { info "Details - ${SETUP_LOG}:"; tail -40 "$SETUP_LOG" | sed 's/^/    /'; }
    [[ -f "$ENVMGR_LOG" ]] && { info "EnvManager.log:"; tail -20 "$ENVMGR_LOG" | sed 's/^/    /'; }
    return 1
  else
    warn "The expected success message was not found - check ${SETUP_LOG}."
  fi
  return 0
}

cleanup_cred() {
  [[ $DRY_RUN -eq 1 ]] && return 0
  [[ $KEEP_CRED -eq 1 ]] && { warn "user.cred kept because of --keep-cred: ${CRED_WORK}"; return 0; }
  if [[ -f "${CRED_WORK:-}" ]]; then
    if confirm "Delete ${CRED_WORK} (vendor recommendation)?"; then
      shred -u "$CRED_WORK" 2>/dev/null || rm -f "$CRED_WORK"
      rm -f "${CRED_WORK}.entropy"
      ok "Credential file deleted."
    else
      warn "user.cred kept - store it in a directory readable only by the administrator."
    fi
  fi
}

#===============================================================================
#  POST-INSTALL VERIFICATION
#===============================================================================

verify_services() {
  step "Services"
  local s st
  for s in psmpsrv sshd; do
    st="$(systemctl is-active "$s" 2>/dev/null)"
    if [[ "$st" == "active" ]]; then ok "${s}: active"; else err "${s}: ${st:-unknown}"; fi
  done
}

verify_vault_link() {
  step "PSMP <-> Vault link (PSMPConsole.log)"
  if [[ ! -f "$CONSOLE_LOG" ]]; then
    warn "${CONSOLE_LOG} is missing."
    return 1
  fi
  local tailtxt; tailtxt="$(tail -200 "$CONSOLE_LOG")"
  if printf '%s' "$tailtxt" | grep -q 'is up and working with Vault' \
     && ! printf '%s' "$tailtxt" | grep -q 'Sockets server is down' \
     && ! printf '%s' "$tailtxt" | grep -q 'PSM SSH Proxy has been terminated'; then
    ok "PSMP is up and working with the Vault."
    return 0
  fi
  err "No confirmation of Vault operation in the log. Last errors:"
  printf '%s' "$tailtxt" | grep -iE 'PSMPS|PSMPD|error|failed' | tail -10 | sed 's/^/    /'
  return 1
}

verify_nsswitch() {
  step "/etc/nsswitch.conf"
  local bad=0 line
  for key in passwd group; do
    line="$(grep -E "^\s*${key}\s*:" /etc/nsswitch.conf 2>/dev/null | head -1)"
    if [[ -z "$line" ]]; then
      warn "Line '${key}:' not found."
    elif printf '%s' "$line" | grep -qw psmp; then
      ok "${line}"
    else
      err "${key}: no 'psmp' module -> ${line}"
      bad=1
    fi
  done
  [[ $bad -eq 1 ]] && warn "Without psmp in nsswitch the integrated mode will not work - run repair."
  return $bad
}

verify_sshd() {
  step "/etc/ssh/sshd_config"
  local files=(/etc/ssh/sshd_config)
  mapfile -t _inc < <(grep -E '^\s*Include\s+' /etc/ssh/sshd_config 2>/dev/null | awk '{print $2}')
  for g in "${_inc[@]}"; do for f in $g; do [[ -f "$f" ]] && files+=("$f"); done; done

  if grep -qs 'PSMP Authentication Configuration Block Start' "${files[@]}"; then
    ok "The PSMP block is present in sshd_config."
  else
    err "The 'PSMP Authentication Configuration Block' was NOT found - run repair."
  fi
  grep -hEs '^\s*AllowUsers?' "${files[@]}" >/dev/null && warn "AllowUser(s) is set - it may block PSMP users."
  grep -hEs '^\s*PubkeyAuthentication\s+yes' "${files[@]}" >/dev/null || warn "PubkeyAuthentication is not yes - MFA caching will break."
  grep -hEs '(Ansible|Puppet|Chef)' "${files[@]}" >/dev/null && warn "sshd_config is managed by Ansible/Puppet/Chef - changes will be overwritten."

  if sshd -t 2>/dev/null; then ok "sshd -t: configuration is valid."; else err "sshd -t: configuration is INVALID (sshd will not restart!)"; sshd -t 2>&1 | sed 's/^/    /'; fi
}

verify_selinux_denials() {
  command -v getenforce >/dev/null 2>&1 || return 0
  [[ "$(getenforce)" == "Enforcing" ]] || return 0
  command -v ausearch >/dev/null 2>&1 || { warn "ausearch is missing - SELinux denials cannot be checked."; return 0; }
  step "SELinux AVC denials for psmp"
  local d; d="$(ausearch -m AVC,USER_AVC -ts recent -f psmp 2>/dev/null | grep psmp | grep -v syntaxparser | tail -5)"
  if [[ -n "$d" ]]; then
    err "AVC denials found:"; printf '%s\n' "$d" | sed 's/^/    /'
    warn "Check that policycoreutils-python-utils was installed BEFORE installing PSMP."
  else
    ok "No AVC denials for psmp."
  fi
}

do_verify() {
  banner
  check_existing_install
  [[ -n "$PSMP_INSTALLED_PKG" ]] || die "PSMP is not installed."
  verify_services
  verify_vault_link || true
  verify_nsswitch   || true
  verify_sshd
  verify_selinux_denials
  step "Ports"
  check_ports || true
  summary
}

#===============================================================================
#  LOG COLLECTION
#===============================================================================

do_collect() {
  banner
  local out shorthost
  shorthost="$(uname -n 2>/dev/null | cut -d. -f1)"
  out="/var/tmp/PSMP-logs-${shorthost}-${STAMP}.tar.gz"
  local tmpd; tmpd="$(mktemp -d)"
  step "Collecting logs -> ${out}"
  mkdir -p "${tmpd}/collect"
  local src
  for src in "${PSMP_VAR}/logs" "${PSMP_VAR}/temp" "${ADB_VAR}/logs" "${ADB_HOME}/logs" "${PSMP_ETC}" \
             /etc/ssh/sshd_config /etc/nsswitch.conf /etc/pam.d/sshd \
             "$INSTALL_LOG" "$PSMPPARMS_LIVE"; do
    [[ -e "$src" ]] && cp -a "$src" "${tmpd}/collect/" 2>/dev/null
  done
  # do not pick up anything sensitive
  find "${tmpd}/collect" -name '*.cred*' -delete 2>/dev/null
  {
    echo "=== hostname ==="; uname -n
    echo "=== os-release ==="; cat /etc/os-release
    echo "=== rpm -qa CARK ==="; rpm -qa | grep -i cark
    echo "=== ssh -V ==="; ssh -V 2>&1
    echo "=== sshd -T (PSMP-relevant) ==="; sshd -T 2>/dev/null | grep -iE 'loglevel|permitempty|pubkey|usepam|subsystem|allowusers'
    echo "=== systemctl ==="; systemctl status psmpsrv --no-pager 2>&1 | head -20
    echo "=== ss -lntp ==="; ss -lntp 2>/dev/null | grep -E '18923|19923|:22'
    echo "=== getenforce ==="; getenforce 2>/dev/null
    echo "=== journalctl psmpsrv ==="; journalctl -u psmpsrv --no-pager -n 100 2>/dev/null
  } > "${tmpd}/collect/system-info.txt" 2>&1
  tar czf "$out" -C "$tmpd" collect 2>/dev/null
  rm -rf "$tmpd"
  ok "Done: ${out}"
  info "Attach this file to a case in the CyberArk Technical Community."
}

#===============================================================================
#  UNINSTALL
#===============================================================================

do_uninstall() {
  banner
  check_existing_install
  [[ -n "$PSMP_INSTALLED_PKG" ]] || die "PSMP is not installed."
  warn "The following package will be removed: ${PSMP_INSTALLED_PKG}"
  warn "Vault users (appuser/gwuser/adbuser) and Safes are NOT removed - clean them up in PVWA manually."
  confirm "Are you sure you want to remove it?" || die "Cancelled."
  backup_configs
  run rpm -e "$PSMP_INSTALLED_PKG" || die "rpm -e exited with an error."
  local infra; infra="$(rpm -qa | grep -i '^CARKpsmp-infra' | head -1)"
  [[ -n "$infra" ]] && run rpm -e "$infra"
  ok "Package removed. Review sshd_config (hardening changes remain) and restart sshd."
}

#===============================================================================
#  SCENARIOS
#===============================================================================

do_prereq() {
  banner
  run_preflight
  [[ -n "$PKG_DIR" ]] && { discover_package; verify_signature; }
  summary
}

do_install() {
  [[ $WIZARD -eq 1 ]] || banner
  check_existing_install
  if [[ -n "$PSMP_INSTALLED_PKG" ]]; then
    err "PSMP is already installed (${PSMP_INSTALLED_PKG}). Use the upgrade or repair mode."
    exit 1
  fi
  discover_package
  run_preflight
  verify_signature
  prompt_credentials
  backup_configs
  build_psmpparms
  do_rpm_install -ivh
  prepare_vault_ini
  make_cred_file
  run_finalize || { post_install_hints; die "Registration failed - see ${SETUP_LOG}"; }
  cleanup_cred
  post_actions
  do_post_checks
}

do_upgrade() {
  [[ $WIZARD -eq 1 ]] || banner
  check_existing_install
  [[ -n "$PSMP_INSTALLED_PKG" ]] || die "PSMP is not installed - use the install mode."
  discover_package
  info "Current: ${PSMP_INSTALLED_VER:-?}  ->  new: ${RPM_VER:-?}"
  confirm "Continue with the upgrade?" || die "Cancelled."
  run_preflight
  verify_signature
  prompt_credentials
  backup_configs
  build_psmpparms
  step "Stopping psmpsrv before the upgrade"
  run systemctl stop psmpsrv || warn "Could not stop psmpsrv."
  do_rpm_install -Uvh
  if [[ -n "$VAULT_IP" || -n "$VAULT_INI_SRC" ]]; then
    prepare_vault_ini
  else
    info "vault.ini not provided - psmp_setup.sh will use ${VAULT_INI_LIVE}"
    VAULT_INI_WORK=""
  fi
  make_cred_file
  run_finalize || { post_install_hints; die "Registration failed - see ${SETUP_LOG}"; }
  cleanup_cred
  post_actions
  do_post_checks
}

do_repair() {
  [[ $WIZARD -eq 1 ]] || banner
  check_existing_install
  [[ -n "$PSMP_INSTALLED_PKG" ]] || die "PSMP is not installed."
  discover_package
  warn "Repair = rpm -Uvh --force with the same build + registration again."
  confirm "Continue?" || die "Cancelled."
  verify_signature
  prompt_credentials
  backup_configs
  build_psmpparms
  do_rpm_install -Uvh --force
  prepare_vault_ini
  make_cred_file
  run_finalize || { post_install_hints; die "Registration failed - see ${SETUP_LOG}"; }
  cleanup_cred
  post_actions
  do_post_checks
}

do_finalize_only() {
  banner
  check_existing_install
  [[ -n "$PSMP_INSTALLED_PKG" ]] || die "PSMP is not installed."
  [[ -n "$PKG_DIR" ]] && PKG_DIR="$(cd "$PKG_DIR" && pwd)"
  prompt_credentials
  prepare_vault_ini
  make_cred_file
  run_finalize || die "Registration failed - see ${SETUP_LOG}"
  cleanup_cred
  do_post_checks
}

post_actions() {
  step "Post-installation tasks"
  if command -v getenforce >/dev/null 2>&1 && [[ "$(getenforce)" != "Disabled" ]]; then
    info "SELinux is enabled - the vendor requires an sshd restart after installation."
    if sshd -t 2>/dev/null; then
      confirm "Restart sshd now?" && run systemctl restart sshd
    else
      err "sshd -t does not pass - NOT restarting sshd, otherwise you would lose access."
      sshd -t 2>&1 | sed 's/^/    /'
    fi
  fi
  info "On the PVWA machine: run iisreset (or wait for the refresh configuration interval)."
}

post_install_hints() {
  info ""
  info "Where to look when something fails:"
  info "  ${INSTALL_LOG}          - package installation"
  info "  ${SETUP_LOG}   - psmp_setup.sh"
  info "  ${ENVMGR_LOG}   - Vault environment creation"
  info "  ${CONSOLE_LOG}       - service operation"
}

do_post_checks() {
  step "Post-installation verification"
  sleep 5
  verify_services
  verify_vault_link || true
  verify_nsswitch   || true
  verify_sshd
  verify_selinux_denials
  post_install_hints
  summary
}

summary() {
  printf '\n%s%s SUMMARY %s\n' "$C_BLD" "==============================" "$C_RST"
  printf '  Mode:           %s\n' "$MODE"
  printf '  Host:           %s (%s)\n' "$(uname -n 2>/dev/null)" "${OS_PRETTY:-?}"
  [[ -n "${RPM_VER:-}" ]] && printf '  Package:        %s\n' "${RPM_BASE:-}"
  printf '  Warnings:       %s\n' "$WARN_COUNT"
  printf '  Errors:         %s\n' "$ERR_COUNT"
  printf '  Log:            %s\n' "$LOGFILE"
  printf '%s\n' "======================================"
  [[ $ERR_COUNT -gt 0 ]] && exit 2
  exit 0
}

#===============================================================================
#  MAIN
#===============================================================================

main() {
  check_homoglyphs "$@" || { printf 'Arguments contain non-ASCII characters.\n' >&2; exit 1; }
  parse_args "$@"
  init_colors
  touch "$LOGFILE" 2>/dev/null || LOGFILE="/tmp/PSMPINST-${STAMP}.log"
  chmod 600 "$LOGFILE" 2>/dev/null
  _raw "=== ${SCRIPT_NAME} v${SCRIPT_VERSION} mode=${MODE} args: $* ==="
  open_input
  require_root
  detect_os
  [[ $WIZARD -eq 1 ]] && run_wizard
  [[ $DRY_RUN -eq 1 ]] && warn "DRY-RUN MODE: no changes are applied."

  case "$MODE" in
    prereq)    do_prereq ;;
    install)   do_install ;;
    upgrade)   do_upgrade ;;
    repair)    do_repair ;;
    finalize)  do_finalize_only ;;
    verify)    do_verify ;;
    collect)   do_collect ;;
    uninstall) do_uninstall ;;
    *) usage; exit 1 ;;
  esac
}

main "$@"
