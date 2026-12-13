#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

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
  if ! command -v python3 >/dev/null 2>&1; then
    echo "Error: python3 is required to load configuration." >&2
    return 1
  fi

  python3 - "$EMULATOR_CONFIG" "$EMULATOR_CONFIG_EXPLICIT" "$EMULATOR_LOCAL_CONFIG" "$EMULATOR_LOCAL_CONFIG_EXPLICIT" <<'PY'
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

ANDROID_SDK_ROOT=""
AVD_NAME=""
AVD_SYSTEM_IMAGE=""
AVD_DEVICE=""
SCRCPY_BIN_CFG=""
USE_SCRCPY_AUDIO=""
HIDE_EMULATOR_PANEL=""
QT_QPA_PLATFORM=""
QT_ACCESSIBILITY=""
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

usage() {
  cat <<'EOF'
Usage: ./emulator.sh <command> [args...]

Commands:
  start | up     Sync AVD config and launch the AVD GUI
  cold-boot      Sync AVD config and launch the AVD ignoring saved quick-boot snapshot
  headless       Sync AVD config and launch the AVD without a GUI window (-no-window)
  stop | down    Shut down the running emulator cleanly
  setup [--check] Verify dependencies, install missing SDK parts/AVD, and sync config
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

run_setup() {
  local check_only=0
  case "${1:-}" in
    "")
      ;;
    --check)
      check_only=1
      ;;
    *)
      echo "Error: unknown setup option '$1'. Usage: ./emulator.sh setup [--check]" >&2
      return 1
      ;;
  esac

  local missing_required=0
  local missing_sdk_pkgs=()

  local os_name
  os_name="$(uname -s)"
  if [[ "$os_name" == "Linux" ]]; then
    echo "[OK] OS: Linux"
  else
    echo "[WARN] OS: $os_name (this script targets Linux)"
  fi

  if python3 -c "import yaml" >/dev/null 2>&1; then
    echo "[OK] Python 3 + PyYAML"
  else
    echo "[MISSING] PyYAML (install: sudo apt install python3-yaml)"
    missing_required=1
  fi

  if [[ ! -e /dev/kvm ]]; then
    echo "[MISSING] /dev/kvm (enable CPU virtualization and qemu-kvm)"
    missing_required=1
  elif [[ ! -r /dev/kvm || ! -w /dev/kvm ]]; then
    echo "[WARN] /dev/kvm exists without rw access for $USER (run: sudo usermod -aG kvm \"$USER\" and re-login)"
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

  local sdkmanager_bin avdmanager_bin java_bin
  sdkmanager_bin="$(find_sdk_tool sdkmanager)"
  avdmanager_bin="$(find_sdk_tool avdmanager)"
  java_bin="$(command -v java || true)"

  if [[ -n "$sdkmanager_bin" && -x "$sdkmanager_bin" ]]; then
    echo "[OK] sdkmanager ($sdkmanager_bin)"
  else
    echo "[WARN] sdkmanager not found under $ANDROID_SDK_ROOT/cmdline-tools"
  fi

  if [[ -n "$avdmanager_bin" && -x "$avdmanager_bin" ]]; then
    echo "[OK] avdmanager ($avdmanager_bin)"
  else
    echo "[WARN] avdmanager not found under $ANDROID_SDK_ROOT/cmdline-tools"
  fi

  if [[ -n "$java_bin" && -x "$java_bin" ]]; then
    echo "[OK] java ($java_bin)"
  else
    echo "[WARN] java not found in PATH (required by sdkmanager/avdmanager)"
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

  if [[ "$USE_SCRCPY_AUDIO" == "1" ]]; then
    if [[ -n "$SCRCPY_BIN" && -x "$SCRCPY_BIN" ]]; then
      echo "[OK] scrcpy ($SCRCPY_BIN)"
    else
      echo "[WARN] scrcpy not found (optional; audio falls back to emulator)"
    fi
  else
    echo "[OK] scrcpy (disabled in config)"
  fi

  if [[ "$HIDE_EMULATOR_PANEL" == "1" ]]; then
    if command -v xwininfo >/dev/null 2>&1 && command -v xprop >/dev/null 2>&1; then
      echo "[OK] xwininfo & xprop"
    else
      echo "[WARN] xwininfo/xprop missing (optional; side panel auto-hide skipped)"
    fi
  else
    echo "[OK] xwininfo & xprop (auto-hide disabled in config)"
  fi

  if [[ -f "$AVD_CONFIG" ]]; then
    echo "[OK] AVD '$AVD_NAME' ($AVD_CONFIG)"
  else
    echo "[MISSING] AVD '$AVD_NAME' ($AVD_CONFIG)"
    missing_required=1
  fi

  if [[ "$check_only" -eq 1 ]]; then
    if [[ "$missing_required" -eq 0 ]]; then
      return 0
    fi
    echo "Missing required components. Run ./emulator.sh setup to install/create them." >&2
    return 1
  fi

  if [[ "${#missing_sdk_pkgs[@]}" -gt 0 ]]; then
    if [[ -z "$sdkmanager_bin" || ! -x "$sdkmanager_bin" ]]; then
      echo "Error: sdkmanager is required to install missing SDK packages (${missing_sdk_pkgs[*]})." >&2
      echo "Install Android SDK command-line tools into $ANDROID_SDK_ROOT/cmdline-tools/latest/ and ensure Java (JDK 17+) is installed." >&2
      return 1
    fi
    if [[ -z "$java_bin" || ! -x "$java_bin" ]]; then
      echo "Error: java is required to run sdkmanager. Install OpenJDK (e.g. sudo apt install openjdk-17-jre-headless)." >&2
      return 1
    fi
    echo "Installing SDK packages: ${missing_sdk_pkgs[*]}"
    mkdir -p "$ANDROID_SDK_ROOT"
    "$sdkmanager_bin" --sdk_root="$ANDROID_SDK_ROOT" "${missing_sdk_pkgs[@]}"
  fi

  if [[ ! -f "$AVD_CONFIG" ]]; then
    if [[ -z "$avdmanager_bin" || ! -x "$avdmanager_bin" ]]; then
      echo "Error: avdmanager is required to create AVD '$AVD_NAME'." >&2
      echo "Install Android SDK command-line tools into $ANDROID_SDK_ROOT/cmdline-tools/latest/." >&2
      return 1
    fi
    if [[ -z "$java_bin" || ! -x "$java_bin" ]]; then
      echo "Error: java is required to run avdmanager. Install OpenJDK (e.g. sudo apt install openjdk-17-jre-headless)." >&2
      return 1
    fi
    echo "Creating AVD '$AVD_NAME' ($AVD_SYSTEM_IMAGE, device: $AVD_DEVICE)..."
    ANDROID_SDK_ROOT="$ANDROID_SDK_ROOT" "$avdmanager_bin" create avd \
      --name "$AVD_NAME" \
      --package "$AVD_SYSTEM_IMAGE" \
      --device "$AVD_DEVICE" <<< "no"
    if [[ ! -f "$AVD_CONFIG" ]]; then
      echo "Error: AVD creation completed but $AVD_CONFIG was not found." >&2
      return 1
    fi
  fi

  sync_avd_config verbose
  echo "Setup complete. Run ./emulator.sh start to launch '$AVD_NAME'."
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

  python3 - "$EMULATOR_CONFIG" "$EMULATOR_LOCAL_CONFIG" "$AVD_CONFIG" "$mode" <<'PY'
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

  if ! command -v python3 >/dev/null 2>&1 || ! command -v xwininfo >/dev/null 2>&1 || ! command -v xprop >/dev/null 2>&1; then
    if [[ "$action" == "wait-hide" ]]; then
      return 0
    fi
    echo "Error: python3, xwininfo, and xprop are required to manage the emulator panel." >&2
    return 1
  fi

  DISPLAY="${DISPLAY:-:0}" python3 - "$action" "$target_pid" <<'PY'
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
    run_setup "${2:-}"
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
  -h|--help|"")
    usage
    ;;
  *)
    echo "Unknown command: $cmd" >&2
    usage
    exit 1
    ;;
esac
