# nvidia-profiles

My NVIDIA driver settings: the global profile and a profile for each game I play, saved as [NVIDIA Profile Inspector](https://github.com/Orbmu2k/nvidiaProfileInspector) files. A script puts them on a PC in one go and can take them off again.

They were made on a desktop with an RTX 5070 and a 170 Hz G-SYNC Compatible monitor. [SETTINGS.md](SETTINGS.md) lists every setting.

## Install

Open PowerShell and run:

```powershell
irm https://raw.githubusercontent.com/26zl/nvidia-profiles/main/install.ps1 | iex
```

The script:

1. checks that the PC has an NVIDIA graphics card
2. downloads NVIDIA Profile Inspector 3.0.2.3 from its GitHub release and checks the file's SHA-256 hash (the import runs it with administrator rights, so every run checks the saved copy again, and that no other file lies beside it)
3. saves your current driver settings in `%LOCALAPPDATA%\nvidia-profiles`
4. sets the frame rate cap to 97% of your refresh rate (165 FPS at 170 Hz, 140 FPS at 144 Hz)
5. imports the profiles that differ from what your driver already has, and leaves all other settings alone

Windows asks for administrator rights once, for the import. Profile Inspector is not signed, so the prompt shows an unknown publisher. A game that is already running uses the new settings the next time it starts.

To see what would change without changing anything, to choose the cap yourself, or to install for a screen without G-SYNC:

```powershell
& ([scriptblock]::Create((irm https://raw.githubusercontent.com/26zl/nvidia-profiles/main/install.ps1))) -WhatIf
& ([scriptblock]::Create((irm https://raw.githubusercontent.com/26zl/nvidia-profiles/main/install.ps1))) -FrameRateCap 141
& ([scriptblock]::Create((irm https://raw.githubusercontent.com/26zl/nvidia-profiles/main/install.ps1))) -FrameRateCap 0 -NoVSync
```

In a clone of this repository, `.\install.ps1` takes the same parameters and uses the local profile files.

## Undo

```powershell
& ([scriptblock]::Create((irm https://raw.githubusercontent.com/26zl/nvidia-profiles/main/install.ps1))) -Undo
```

Every profile the script changed goes back to how it was before the first install. Profiles it created stay, without settings. Profile Inspector cannot write the NVIDIA App's DLSS model preset choice, so if you had picked one, pick it again in the NVIDIA App. The backup from step 3 and a log of each import and undo are in `%LOCALAPPDATA%\nvidia-profiles`.

## What the settings do

Global profile:

- G-SYNC on in fullscreen and windowed mode, V-Sync forced on, and a frame rate cap just below the refresh rate. G-SYNC follows the frame rate, V-Sync removes the tearing left by frame time spikes, and the cap keeps the frame rate under the refresh rate, where V-Sync would add input lag.
- DLSS Super Resolution, Ray Reconstruction and Frame Generation use the newest DLSS version the driver has, with NVIDIA's recommended presets.
- Low Latency Mode off, since games with NVIDIA Reflex handle latency themselves. Preferred refresh rate: highest available. Shader cache: 16 GB. FXAA, MFAA, ambient occlusion and sharpening off.

Competitive games (Counter-Strike 2, Call of Duty: Black Ops 6 and 7, Hood Warfare 2, EA SPORTS FC 27) add Ultra Low Latency, one pre-rendered frame and "Prefer maximum performance". Counter-Strike 2 and Hood Warfare 2 turn the frame rate cap off.

Most other game profiles only hold the NVIDIA App's "Streamline override: off" and take the rest from the global profile.

## Will it work on my PC?

- It works with any NVIDIA graphics card on 64-bit Windows 10 or 11 with a recent driver. An older driver skips settings it does not know, and the script lists them.
- DLSS needs an RTX card, frame generation an RTX 40 or 50 series card and multi frame generation an RTX 50. On other cards these settings do nothing.
- The global setup expects a G-SYNC or G-SYNC Compatible monitor with G-SYNC turned on in the NVIDIA Control Panel. On a screen without variable refresh rate, install with `-FrameRateCap 0 -NoVSync`. That turns the cap off and leaves V-Sync to each game in every profile, because forced V-Sync without G-SYNC adds input lag, and stutter when the frame rate is under the refresh rate. Pass both on every install: a run without them sets the cap and forces V-Sync on again.
- Laptops work too. With Optimus the built-in screen is usually driven by the integrated GPU, so G-SYNC only works there in dGPU (MUX) mode or with Advanced Optimus. Without either, use `-FrameRateCap 0 -NoVSync`. The competitive game profiles keep the GPU at full clocks, which costs battery.
- The script prints the cap it picks. It goes by the fastest screen that is on and connected to the NVIDIA card, or by the fastest screen that is on when the NVIDIA card drives none. With several monitors it may not suit all of them; set it yourself with `-FrameRateCap`.
- AMD and Intel graphics are not supported. The script stops on a PC without an NVIDIA card.

## Without the script

Install Profile Inspector with `winget install --id Orbmu2k.nvidiaProfileInspector --exact` and import a file from `profiles/`. `all-profiles.nip` has every profile, including my 165 FPS cap; `global/`, `games/` and `apps/` have one file per profile.

```powershell
nvpi -mergeImport ".\profiles\games\Counter-strike 2.nip"
```

`-mergeImport` writes the settings in the file and keeps the rest of the profile. `-replaceImport` resets each profile in the file first.

## Back up your own settings

Fork the repository, change settings in the NVIDIA App, the NVIDIA Control Panel or Profile Inspector, and run:

```powershell
.\scripts\Export-NvidiaProfiles.ps1 -Commit
```

This exports every customized profile, writes `profiles/` and SETTINGS.md, then commits and pushes. Without `-Commit` it only writes the files. After a clean driver install the driver has lost its profiles, so the script stops instead of overwriting the backup: restore first, or pass `-AllowRemoval` if you deleted the profiles on purpose.

`.\scripts\Register-BackupTask.ps1` sets up a scheduled task that runs the backup every Sunday at 20:00 (`-DayOfWeek` and `-At` change that, `-Unregister` removes it). The log is `%LOCALAPPDATA%\nvidia-profiles\backup.log`, and Windows shows a notification when a backup fails.

## License

[MIT](LICENSE). Not affiliated with NVIDIA.
