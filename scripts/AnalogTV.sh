#!/usr/bin/env bash
set -euo pipefail

echo "----------------------------------------"
echo "  AnalogTV / FieldStation42 - Scheduler"
echo "----------------------------------------"

# Fixed locations
PROJECT_DIR="/home/analog/FieldStation42"
REMOTE_SCRIPT="$PROJECT_DIR/scripts/remote.sh"
WIFI_SCRIPT="$PROJECT_DIR/scripts/wifi-setup.sh"
RUNTIME_SCRIPT="$PROJECT_DIR/scripts/runtimeReport.sh"
USB_BASE="/mnt/analogtv"
USB_CONFS="$USB_BASE/confs"
USB_CATALOG="$USB_BASE/catalog"
USB_SCRIPTS="$USB_BASE/scripts"
LOG_DIR="$PROJECT_DIR/logs"
TEMPLATES_DIR="/home/analog/Templates"
OSD_LINK="$PROJECT_DIR/osd/osd.json"
CUSTOM_OSD="$PROJECT_DIR/scripts/osd.json"
CUSTOM_OSD_STORAGE="$USB_SCRIPTS/osd.json"
RUNTIME_DIR="$PROJECT_DIR/runtime"

# This controller must never create root-owned Git, runtime, or log files.
if [ "$(id -un)" != "analog" ]; then
  echo "Error: AnalogTV must be run as user 'analog' (without sudo)."
  echo "Run: AnalogTV"
  exit 1
fi

if [ ! -f "$PROJECT_DIR/station_42.py" ]; then
  echo "Error: station_42.py not found in:"
  echo "  $PROJECT_DIR"
  exit 1
fi

mkdir -p "$LOG_DIR"

SYMLINK_ISSUE=0

# Terminal colors are used only when output is connected to a terminal.
if [ -t 1 ] && [ "${TERM:-dumb}" != "dumb" ]; then
  COLOR_RED=$'\033[0;31m'
  COLOR_GREEN=$'\033[0;32m'
  COLOR_YELLOW=$'\033[0;33m'
  COLOR_RESET=$'\033[0m'
else
  COLOR_RED=""
  COLOR_GREEN=""
  COLOR_YELLOW=""
  COLOR_RESET=""
fi

CURRENT_BRANCH="unknown"
CURRENT_SHA=""
CURRENT_VERSION="unknown"
LATEST_SHA=""
LATEST_VERSION=""
GIT_REMOTE_NAME=""
GIT_REMOTE_BRANCH=""
GIT_UPDATE_STATUS="unknown"

check_usb_mount() {
  if [ ! -d "$USB_BASE" ] || ! mountpoint -q "$USB_BASE"; then
    echo "WARNING: The AnalogTV USB drive is not mounted."
    echo "Connect the drive, then run AnalogTV again."
    exit 1
  fi
}

