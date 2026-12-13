#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

DEFAULT_CMDLINE_TOOLS_URL="https://dl.google.com/android/repository/commandlinetools-linux-17093898_latest.zip"
DEFAULT_CMDLINE_TOOLS_SHA256="c71a5ad028f8cd0ed744b0876beb0007f93d082a7ba3e215685bb2b6420da9d3"
SETUP_CHECK_ONLY=0
SETUP_AUTO_YES=0
APT_UPDATED=0
DNF_REFRESHED=0
ZYPPER_REFRESHED=0
PYTHON_BIN=""
SDK_LICENSES_CONFIRMED=0

usage() {
  cat <<'EOF'
Usage: ./emulator.sh <command> [args...]

Commands:
  start | up     Sync AVD config and launch the AVD GUI
  cold-boot      Sync AVD config and launch the AVD ignoring saved quick-boot snapshot
  headless       Sync AVD config and launch the AVD without a GUI window (-no-window)
  stop | down    Shut down the running emulator cleanly
  setup [--check] [-y|--yes]
                 Verify dependencies, install missing tools/SDK/AVD, and sync config
  sync-config    Sync avd/gpu settings from emulator.yaml into AVD config.ini
  status         Show active config, AVD config presence, and ADB devices
  audio          Attach scrcpy audio forwarding to the running emulator
  panel [action] Hide, show, or toggle the emulator side panel (hide|show|toggle)
  install <apk>  Install an APK into the running emulator
  shell          Open an interactive ADB shell
  info           Show key hardware/display settings from AVD config.ini
  -h, --help     Show this help message

Configuration:
  Defaults are loaded from emulator.yaml and overridden by emulator.local.yaml (gitignored).
  Override paths with EMULATOR_CONFIG=/path/to/custom.yaml and EMULATOR_LOCAL_CONFIG=/path/to/local.yaml.
EOF
}

detect_pkg_manager() {
  if command -v apt-get >/dev/null 2>&1; then
    echo "apt"
  elif command -v dnf >/dev/null 2>&1; then
    echo "dnf"
  elif command -v pacman >/dev/null 2>&1; then
    echo "pacman"
  elif command -v zypper >/dev/null 2>&1; then
    echo "zypper"
  else
    echo ""
  fi
}

confirm_action() {
  local prompt="$1"
  local mode="${2:-required}"
  local reply=""
  if [[ "$SETUP_AUTO_YES" -eq 1 ]]; then
    return 0
  fi
  if [[ ! -t 0 ]]; then
    if [[ "$mode" == "optional" ]]; then
      echo "[WARN] Skipping optional action (non-interactive stdin): $prompt" >&2
      return 1
    fi
    echo "Error: non-interactive stdin cannot confirm '$prompt'. Re-run with --yes." >&2
    return 1
  fi
  read -r -p "$prompt [y/N] " reply || return 1
  case "$reply" in
    y|Y|yes|YES)
      return 0
      ;;
    *)
      return 1
      ;;
  esac
}

run_privileged() {
  if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
    "$@"
  elif command -v sudo >/dev/null 2>&1; then
    sudo "$@"
  else
    echo "Error: sudo is required to run: $*" >&2
    return 1
  fi
}

resolve_apt_java_pkg() {
  if command -v apt-cache >/dev/null 2>&1; then
    local candidate
    for candidate in openjdk-21-jre-headless openjdk-17-jre-headless; do
      if apt-cache show "$candidate" >/dev/null 2>&1; then
        echo "$candidate"
        return 0
      fi
    done
  fi
  echo "default-jre-headless"
}

resolve_dnf_java_pkg() {
  local use_priv="${1:-}"
  if command -v dnf >/dev/null 2>&1; then
    local candidate
    for candidate in java-21-openjdk-headless java-17-openjdk-headless java-latest-openjdk-headless; do
      if [[ "$use_priv" == "privileged" ]]; then
        if run_privileged dnf -q info --cacheonly "$candidate" >/dev/null 2>&1; then
          echo "$candidate"
          return 0
        fi
      elif dnf -q info --cacheonly "$candidate" >/dev/null 2>&1; then
        echo "$candidate"
        return 0
      fi
    done
  fi
  echo "java-21-openjdk-headless"
}

resolve_zypper_java_pkg() {
  if command -v zypper >/dev/null 2>&1; then
    local candidate
    for candidate in java-21-openjdk-headless java-17-openjdk-headless; do
      if zypper --non-interactive --no-refresh se -x "$candidate" >/dev/null 2>&1; then
        echo "$candidate"
        return 0
      fi
    done
  fi
  echo "java-21-openjdk-headless"
}

resolve_pacman_java_pkg() {
  if command -v pacman >/dev/null 2>&1; then
    local candidate
    for candidate in jre21-openjdk-headless jre17-openjdk-headless jre-openjdk-headless; do
      if pacman -Si "$candidate" >/dev/null 2>&1; then
        echo "$candidate"
        return 0
      fi
    done
  fi
  echo "jre-openjdk-headless"
}

map_distro_pkgs() {
  local pm="$1"
  shift
  local dep pkg_str pkg existing seen
  local out=()
  for dep in "$@"; do
    case "$pm:$dep" in
      apt:python3|dnf:python3|zypper:python3) pkg_str="python3" ;;
      pacman:python3) pkg_str="python" ;;
      apt:pyyaml) pkg_str="python3-yaml" ;;
      dnf:pyyaml) pkg_str="python3-pyyaml" ;;
      pacman:pyyaml) pkg_str="python-yaml" ;;
      zypper:pyyaml) pkg_str="python3-PyYAML" ;;
      apt:java) pkg_str="$(resolve_apt_java_pkg)" ;;
      dnf:java) pkg_str="$(resolve_dnf_java_pkg)" ;;
      zypper:java) pkg_str="$(resolve_zypper_java_pkg)" ;;
      pacman:java) pkg_str="$(resolve_pacman_java_pkg)" ;;
      *:curl) pkg_str="curl" ;;
      *:unzip) pkg_str="unzip" ;;
      apt:kvm|dnf:kvm|zypper:kvm) pkg_str="qemu-kvm" ;;
      pacman:kvm) pkg_str="qemu-base" ;;
      *:scrcpy) pkg_str="scrcpy" ;;
      apt:x11) pkg_str="x11-utils" ;;
      dnf:x11|zypper:x11) pkg_str="xwininfo xprop" ;;
      pacman:x11) pkg_str="xorg-xwininfo xorg-xprop" ;;
      *) pkg_str="" ;;
    esac
    for pkg in $pkg_str; do
      seen=0
      for existing in "${out[@]+"${out[@]}"}"; do
        if [[ "$existing" == "$pkg" ]]; then
          seen=1
          break
        fi
      done
      if [[ "$seen" -eq 0 ]]; then
        out+=("$pkg")
      fi
    done
  done
  if [[ "${#out[@]}" -gt 0 ]]; then
    printf '%s\n' "${out[@]}"
  fi
}

install_distro_pkgs() {
  local pm="$1"
  local mode="$2"
  local label="$3"
  shift 3
  local pkgs=("$@")
  if [[ "${#pkgs[@]}" -eq 0 ]]; then
    return 0
  fi
  echo "Pending $label ($pm): ${pkgs[*]}"
  if ! confirm_action "Install $label using $pm?" "$mode"; then
    return 1
  fi
  case "$pm" in
    apt)
      if [[ "$APT_UPDATED" -eq 0 ]]; then
        run_privileged apt-get update || return 1
        APT_UPDATED=1
        local idx resolved_java=""
        for idx in "${!pkgs[@]}"; do
          if [[ "${pkgs[$idx]}" == "default-jre-headless" ]]; then
            resolved_java="$(resolve_apt_java_pkg)"
            if [[ -n "$resolved_java" && "$resolved_java" != "default-jre-headless" ]]; then
              echo "Resolved apt Java package after apt-get update: $resolved_java"
              pkgs[$idx]="$resolved_java"
            fi
          fi
        done
      fi
      run_privileged apt-get install -y "${pkgs[@]}"
      ;;
    dnf)
      local idx resolved_java=""
      for idx in "${!pkgs[@]}"; do
        if [[ "${pkgs[$idx]}" == "java-21-openjdk-headless" ]] && ! dnf -q info --cacheonly java-21-openjdk-headless >/dev/null 2>&1; then
          if [[ "$DNF_REFRESHED" -eq 0 ]]; then
            run_privileged dnf -q makecache || true
            DNF_REFRESHED=1
          fi
          resolved_java="$(resolve_dnf_java_pkg privileged)"
          if [[ -n "$resolved_java" && "$resolved_java" != "java-21-openjdk-headless" ]]; then
            echo "Resolved dnf Java package after metadata refresh: $resolved_java"
            pkgs[$idx]="$resolved_java"
          fi
        fi
      done
      run_privileged dnf install -y "${pkgs[@]}"
      ;;
    pacman)
      local rc=0
      run_privileged pacman -S --needed --noconfirm "${pkgs[@]}" || rc=$?
      if [[ "$rc" -ne 0 ]]; then
        echo "Hint: if pacman failed to download packages due to an outdated sync database, run 'sudo pacman -Syu' and retry." >&2
        return "$rc"
      fi
      ;;
    zypper)
      local idx resolved_java=""
      for idx in "${!pkgs[@]}"; do
        if [[ "${pkgs[$idx]}" == "java-21-openjdk-headless" ]] && ! zypper --non-interactive --no-refresh se -x java-21-openjdk-headless >/dev/null 2>&1; then
          if [[ "$ZYPPER_REFRESHED" -eq 0 ]]; then
            run_privileged zypper --non-interactive refresh || true
            ZYPPER_REFRESHED=1
          fi
          resolved_java="$(resolve_zypper_java_pkg)"
          if [[ -n "$resolved_java" && "$resolved_java" != "java-21-openjdk-headless" ]]; then
            echo "Resolved zypper Java package after metadata refresh: $resolved_java"
            pkgs[$idx]="$resolved_java"
          fi
        fi
      done
      run_privileged zypper --non-interactive install "${pkgs[@]}"
      ;;
    *)
      echo "Error: unsupported package manager '$pm'." >&2
      return 1
      ;;
  esac
}

