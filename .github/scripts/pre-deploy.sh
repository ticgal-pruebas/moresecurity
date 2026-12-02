#!/usr/bin/env bash
#
# Deploys a packaged GLPI plugin (tar.bz2 built by tools/make_release.sh) to a
# PRE instance: extract, install/update, activate and verify. If ANY step fails
# the plugin is left exactly as it was (files and activation state).
#
# Runs on a self-hosted runner that can write the plugins directory of PRE and
# run GLPI's bin/console. Everything is configured through the environment:
#
#   PLUGIN              plugin key (folder name), e.g. moresecurity            [required]
#   VERSION             version declared in the package's setup.php            [required]
#   PACKAGE             path of the glpi-<plugin>-<version>.tar.bz2            [required]
#   PRE_PLUGINS_DIR     absolute path of GLPI's plugins directory (as seen by
#                       the runner user)                                       [required]
#   PRE_CONSOLE_CMD     command that runs GLPI's console as the web user, e.g.
#                       "sudo -n -u www-data php /var/www/glpi/bin/console"    [required]
#   PRE_GLPI_USER       optional GLPI user name passed to plugin:install (-u)
#   PRE_AFTER_EXTRACT_CMD  optional shell command run after the new files are
#                       in place and before install (e.g. fix ownership).
#                       Receives PLUGIN and PLUGIN_DIR.
#   PRE_AFTER_DEPLOY_CMD   optional shell command run after a successful deploy
#                       (e.g. reload php-fpm to drop opcache). A failure here
#                       also rolls back. Receives PLUGIN and PLUGIN_DIR.
#   PRE_HEALTHCHECK_URL optional URL that must answer 2xx/3xx after the deploy
#   PRE_LOCK_FILE       lock shared by all deployments to this PRE
#                       (default: /tmp/pre-deploy-<hash of PRE_PLUGINS_DIR>.lock)
#
# Variables are set by repository/organization admins: they are trusted input.
# Requires bash, tar, bzip2, python3, flock and (optionally) curl on the runner.

set -Eeuo pipefail

log()  { printf '[pre-deploy] %s\n' "$*"; }
warn() { printf '[pre-deploy] WARNING: %s\n' "$*" >&2; }
summary() { if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then printf '%s\n' "$*" >> "$GITHUB_STEP_SUMMARY"; fi; }

: "${PLUGIN:?PLUGIN is required}" "${VERSION:?VERSION is required}" "${PACKAGE:?PACKAGE is required}"
: "${PRE_PLUGINS_DIR:?PRE_PLUGINS_DIR is required}" "${PRE_CONSOLE_CMD:?PRE_CONSOLE_CMD is required}"