check_usb_dirs() {
  local missing=()
  local need_confs=0
  local need_catalog=0
  local need_scripts=0

  if [ ! -d "$USB_CONFS" ]; then
    missing+=("confs ($USB_CONFS)")
    need_confs=1
  fi
  if [ ! -d "$USB_CATALOG" ]; then
    missing+=("catalog ($USB_CATALOG)")
    need_catalog=1
  fi
  if [ ! -d "$USB_SCRIPTS" ]; then
    missing+=("scripts ($USB_SCRIPTS)")
    need_scripts=1
  fi

  if [ "${#missing[@]}" -gt 0 ]; then
    echo "WARNING: The following expected directories are missing on the AnalogTV drive:"
    for m in "${missing[@]}"; do
      echo "  - $m"
    done
    echo
    echo "These folders can be created from templates in:"
    echo "  $TEMPLATES_DIR"
    echo
    read -rp "Create missing folders from templates now? [y/N] " ans
    case "${ans:-N}" in
      y|Y|yes|YES)
        if [ ! -d "$TEMPLATES_DIR" ]; then
          echo "Error: Templates directory not found at:"
          echo "  $TEMPLATES_DIR"
          echo "Cannot create missing folders automatically."
          exit 1
        fi

        local src dest

        if [ $need_confs -eq 1 ]; then
          src="$TEMPLATES_DIR/confs"
          dest="$USB_CONFS"
          if [ ! -d "$src" ]; then
            echo "Error: Template 'confs' folder not found at:"
            echo "  $src"
          else
            echo "Copying template 'confs' -> $dest"
            sudo cp -r "$src" "$dest"
          fi
        fi

        if [ $need_catalog -eq 1 ]; then
          src="$TEMPLATES_DIR/catalog"
          dest="$USB_CATALOG"
          if [ ! -d "$src" ]; then
            echo "Error: Template 'catalog' folder not found at:"
            echo "  $src"
          else
            echo "Copying template 'catalog' -> $dest"
            sudo cp -r "$src" "$dest"
          fi
        fi

        if [ $need_scripts -eq 1 ]; then
          src="$TEMPLATES_DIR/scripts"
          dest="$USB_SCRIPTS"
          if [ ! -d "$src" ]; then
            echo "Error: Template 'scripts' folder not found at:"
            echo "  $src"
          else
            echo "Copying template 'scripts' -> $dest"
            sudo cp -r "$src" "$dest"
          fi
        fi

        # Re-check after copy
        local still_missing=()
        if [ ! -d "$USB_CONFS" ]; then still_missing+=("$USB_CONFS"); fi
        if [ ! -d "$USB_CATALOG" ]; then still_missing+=("$USB_CATALOG"); fi
        if [ ! -d "$USB_SCRIPTS" ]; then still_missing+=("$USB_SCRIPTS"); fi

        if [ "${#still_missing[@]}" -gt 0 ]; then
          echo
          echo "Error: Some expected directories are still missing after template copy:"
          for d in "${still_missing[@]}"; do
            echo "  - $d"
          done
          echo "Please check the drive and templates, then run AnalogTV again."
          exit 1
        fi

        echo
        echo "Missing AnalogTV directories created from templates."
        ;;

      *)
        echo "Cannot continue without these directories."
        echo "Please prepare the AnalogTV drive and run AnalogTV again."
        exit 1
        ;;
    esac
  fi
}

symlink_matches() {
  local link_path="$1"
  local target="$2"
  local link_resolved=""
  local target_resolved=""

  [ -L "$link_path" ] || return 1

  link_resolved="$(readlink -f -- "$link_path" 2>/dev/null || true)"
  target_resolved="$(readlink -f -- "$target" 2>/dev/null || true)"

  [ -n "$link_resolved" ] &&
    [ -n "$target_resolved" ] &&
    [ "$link_resolved" = "$target_resolved" ]
}

# Detection only. Problems are reported, then option 6 can repair them.
ensure_symlink() {
  local link_path="$1"
  local target="$2"
  local name="$3"

  if symlink_matches "$link_path" "$target"; then
    echo "$name symlink OK: $link_path -> $(readlink "$link_path")"
  elif [ -L "$link_path" ]; then
    echo "WARNING: $name symlink is incorrect or broken:"
    echo "  $link_path -> $(readlink "$link_path")"
    echo "Expected target:"
    echo "  $target"
    SYMLINK_ISSUE=1
  elif [ -e "$link_path" ]; then
    echo "WARNING: '$link_path' exists but is not a symlink."
    SYMLINK_ISSUE=1
  else
    echo "WARNING: $name symlink is missing:"
    echo "  $link_path"
    SYMLINK_ISSUE=1
  fi
}

repair_directory_symlink() {
  local link_path="$1"
  local target="$2"
  local name="$3"

  if [ ! -d "$target" ]; then
    echo "Error: $name source folder is missing:"
    echo "  $target"
    return 1
  fi

  if symlink_matches "$link_path" "$target"; then
    echo "$name link is already correct."
    return 0
  fi

  if [ -L "$link_path" ]; then
    echo "Replacing incorrect $name link."
    rm -- "$link_path"
  elif [ -e "$link_path" ]; then
    echo "Replacing the project copy of '$name' with the AnalogTV link."
    rm -rf -- "$link_path"
  else
    echo "Creating $name link."
  fi

  ln -s "$target" "$link_path"
  echo "  $link_path -> $target"
}

prepare_custom_osd() {
  if [ -f "$CUSTOM_OSD_STORAGE" ]; then
    return 0
  fi

  echo "Saving the AnalogTV OSD settings outside the Git project..."

  if [ -f "$CUSTOM_OSD" ]; then
    cp -- "$CUSTOM_OSD" "$CUSTOM_OSD_STORAGE"
    echo "  Saved to: $CUSTOM_OSD_STORAGE"
    return 0
  fi

  if [ -f "$OSD_LINK" ]; then
    cp -- "$(readlink -f "$OSD_LINK")" "$CUSTOM_OSD_STORAGE"
    echo "  Saved to: $CUSTOM_OSD_STORAGE"
    return 0
  fi

  echo "Error: No OSD settings file is available to preserve."
  echo "Expected one of:"
  echo "  $CUSTOM_OSD"
  echo "  $OSD_LINK"
  return 1
}