parse_setup_args() {
  local arg
  for arg in "$@"; do
    case "$arg" in
      --check)
        SETUP_CHECK_ONLY=1
        ;;
      -y|--yes)
        SETUP_AUTO_YES=1
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        echo "Error: unknown setup option '$arg'. Usage: ./emulator.sh setup [--check] [-y|--yes]" >&2
        exit 1
        ;;
    esac
  done
  if [[ "$SETUP_CHECK_ONLY" -eq 1 && "$SETUP_AUTO_YES" -eq 1 ]]; then
    echo "Error: --check and --yes cannot be used together." >&2
    exit 1
  fi
}

find_python_with_yaml() {
  local candidate path_py
  path_py="$(command -v python3 || true)"
  for candidate in "$path_py" "/usr/bin/python3"; do
    [[ -n "$candidate" && -x "$candidate" ]] || continue
    if "$candidate" -c "import yaml" >/dev/null 2>&1; then
      echo "$candidate"
      return 0
    fi
  done
  return 0
}

resolve_python_bin() {
  local py
  py="$(find_python_with_yaml)"
  if [[ -n "$py" ]]; then
    PYTHON_BIN="$py"
    return 0
  fi
  py="$(command -v python3 || true)"
  if [[ -z "$py" && -x /usr/bin/python3 ]]; then
    py="/usr/bin/python3"
  fi
  PYTHON_BIN="$py"
}

bootstrap_python_yaml() {
  PYTHON_BIN="$(find_python_with_yaml)"
  if [[ -n "$PYTHON_BIN" ]]; then
    return 0
  fi

  local missing_deps=()
  if ! command -v python3 >/dev/null 2>&1 && [[ ! -x /usr/bin/python3 ]]; then
    missing_deps+=("python3")
  fi
  missing_deps+=("pyyaml")

  local pm
  pm="$(detect_pkg_manager)"
  if [[ -z "$pm" ]]; then
    echo "Error: python3 and PyYAML are required, and no supported package manager (apt, dnf, pacman, zypper) was found." >&2
    exit 1
  fi

  local pkgs=()
  mapfile -t pkgs < <(map_distro_pkgs "$pm" "${missing_deps[@]}")
  if ! install_distro_pkgs "$pm" required "Python 3 / PyYAML bootstrap" "${pkgs[@]}"; then
    echo "Error: Python 3 and PyYAML are required to continue setup." >&2
    exit 1
  fi
  PYTHON_BIN="$(find_python_with_yaml)"
  if [[ -z "$PYTHON_BIN" ]]; then
    echo "Error: python3 or PyYAML is still unavailable after installation. If using a virtualenv/pyenv/conda environment, install PyYAML there or deactivate it." >&2
    exit 1
  fi
}

resolve_python_bin

EARLY_CMD="${1:-}"
case "$EARLY_CMD" in
  -h|--help|"")
    usage
    exit 0
    ;;
  setup)
    parse_setup_args "${@:2}"
    if [[ "$SETUP_CHECK_ONLY" -eq 1 ]]; then
      missing_py=0
      if [[ -z "$PYTHON_BIN" || ! -x "$PYTHON_BIN" ]]; then
        echo "[MISSING] Python 3"
        missing_py=1
      elif ! "$PYTHON_BIN" -c "import yaml" >/dev/null 2>&1; then
        echo "[MISSING] PyYAML"
        missing_py=1
      fi
      if [[ "$missing_py" -eq 1 ]]; then
        echo "Missing required components. Run ./emulator.sh setup to install/create them." >&2
        exit 1
      fi
    else
      bootstrap_python_yaml
    fi
    ;;
esac

if [[ -n "${EMULATOR_CONFIG:-}" ]]; then
  EMULATOR_CONFIG_EXPLICIT=1
else
  EMULATOR_CONFIG_EXPLICIT=0
  EMULATOR_CONFIG="$SCRIPT_DIR/emulator.yaml"
fi

if [[ "$EMULATOR_CONFIG_EXPLICIT" -eq 1 && ! -f "$EMULATOR_CONFIG" ]]; then
  echo "Error: config file not found at $EMULATOR_CONFIG." >&2
  exit 1
fi

if [[ -n "${EMULATOR_LOCAL_CONFIG:-}" ]]; then
  EMULATOR_LOCAL_CONFIG_EXPLICIT=1
  if [[ ! -f "$EMULATOR_LOCAL_CONFIG" ]]; then
    echo "Error: local config file not found at $EMULATOR_LOCAL_CONFIG." >&2
    exit 1
  fi
elif [[ "$EMULATOR_CONFIG_EXPLICIT" -eq 0 ]]; then
  EMULATOR_LOCAL_CONFIG_EXPLICIT=0
  EMULATOR_LOCAL_CONFIG="$SCRIPT_DIR/emulator.local.yaml"
else
  EMULATOR_LOCAL_CONFIG_EXPLICIT=0
  EMULATOR_LOCAL_CONFIG=""
fi

