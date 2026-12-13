# Android 16 SDK Emulator

Setup for running the `gaming_android16` AVD (`android-36`, Google Play Store, built-in ARM translation) with NVIDIA RTX 4060 hardware acceleration via the Android SDK Emulator.

## Configuration

Settings live in `emulator.yaml`. For machine-specific overrides without modifying tracked files, create `emulator.local.yaml` (gitignored; deep-merged over `emulator.yaml`). Override paths with `EMULATOR_CONFIG` and `EMULATOR_LOCAL_CONFIG`.

Precedence order:

`CLI flags > Environment variables > emulator.local.yaml > emulator.yaml > built-in defaults`

On `start`, `cold-boot`, `headless`, `setup`, or `sync-config`, the `avd` section (CPU cores, RAM, heap, storage, display resolution/density/vsync, device frame, `avd.extra`) and `gpu.mode` are automatically synced into `~/.android/avd/<avd_name>.avd/config.ini`.

Default configuration in `emulator.yaml`:

- **GPU**: `-gpu host -feature Vulkan -feature GuestAngle -feature VulkanAllocateHostMemory -feature -VulkanBatchedDescriptorSetUpdate -feature -VulkanQueueSubmitWithCommands` (+ `VulkanNativeSwapchain` on GUI launch)
- **Resources**: 6 vCPU, 8 GB RAM, 512 MB VM heap, 32 GB storage
- **Display**: `1080x2340` FHD+, 420 DPI, 60 Hz vsync, no device frame
- **Audio**: Forwarded over ADB via `scrcpy --no-window --no-video --no-control --audio-codec=raw --audio-buffer=50` (QEMU uses `-no-audio` when `scrcpy` audio is active)
- **Side panel**: Automatically hidden on GUI launch via X11 (`ui.hide_panel: true`, or `HIDE_EMULATOR_PANEL=0`)

## Setup on Another PC

Prerequisites on Linux:
- KVM access (`/dev/kvm` readable/writable)
- Python 3 + `PyYAML` (`sudo apt install python3-yaml`)
- Android SDK `cmdline-tools` + Java (JDK 17+)
- Optional: `scrcpy` (audio forwarding), `xwininfo` and `xprop` (X11 side panel auto-hide)

Run `./emulator.sh setup` to check dependencies, install missing SDK components (`emulator`, `platform-tools`, system image), create the AVD if missing, and sync `config.ini`. For non-NVIDIA GPUs or lower-spec machines, override `gpu.mode`, `gpu.features`, `gpu.gui_features`, or `avd` in `emulator.local.yaml`.

## Commands

- `./emulator.sh setup [--check]` - Check dependencies, install missing SDK parts/AVD, and sync config
- `./emulator.sh start` - Sync config and launch the emulator window
- `./emulator.sh stop` - Shut down the running emulator
- `./emulator.sh cold-boot` - Sync config and boot ignoring saved quick-boot snapshot
- `./emulator.sh headless` - Sync config and boot without a GUI window
- `./emulator.sh sync-config` - Sync `emulator.yaml` into AVD `config.ini` without launching
- `./emulator.sh install <file.apk>` - Install an APK directly
- `./emulator.sh shell` - Open an interactive ADB shell
- `./emulator.sh status` - Show active config, AVD status, and ADB devices
- `./emulator.sh audio` - Attach `scrcpy` audio forwarding manually
- `./emulator.sh panel [hide|show|toggle]` - Hide, show, or toggle the emulator side panel
- `./emulator.sh info` - Show key AVD configuration values