repair_osd_symlink() {
  mkdir -p -- "$(dirname "$OSD_LINK")"

  if ! prepare_custom_osd; then
    return 1
  fi

  if symlink_matches "$OSD_LINK" "$CUSTOM_OSD"; then
    echo "OSD settings link is already correct."
    return 0
  fi

  if [ -d "$OSD_LINK" ] && [ ! -L "$OSD_LINK" ]; then
    echo "Error: Expected an OSD settings file, but found a directory:"
    echo "  $OSD_LINK"
    return 1
  fi

  if [ -e "$OSD_LINK" ] || [ -L "$OSD_LINK" ]; then
    echo "Replacing FieldStation42's OSD settings file with the AnalogTV link."
    rm -f -- "$OSD_LINK"
  else
    echo "Creating OSD settings link."
  fi

  ln -s "$CUSTOM_OSD" "$OSD_LINK"
  echo "  $OSD_LINK -> $CUSTOM_OSD"
}

fix_symlinks() {
  local failed=0

  echo
  echo "Repairing AnalogTV links..."

  # Preserve OSD settings before replacing a project scripts directory.
  prepare_custom_osd || failed=1

  repair_directory_symlink "$PROJECT_DIR/confs" "$USB_CONFS" "confs" || failed=1
  repair_directory_symlink "$PROJECT_DIR/catalog" "$USB_CATALOG" "catalog" || failed=1
  repair_directory_symlink "$PROJECT_DIR/scripts" "$USB_SCRIPTS" "scripts" || failed=1
  repair_osd_symlink || failed=1

  echo
  if [ "$failed" -eq 0 ]; then
    echo "AnalogTV symlink repair complete."
    return 0
  fi

  echo "One or more AnalogTV links could not be repaired."
  return 1
}

# FieldStation42 needs to write its runtime database and lock files as analog.
# Repair only this local directory; never alter ownership of the USB drive.
repair_runtime_permissions() {
  local owner="analog"
  local group="$(id -gn)"
  local wrong_owner=""

  if [ "$(id -un)" != "$owner" ]; then
    echo "Error: Run AnalogTV as '$owner', not with sudo."
    return 1
  fi

  if [ -L "$RUNTIME_DIR" ]; then
    echo "Error: The FieldStation42 runtime folder is unexpectedly a symlink."
    echo "  $RUNTIME_DIR"
    echo "No permissions were changed."
    return 1
  fi

  if [ -e "$RUNTIME_DIR" ] && [ ! -d "$RUNTIME_DIR" ]; then
    echo "Error: The runtime path is not a directory: $RUNTIME_DIR"
    return 1
  fi

  if [ ! -d "$RUNTIME_DIR" ]; then
    if ! mkdir -p -- "$RUNTIME_DIR"; then
      echo "Error: Cannot create FieldStation42 runtime directory."
      return 1
    fi
  fi

  # -P keeps find inside runtime even if entries happen to be symlinks.
  wrong_owner="$(find -P "$RUNTIME_DIR" \( ! -user "$owner" -o ! -group "$group" \) -print -quit 2>/dev/null || true)"
  if [ -z "$wrong_owner" ] && [ -w "$RUNTIME_DIR" ]; then
    echo "Runtime permissions are correct."
    return 0
  fi

  echo "Fixing runtime ownership for user '$owner'..."
  # -h prevents changing the targets of symlinks inside runtime.
  if ! sudo chown -hR "$owner:$group" -- "$RUNTIME_DIR"; then
    echo "Error: Could not repair FieldStation42 runtime ownership."
    return 1
  fi

  if [ ! -w "$RUNTIME_DIR" ]; then
    echo "Error: The runtime directory is still not writable by '$owner'."
    return 1
  fi

  wrong_owner="$(find -P "$RUNTIME_DIR" \( ! -user "$owner" -o ! -group "$group" \) -print -quit 2>/dev/null || true)"
  if [ -n "$wrong_owner" ]; then
    echo "Error: Some runtime files still have incorrect ownership."
    return 1
  fi

  echo "Runtime permissions repaired."
}