load_config() {
  if [[ -z "$PYTHON_BIN" || ! -x "$PYTHON_BIN" ]]; then
    echo "Error: python3 is required to load configuration." >&2
    return 1
  fi

  "$PYTHON_BIN" - "$EMULATOR_CONFIG" "$EMULATOR_CONFIG_EXPLICIT" "$EMULATOR_LOCAL_CONFIG" "$EMULATOR_LOCAL_CONFIG_EXPLICIT" <<'PY'
import os
import re
import sys

config_path = sys.argv[1]
explicit = sys.argv[2] == "1"
local_path = sys.argv[3]
local_explicit = sys.argv[4] == "1"

DEFAULTS = {
    "sdk_root": "~/Android/Sdk",
    "avd_name": "gaming_android16",
    "avd_system_image": "system-images;android-36;google_apis_playstore;x86_64",
    "avd_device": "pixel_7_pro",
    "gpu_mode": "host",
    "gpu_features": [
        "Vulkan",
        "GuestAngle",
        "VulkanAllocateHostMemory",
        "-VulkanBatchedDescriptorSetUpdate",
        "-VulkanQueueSubmitWithCommands",
    ],
    "gpu_gui_features": ["VulkanNativeSwapchain"],
    "flags": [
        "-no-snapshot",
        "-no-boot-anim",
        "-no-metrics",
        "-netdelay",
        "none",
        "-netspeed",
        "full",
    ],
    "use_scrcpy": True,
    "scrcpy_bin": "",
    "audio_args": ["--audio-codec=raw", "--audio-buffer=50"],
    "hide_panel": True,
    "qt_platform": "xcb",
    "qt_accessibility": "0",
}


AVD_NAME_RE = re.compile(r"\A[A-Za-z0-9][A-Za-z0-9._-]*\Z")
INI_KEY_RE = re.compile(r"\A[^#;=\s\x00-\x1f\x7f]+\Z")


def fail(msg, path=config_path):
    print(f"Error in config ({path}): {msg}", file=sys.stderr)
    sys.exit(1)


def deep_merge(base, override):
    result = dict(base)
    for k, v in override.items():
        if k in result and isinstance(result[k], dict) and isinstance(v, dict):
            result[k] = deep_merge(result[k], v)
        else:
            result[k] = v
    return result


def load_yaml_file(path, is_explicit):
    if not path or not os.path.isfile(path):
        if is_explicit:
            fail("config file does not exist.", path)
        return {}
    try:
        import yaml
    except ImportError as exc:
        fail(
            f"PyYAML is required to parse YAML config ({exc}). "
            "Install it with: sudo apt install python3-yaml (or pip install pyyaml).",
            path,
        )
    try:
        with open(path, "r", encoding="utf-8") as fh:
            loaded = yaml.safe_load(fh)
    except Exception as exc:
        fail(f"failed to parse YAML: {exc}", path)
    if loaded is None:
        return {}
    if not isinstance(loaded, dict):
        fail("top-level YAML value must be a mapping.", path)
    return loaded


def is_pos_int(val):
    return isinstance(val, int) and not isinstance(val, bool) and val > 0


def parse_bool_env(name, raw):
    norm = raw.strip().lower()
    if norm in ("1", "true", "yes", "on"):
        return True
    if norm in ("0", "false", "no", "off"):
        return False
    fail(f"invalid boolean value '{raw}' for environment variable {name}.")


def reject_nul(val, name):
    if "\x00" in val:
        fail(f"'{name}' must not contain NUL bytes.")


def reject_newlines(val, name):
    if "\n" in val or "\r" in val or "\x00" in val:
        fail(f"'{name}' must not contain newlines or NUL bytes.")


def validate_avd_name(val, name):
    expect_str(val, name)
    reject_newlines(val, name)
    if not AVD_NAME_RE.fullmatch(val):
        fail(f"'{name}' must match {AVD_NAME_RE.pattern} (got '{val}').")
    return val


def validate_system_image(val, name):
    expect_str(val, name)
    reject_newlines(val, name)
    if "/" in val or "\\" in val or ".." in val:
        fail(f"'{name}' must not contain '/', '\\', or '..'.")
    return val


def expect_dict(val, name):
    if val is None:
        return {}
    if not isinstance(val, dict):
        fail(f"'{name}' must be a mapping.")
    return val


def expect_str(val, name, allow_empty=False):
    if not isinstance(val, str):
        fail(f"'{name}' must be a string.")
    reject_nul(val, name)
    if not allow_empty and not val.strip():
        fail(f"'{name}' must be a non-empty string.")
    return val


def expect_str_list(val, name, allow_scalar=False):
    if val is None:
        return []
    if not isinstance(val, list):
        fail(f"'{name}' must be a list.")
    out = []
    for idx, item in enumerate(val):
        if allow_scalar:
            if isinstance(item, bool) or item is None or isinstance(item, (dict, list)):
                fail(f"'{name}[{idx}]' must be a string or number.")
            s = str(item)
            reject_nul(s, f"{name}[{idx}]")
        else:
            if not isinstance(item, str) or not item:
                fail(f"'{name}[{idx}]' must be a non-empty string.")
            s = item
            reject_nul(s, f"{name}[{idx}]")
        out.append(s)
    return out


def validate_avd_section(avd):
    if "system_image" in avd and avd["system_image"] is not None:
        validate_system_image(avd["system_image"], "avd.system_image")

    if "device" in avd and avd["device"] is not None:
        expect_str(avd["device"], "avd.device")

    for field in ("cores", "ram_mb", "heap_mb"):
        if field in avd and avd[field] is not None and not is_pos_int(avd[field]):
            fail(f"'avd.{field}' must be a positive integer.")

    if "storage" in avd and avd["storage"] is not None:
        storage = avd["storage"]
        if isinstance(storage, bool) or not isinstance(storage, (str, int)):
            fail("'avd.storage' must be a string or positive integer.")
        if isinstance(storage, int) and storage <= 0:
            fail("'avd.storage' must be positive.")
        if isinstance(storage, str):
            reject_newlines(storage, "avd.storage")
            if not storage.strip():
                fail("'avd.storage' must not be empty.")

    if "display" in avd and avd["display"] is not None:
        display = expect_dict(avd["display"], "avd.display")
        for field in ("width", "height", "density", "vsync"):
            if field in display and display[field] is not None and not is_pos_int(display[field]):
                fail(f"'avd.display.{field}' must be a positive integer.")

    if "show_device_frame" in avd and avd["show_device_frame"] is not None:
        if not isinstance(avd["show_device_frame"], bool):
            fail("'avd.show_device_frame' must be a boolean.")

    if "extra" in avd and avd["extra"] is not None:
        extra = expect_dict(avd["extra"], "avd.extra")
        for k, v in extra.items():
            if not isinstance(k, str) or not INI_KEY_RE.fullmatch(k):
                fail(f"'avd.extra' key '{k}' is invalid (must not be empty or contain '#', ';', '=', whitespace, or control chars).")
            if v is not None:
                if isinstance(v, (dict, list)):
                    fail(f"'avd.extra.{k}' must be a scalar value.")
                reject_newlines(str(v), f"avd.extra.{k}")


base_data = load_yaml_file(config_path, explicit)
local_data = load_yaml_file(local_path, local_explicit)
data = deep_merge(base_data, local_data)

sdk_root = DEFAULTS["sdk_root"]
if "sdk_root" in data and data["sdk_root"] is not None:
    sdk_root = expect_str(data["sdk_root"], "sdk_root")

avd_name = DEFAULTS["avd_name"]
if "avd_name" in data and data["avd_name"] is not None:
    avd_name = validate_avd_name(data["avd_name"], "avd_name")

avd_cfg = {}
if "avd" in data and data["avd"] is not None:
    avd_cfg = expect_dict(data["avd"], "avd")
    validate_avd_section(avd_cfg)

avd_system_image = DEFAULTS["avd_system_image"]
if "system_image" in avd_cfg and avd_cfg["system_image"] is not None:
    avd_system_image = avd_cfg["system_image"]

avd_device = DEFAULTS["avd_device"]
if "device" in avd_cfg and avd_cfg["device"] is not None:
    avd_device = avd_cfg["device"]

gpu = expect_dict(data.get("gpu"), "gpu") if "gpu" in data else {}
if "mode" in gpu:
    raw_gpu_mode = gpu["mode"]
    if raw_gpu_mode is None:
        gpu_mode = None
    elif raw_gpu_mode is False:
        # PyYAML (YAML 1.1) parses unquoted `off` as boolean False.
        gpu_mode = "off"
    else:
        gpu_mode = expect_str(raw_gpu_mode, "gpu.mode", allow_empty=True)
        if gpu_mode:
            reject_newlines(gpu_mode, "gpu.mode")
else:
    gpu_mode = DEFAULTS["gpu_mode"]

if "features" in gpu:
    gpu_features = expect_str_list(gpu["features"], "gpu.features")
else:
    gpu_features = list(DEFAULTS["gpu_features"])

if "gui_features" in gpu:
    gpu_gui_features = expect_str_list(gpu["gui_features"], "gpu.gui_features")
else:
    gpu_gui_features = list(DEFAULTS["gpu_gui_features"])

if "flags" in data:
    flags = expect_str_list(data["flags"], "flags", allow_scalar=True)
else:
    flags = list(DEFAULTS["flags"])

audio = expect_dict(data.get("audio"), "audio") if "audio" in data else {}
if "use_scrcpy" in audio and audio["use_scrcpy"] is not None:
    if not isinstance(audio["use_scrcpy"], bool):
        fail("'audio.use_scrcpy' must be a boolean.")
    use_scrcpy = audio["use_scrcpy"]
else:
    use_scrcpy = DEFAULTS["use_scrcpy"]

if "scrcpy_bin" in audio and audio["scrcpy_bin"] is not None:
    scrcpy_bin = expect_str(audio["scrcpy_bin"], "audio.scrcpy_bin", allow_empty=True)
else:
    scrcpy_bin = DEFAULTS["scrcpy_bin"]

if "args" in audio:
    audio_args = expect_str_list(audio["args"], "audio.args", allow_scalar=True)
else:
    audio_args = list(DEFAULTS["audio_args"])

ui = expect_dict(data.get("ui"), "ui") if "ui" in data else {}
if "hide_panel" in ui and ui["hide_panel"] is not None:
    if not isinstance(ui["hide_panel"], bool):
        fail("'ui.hide_panel' must be a boolean.")
    hide_panel = ui["hide_panel"]
else:
    hide_panel = DEFAULTS["hide_panel"]

if "qt_platform" in ui and ui["qt_platform"] is not None:
    qt_platform = expect_str(ui["qt_platform"], "ui.qt_platform")
else:
    qt_platform = DEFAULTS["qt_platform"]

if "qt_accessibility" in ui and ui["qt_accessibility"] is not None:
    qa = ui["qt_accessibility"]
    if isinstance(qa, bool):
        qt_accessibility = "1" if qa else "0"
    elif isinstance(qa, int):
        qt_accessibility = str(qa)
    elif isinstance(qa, str):
        reject_nul(qa, "ui.qt_accessibility")
        if not qa.strip():
            fail("'ui.qt_accessibility' must be an integer, boolean, or non-empty string.")
        qt_accessibility = qa
    else:
        fail("'ui.qt_accessibility' must be an integer, boolean, or non-empty string.")
else:
    qt_accessibility = DEFAULTS["qt_accessibility"]

# Apply environment overrides (env > yaml > default)
if os.environ.get("ANDROID_SDK_ROOT"):
    sdk_root = os.environ["ANDROID_SDK_ROOT"]
    reject_nul(sdk_root, "ANDROID_SDK_ROOT")
sdk_root = os.path.expanduser(os.path.expandvars(sdk_root))

if os.environ.get("ANDROID_AVD_NAME"):
    avd_name = validate_avd_name(os.environ["ANDROID_AVD_NAME"], "ANDROID_AVD_NAME")

if os.environ.get("SCRCPY_BIN"):
    scrcpy_bin = os.environ["SCRCPY_BIN"]
    reject_nul(scrcpy_bin, "SCRCPY_BIN")
if scrcpy_bin:
    scrcpy_bin = os.path.expanduser(os.path.expandvars(scrcpy_bin))

if os.environ.get("USE_SCRCPY_AUDIO"):
    use_scrcpy = parse_bool_env("USE_SCRCPY_AUDIO", os.environ["USE_SCRCPY_AUDIO"])

if os.environ.get("HIDE_EMULATOR_PANEL"):
    hide_panel = parse_bool_env("HIDE_EMULATOR_PANEL", os.environ["HIDE_EMULATOR_PANEL"])

if os.environ.get("QT_QPA_PLATFORM"):
    qt_platform = os.environ["QT_QPA_PLATFORM"]
    reject_nul(qt_platform, "QT_QPA_PLATFORM")

if os.environ.get("QT_ACCESSIBILITY"):
    qt_accessibility = os.environ["QT_ACCESSIBILITY"]
    reject_nul(qt_accessibility, "QT_ACCESSIBILITY")

common_flags = ["-avd", avd_name]
if gpu_mode:
    common_flags.extend(["-gpu", gpu_mode])
for feat in gpu_features:
    common_flags.extend(["-feature", feat])
common_flags.extend(flags)

gui_flags = []
for feat in gpu_gui_features:
    gui_flags.extend(["-feature", feat])

scrcpy_audio_args = ["--no-window", "--no-video", "--no-control", *audio_args]


def emit_scalar(key, val):
    reject_nul(key, "config key")
    reject_nul(val, key)
    sys.stdout.write(f"S\0{key}\0{val}\0")


def emit_array(key, items):
    reject_nul(key, "config key")
    for idx, item in enumerate(items):
        reject_nul(item, f"{key}[{idx}]")
        sys.stdout.write(f"A\0{key}\0{item}\0")


emit_scalar("ANDROID_SDK_ROOT", sdk_root)
emit_scalar("AVD_NAME", avd_name)
emit_scalar("AVD_SYSTEM_IMAGE", avd_system_image)
emit_scalar("AVD_DEVICE", avd_device)
emit_scalar("SCRCPY_BIN_CFG", scrcpy_bin)
emit_scalar("USE_SCRCPY_AUDIO", "1" if use_scrcpy else "0")
emit_scalar("HIDE_EMULATOR_PANEL", "1" if hide_panel else "0")
emit_scalar("QT_QPA_PLATFORM", qt_platform)
emit_scalar("QT_ACCESSIBILITY", qt_accessibility)
emit_array("COMMON_FLAGS", common_flags)
emit_array("GUI_FLAGS", gui_flags)
emit_array("SCRCPY_AUDIO_ARGS", scrcpy_audio_args)
sys.stdout.write("END\0")
PY
}

