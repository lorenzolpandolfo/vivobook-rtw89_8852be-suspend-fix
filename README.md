# Vivobook S14 Tweaks

Setup and fix utilities for the ASUS Vivobook on Fedora.

## Usage

Check which patches are applied and verify Intel VMD status:
```bash
./run.sh
# or remotely:
bash -c "$(curl -fsSL https://raw.githubusercontent.com/lorenzolpandolfo/vivobook-rtw89_8852be-suspend-fix/main/run.sh)"
```

Interactively select and install patches (`↑`/`↓` to navigate, `Space` to toggle `[*]`, `Enter` to apply):
```bash
./run.sh -i
# or remotely:
bash -c "$(curl -fsSL https://raw.githubusercontent.com/lorenzolpandolfo/vivobook-rtw89_8852be-suspend-fix/main/run.sh)" -- -i
```

## Scripts

- `scripts/wifi-sleep.sh` — reloads the `rtw89_8852be` Wi-Fi driver across suspend/resume and installs `/etc/udev/rules.d/99-vivobook-wifi-d3cold.rules` to disable PCIe `D3cold` for the Wi-Fi adapter and its Root Port.
- `scripts/suspend-freeze.sh` — adds `nvme_core.default_ps_max_latency_us=0 pcie_aspm=off nvme.noacpi=1` (reboot required) and installs `/etc/udev/rules.d/99-vivobook-nvme-d3cold.rules` to disable PCIe `D3cold` for NVMe controller(s) and their Root Port(s).
- `scripts/howdy-setup.sh` — installs and configures Howdy 3.0.0 facial authentication on Fedora + GNOME (`sudo` and GDM).
- `scripts/check-vmd.sh` — checks whether Intel VMD is enabled (recommended disabled in BIOS/UEFI).