# A catalog rebuild clears its generated schedules, so both steps are required.
# Run as analog, never with sudo. Stop immediately if either command fails.
rebuild_after_update() {
  echo
  echo "Rebuilding FieldStation42 catalog..."
  echo "This can take several minutes."
  if ! (cd "$PROJECT_DIR" && python3 station_42.py --rebuild_catalog); then
    echo "Error: Catalog rebuild failed. Schedules were not generated."
    echo "After correcting the error, use AnalogTV menu option 1."
    return 1
  fi

  echo
  echo "Generating one month of schedules..."
  if ! (cd "$PROJECT_DIR" && python3 station_42.py -m); then
    echo "Error: Schedule generation failed."
    echo "After correcting the error, use AnalogTV menu option 2 to add a month."
    return 1
  fi

  echo "Catalog and one month of schedules are ready."
}

refresh_version_info() {
  CURRENT_BRANCH="unknown"
  CURRENT_SHA=""
  CURRENT_VERSION="unknown"
  LATEST_SHA=""
  LATEST_VERSION=""
  GIT_REMOTE_NAME=""
  GIT_REMOTE_BRANCH=""
  GIT_UPDATE_STATUS="unknown"

  if ! git -C "$PROJECT_DIR" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    GIT_UPDATE_STATUS="not-git"
    return 0
  fi

  CURRENT_SHA="$(git -C "$PROJECT_DIR" rev-parse HEAD 2>/dev/null || true)"
  CURRENT_BRANCH="$(git -C "$PROJECT_DIR" symbolic-ref --quiet --short HEAD 2>/dev/null || true)"
  [ -n "$CURRENT_BRANCH" ] || CURRENT_BRANCH="detached"

  local described=""
  described="$(git -C "$PROJECT_DIR" describe --tags --always 2>/dev/null || true)"
  if [ -n "$described" ]; then
    CURRENT_VERSION="$described"
  elif [ -n "$CURRENT_SHA" ]; then
    CURRENT_VERSION="${CURRENT_SHA:0:7}"
  fi

  local upstream=""
  upstream="$(git -C "$PROJECT_DIR" rev-parse --abbrev-ref --symbolic-full-name '@{upstream}' 2>/dev/null || true)"

  if [ -n "$upstream" ] && [[ "$upstream" == */* ]]; then
    GIT_REMOTE_NAME="${upstream%%/*}"
    GIT_REMOTE_BRANCH="${upstream#*/}"
  else
    GIT_REMOTE_NAME="origin"
    GIT_REMOTE_BRANCH="$CURRENT_BRANCH"
    if [ -z "$GIT_REMOTE_BRANCH" ] || [ "$GIT_REMOTE_BRANCH" = "detached" ]; then
      GIT_REMOTE_BRANCH="main"
    fi
  fi

  local remote_url=""
  remote_url="$(git -C "$PROJECT_DIR" remote get-url "$GIT_REMOTE_NAME" 2>/dev/null || true)"
  if [ -z "$remote_url" ]; then
    GIT_UPDATE_STATUS="no-remote"
    return 0
  fi

  local remote_line=""
  if command -v timeout >/dev/null 2>&1; then
    if [[ "$remote_url" == git@* || "$remote_url" == ssh://* ]]; then
      remote_line="$(GIT_TERMINAL_PROMPT=0 GIT_SSH_COMMAND='ssh -o BatchMode=yes -o ConnectTimeout=4' timeout 6 git ls-remote "$remote_url" "refs/heads/$GIT_REMOTE_BRANCH" 2>/dev/null | head -n 1 || true)"
    else
      remote_line="$(GIT_TERMINAL_PROMPT=0 timeout 6 git ls-remote "$remote_url" "refs/heads/$GIT_REMOTE_BRANCH" 2>/dev/null | head -n 1 || true)"
    fi
  else
    remote_line="$(GIT_TERMINAL_PROMPT=0 git ls-remote "$remote_url" "refs/heads/$GIT_REMOTE_BRANCH" 2>/dev/null | head -n 1 || true)"
  fi

  LATEST_SHA="$(printf '%s\n' "$remote_line" | awk 'NR == 1 {print $1}')"
  if [ -z "$LATEST_SHA" ]; then
    GIT_UPDATE_STATUS="offline"
    return 0
  fi

  LATEST_VERSION="${LATEST_SHA:0:7}"
  if [ "$CURRENT_SHA" = "$LATEST_SHA" ]; then
    GIT_UPDATE_STATUS="current"
  else
    GIT_UPDATE_STATUS="update-available"
  fi
}

show_version_info() {
  echo "FieldStation42 version:"
  printf "  Installed: %s (%s)\n" "$CURRENT_VERSION" "$CURRENT_BRANCH"

  case "$GIT_UPDATE_STATUS" in
    current)
      printf "  Latest:    %s%s (%s)%s\n" "$COLOR_GREEN" "$LATEST_VERSION" "$GIT_REMOTE_BRANCH" "$COLOR_RESET"
      printf "  Status:    %sUp to date%s\n" "$COLOR_GREEN" "$COLOR_RESET"
      ;;
    update-available)
      printf "  Latest:    %s%s (%s)%s\n" "$COLOR_RED" "$LATEST_VERSION" "$GIT_REMOTE_BRANCH" "$COLOR_RESET"
      printf "  Status:    %sUpdate available%s\n" "$COLOR_RED" "$COLOR_RESET"
      ;;
    not-git)
      printf "  Status:    %sVersion check unavailable%s\n" "$COLOR_YELLOW" "$COLOR_RESET"
      ;;
    no-remote)
      printf "  Status:    %sNo GitHub remote configured%s\n" "$COLOR_YELLOW" "$COLOR_RESET"
      ;;
    offline|unknown)
      # Per the offline behavior, show only the installed version.
      ;;
  esac
}