[[ "$PLUGIN" =~ ^[a-z0-9_]+$ ]] || { echo "::error::Invalid plugin key '$PLUGIN'"; exit 1; }
[[ "$PRE_PLUGINS_DIR" = /* ]]   || { echo "::error::PRE_PLUGINS_DIR must be an absolute path"; exit 1; }
[ -d "$PRE_PLUGINS_DIR" ] && [ -w "$PRE_PLUGINS_DIR" ] \
  || { echo "::error::PRE_PLUGINS_DIR '$PRE_PLUGINS_DIR' does not exist or is not writable by $(id -un)"; exit 1; }
[ -s "$PACKAGE" ] || { echo "::error::Package '$PACKAGE' not found"; exit 1; }
command -v python3 >/dev/null || { echo "::error::python3 is required on the runner"; exit 1; }
command -v flock   >/dev/null || { echo "::error::flock is required on the runner"; exit 1; }

PLUGINS_DIR="${PRE_PLUGINS_DIR%/}"
TARGET="$PLUGINS_DIR/$PLUGIN"
STAGE="$PLUGINS_DIR/.deploy-$PLUGIN-new.$$"
OLD="$PLUGINS_DIR/.deploy-$PLUGIN-old.$$"
# shellcheck disable=SC2206  # intentional word splitting of the admin-provided command
CONSOLE=($PRE_CONSOLE_CMD)

console() { "${CONSOLE[@]}" "$@" --no-interaction; }

INSTALL_ARGS=()
[ -z "${PRE_GLPI_USER:-}" ] || INSTALL_ARGS+=(-u "$PRE_GLPI_USER")

# --- serialise deployments to the same PRE (several plugins, several repos) ---
LOCK="${PRE_LOCK_FILE:-/tmp/pre-deploy-$(printf '%s' "$PLUGINS_DIR" | cksum | cut -d' ' -f1).lock}"
exec 9>"$LOCK"
log "Waiting for the deployment lock ($LOCK)..."
flock -w 900 9 || { echo "::error::Could not get the deployment lock in 15 minutes"; exit 1; }

# plugin_info prints "<version>|<state>" for $PLUGIN, nothing if GLPI does not know it.
# The state is always requested in English so it can be compared.
plugin_info() {
  local out
  out="$(console plugin:list --format=json --lang=en_GB 2>/dev/null)" || return 1
  printf '%s\n' "$out" | python3 -c '
import json, sys
key = sys.argv[1]
data = None
for line in sys.stdin:                       # skip any noise (e.g. Xdebug) around the JSON
    line = line.strip()
    if line.startswith("["):
        try:
            data = json.loads(line)
            break
        except ValueError:
            pass
if data is None:
    sys.exit(2)
for p in data:
    if p.get("key") == key:
        print("%s|%s" % (p.get("version", ""), p.get("state", "")))
        break
' "$PLUGIN"
}
state_of()   { printf '%s' "${1#*|}"; }
version_of() { printf '%s' "${1%%|*}"; }

# ----------------------------------------------------------------- rollback --
HAD_OLD=0       # a previous version of the plugin directory existed
SWAPPED=0       # the new directory is in place
BEFORE=""       # "<version>|<state>" before the deployment, empty = unknown to GLPI
DONE=0
STEP="preflight"  # human readable name of the step in progress, shown when something fails

# True when GLPI had no installed copy of the plugin (nothing to preserve).
is_fresh_state() {
  case "$(state_of "$1")" in ""|"Not installed"|"Error / to clean"|"New"|"Replaced") return 0 ;; *) return 1 ;; esac
}

cleanup() {
  rm -rf "$STAGE" 2>/dev/null || true
  # The old directory is only discarded after a successful deployment.
  if [ "$DONE" = 1 ]; then rm -rf "$OLD" 2>/dev/null || true; fi
}

rollback() {
  trap - ERR
  set +e
  warn "Deployment of $PLUGIN $VERSION FAILED during: $STEP (command: $2, line $1)."
  if [ "$SWAPPED" = 0 ]; then
    warn "It failed before touching the plugin directory: nothing to restore."
    summary "### Deployment of \`$PLUGIN\` $VERSION to PRE: FAILED during $STEP, nothing was changed"
    cleanup
    exit 1
  fi
  warn "Restoring the previous situation."

  if [ "$SWAPPED" = 1 ]; then
    # 1. Let the NEW code deactivate / uninstall itself while its files are still there.
    local cur; cur="$(plugin_info 2>/dev/null)"
    if [ -n "$cur" ]; then
      case "$(state_of "$cur")" in
        "Enabled") console plugin:deactivate "$PLUGIN" >/dev/null 2>&1 || warn "plugin:deactivate failed during rollback" ;;
      esac
      if is_fresh_state "$BEFORE"; then
        # Fresh installation that failed: undo it (it had no data before this run).
        case "$(state_of "$(plugin_info 2>/dev/null)")" in
          "Not installed"|"Error / to clean"|"") ;;
          *) console plugin:uninstall "$PLUGIN" >/dev/null 2>&1 || warn "plugin:uninstall failed during rollback" ;;
        esac
      fi
    fi
    # 2. Put the files back.
    rm -rf "$TARGET"
    if [ "$HAD_OLD" = 1 ]; then
      mv "$OLD" "$TARGET" && log "Previous files restored." || warn "Could NOT restore the previous directory ($OLD)"
    else
      log "The plugin did not exist before: new files removed."
    fi
    # 3. Bring GLPI's activation state back to what it was.
    if [ "$HAD_OLD" = 1 ] && [ -n "$BEFORE" ]; then
      local now; now="$(state_of "$(plugin_info 2>/dev/null)")"
      local was; was="$(state_of "$BEFORE")"
      # A failed install/update leaves GLPI flagging the plugin "To update" even
      # though the old files are back: run the old version's install again
      # (idempotent by TICGAL convention) so GLPI sees it as installed.
      if [ "$now" = "To update" ] && [ "$was" != "To update" ]; then
        console plugin:install --force "${INSTALL_ARGS[@]}" "$PLUGIN" >/dev/null 2>&1 || warn "Re-running the previous install failed during rollback"
      fi
      now="$(state_of "$(plugin_info 2>/dev/null)")"
      if [ "$was" = "Enabled" ] && [ "$now" != "Enabled" ]; then
        console plugin:activate "$PLUGIN" >/dev/null 2>&1 || warn "Could not re-activate $PLUGIN after the rollback"
      fi
      now="$(state_of "$(plugin_info 2>/dev/null)")"
      log "State before: '$was' - state after the rollback: '$now'"
      if [ "$was" = "Enabled" ] && [ "$now" != "Enabled" ]; then
        warn "$PLUGIN is NOT enabled after the rollback: manual intervention needed. The database may have been changed by the failed install/update and that is not rolled back."
      fi
    fi
  fi
  summary "### Deployment of \`$PLUGIN\` $VERSION to PRE: FAILED during $STEP, previous situation restored"
  cleanup
  exit 1
}
trap 'rollback "$LINENO" "$BASH_COMMAND"' ERR
trap cleanup EXIT

# --------------------------------------------------------------- preflight ---
log "Plugin $PLUGIN $VERSION -> $TARGET"
GLPI_OUT="$(console --version 2>/dev/null | tail -n1 || true)"
GLPI_VERSION="$(printf '%s' "$GLPI_OUT" | grep -oE '[0-9]+(\.[0-9]+)+' | head -n1 || true)"
[ -n "$GLPI_VERSION" ] || { echo "::error::The console command does not answer ('$GLPI_OUT'). Check PRE_CONSOLE_CMD."; exit 1; }
log "Target GLPI: $GLPI_VERSION"

BEFORE="$(plugin_info)" || { echo "::error::plugin:list failed. Check PRE_CONSOLE_CMD and the GLPI installation."; exit 1; }
log "State before: ${BEFORE:-<unknown to GLPI>}"

STEP="extracting the package"
mkdir "$STAGE"
tar xjf "$PACKAGE" -C "$STAGE"
[ -f "$STAGE/$PLUGIN/setup.php" ] && [ -f "$STAGE/$PLUGIN/hook.php" ] \
  || { echo "::error::The package does not contain $PLUGIN/setup.php and $PLUGIN/hook.php"; exit 1; }
[ "$(find "$STAGE" -mindepth 1 -maxdepth 1 | wc -l)" = 1 ] \
  || { echo "::error::The package must contain a single top-level directory ($PLUGIN)"; exit 1; }

# Best-effort compatibility check against the constants of setup.php (GLPI itself checks again).
const() { grep -oP "define\('PLUGIN_$(printf '%s' "$PLUGIN" | tr '[:lower:]' '[:upper:]')_$1',\s*'\K[^']+" "$STAGE/$PLUGIN/setup.php" | head -n1 || true; }
MIN="$(const MIN_GLPI)"; MAX="$(const MAX_GLPI)"
if [ -n "$MIN" ] && [ "$(printf '%s\n%s\n' "$MIN" "$GLPI_VERSION" | sort -V | head -n1)" != "$MIN" ]; then
  echo "::error::$PLUGIN $VERSION needs GLPI >= $MIN but PRE runs $GLPI_VERSION. Nothing was changed."; exit 1
fi
if [ -n "$MAX" ] && [ "$(printf '%s\n%s\n' "$MAX" "$GLPI_VERSION" | sort -V | head -n1)" = "$MAX" ]; then
  echo "::error::$PLUGIN $VERSION supports GLPI < $MAX but PRE runs $GLPI_VERSION. Nothing was changed."; exit 1
fi

# ------------------------------------------------------------------- deploy --
STEP="replacing the plugin files"
# SWAPPED/HAD_OLD are raised right after the first rename that touches the plugin,
# so a failure between the two renames can still be rolled back.
if [ -e "$TARGET" ]; then mv "$TARGET" "$OLD"; HAD_OLD=1; SWAPPED=1; fi
SWAPPED=1
mv "$STAGE/$PLUGIN" "$TARGET"
log "New files in place."

if [ -n "${PRE_AFTER_EXTRACT_CMD:-}" ]; then
  STEP="PRE_AFTER_EXTRACT_CMD"
  log "Running PRE_AFTER_EXTRACT_CMD"
  PLUGIN_DIR="$TARGET" bash -c "$PRE_AFTER_EXTRACT_CMD"
fi

STEP="plugin:install"
if is_fresh_state "$BEFORE"; then
  log "plugin:install (new installation)"
  console plugin:install "${INSTALL_ARGS[@]}" "$PLUGIN"
else
    if [ "$(version_of "$BEFORE")" != "$VERSION" ] || [ "$(state_of "$BEFORE")" = "To update" ]; then
      log "plugin:install --force (update $(version_of "$BEFORE") -> $VERSION)"
      console plugin:install --force "${INSTALL_ARGS[@]}" "$PLUGIN"
    else
      log "Same version already installed: no install step."
    fi
fi

NOW="$(plugin_info)"
if [ "$(state_of "$NOW")" != "Enabled" ]; then
  STEP="plugin:activate"
  log "plugin:activate"
  console plugin:activate "$PLUGIN"
fi

# ------------------------------------------------------------------- verify --
STEP="verification (state, version and console)"
NOW="$(plugin_info)"
[ "$(state_of "$NOW")" = "Enabled" ] || { echo "::error::$PLUGIN is not enabled after the deployment (state: '$(state_of "$NOW")')"; false; }
[ "$(version_of "$NOW")" = "$VERSION" ] || { echo "::error::GLPI reports version '$(version_of "$NOW")', expected '$VERSION'"; false; }
console --version >/dev/null 2>&1 || { echo "::error::The GLPI console fails with the new plugin"; false; }

if [ -n "${PRE_AFTER_DEPLOY_CMD:-}" ]; then
  STEP="PRE_AFTER_DEPLOY_CMD"
  log "Running PRE_AFTER_DEPLOY_CMD"
  PLUGIN_DIR="$TARGET" bash -c "$PRE_AFTER_DEPLOY_CMD"
fi
if [ -n "${PRE_HEALTHCHECK_URL:-}" ]; then
  STEP="health check"
  log "Health check: $PRE_HEALTHCHECK_URL"
  code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 30 "$PRE_HEALTHCHECK_URL" || true)"
  case "$code" in 2??|3??) log "Health check OK ($code)" ;; *) echo "::error::Health check answered $code"; false ;; esac
fi

DONE=1
trap - ERR
log "OK: $PLUGIN $VERSION is enabled in PRE (GLPI $GLPI_VERSION). Before: ${BEFORE:-<not installed>}"
summary "### Deployment of \`$PLUGIN\` $VERSION to PRE: OK"
summary "- GLPI $GLPI_VERSION, before: \`${BEFORE:-not installed}\`, now: \`$NOW\`"
