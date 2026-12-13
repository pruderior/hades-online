# Hades Online

Online co-op mod for **Hades** (Supergiant Games, Steam, game version V1.38290): up to
4 players, the host makes a room, friends join through Steam. Current version: **0.6.5**
(prerelease). Design: [docs/DESIGN.md](docs/DESIGN.md).

[中文](#中文) · [English](#english)

---

## 中文

Hades（哈迪斯）的在线联机 mod，最多 4 人：主机建房，其他人通过 Steam 好友加入。当前版本
**0.6.5**（预发布）。

### 能做什么

- **只用主机的存档**：主机照常选存档位；客机没有选存档界面，收到主机存档的一份副本，
  从同一个地方、同样的进度开始。客机自己的存档不会被使用或修改。
- **跟着主机走**：主机开始逃脱，客机自动进入同一个房间；每个人保留自己的英雄（血量、
  武器、形态、信物、祝福）。
- **同一批敌人**：所有电脑上敌人、位置、攻击和死亡都相同；你自己的攻击会算数（由主机的
  游戏结算），敌人打你在你自己的电脑上判定。每多一个玩家，敌人血量 +50%。
- **选门投票**：房间的门打开后，每个人走到一扇门前按 **E**（「继续前进」）就是投票，可以
  改票。所有人都投完后，从所有票里随机抽一票（选同一扇门的人越多越可能），大家一起从那
  扇门走。要先拿自己的房间奖励才能投票。倒地的玩家不用投；第一票之后 2 分钟还没投的人不再等
  （最后 30 秒有提示）。第一个房间要等所有人拿完祝福才开打（最多 60 秒）。
- **奖励每人一份**：祝福、力量石榴、代达罗斯之锤、赫尔墨斯、混沌、半人马之心，每个玩家
  都有自己的一份，从自己的选项里选（按自己已有的祝福抽取）。冥币和卡戎的商店也是每人一
  份：各有各的钱包、商店、许愿井和净化池。暗黑、宝石、钥匙、花蜜只归主机。
- **右上角玩家列表**：每个人的名字和血量（自己那行金色带 *），倒地/暂停会注明，开门时显
  示每个人投的门。别的玩家头顶还有名字和血条。
- **Boss**：每个人都能看到 Boss、它的对话（主机关掉时所有人一起关）和被打败的画面。
- **倒地**：血量归零（死亡抗拒用完）时倒地而不是死亡，本房间战斗结束时以一半血量站起来；
  所有人都倒地，这次逃脱对所有人结束。
- **离开**：任何人可以随时退出；主机退出或回到主菜单时，客机会收到提示并回到主菜单。

### 还不支持 / 已知问题

- 和 Boss 以外的角色对话需要主机点击，客机等待。
- 客机祝福带来的效果（厄运、眩晕、寒冷、虚弱等）会作用到主机的敌人，个别种类复制不过去。
- 卡戎商店的食物满血时买不了（原版规则，只会抖一下）。
- 开着中文输入法时 WASD / E 可能被输入法吞掉，请切到英文输入。

### 安装与游玩

1. 从 [Releases](../../releases) 页面下载 `HadesOnline-<版本>.zip`（每个玩家都要装同一个
   版本；0.6.x 不能和 0.5.x 连接）。
2. 关闭 Hades，解压到任意位置（不要解压进游戏目录），双击 `install.cmd`。
3. **从 Steam 启动 Hades**（Steam 加入需要 Steam 启动游戏）。
4. 主机：主菜单 →「游戏模式」→ Online →「Host (Steam + IP)」，再按「Start game」选存档位。
5. 客机（主机的 Steam 好友）：打开同一个 Online 页面，点「Join …'s game」按钮；也可以用
   Steam 的「加入游戏」或邀请。
6. 包里的 `INSTALL.txt`（中英文）有完整说明、IP 直连方式和日志位置。

**先备份**「文档\Saved Games\Hades」（有的电脑上「文档」在 OneDrive 里），主机请用可以随便试
验的存档位。遇到问题请关闭游戏后，把 `文档\Saved Games\Hades\HadesOnline.log` 和
`Hades.log` 发回，并记下出问题的时间。

---

## English

Online co-op for Hades, up to 4 players: the host makes a room, friends join through Steam.
Current version **0.6.5** (prerelease).

### What it does

- **Only the host's save is used**: the host picks a save slot as usual; guests have no save
  slot screen and play a copy of the host's save, so everybody starts in the same place with
  the same progress. A guest's own saves are never used or changed.
- **Guests follow the host** into every room; each player keeps their own hero (health,
  weapon, aspect, keepsake, boons).
- **The same enemies** on every PC (positions, attacks, deaths); your own hits count (the
  host's game applies them); enemies hit you on your own PC. Enemies have +50% health per
  extra player.
- **Door vote**: when a room's doors open, every player stands at a door and presses **E**
  (Proceed) to vote, and can change it. When everybody has voted, one vote is drawn at random
  (a door more players chose is more likely) and everybody goes through it. Take your own
  room reward first. A downed player does not vote; 2 minutes after the first vote, the vote
  closes without those who have not voted (a warning 30 s before). The first room's fight
  starts when everybody has taken their boon (at most 60 s).
- **Rewards per player**: boon, Pom of Power, Daedalus hammer, Hermes, Chaos, Centaur heart:
  every player gets their own and picks from their own choices. Obols and Charon's shop are
  per player too (own purse, shop, well and purging pool). Darkness, gems, keys and nectar
  are the host's.
- **Player list** at the top right: name and health of everybody (yours in gold with *),
  down/paused, and each player's door vote. Name and health bar above the other heroes too.
- **Bosses**: everybody sees the boss, its dialogue (closed for everybody when the host closes
  it) and its defeat.
- **Down, not dead** while another player is up; everybody stands up with half health when the
  room's fight ends; when everybody is down, the escape is over for all.
- **Leaving**: anybody can quit at any time; when the host quits or goes back to its main menu,
  the guests are told and go back to theirs.

### Not yet / known

- Dialogue with characters other than bosses needs the host's clicks; the guests wait.
- A guest's boon effects (Doom, stun, chill, weak, ...) reach the host's enemies; a few kinds cannot be copied.
- Charon's food cannot be bought at full health (the game's own rule: it only shakes).
- A Chinese input method can swallow WASD / E: switch to English input.

### Install and play

1. Download `HadesOnline-<version>.zip` from [Releases](../../releases) (every player needs
   the same version; 0.6.x does not connect to 0.5.x).
2. Close Hades, unzip anywhere (not into the game folder), double-click `install.cmd`.
3. **Start Hades from Steam** (joining through Steam needs it).
4. Host: main menu -> "Select gamemode" -> Online -> "Host (Steam + IP)", then "Start game" and
   pick a save slot.
5. Guests (the host's Steam friends): open the same Online page and click "Join …'s game", or
   use Steam's "Join Game" / an invitation.
6. `INSTALL.txt` in the zip (English + 中文) has the details, IP join and where the logs are.

**Back up** `Documents\Saved Games\Hades` first, and host on a save slot you do not mind
experimenting with. To report a problem, close the game and send
`Documents\Saved Games\Hades\HadesOnline.log` and `Hades.log` with the time it happened.

---

## Build from source

Requirements: Visual Studio Build Tools 2022 (C++ workload), CMake, git.

```powershell
git clone --recurse-submodules <this repository>
powershell -NoProfile -ExecutionPolicy Bypass -File tools\build.ps1 -Test
powershell -NoProfile -ExecutionPolicy Bypass -File tools\package.ps1   # -> dist\HadesOnline-<version>.zip
```

`tools\deploy.ps1` installs a build into the local game folder (`-Uninstall` removes it).

## Credits

Built on MIT-licensed work by TheNormalnij: HadesModLoader, HadesMainMenuAPI, HadesCoopMod
(git submodules under `upstream/`), and ENet (`native/third_party/enet`). See [NOTICE](NOTICE).
License: MIT ([LICENSE](LICENSE)).