perform_fieldstation_update_and_reboot() {
  local installed_version=""

  echo "[$(date)] FieldStation42 update started."

  if ! prepare_custom_osd; then
    echo "Error: The update was stopped so the current OSD settings are not lost."
    return 1
  fi

  echo
  echo "Resetting the local FieldStation42 checkout..."
  if ! git -C "$PROJECT_DIR" reset --hard HEAD; then
    echo "Error: FieldStation42 could not be reset before updating."
    return 1
  fi

  echo
  echo "Downloading the FieldStation42 update..."
  if ! GIT_TERMINAL_PROMPT=0 git -C "$PROJECT_DIR" pull --ff-only "$GIT_REMOTE_NAME" "$GIT_REMOTE_BRANCH"; then
    echo "Error: The FieldStation42 update could not be installed."
    echo "AnalogTV will not reboot."
    return 1
  fi

  installed_version="$(git -C "$PROJECT_DIR" describe --tags --always 2>/dev/null || true)"
  if [ -z "$installed_version" ]; then
    installed_version="$(git -C "$PROJECT_DIR" rev-parse --short HEAD 2>/dev/null || printf 'unknown')"
  fi

  echo
  echo "FieldStation42 update complete."
  echo "Installed version: $installed_version"

  echo
  echo "Restoring AnalogTV symlinks..."
  if ! fix_symlinks; then
    echo "Error: AnalogTV symlinks could not be repaired."
    echo "The catalog was not rebuilt and AnalogTV will not reboot."
    return 1
  fi

  echo
  if ! repair_runtime_permissions; then
    echo "Error: Runtime permissions could not be repaired."
    echo "The catalog was not rebuilt and AnalogTV will not reboot."
    return 1
  fi

  if ! rebuild_after_update; then
    echo "AnalogTV will not reboot because the rebuild did not finish successfully."
    return 1
  fi

  echo
  echo "FieldStation42 update and AnalogTV setup complete."
  echo "Synchronizing files before reboot..."
  sync
  echo "Rebooting AnalogTV now..."

  if ! sudo -n reboot; then
    echo "Error: Automatic reboot failed."
    echo "Run 'sudo reboot' manually."
    return 1
  fi
}

run_update_job() {
  local ts=""
  local logfile=""
  local worker_pid=""
  local tail_pid=""
  local status=0

  echo
  echo "Administrator permission is required for permission repair and the final reboot."
  if ! sudo -v; then
    echo "Update canceled because administrator permission was not granted."
    return 1
  fi

  ts="$(date +%Y%m%d-%H%M%S)"
  logfile="$LOG_DIR/AnalogTV_update_${ts}.log"
  : > "$logfile"

  echo
  echo "Starting the FieldStation42 update."
  echo "The catalog will be rebuilt, one month of schedules will be added,"
  echo "and AnalogTV will reboot automatically when everything succeeds."
  echo
  echo "This job will continue if this terminal or SSH connection closes."
  echo "Live progress:"
  echo "------------------------------------------------------------------"

  (
    trap '' HUP INT
    exec </dev/null

    # Keep the sudo timestamp active while the detached update is running.
    (
      while sleep 60; do
        sudo -n -v >/dev/null 2>&1 || exit 0
      done
    ) &
    local keepalive_pid=$!
    trap 'kill "$keepalive_pid" 2>/dev/null || true' EXIT

    perform_fieldstation_update_and_reboot
  ) >>"$logfile" 2>&1 &
  worker_pid=$!

  tail -n +1 -f "$logfile" &
  tail_pid=$!

  if wait "$worker_pid" 2>/dev/null; then
    status=0
  else
    status=$?
  fi

  kill "$tail_pid" 2>/dev/null || true
  wait "$tail_pid" 2>/dev/null || true

  echo "------------------------------------------------------------------"

  if [ "$status" -eq 0 ]; then
    echo "Update complete. Automatic reboot requested."
  else
    echo "The update stopped because a step failed. AnalogTV was not rebooted."
    echo "Full log: $logfile"
  fi

  return "$status"
}

