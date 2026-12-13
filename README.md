# lidroid

YAML-driven Linux CLI wrapper for setting up and running the Android SDK Emulator (`android-36`, Google Play Store, built-in ARM translation) with Vulkan GPU acceleration, `scrcpy` audio forwarding, and X11 side-panel control. Default GPU settings target NVIDIA GPUs and can be overridden per machine.

## Prerequisites

- Linux with KVM access (`/dev/kvm` readable/writable)
- `./emulator.sh setup` automatically checks and offers to install missing dependencies across `apt`, `dnf`, `pacman`, and `zypper`:
  - `python3`, `PyYAML`, Java 17+, `curl`/`unzip`, and Android SDK `cmdline-tools` (downloaded with SHA-256 verification)
  - Optional (based on `emulator.yaml`): `scrcpy` (>= 2.0 for audio forwarding), `xwininfo` and `xprop` (X11 side-panel control), and `qemu-kvm` / `kvm` group membership

## Quick Start

```bash
git clone https://github.com/gerryanggryman/lidroid.git
cd lidroid
./emulator.sh setup
./emulator.sh start
```

## Commands

- `./emulator.sh setup [--check] [-y|--yes]` - Check dependencies, optionally install missing system packages/`cmdline-tools`/SDK components/AVD, and sync config
- `./emulator.sh start | up [args...]` - Sync config and launch the emulator GUI
- `./emulator.sh cold-boot [args...]` - Sync config and boot ignoring saved quick-boot snapshot
- `./emulator.sh headless [args...]` - Sync config and boot without a GUI window (`-no-window`)
- `./emulator.sh stop | down` - Shut down the running emulator cleanly
- `./emulator.sh sync-config` - Sync `emulator.yaml` into AVD `config.ini` without launching
- `./emulator.sh status` - Show active config, AVD presence, and ADB devices
- `./emulator.sh audio [args...]` - Attach `scrcpy` audio forwarding manually
- `./emulator.sh panel [hide|show|toggle]` - Hide, show, or toggle the emulator side panel (default: `toggle`)
- `./emulator.sh install <file.apk>` - Install an APK into the running emulator
- `./emulator.sh shell` - Open an interactive ADB shell
- `./emulator.sh info` - Show key hardware and display settings from AVD `config.ini`

Extra arguments passed to `start`, `cold-boot`, `headless`, and `audio` are forwarded directly to `emulator` or `scrcpy`.

## Configuration

Settings live in `emulator.yaml`. For machine-specific overrides without modifying tracked files, create `emulator.local.yaml` (gitignored; deep-merged over `emulator.yaml`).

> **Note:** Treat `emulator.yaml` and `emulator.local.yaml` as trusted input, since `sdk_root` and `audio.scrcpy_bin` configure executable paths.

Precedence order:

`CLI flags > Environment variables > emulator.local.yaml > emulator.yaml > built-in defaults`

On `start`, `cold-boot`, `headless`, `setup`, or `sync-config`, the `avd` section and `gpu.mode` are automatically synced into `~/.android/avd/<avd_name>.avd/config.ini`.

Default profile in `emulator.yaml`:

- **GPU**: `-gpu host -feature Vulkan -feature GuestAngle -feature VulkanAllocateHostMemory -feature -VulkanBatchedDescriptorSetUpdate -feature -VulkanQueueSubmitWithCommands` (+ `VulkanNativeSwapchain` on GUI launch)
- **Resources**: 6 vCPU, 8 GB RAM, 512 MB VM heap, 32 GB storage
- **Display**: `1080x2340` FHD+, 420 DPI, 60 Hz vsync, no device frame
- **Audio**: Forwarded over ADB via `scrcpy --no-window --no-video --no-control --audio-codec=raw --audio-buffer=50` (QEMU uses `-no-audio` when `scrcpy` audio is active)
- **Side panel**: Automatically hidden on GUI launch via X11 (`ui.hide_panel: true`)

### Local Override Example

Create `emulator.local.yaml` for non-NVIDIA GPUs or lower-spec machines:

```yaml
avd:
  cores: 4
  ram_mb: 4096

gpu:
  mode: swiftshader_indirect
  features: []
  gui_features: []
```

### Environment Variables

| Variable | Description |
| --- | --- |
| `EMULATOR_CONFIG` | Path to main YAML config |
| `EMULATOR_LOCAL_CONFIG` | Path to local override YAML config |
| `ANDROID_SDK_ROOT` | Override `sdk_root` |
| `ANDROID_AVD_NAME` | Override `avd_name` |
| `ANDROID_CMDLINE_TOOLS_URL` | Override Android `cmdline-tools` download URL |
| `ANDROID_CMDLINE_TOOLS_SHA256` | Override expected SHA-256 checksum for `cmdline-tools` archive |
| `SCRCPY_BIN` | Override `scrcpy` binary path |
| `USE_SCRCPY_AUDIO` | Enable/disable `scrcpy` audio (`1`/`0`, `true`/`false`) |
| `HIDE_EMULATOR_PANEL` | Auto-hide X11 side panel on launch (`1`/`0`, `true`/`false`) |
| `QT_QPA_PLATFORM` | Override Qt platform plugin (default: `xcb`) |
| `QT_ACCESSIBILITY` | Override Qt accessibility setting (default: `0`) |

## License

[MIT](LICENSE)