AVD_NAME=""
AVD_SYSTEM_IMAGE=""
AVD_DEVICE=""
SCRCPY_BIN_CFG=""
COMMON_FLAGS=()
GUI_FLAGS=()
SCRCPY_AUDIO_ARGS=()

load_config_into_env() {
  local kind="" key="" val="" got_end=0 py_pid=0 py_status=0

  while IFS= read -r -d '' kind; do
    if [[ "$kind" == "END" ]]; then
      got_end=1
      break
    fi
    IFS= read -r -d '' key || return 1
    IFS= read -r -d '' val || return 1
    case "$kind:$key" in
      S:ANDROID_SDK_ROOT) ANDROID_SDK_ROOT="$val" ;;
      S:AVD_NAME) AVD_NAME="$val" ;;
      S:AVD_SYSTEM_IMAGE) AVD_SYSTEM_IMAGE="$val" ;;
      S:AVD_DEVICE) AVD_DEVICE="$val" ;;
      S:SCRCPY_BIN_CFG) SCRCPY_BIN_CFG="$val" ;;
      S:USE_SCRCPY_AUDIO) USE_SCRCPY_AUDIO="$val" ;;
      S:HIDE_EMULATOR_PANEL) HIDE_EMULATOR_PANEL="$val" ;;
      S:QT_QPA_PLATFORM) QT_QPA_PLATFORM="$val" ;;
      S:QT_ACCESSIBILITY) QT_ACCESSIBILITY="$val" ;;
      A:COMMON_FLAGS) COMMON_FLAGS+=("$val") ;;
      A:GUI_FLAGS) GUI_FLAGS+=("$val") ;;
      A:SCRCPY_AUDIO_ARGS) SCRCPY_AUDIO_ARGS+=("$val") ;;
      *)
        echo "Error: unexpected config key '$kind:$key'." >&2
        return 1
        ;;
    esac
  done < <(load_config)
  py_pid=$!
  wait "$py_pid" || py_status=$?
  if [[ "$py_status" -ne 0 || "$got_end" -ne 1 ]]; then
    return 1
  fi
}

load_config_into_env || exit 1

EMULATOR_BIN="$ANDROID_SDK_ROOT/emulator/emulator"
ADB_BIN="$ANDROID_SDK_ROOT/platform-tools/adb"
AVD_CONFIG="$HOME/.android/avd/${AVD_NAME}.avd/config.ini"
if [[ -n "$SCRCPY_BIN_CFG" ]]; then
  SCRCPY_BIN="$SCRCPY_BIN_CFG"
else
  SCRCPY_BIN="$(command -v scrcpy || true)"
fi

export ANDROID_SDK_ROOT
export ANDROID_HOME="$ANDROID_SDK_ROOT"
export QT_QPA_PLATFORM
export QT_ACCESSIBILITY

require_emulator_bin() {
  if [[ ! -x "$EMULATOR_BIN" ]]; then
    echo "Error: emulator binary not found at $EMULATOR_BIN. Run ./emulator.sh setup to install SDK components." >&2
    exit 1
  fi
}

require_adb_bin() {
  if [[ ! -x "$ADB_BIN" ]]; then
    echo "Error: adb binary not found at $ADB_BIN. Run ./emulator.sh setup to install SDK components." >&2
    exit 1
  fi
}

find_running_serial() {
  "$ADB_BIN" devices 2>/dev/null | awk '/^emulator-[0-9]+[[:space:]]+device$/ {print $1; exit}'
}

require_running_serial() {
  local serial
  serial="$(find_running_serial)"
  if [[ -z "$serial" ]]; then
    echo "Error: no running Android Emulator detected via adb." >&2
    exit 1
  fi
  echo "$serial"
}