update_fieldstation42_and_fix_symlinks() {
  echo
  echo "FieldStation42 update and AnalogTV repair"
  echo "-----------------------------------------"

  refresh_version_info
  show_version_info
  echo

  case "$GIT_UPDATE_STATUS" in
    update-available)
      echo "A FieldStation42 update is available."
      echo
      echo "WARNING: A successful update will automatically:"
      echo "  - Replace local FieldStation42 project files with the GitHub version"
      echo "  - Restore the AnalogTV symlinks"
      echo "  - Repair runtime permissions"
      echo "  - Rebuild the catalog and add one month of schedules"
      echo "  - Reboot AnalogTV"
      echo
      echo "Do not unplug AnalogTV during this process."
      read -rp "Install the update and reboot automatically when finished? [y/N] " update_answer
      case "${update_answer:-N}" in
        y|Y|yes|YES)
          run_update_job
          return $?
          ;;
        *)
          echo "FieldStation42 update skipped."
          ;;
      esac
      ;;
    current)
      echo "FieldStation42 is already up to date."
      ;;
    offline)
      echo "GitHub could not be reached. The installed version was not changed."
      ;;
    no-remote)
      echo "No GitHub remote is configured, so the update check was skipped."
      ;;
    not-git)
      echo "The FieldStation42 folder is not a Git checkout, so it cannot be updated here."
      ;;
    *)
      echo "The FieldStation42 update status could not be determined."
      ;;
  esac

  # When no update was installed, standalone symlink repair remains optional.
  echo
  read -rp "Fix AnalogTV symlinks now? [y/N] " fix_answer
  case "${fix_answer:-N}" in
    y|Y|yes|YES)
      if fix_symlinks; then
        echo "AnalogTV is ready."
      else
        echo "AnalogTV link repair finished with errors."
        return 1
      fi
      ;;
    *)
      echo "Symlink repair skipped."
      ;;
  esac
}

program_remote() {
  echo
  echo "Launching remote control options (FLIRC)..."
  echo "Note: this is interactive. Do not close the terminal until it finishes."
  echo

  if [ ! -f "$REMOTE_SCRIPT" ]; then
    echo "remote.sh not found at:"
    echo "  $REMOTE_SCRIPT"
    echo "Expected path: /home/analog/FieldStation42/scripts/remote.sh"
    return 1
  fi

  if [ ! -x "$REMOTE_SCRIPT" ]; then
    echo "remote.sh is not executable. Making it executable."
    chmod +x "$REMOTE_SCRIPT" || {
      echo "Failed to chmod +x remote.sh"
      return 1
    }
  fi

  "$REMOTE_SCRIPT"
}

wifi_setup() {
  echo
  echo "Launching Wi-Fi setup..."
  echo

  if [ ! -f "$WIFI_SCRIPT" ]; then
    echo "wifi-setup.sh not found at:"
    echo "  $WIFI_SCRIPT"
    echo "Expected path: /home/analog/FieldStation42/scripts/wifi-setup.sh"
    return 1
  fi

  if [ "$(id -u)" -ne 0 ]; then
    echo "Running wifi-setup with sudo (root required for Wi-Fi configuration)..."
    sudo "$WIFI_SCRIPT"
  else
    "$WIFI_SCRIPT"
  fi
}

runtime_report() {
  echo
  echo "Running total runtime scan for all channel videos..."
  echo

  if [ ! -f "$RUNTIME_SCRIPT" ]; then
    echo "runtimeReport.sh not found at:"
    echo "  $RUNTIME_SCRIPT"
    echo "Expected path: /home/analog/FieldStation42/scripts/runtimeReport.sh"
    return 1
  fi

  if [ ! -x "$RUNTIME_SCRIPT" ]; then
    echo "runtimeReport.sh is not executable. Making it executable."
    chmod +x "$RUNTIME_SCRIPT" || {
      echo "Failed to chmod +x runtimeReport.sh"
      return 1
    }
  fi

  "$RUNTIME_SCRIPT"
}

