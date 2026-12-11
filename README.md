# Hades Online

Online two-player co-op mod for **Hades** (Supergiant Games, Steam, game version V1.38290).
Work in progress: milestone M1 (each player sees the other player's hero; enemies and rooms
are not synchronised yet). See [docs/DESIGN.md](docs/DESIGN.md).

Hades 的在线双人联机 mod（开发中，当前为 M1：双方能看到对方的角色，敌人和房间还未同步）。

## Install / 安装

1. Download `HadesOnline-<version>.zip` from the [Releases](../../releases) page.
   从 Releases 页面下载 `HadesOnline-<版本>.zip`。
2. Close Hades, unzip anywhere (not into the game folder), double-click `install.cmd`.
   关闭 Hades，解压到任意位置（不要解压进游戏目录），双击 `install.cmd`。
3. Read `INSTALL.txt` in the zip (English + 中文) for hosting, joining and logs.
   包里的 `INSTALL.txt`（中英文）说明了如何做主机、加入以及日志位置。

Back up `Documents\Saved Games\Hades` first, and play on a save slot you do not mind
experimenting with. / 先备份「文档\Saved Games\Hades」，并使用可以随便试验的存档位。

## Build from source

Requirements: Visual Studio Build Tools 2022 (C++ workload), CMake, git.

```powershell
git clone --recurse-submodules <this repository>
powershell -NoProfile -ExecutionPolicy Bypass -File tools\build.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File tools\package.ps1   # -> dist\HadesOnline-<version>.zip
```

`tools\deploy.ps1` installs a build into the local game folder (`-Uninstall` removes it).

## Credits

Built on MIT-licensed work by TheNormalnij: HadesModLoader, HadesMainMenuAPI, HadesCoopMod
(git submodules under `upstream/`), and ENet (`native/third_party/enet`). See [NOTICE](NOTICE).
License: MIT ([LICENSE](LICENSE)).