find_sdk_tool() {
  local tool="$1"
  local candidate
  candidate="$ANDROID_SDK_ROOT/cmdline-tools/latest/bin/$tool"
  if [[ -x "$candidate" ]]; then
    echo "$candidate"
    return 0
  fi

  local matches=()
  shopt -s nullglob
  matches=("$ANDROID_SDK_ROOT"/cmdline-tools/*/bin/"$tool")
  shopt -u nullglob
  if [[ "${#matches[@]}" -gt 0 ]]; then
    while IFS= read -r candidate; do
      if [[ -x "$candidate" ]]; then
        echo "$candidate"
        return 0
      fi
    done < <(printf '%s\n' "${matches[@]}" | sort -r)
  fi

  command -v "$tool" || true
}

get_java_major_version() {
  local java_bin="$1"
  local line major
  while IFS= read -r line; do
    if [[ "$line" =~ version[[:space:]]+\"([0-9]+)(\.([0-9]+))? ]]; then
      major="${BASH_REMATCH[1]}"
      if [[ "$major" == "1" && -n "${BASH_REMATCH[3]:-}" ]]; then
        major="${BASH_REMATCH[3]}"
      fi
      echo "$major"
      return 0
    fi
  done < <("$java_bin" -version 2>&1 || true)
}

find_java_17() {
  local candidates=()
  local path_java jvm_java resolved major seen existing
  local seen_resolved=()

  if [[ -n "${JAVA_HOME:-}" ]]; then
    candidates+=("${JAVA_HOME}/bin/java")
  fi
  path_java="$(command -v java || true)"
  if [[ -n "$path_java" ]]; then
    candidates+=("$path_java")
  fi
  while IFS= read -r jvm_java; do
    [[ -n "$jvm_java" ]] && candidates+=("$jvm_java")
  done < <(
    shopt -s nullglob
    for jvm_java in /usr/lib/jvm/*/bin/java /usr/lib64/jvm/*/bin/java; do
      printf '%s\n' "$jvm_java"
    done | sort -Vr
  )

  for jvm_java in "${candidates[@]+"${candidates[@]}"}"; do
    [[ -x "$jvm_java" ]] || continue
    resolved="$(readlink -f "$jvm_java" 2>/dev/null || echo "$jvm_java")"
    seen=0
    for existing in "${seen_resolved[@]+"${seen_resolved[@]}"}"; do
      if [[ "$existing" == "$resolved" ]]; then
        seen=1
        break
      fi
    done
    [[ "$seen" -eq 1 ]] && continue
    seen_resolved+=("$resolved")
    major="$(get_java_major_version "$jvm_java")"
    if [[ -n "$major" && "$major" -ge 17 ]]; then
      echo "$jvm_java"
      return 0
    fi
  done
  return 0
}

derive_java_home() {
  local java_bin="$1"
  local resolved candidate_home
  resolved="$(readlink -f "$java_bin" 2>/dev/null || echo "$java_bin")"
  candidate_home="$(dirname "$(dirname "$resolved")")"
  if [[ -x "$candidate_home/bin/java" ]]; then
    echo "$candidate_home"
  fi
}

run_with_java_17() {
  local java_bin="$1"
  local java_home="$2"
  shift 2
  if [[ -n "$java_home" ]]; then
    JAVA_HOME="$java_home" "$@"
  elif [[ -n "$java_bin" ]]; then
    env -u JAVA_HOME PATH="$(dirname "$java_bin"):$PATH" "$@"
  else
    "$@"
  fi
}

require_java_17() {
  local java_bin="$1"
  local tool_name="$2"
  local java_major=""
  if [[ -n "$java_bin" && -x "$java_bin" ]]; then
    java_major="$(get_java_major_version "$java_bin")"
  fi
  if [[ -z "$java_bin" || ! -x "$java_bin" || -z "$java_major" || "$java_major" -lt 17 ]]; then
    echo "Error: Java 17+ is required to run $tool_name." >&2
    return 1
  fi
}

get_scrcpy_version() {
  local scrcpy_bin="$1"
  local raw
  raw="$("$scrcpy_bin" --version 2>/dev/null | head -n 1 || true)"
  if [[ "$raw" =~ ([0-9]+(\.[0-9]+)+) ]]; then
    echo "${BASH_REMATCH[1]}"
  fi
}

install_cmdline_tools() {
  local url="${ANDROID_CMDLINE_TOOLS_URL:-$DEFAULT_CMDLINE_TOOLS_URL}"
  local expected_sha256=""
  if [[ -n "${ANDROID_CMDLINE_TOOLS_SHA256:-}" ]]; then
    expected_sha256="$ANDROID_CMDLINE_TOOLS_SHA256"
  elif [[ "$url" == "$DEFAULT_CMDLINE_TOOLS_URL" ]]; then
    expected_sha256="$DEFAULT_CMDLINE_TOOLS_SHA256"
  else
    echo "Warning: custom ANDROID_CMDLINE_TOOLS_URL provided without ANDROID_CMDLINE_TOOLS_SHA256; skipping checksum verification." >&2
  fi

  if ! confirm_action "Download Android SDK command-line tools to $ANDROID_SDK_ROOT/cmdline-tools/latest?"; then
    echo "Error: Android SDK command-line tools are required to continue setup." >&2
    return 1
  fi

  (
    local tmp_dir="" stage_dir="" backup_dir="" zip_path="" actual_sha256=""
    cleanup_cmdline_stage() {
      if [[ -n "$backup_dir" && ( -e "$backup_dir" || -L "$backup_dir" ) && ! -e "$ANDROID_SDK_ROOT/cmdline-tools/latest" && ! -L "$ANDROID_SDK_ROOT/cmdline-tools/latest" ]]; then
        if mv "$backup_dir" "$ANDROID_SDK_ROOT/cmdline-tools/latest" 2>/dev/null; then
          backup_dir=""
        fi
      fi
      rm -rf ${tmp_dir:+"$tmp_dir"} ${stage_dir:+"$stage_dir"} ${backup_dir:+"$backup_dir"}
    }
    trap cleanup_cmdline_stage EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    tmp_dir="$(mktemp -d)"
    zip_path="$tmp_dir/cmdline-tools.zip"

    echo "Downloading Android SDK command-line tools..."
    if command -v curl >/dev/null 2>&1; then
      if ! curl -fSL -o "$zip_path" "$url"; then
        echo "Error: failed to download cmdline-tools from $url." >&2
        exit 1
      fi
    elif command -v wget >/dev/null 2>&1; then
      if ! wget -O "$zip_path" "$url"; then
        echo "Error: failed to download cmdline-tools from $url." >&2
        exit 1
      fi
    else
      echo "Error: curl or wget is required to download cmdline-tools." >&2
      exit 1
    fi

    if [[ -n "$expected_sha256" ]]; then
      if ! command -v sha256sum >/dev/null 2>&1; then
        echo "Error: sha256sum is required to verify cmdline-tools archive." >&2
        exit 1
      fi
      actual_sha256="$(sha256sum "$zip_path" | awk '{print $1}')"
      if [[ "${actual_sha256,,}" != "${expected_sha256,,}" ]]; then
        echo "Error: SHA-256 checksum mismatch for cmdline-tools archive." >&2
        echo "  Expected: $expected_sha256" >&2
        echo "  Actual:   $actual_sha256" >&2
        exit 1
      fi
      echo "[OK] cmdline-tools SHA-256 verified"
    fi

    if ! command -v unzip >/dev/null 2>&1; then
      echo "Error: unzip is required to extract cmdline-tools." >&2
      exit 1
    fi

    mkdir -p "$ANDROID_SDK_ROOT/cmdline-tools"
    stage_dir="$(mktemp -d "$ANDROID_SDK_ROOT/cmdline-tools/.latest.stage.XXXXXX")"

    if ! unzip -q "$zip_path" -d "$stage_dir"; then
      echo "Error: failed to extract cmdline-tools archive." >&2
      exit 1
    fi

    if [[ ! -x "$stage_dir/cmdline-tools/bin/sdkmanager" ]]; then
      echo "Error: extracted archive does not contain cmdline-tools/bin/sdkmanager." >&2
      exit 1
    fi

    if [[ -e "$ANDROID_SDK_ROOT/cmdline-tools/latest" || -L "$ANDROID_SDK_ROOT/cmdline-tools/latest" ]]; then
      backup_dir="$(mktemp -d "$ANDROID_SDK_ROOT/cmdline-tools/.latest.bak.XXXXXX")"
      rmdir "$backup_dir"
      mv "$ANDROID_SDK_ROOT/cmdline-tools/latest" "$backup_dir"
    fi

    if ! mv "$stage_dir/cmdline-tools" "$ANDROID_SDK_ROOT/cmdline-tools/latest"; then
      if [[ -n "$backup_dir" && ( -e "$backup_dir" || -L "$backup_dir" ) ]]; then
        mv "$backup_dir" "$ANDROID_SDK_ROOT/cmdline-tools/latest" || true
        backup_dir=""
      fi
      echo "Error: failed to install cmdline-tools into $ANDROID_SDK_ROOT/cmdline-tools/latest." >&2
      exit 1
    fi
  ) || return 1

  echo "[OK] Installed Android SDK command-line tools to $ANDROID_SDK_ROOT/cmdline-tools/latest"
}

accept_sdk_licenses() {
  local sdkmanager_bin="$1"
  local java_bin="${2:-}"
  local java_home="${3:-}"
  SDK_LICENSES_CONFIRMED=0
  local check_output=""
  check_output="$(run_with_java_17 "$java_bin" "$java_home" "$sdkmanager_bin" --sdk_root="$ANDROID_SDK_ROOT" --licenses </dev/null 2>&1 || true)"
  if printf '%s\n' "$check_output" | grep -q "All SDK package licenses accepted"; then
    return 0
  fi
  if ! confirm_action "Accept Android SDK licenses via sdkmanager --licenses?"; then
    echo "Error: Android SDK licenses must be accepted to install SDK packages." >&2
    return 1
  fi
  SDK_LICENSES_CONFIRMED=1
  local output="" had_pipefail=0 rc=0
  if [[ -o pipefail ]]; then
    had_pipefail=1
  fi
  set +o pipefail
  output="$(yes | run_with_java_17 "$java_bin" "$java_home" "$sdkmanager_bin" --sdk_root="$ANDROID_SDK_ROOT" --licenses 2>&1)" || rc=$?
  if [[ "$had_pipefail" -eq 1 ]]; then
    set -o pipefail
  fi
  if [[ "$rc" -ne 0 && -n "$output" ]]; then
    printf '%s\n' "$output" >&2
  fi
  return "$rc"
}

install_sdk_packages() {
  local sdkmanager_bin="$1"
  local java_bin="$2"
  local java_home="$3"
  local auto_accept="$4"
  shift 4
  if [[ "$auto_accept" -eq 1 ]]; then
    local had_pipefail=0 rc=0
    if [[ -o pipefail ]]; then
      had_pipefail=1
    fi
    set +o pipefail
    yes | run_with_java_17 "$java_bin" "$java_home" "$sdkmanager_bin" --sdk_root="$ANDROID_SDK_ROOT" "$@" || rc=$?
    if [[ "$had_pipefail" -eq 1 ]]; then
      set -o pipefail
    fi
    return "$rc"
  elif [[ -t 0 ]]; then
    run_with_java_17 "$java_bin" "$java_home" "$sdkmanager_bin" --sdk_root="$ANDROID_SDK_ROOT" "$@"
  else
    run_with_java_17 "$java_bin" "$java_home" "$sdkmanager_bin" --sdk_root="$ANDROID_SDK_ROOT" "$@" </dev/null
  fi
}

user_in_group() {
  local user="$1"
  local group="$2"
  id -nG "$user" 2>/dev/null | tr ' ' '\n' | grep -qx "$group"
}

run_setup() {
  local missing_required=0
  local missing_sdk_pkgs=()
  local missing_req_sys_deps=()
  local missing_opt_sys_deps=()
  local need_kvm_pkg=0
  local need_kvm_group=0
  local need_cmdline_tools=0
  local target_user
  target_user="$(id -un)"
  SDK_LICENSES_CONFIRMED=0

  local os_name
  os_name="$(uname -s)"
  if [[ "$os_name" == "Linux" ]]; then
    echo "[OK] OS: Linux"
  else
    echo "[WARN] OS: $os_name (this script targets Linux)"
  fi

  if [[ -n "$PYTHON_BIN" && -x "$PYTHON_BIN" ]] && "$PYTHON_BIN" -c "import yaml" >/dev/null 2>&1; then
    echo "[OK] Python 3 + PyYAML ($PYTHON_BIN)"
  else
    echo "[MISSING] PyYAML"
    missing_required=1
  fi

  if [[ ! -e /dev/kvm ]]; then
    echo "[MISSING] /dev/kvm (enable CPU virtualization and qemu-kvm)"
    need_kvm_pkg=1
    missing_required=1
  elif [[ ! -r /dev/kvm || ! -w /dev/kvm ]]; then
    missing_required=1
    if user_in_group "$target_user" kvm; then
      echo "[MISSING] /dev/kvm exists without rw access in current session for $target_user (already in 'kvm' group; log out and back in, or run: sg kvm -c \"./emulator.sh start\")"
    else
      echo "[MISSING] /dev/kvm exists without rw access for $target_user (needs kvm group membership)"
      need_kvm_group=1
    fi
  else
    echo "[OK] KVM (/dev/kvm)"
  fi

  echo "SDK root: $ANDROID_SDK_ROOT"

  if [[ -x "$EMULATOR_BIN" ]]; then
    echo "[OK] emulator ($EMULATOR_BIN)"
  else
    echo "[MISSING] emulator ($EMULATOR_BIN)"
    missing_sdk_pkgs+=("emulator")
    missing_required=1
  fi

  if [[ -x "$ADB_BIN" ]]; then
    echo "[OK] adb ($ADB_BIN)"
  else
    echo "[MISSING] adb ($ADB_BIN)"
    missing_sdk_pkgs+=("platform-tools")
    missing_required=1
  fi

  local sysimg_rel sysimg_dir
  sysimg_rel="${AVD_SYSTEM_IMAGE//;//}"
  sysimg_dir="$ANDROID_SDK_ROOT/$sysimg_rel"
  if [[ -f "$sysimg_dir/build.prop" || -f "$sysimg_dir/source.properties" ]]; then
    echo "[OK] System image ($AVD_SYSTEM_IMAGE)"
  else
    echo "[MISSING] System image ($AVD_SYSTEM_IMAGE)"
    missing_sdk_pkgs+=("$AVD_SYSTEM_IMAGE")
    missing_required=1
  fi

  if [[ -f "$AVD_CONFIG" ]]; then
    echo "[OK] AVD '$AVD_NAME' ($AVD_CONFIG)"
  else
    echo "[MISSING] AVD '$AVD_NAME' ($AVD_CONFIG)"
    missing_required=1
  fi

  local need_sdk_pkgs=0 need_avd_create=0 need_sdk_or_avd=0
  if [[ "${#missing_sdk_pkgs[@]}" -gt 0 ]]; then
    need_sdk_pkgs=1
  fi
  if [[ ! -f "$AVD_CONFIG" ]]; then
    need_avd_create=1
  fi
  if [[ "$need_sdk_pkgs" -eq 1 || "$need_avd_create" -eq 1 ]]; then
    need_sdk_or_avd=1
  fi

  local sdkmanager_bin avdmanager_bin java_bin java_home="" java_major="" active_java=""
  sdkmanager_bin="$(find_sdk_tool sdkmanager)"
  avdmanager_bin="$(find_sdk_tool avdmanager)"
  java_bin="$(find_java_17)"
  if [[ -n "$java_bin" ]]; then
    java_home="$(derive_java_home "$java_bin")"
  fi

  if [[ -n "$sdkmanager_bin" && -x "$sdkmanager_bin" ]]; then
    echo "[OK] sdkmanager ($sdkmanager_bin)"
  elif [[ "$need_sdk_pkgs" -eq 1 ]]; then
    echo "[MISSING] sdkmanager not found under $ANDROID_SDK_ROOT/cmdline-tools"
    need_cmdline_tools=1
  else
    echo "[WARN] sdkmanager not found under $ANDROID_SDK_ROOT/cmdline-tools (not needed while SDK packages are already installed)"
  fi

  if [[ -n "$avdmanager_bin" && -x "$avdmanager_bin" ]]; then
    echo "[OK] avdmanager ($avdmanager_bin)"
  elif [[ "$need_avd_create" -eq 1 ]]; then
    echo "[MISSING] avdmanager not found under $ANDROID_SDK_ROOT/cmdline-tools"
    need_cmdline_tools=1
  else
    echo "[WARN] avdmanager not found under $ANDROID_SDK_ROOT/cmdline-tools (not needed while AVD is already created)"
  fi

  if [[ "$need_cmdline_tools" -eq 1 ]]; then
    missing_required=1
    if ! command -v curl >/dev/null 2>&1 && ! command -v wget >/dev/null 2>&1; then
      echo "[MISSING] curl or wget (required to download cmdline-tools)"
      missing_req_sys_deps+=("curl")
    fi
    if ! command -v unzip >/dev/null 2>&1; then
      echo "[MISSING] unzip (required to extract cmdline-tools)"
      missing_req_sys_deps+=("unzip")
    fi
  fi

  if [[ -n "$java_bin" && -x "$java_bin" ]]; then
    java_major="$(get_java_major_version "$java_bin")"
    echo "[OK] java $java_major ($java_bin)"
  else
    if [[ -n "${JAVA_HOME:-}" && -x "${JAVA_HOME}/bin/java" ]]; then
      active_java="${JAVA_HOME}/bin/java"
    else
      active_java="$(command -v java || true)"
    fi
    if [[ -n "$active_java" && -x "$active_java" ]]; then
      java_major="$(get_java_major_version "$active_java")"
      if [[ "$need_sdk_or_avd" -eq 1 ]]; then
        echo "[MISSING] Java 17+ required (found '${java_major:-unknown}' at $active_java)"
        missing_req_sys_deps+=("java")
        missing_required=1
      else
        echo "[WARN] Java 17+ not found (found '${java_major:-unknown}' at $active_java; not needed while SDK and AVD are already installed)"
      fi
    elif [[ "$need_sdk_or_avd" -eq 1 ]]; then
      echo "[MISSING] Java 17+ not found in PATH (required by sdkmanager/avdmanager)"
      missing_req_sys_deps+=("java")
      missing_required=1
    else
      echo "[WARN] Java 17+ not found in PATH (not needed while SDK and AVD are already installed)"
    fi
  fi

  local scrcpy_ver scrcpy_major
  if [[ "$USE_SCRCPY_AUDIO" == "1" ]]; then
    if [[ -n "$SCRCPY_BIN" && -x "$SCRCPY_BIN" ]]; then
      scrcpy_ver="$(get_scrcpy_version "$SCRCPY_BIN")"
      scrcpy_major="${scrcpy_ver%%.*}"
      if [[ -n "$scrcpy_major" && "$scrcpy_major" -lt 2 ]]; then
        echo "[WARN] scrcpy $scrcpy_ver found ($SCRCPY_BIN), but audio forwarding requires scrcpy >= 2.0"
      else
        echo "[OK] scrcpy ${scrcpy_ver:-unknown} ($SCRCPY_BIN)"
      fi
    elif [[ -n "$SCRCPY_BIN_CFG" ]]; then
      echo "[WARN] configured scrcpy_bin not found or not executable ($SCRCPY_BIN_CFG); skipping distro scrcpy install (audio falls back to emulator)"
    else
      echo "[WARN] scrcpy not found (optional; audio falls back to emulator)"
      missing_opt_sys_deps+=("scrcpy")
    fi
  else
    echo "[OK] scrcpy (disabled in config)"
  fi

  if [[ "$HIDE_EMULATOR_PANEL" == "1" ]]; then
    if command -v xwininfo >/dev/null 2>&1 && command -v xprop >/dev/null 2>&1; then
      echo "[OK] xwininfo & xprop"
    else
      echo "[WARN] xwininfo/xprop missing (optional; side panel auto-hide skipped)"
      missing_opt_sys_deps+=("x11")
    fi
  else
    echo "[OK] xwininfo & xprop (auto-hide disabled in config)"
  fi

  if [[ "$SETUP_CHECK_ONLY" -eq 1 ]]; then
    if [[ "$missing_required" -eq 0 ]]; then
      return 0
    fi
    echo "Missing required components. Run ./emulator.sh setup to install/create them." >&2
    return 1
  fi

  local pm
  pm="$(detect_pkg_manager)"

  if [[ "${#missing_req_sys_deps[@]}" -gt 0 ]]; then
    if [[ -z "$pm" ]]; then
      echo "Error: missing required dependencies (${missing_req_sys_deps[*]}) and no supported package manager (apt, dnf, pacman, zypper) was found." >&2
      return 1
    fi
    local req_pkgs=()
    mapfile -t req_pkgs < <(map_distro_pkgs "$pm" "${missing_req_sys_deps[@]}")
    if ! install_distro_pkgs "$pm" required "required system packages" "${req_pkgs[@]}"; then
      echo "Error: required system packages were not installed." >&2
      return 1
    fi
    java_bin="$(find_java_17)"
    java_home=""
    if [[ -n "$java_bin" ]]; then
      java_home="$(derive_java_home "$java_bin")"
    fi
  fi

  if [[ "$need_kvm_pkg" -eq 1 ]]; then
    if [[ -n "$pm" ]]; then
      local kvm_pkgs=()
      mapfile -t kvm_pkgs < <(map_distro_pkgs "$pm" "kvm")
      if ! install_distro_pkgs "$pm" optional "KVM package" "${kvm_pkgs[@]}"; then
        echo "Warning: KVM package installation skipped or failed; continuing." >&2
      fi
    else
      echo "Warning: no supported package manager found for KVM package." >&2
    fi
    if [[ ! -e /dev/kvm ]]; then
      echo "Warning: /dev/kvm is still absent. Ensure CPU virtualization (Intel VT-x / AMD-V) is enabled in BIOS/UEFI." >&2
    elif [[ ! -r /dev/kvm || ! -w /dev/kvm ]]; then
      if user_in_group "$target_user" kvm; then
        echo "[WARN] '$target_user' is already in 'kvm' group; log out and back in (or run: sg kvm -c \"./emulator.sh start\")."
      else
        need_kvm_group=1
      fi
    fi
  fi

  if [[ "${#missing_opt_sys_deps[@]}" -gt 0 ]]; then
    if [[ -n "$pm" ]]; then
      local opt_dep
      for opt_dep in "${missing_opt_sys_deps[@]}"; do
        local opt_pkgs=()
        mapfile -t opt_pkgs < <(map_distro_pkgs "$pm" "$opt_dep")
        if ! install_distro_pkgs "$pm" optional "optional $opt_dep package(s)" "${opt_pkgs[@]}"; then
          echo "Warning: optional $opt_dep package installation skipped or failed; continuing." >&2
        fi
      done
      if [[ -z "$SCRCPY_BIN_CFG" ]]; then
        SCRCPY_BIN="$(command -v scrcpy || true)"
      fi
      if [[ "$USE_SCRCPY_AUDIO" == "1" && -n "$SCRCPY_BIN" && -x "$SCRCPY_BIN" ]]; then
        scrcpy_ver="$(get_scrcpy_version "$SCRCPY_BIN")"
        scrcpy_major="${scrcpy_ver%%.*}"
        if [[ -n "$scrcpy_major" && "$scrcpy_major" -lt 2 ]]; then
          echo "[WARN] Installed scrcpy $scrcpy_ver ($SCRCPY_BIN), but audio forwarding requires scrcpy >= 2.0"
        fi
      fi
    else
      echo "Warning: no supported package manager found for optional dependencies (${missing_opt_sys_deps[*]})." >&2
    fi
  fi

  if [[ "$need_kvm_group" -eq 1 ]]; then
    if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
      echo "Warning: /dev/kvm is not readable/writable even as root; check container/host KVM permissions." >&2
    elif confirm_action "Add user '$target_user' to the 'kvm' group for /dev/kvm access (requires sudo)?" optional; then
      if run_privileged usermod -aG kvm "$target_user"; then
        echo "[OK] Added '$target_user' to 'kvm' group. Log out and back in (or run: sg kvm -c \"./emulator.sh start\")."
      else
        echo "Warning: failed to add '$target_user' to 'kvm' group." >&2
      fi
    fi
  fi

  if [[ "$need_cmdline_tools" -eq 1 ]]; then
    install_cmdline_tools || return 1
    sdkmanager_bin="$(find_sdk_tool sdkmanager)"
    avdmanager_bin="$(find_sdk_tool avdmanager)"
  fi

  if [[ "${#missing_sdk_pkgs[@]}" -gt 0 ]]; then
    if [[ -z "$sdkmanager_bin" || ! -x "$sdkmanager_bin" ]]; then
      echo "Error: sdkmanager is required to install missing SDK packages (${missing_sdk_pkgs[*]})." >&2
      return 1
    fi
    require_java_17 "$java_bin" "sdkmanager" || return 1
    mkdir -p "$ANDROID_SDK_ROOT"
    accept_sdk_licenses "$sdkmanager_bin" "$java_bin" "$java_home" || return 1
    local auto_accept_sdk=0
    if [[ "$SETUP_AUTO_YES" -eq 1 || "$SDK_LICENSES_CONFIRMED" -eq 1 ]]; then
      auto_accept_sdk=1
    fi
    echo "Installing SDK packages: ${missing_sdk_pkgs[*]}"
    install_sdk_packages "$sdkmanager_bin" "$java_bin" "$java_home" "$auto_accept_sdk" "${missing_sdk_pkgs[@]}"
  fi

  if [[ ! -f "$AVD_CONFIG" ]]; then
    if [[ -z "$avdmanager_bin" || ! -x "$avdmanager_bin" ]]; then
      echo "Error: avdmanager is required to create AVD '$AVD_NAME'." >&2
      return 1
    fi
    require_java_17 "$java_bin" "avdmanager" || return 1
    echo "Creating AVD '$AVD_NAME' ($AVD_SYSTEM_IMAGE, device: $AVD_DEVICE)..."
    run_with_java_17 "$java_bin" "$java_home" env ANDROID_HOME="$ANDROID_SDK_ROOT" ANDROID_SDK_ROOT="$ANDROID_SDK_ROOT" "$avdmanager_bin" create avd \
      --name "$AVD_NAME" \
      --package "$AVD_SYSTEM_IMAGE" \
      --device "$AVD_DEVICE" <<< "no"
    if [[ ! -f "$AVD_CONFIG" ]]; then
      echo "Error: AVD creation completed but $AVD_CONFIG was not found." >&2
      return 1
    fi
  fi

  sync_avd_config verbose
  if [[ ! -e /dev/kvm ]]; then
    echo "Setup finished for SDK/AVD '$AVD_NAME', but /dev/kvm is unavailable. Enable CPU virtualization/KVM before running ./emulator.sh start."
  elif [[ ! -r /dev/kvm || ! -w /dev/kvm ]]; then
    echo "Setup finished for SDK/AVD '$AVD_NAME', but /dev/kvm lacks rw access in this session. Log out and back in (or run: sg kvm -c \"./emulator.sh start\")."
  else
    echo "Setup complete. Run ./emulator.sh start to launch '$AVD_NAME'."
  fi
}

sync_avd_config() {
  local mode="${1:-quiet}"

  if [[ ! -f "$EMULATOR_CONFIG" && ( -z "$EMULATOR_LOCAL_CONFIG" || ! -f "$EMULATOR_LOCAL_CONFIG" ) ]]; then
    return 0
  fi

  if [[ ! -f "$AVD_CONFIG" ]]; then
    echo "Error: AVD config not found at $AVD_CONFIG. Run ./emulator.sh setup to create it." >&2
    return 1
  fi

  if [[ -x "$ADB_BIN" ]]; then
    local serial running_avd
    while IFS= read -r serial; do
      [[ -z "$serial" ]] && continue
      running_avd="$("$ADB_BIN" -s "$serial" emu avd name 2>/dev/null | head -n 1 | tr -d '\r' || true)"
      if [[ "$running_avd" == "$AVD_NAME" ]]; then
        echo "Warning: AVD '$AVD_NAME' is currently running ($serial); config.ini changes may require a restart or be overwritten on shutdown." >&2
        break
      fi
    done < <("$ADB_BIN" devices 2>/dev/null | awk '/^emulator-[0-9]+[[:space:]]+device$/ {print $1}')
  fi

  "$PYTHON_BIN" - "$EMULATOR_CONFIG" "$EMULATOR_LOCAL_CONFIG" "$AVD_CONFIG" "$mode" <<'PY'
import os
import re
import sys
import tempfile
import yaml

config_path, local_path, avd_config_path, mode = sys.argv[1:5]


def deep_merge(base, override):
    result = dict(base)
    for k, v in override.items():
        if k in result and isinstance(result[k], dict) and isinstance(v, dict):
            result[k] = deep_merge(result[k], v)
        else:
            result[k] = v
    return result


data = {}
if config_path and os.path.isfile(config_path):
    with open(config_path, "r", encoding="utf-8") as fh:
        data = yaml.safe_load(fh) or {}
if local_path and os.path.isfile(local_path):
    with open(local_path, "r", encoding="utf-8") as fh:
        local_data = yaml.safe_load(fh) or {}
    data = deep_merge(data, local_data)

with open(avd_config_path, "r", encoding="utf-8") as fh:
    orig_lines = fh.readlines()

LINE_RE = re.compile(r"^([^#;=\s][^=]*?)(\s*=\s*)(.*?)(\r?\n?)$")
existing_values = {}
for line in orig_lines:
    m = LINE_RE.match(line)
    if m:
        existing_values[m.group(1)] = m.group(3)

updates = {}
avd = data.get("avd") or {}

direct_map = {
    "cores": "hw.cpu.ncore",
    "ram_mb": "hw.ramSize",
    "heap_mb": "vm.heapSize",
    "storage": "disk.dataPartition.size",
}
for yaml_key, ini_key in direct_map.items():
    if yaml_key in avd and avd[yaml_key] is not None:
        updates[ini_key] = str(avd[yaml_key])

display = avd.get("display") or {}
display_map = {
    "width": "hw.lcd.width",
    "height": "hw.lcd.height",
    "density": "hw.lcd.density",
    "vsync": "hw.lcd.vsync",
}
for yaml_key, ini_key in display_map.items():
    if yaml_key in display and display[yaml_key] is not None:
        updates[ini_key] = str(display[yaml_key])

if "show_device_frame" in avd and avd["show_device_frame"] is not None:
    updates["showDeviceFrame"] = "yes" if avd["show_device_frame"] else "no"

gpu = data.get("gpu") or {}
if "mode" in gpu and gpu["mode"] is not None:
    gpu_mode = "off" if gpu["mode"] is False else gpu["mode"]
    if isinstance(gpu_mode, str) and gpu_mode:
        updates["hw.gpu.mode"] = gpu_mode
        updates["hw.gpu.enabled"] = "no" if gpu_mode == "off" else "yes"

extra = avd.get("extra") or {}
for k, v in extra.items():
    if v is None:
        continue
    if isinstance(v, bool):
        prev = existing_values.get(k, "").strip().lower()
        if prev in ("true", "false"):
            updates[k] = "true" if v else "false"
        else:
            updates[k] = "yes" if v else "no"
    else:
        updates[k] = str(v)

if not updates:
    if mode == "verbose":
        print(f"AVD config already in sync ({avd_config_path}).")
    sys.exit(0)

INI_KEY_RE = re.compile(r"\A[^#;=\s\x00-\x1f\x7f]+\Z")
for key, val in updates.items():
    if not INI_KEY_RE.fullmatch(key):
        print(f"Error: invalid config.ini key '{key}'.", file=sys.stderr)
        sys.exit(1)
    if "\n" in val or "\r" in val or "\x00" in val:
        print(f"Error: invalid config.ini value for '{key}'.", file=sys.stderr)
        sys.exit(1)

new_lines = []
seen = set()
changes = []

for line in orig_lines:
    m = LINE_RE.match(line)
    if m:
        key, sep, old_val, eol = m.groups()
        if key in updates and key not in seen:
            seen.add(key)
            new_val = updates[key]
            if new_val != old_val:
                changes.append((key, old_val, new_val))
                new_lines.append(f"{key}{sep}{new_val}{eol or chr(10)}")
                continue
    new_lines.append(line)

for key, new_val in updates.items():
    if key not in seen:
        if new_lines and not new_lines[-1].endswith(("\n", "\r")):
            new_lines[-1] += "\n"
        new_lines.append(f"{key} = {new_val}\n")
        changes.append((key, "<unset>", new_val))

if not changes:
    if mode == "verbose":
        print(f"AVD config already in sync ({avd_config_path}).")
    sys.exit(0)

st = os.stat(avd_config_path)
avd_dir = os.path.dirname(avd_config_path)
fd, tmp_path = tempfile.mkstemp(prefix=".config.ini.", suffix=".tmp", dir=avd_dir)
try:
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        fh.writelines(new_lines)
    os.chmod(tmp_path, st.st_mode)
    os.replace(tmp_path, avd_config_path)
except Exception:
    if os.path.exists(tmp_path):
        os.unlink(tmp_path)
    raise

print(f"Synced {len(changes)} setting(s) to {avd_config_path}:")
for key, old_val, new_val in changes:
    print(f"  {key}: {old_val} -> {new_val}")
PY
}

control_panel() {
  local action="$1"
  local target_pid="${2:-}"

  if [[ -z "$PYTHON_BIN" || ! -x "$PYTHON_BIN" ]] || ! command -v xwininfo >/dev/null 2>&1 || ! command -v xprop >/dev/null 2>&1; then
    if [[ "$action" == "wait-hide" ]]; then
      return 0
    fi
    echo "Error: python3, xwininfo, and xprop are required to manage the emulator panel." >&2
    return 1
  fi

  DISPLAY="${DISPLAY:-:0}" "$PYTHON_BIN" - "$action" "$target_pid" <<'PY'
import ctypes
import os
import re
import subprocess
import sys
import time

action = sys.argv[1]
target_pid = sys.argv[2]

WINDOW_RE = re.compile(
    r'^\s*(0x[0-9a-fA-F]+)\s+"Emulator":\s+\("qemu-system-x86_64"\s+"Emulator"\)\s+(\d+)x(\d+)'
)


def find_toolbar_window(pid_filter):
    try:
        tree = subprocess.check_output(
            ["xwininfo", "-root", "-tree"], text=True, stderr=subprocess.DEVNULL
        )
    except subprocess.SubprocessError:
        return None

    for line in tree.splitlines():
        m = WINDOW_RE.match(line)
        if not m:
            continue
        wid_hex, w_str, h_str = m.groups()
        if int(w_str) > 200 or int(h_str) < 150:
            continue
        try:
            props = subprocess.check_output(
                ["xprop", "-id", wid_hex], text=True, stderr=subprocess.DEVNULL
            )
        except subprocess.SubprocessError:
            continue
        if "_NET_WM_WINDOW_TYPE_UTILITY" not in props:
            continue
        if "WM_TRANSIENT_FOR(WINDOW):" not in props:
            continue
        if pid_filter and not re.search(
            rf"^_NET_WM_PID\(CARDINAL\) = {re.escape(pid_filter)}$", props, re.M
        ):
            continue
        return int(wid_hex, 16)
    return None


def is_viewable(wid):
    try:
        info = subprocess.check_output(
            ["xwininfo", "-id", hex(wid)], text=True, stderr=subprocess.DEVNULL
        )
    except subprocess.SubprocessError:
        return False
    return "Map State: IsViewable" in info


def pid_alive(pid_str):
    if not pid_str:
        return True
    try:
        os.kill(int(pid_str), 0)
        return True
    except OSError:
        return False


def open_x11():
    x11 = ctypes.CDLL("libX11.so.6")
    x11.XOpenDisplay.argtypes = [ctypes.c_char_p]
    x11.XOpenDisplay.restype = ctypes.c_void_p
    x11.XMapWindow.argtypes = [ctypes.c_void_p, ctypes.c_ulong]
    x11.XUnmapWindow.argtypes = [ctypes.c_void_p, ctypes.c_ulong]
    x11.XSync.argtypes = [ctypes.c_void_p, ctypes.c_int]
    x11.XCloseDisplay.argtypes = [ctypes.c_void_p]
    dpy = x11.XOpenDisplay(None)
    if not dpy:
        return None, None
    return x11, dpy


x11, dpy = open_x11()
if not dpy:
    if action == "wait-hide":
        sys.exit(0)
    print("Error: unable to open X11 display.", file=sys.stderr)
    sys.exit(1)

try:
    if action == "wait-hide":
        start = time.monotonic()
        settle_deadline = None
        while pid_alive(target_pid):
            now = time.monotonic()
            if settle_deadline is not None and now >= settle_deadline:
                break
            if settle_deadline is None and now - start >= 30.0:
                break
            wid = find_toolbar_window(target_pid)
            if wid is not None:
                if is_viewable(wid):
                    x11.XUnmapWindow(dpy, wid)
                    x11.XSync(dpy, 0)
                if settle_deadline is None:
                    settle_deadline = now + 3.0
            time.sleep(0.3)
        sys.exit(0)

    wid = find_toolbar_window(target_pid)
    if wid is None:
        print("Error: emulator side panel window not found.", file=sys.stderr)
        sys.exit(1)

    currently_viewable = is_viewable(wid)
    if action == "hide" or (action == "toggle" and currently_viewable):
        x11.XUnmapWindow(dpy, wid)
        x11.XSync(dpy, 0)
        print(f"Emulator side panel hidden ({hex(wid)}).")
    else:
        x11.XMapWindow(dpy, wid)
        x11.XSync(dpy, 0)
        print(f"Emulator side panel shown ({hex(wid)}).")
finally:
    x11.XCloseDisplay(dpy)
PY
}

launch_gui() {
  local has_scrcpy=0
  if [[ "$USE_SCRCPY_AUDIO" == "1" ]]; then
    if [[ -n "$SCRCPY_BIN" && -x "$SCRCPY_BIN" ]]; then
      has_scrcpy=1
    else
      echo "Warning: scrcpy not found; launching with emulator audio." >&2
    fi
  fi

  local emu_pid=""
  local audio_watcher_pid=""
  local panel_watcher_pid=""
  local emu_status=0

  cleanup_gui() {
    if [[ -n "${panel_watcher_pid:-}" ]]; then
      pkill -P "$panel_watcher_pid" 2>/dev/null || true
      kill "$panel_watcher_pid" 2>/dev/null || true
    fi
    if [[ -n "${audio_watcher_pid:-}" ]]; then
      pkill -P "$audio_watcher_pid" 2>/dev/null || true
      kill "$audio_watcher_pid" 2>/dev/null || true
    fi
  }

  on_signal() {
    cleanup_gui
    if [[ -n "${emu_pid:-}" ]]; then
      kill "$emu_pid" 2>/dev/null || true
    fi
  }

  trap cleanup_gui EXIT
  trap on_signal INT TERM

  local emu_args=("${COMMON_FLAGS[@]}" "${GUI_FLAGS[@]}")
  if [[ "$has_scrcpy" -eq 1 ]]; then
    emu_args+=(-no-audio)
  fi

  "$EMULATOR_BIN" "${emu_args[@]}" "$@" &
  emu_pid=$!

  if [[ "$HIDE_EMULATOR_PANEL" == "1" ]]; then
    control_panel wait-hide "$emu_pid" </dev/null >/dev/null 2>&1 &
    panel_watcher_pid=$!
  fi

  if [[ "$has_scrcpy" -eq 1 ]]; then
    (
      set +e
      scrcpy_pid=""
      trap 'if [[ -n "$scrcpy_pid" ]]; then kill "$scrcpy_pid" 2>/dev/null || true; fi; exit 0' INT TERM EXIT

      while kill -0 "$emu_pid" 2>/dev/null; do
        serial="$(find_running_serial)"
        if [[ -n "$serial" ]] && [[ "$("$ADB_BIN" -s "$serial" shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" == "1" ]]; then
          ADB="$ADB_BIN" "$SCRCPY_BIN" -s "$serial" "${SCRCPY_AUDIO_ARGS[@]}" </dev/null &
          scrcpy_pid=$!
          wait "$scrcpy_pid"
          scrcpy_pid=""
        fi
        sleep 2
      done
    ) &
    audio_watcher_pid=$!
  fi

  wait "$emu_pid" || emu_status=$?
  return "$emu_status"
}

cmd="${1:-}"
case "$cmd" in
  start|up)
    require_emulator_bin
    require_adb_bin
    sync_avd_config quiet
    launch_gui "${@:2}"
    ;;
  cold-boot)
    require_emulator_bin
    require_adb_bin
    sync_avd_config quiet
    has_no_snapshot=0
    for f in "${COMMON_FLAGS[@]}"; do
      if [[ "$f" == "-no-snapshot" || "$f" == "-no-snapshot-load" ]]; then
        has_no_snapshot=1
        break
      fi
    done
    if [[ "$has_no_snapshot" -eq 0 ]]; then
      launch_gui -no-snapshot-load "${@:2}"
    else
      launch_gui "${@:2}"
    fi
    ;;
  headless)
    require_emulator_bin
    sync_avd_config quiet
    exec "$EMULATOR_BIN" "${COMMON_FLAGS[@]}" -no-window "${@:2}"
    ;;
  stop|down)
    require_adb_bin
    serial="$(find_running_serial)"
    if [[ -z "$serial" ]]; then
      echo "No running emulator found."
      exit 0
    fi
    timeout 10 "$ADB_BIN" -s "$serial" emu kill
    echo "Sent shutdown signal to $serial."
    ;;
  setup)
    run_setup
    ;;
  sync-config)
    sync_avd_config verbose
    ;;
  status)
    if [[ -f "$EMULATOR_CONFIG" ]]; then
      echo "Config: $EMULATOR_CONFIG"
    else
      echo "Config: $EMULATOR_CONFIG (not found, using built-in defaults)"
    fi
    if [[ -n "$EMULATOR_LOCAL_CONFIG" && -f "$EMULATOR_LOCAL_CONFIG" ]]; then
      echo "Local override: $EMULATOR_LOCAL_CONFIG"
    fi
    if [[ -f "$AVD_CONFIG" ]]; then
      echo "AVD '$AVD_NAME': configured ($AVD_CONFIG)"
    else
      echo "AVD '$AVD_NAME': NOT FOUND ($AVD_CONFIG)"
    fi
    echo ""
    if [[ -x "$ADB_BIN" ]]; then
      "$ADB_BIN" devices
    else
      echo "ADB: NOT FOUND ($ADB_BIN)"
    fi
    ;;
  audio)
    require_adb_bin
    if [[ -z "$SCRCPY_BIN" || ! -x "$SCRCPY_BIN" ]]; then
      echo "Error: scrcpy binary not found." >&2
      exit 1
    fi
    serial="$(require_running_serial)"
    exec env ADB="$ADB_BIN" "$SCRCPY_BIN" -s "$serial" "${SCRCPY_AUDIO_ARGS[@]}" "${@:2}"
    ;;
  panel)
    action="${2:-toggle}"
    case "$action" in
      hide|show|toggle)
        control_panel "$action"
        ;;
      *)
        echo "Error: invalid panel action '$action'. Use: hide, show, or toggle." >&2
        exit 1
        ;;
    esac
    ;;
  install)
    require_adb_bin
    apk_path="${2:-}"
    if [[ -z "$apk_path" || ! -f "$apk_path" ]]; then
      echo "Error: provide a valid APK file path. Usage: ./emulator.sh install <path-to.apk>" >&2
      exit 1
    fi
    serial="$(require_running_serial)"
    "$ADB_BIN" -s "$serial" install -r "$apk_path"
    ;;
  shell)
    require_adb_bin
    serial="$(require_running_serial)"
    exec "$ADB_BIN" -s "$serial" shell
    ;;
  info)
    if [[ ! -f "$AVD_CONFIG" ]]; then
      echo "Error: AVD config not found at $AVD_CONFIG." >&2
      exit 1
    fi
    grep -E '^(hw\.gpu\.|hw\.ramSize|hw\.cpu\.ncore|vm\.heapSize|disk\.dataPartition\.size|hw\.lcd\.|PlayStore\.enabled|showDeviceFrame)' "$AVD_CONFIG"
    ;;
  *)
    echo "Unknown command: $cmd" >&2
    usage
    exit 1
    ;;
esac