run_in_background() {
  local desc="$1"
  shift
  local cmds=("$@")

  local ts
  ts="$(date +%Y%m%d-%H%M%S)"
  local logfile="$LOG_DIR/AnalogTV_${ts}.log"

  echo
  echo "Starting job:"
  echo "  $desc"
  echo "Log file:"
  echo "  $logfile"
  echo
  echo "Live log output (you can close this window; the job will continue):"
  echo "------------------------------------------------------------------"

  (
    trap '' HUP INT
    cd "$PROJECT_DIR" || exit 1
    {
      echo "[$(date)] AnalogTV job started: $desc"
      for cmd in "${cmds[@]}"; do
        echo "[$(date)] Running: $cmd"
        eval "$cmd"
        status=$?
        echo "[$(date)] Finished: $cmd (exit=$status)"
        if [ $status -ne 0 ]; then
          echo "[$(date)] Command failed, stopping job."
          exit $status
        fi
      done
      echo "[$(date)] AnalogTV job completed: $desc"
    } >>"$logfile" 2>&1
  ) &
  local worker_pid=$!

  tail -f "$logfile" &
  local tail_pid=$!

  wait "$worker_pid" 2>/dev/null || true
  kill "$tail_pid" 2>/dev/null || true
  wait "$tail_pid" 2>/dev/null || true

  echo "------------------------------------------------------------------"
  echo "Job finished: $desc"
  echo "Full log stored at: $logfile"
}

schedule_options_menu() {
  echo
  echo "Schedule options:"
  echo "  1) Add a day to the schedule"
  echo "  2) Add a week to the schedule"
  echo "  3) Add a month to the schedule"
  echo "  0) Back / cancel"
  echo

  read -rp "Enter choice [0-3]: " schoice
  local desc=""
  local cmds=()

  case "$schoice" in
    1)
      desc="Add a day to the schedule"
      cmds=("python3 station_42.py -d")
      ;;
    2)
      desc="Add a week to the schedule"
      cmds=("python3 station_42.py -w")
      ;;
    3)
      desc="Add a month to the schedule"
      cmds=("python3 station_42.py -m")
      ;;
    0|"")
      echo "Canceled. No changes made."
      return 0
      ;;
    *)
      echo "Invalid choice. No changes made."
      return 1
      ;;
  esac

  echo
  echo "You chose: $desc"
  read -rp "Proceed? [y/N] " confirm
  case "${confirm:-N}" in
    y|Y|yes|YES)
      if ! repair_runtime_permissions; then
        echo "Cannot continue until runtime permissions are corrected."
        return 1
      fi
      run_in_background "$desc" "${cmds[@]}"
      ;;
    *)
      echo "Canceled. No changes made."
      ;;
  esac
}

# ---- startup checks ----

check_usb_mount
check_usb_dirs
ensure_symlink "$PROJECT_DIR/confs"   "$USB_CONFS"   "Config (confs)"
ensure_symlink "$PROJECT_DIR/catalog" "$USB_CATALOG" "Catalog"
ensure_symlink "$PROJECT_DIR/scripts" "$USB_SCRIPTS" "Scripts"
ensure_symlink "$OSD_LINK" "$CUSTOM_OSD" "OSD settings"

echo
echo "Using project directory:"
echo "  $PROJECT_DIR"
echo

cd "$PROJECT_DIR"

refresh_version_info
show_version_info
echo

if ! command -v python3 >/dev/null 2>&1; then
  echo "Error: python3 not found in PATH."
  exit 1
fi

if [ "$SYMLINK_ISSUE" -eq 1 ]; then
  echo "NOTE: Symlink issues were detected. It is recommended to use option 6 to repair them."
  echo
fi

echo "What would you like to do?"
echo "  1) Scan new files and rebuild catalog"
echo "  2) Schedule options (add day / week / month)"
echo "  3) Show schedule for all channels"
echo "  4) Scan total runtime for all channel videos"
echo "  5) Delete all schedules (advanced / destructive)"
echo "  6) Update FieldStation42 and fix AnalogTV symlinks"
echo "  7) Remote control options"
echo "  8) Join new Wi-Fi network"
echo "  9) Reboot AnalogTV"
echo "  0) Cancel / exit"
echo

read -rp "Enter choice [0-9]: " choice

ACTION_DESC=""
COMMANDS=()
RUN_IN_BACKGROUND=1   # default: use run_in_background, except where overridden

case "$choice" in
  1)
    ACTION_DESC="Scan new files and rebuild catalog"
    COMMANDS=(
      "python3 station_42.py --rebuild_catalog"
      "python3 station_42.py -m"
    )
    ;;
  2)
    schedule_options_menu
    exit 0
    ;;
  3)
    ACTION_DESC="Show schedule for all channels"
    COMMANDS=("python3 station_42.py --schedule")
    RUN_IN_BACKGROUND=0
    ;;
  4)
    ACTION_DESC="Scan total runtime for all channel videos"
    COMMANDS=("runtime_report")
    RUN_IN_BACKGROUND=0
    ;;
  5)
    echo
    echo "WARNING: This will DELETE ALL SCHEDULES."
    echo "  - This cannot be undone."
    echo "  - With no prebuilt schedules, channel changes may take longer."
    echo
    read -rp "Are you sure you want to delete ALL schedules? [y/N] " really
    case "${really:-N}" in
      y|Y|yes|YES)
        read -rp "After deleting, automatically add a month to all schedules? [y/N] " addmonth
        case "${addmonth:-N}" in
          y|Y|yes|YES)
            ACTION_DESC="Delete all schedules, then add a month"
            COMMANDS=(
              "python3 station_42.py --delete_schedules"
              "python3 station_42.py -m"
            )
            ;;
          *)
            ACTION_DESC="Delete all schedules (no automatic month added)"
            COMMANDS=("python3 station_42.py --delete_schedules")
            ;;
        esac
        ;;
      *)
        echo "Canceled. No changes made."
        exit 0
        ;;
    esac
    ;;
  6)
    update_fieldstation42_and_fix_symlinks
    exit 0
    ;;
  7)
    ACTION_DESC="Remote control options"
    COMMANDS=("program_remote")
    RUN_IN_BACKGROUND=0
    ;;
  8)
    ACTION_DESC="Join new Wi-Fi network"
    COMMANDS=("wifi_setup")
    RUN_IN_BACKGROUND=0
    ;;
  9)
    echo
    echo "Rebooting will stop playback and restart the system."
    read -rp "Reboot AnalogTV now? [y/N] " rb
    case "${rb:-N}" in
      y|Y|yes|YES)
        echo "Rebooting AnalogTV..."
        sudo reboot
        exit 0
        ;;
      *)
        echo "Canceled. No changes made."
        exit 0
        ;;
    esac
    ;;
  0|"")
    echo "Canceled. No changes made."
    exit 0
    ;;
  *)
    echo "Invalid choice. Exiting without doing anything."
    exit 1
    ;;
esac

if [ "${#COMMANDS[@]}" -eq 0 ]; then
  echo "No commands to run. Exiting."
  exit 0
fi

echo
echo "You chose: $ACTION_DESC"

if [ "$ACTION_DESC" = "Scan total runtime for all channel videos" ]; then
  echo "Note: This scan can take several minutes, especially if you have a lot of content."
fi

read -rp "Proceed? [y/N] " confirm
case "${confirm:-N}" in
  y|Y|yes|YES)
    if [ "$RUN_IN_BACKGROUND" -eq 0 ]; then
      echo
      for cmd in "${COMMANDS[@]}"; do
        echo "Running: $cmd"
        eval "$cmd"
        echo
      done
      echo "Done."
    else
      if [ "$ACTION_DESC" = "Scan new files and rebuild catalog" ]; then
        if ! repair_runtime_permissions; then
          echo "Cannot rebuild the catalog until runtime permissions are corrected."
          exit 1
        fi
      fi
      run_in_background "$ACTION_DESC" "${COMMANDS[@]}"
    fi

    # After option 1 finishes, offer a reboot
    if [ "$ACTION_DESC" = "Scan new files and rebuild catalog" ]; then
      echo
      read -rp "Reboot AnalogTV now? [y/N] " rb_after
      case "${rb_after:-N}" in
        y|Y|yes|YES)
          echo "Rebooting AnalogTV..."
          sudo reboot
          ;;
        *)
          echo "No reboot selected."
          ;;
      esac
    fi
    ;;
  *)
    echo "Canceled. No changes made."
    exit 0
    ;;
esac
