# Hades Online — 联机 mod 设计（v0.1，2026-12-09）

目标：给 Hades 1（Steam 版）做一个开源（MIT）的双人在线合作 mod。两台电脑各跑一份游戏，同一次逃脱，各自屏幕、各自选祝福、各自存档，敌人血量加成。

本文是执行者（Opus 子代理）的工作依据。标了「待验证」的地方由里程碑 M0 的实验确认，结论回写到本文。

## 1. 已确认的事实

- 游戏：`C:\Program Files (x86)\Steam\steamapps\common\Hades`，Steam buildid 10929685，有 `x64`（DX，`EngineWin64s.dll`）和 `x64Vk`（Vulkan，`EngineWin64sv.dll`）两套，都带引擎 PDB。脚本是 Lua 5.2（`lua52.dll`），游戏逻辑在 `Content\Scripts\*.lua`。
- 上游（都在 `upstream/`，MIT，作者 TheNormalnij）：
  - `HadesModLoader`：`xinput` 代理 DLL 加载 `HadesModCore.dll`。Core 扫描 `Content\Mods\<目录>\meta.sjson`，按 `Library` 加载原生 DLL（导出 `HadesModInit / HadesModLuaCreated / HadesModStart / HadesModStop`），并在游戏每次重建 Lua 状态、加载 `Main.lua` 之前执行该目录的 `init.lua`。引擎函数地址通过 `dbghelp` + PDB **按符号名**解析（`IModApi::GetSymbolAddress`），不依赖硬编码偏移。提供 Lua 全局 `ModRequire`、`SetTempRuntimeData/GetTempRuntimeData`。
  - `HadesMainMenuAPI`：`MainMenuAPIAddGamemode(name, fn)` 往主菜单加模式，可建菜单页、按钮、文本框。
  - `HadesCoopMod`：同屏双人。原生侧用 `sgg::PlayerManager::AddPlayer`、`sgg::UnitManager::CreatePlayerUnit` 造出第二个 `Player` + `PlayerUnit`；Lua 侧用「英雄上下文」（`HeroContext.lua`：按协程把 `CurrentRun.Hero` 切到对应英雄）让原版脚本对两个英雄都成立，并已处理敌人索敌、伤害、祝福掉落、死亡、存档、UI。
- 本机目前**没有** C++ 工具链（无 MSVC、无 CMake），需要安装 VS Build Tools 2022。

## 2. 总体架构

```
 主机 PC                                   客机 PC
 ┌───────────────────────────┐            ┌───────────────────────────┐
 │ Hades.exe                 │            │ Hades.exe                 │
 │  英雄 H（本机输入，权威）    │◀── UDP ───▶│  英雄 G（本机输入，权威）    │
 │  傀儡 G（网络输入+校正）     │            │  傀儡 H（网络输入+校正）     │
 │  敌人/房间/随机：权威        │            │  敌人：主机的镜像，AI 关闭   │
 └───────────────────────────┘            └───────────────────────────┘
```

权威划分：

| 状态 | 谁说了算 | 说明 |
|---|---|---|
| 自己英雄的位置、血量、祝福、死亡 | 各自本机 | 对方机器上的傀儡无敌，血量只显示 |
| 敌人生成、AI、位置、血量、死亡 | 主机 | 客机关闭敌人 AI，只按主机快照和事件表现 |
| 对敌人造成的伤害 | 主机 | 主机上的傀儡 G 是真实的 `PlayerUnit`，带 G 的武器和祝福，它打中敌人即生效。客机本地打镜像敌人只做表现 |
| 敌人对英雄的伤害 | 被打的那台机器 | 主机广播「敌人开火」事件，客机让镜像敌人开同一发，弹道在本地判定是否打中本机英雄 |
| 房间序列、遭遇、奖励类型、随机种子 | 主机 | 客机覆盖本地随机结果 |
| 过门 | 主机发起，等双方就绪 | 对方选祝福或购物时门等待 |

傀儡的驱动方式（**待验证 S3**）：首选「输入复制」——把远端玩家的手柄/键鼠状态经网络送来，注入本机第二个 `Player` 的输入（`InputHandler` / `GamePadHandler`，其中有 `mStateOverrided` 字段），再用 20 Hz 的位置/朝向快照做平滑校正。这样蓄力、冲刺、各武器形态和祝福特效都由引擎按原样模拟，不用逐个武器写同步。若输入注入不可行，退回 Lua 层的事件复制（位置快照 + 开火/冲刺/动画事件）。

玩法规则（已与用户确认）：2 人；各自选祝福（沿用 CoopMod 的「每人一份掉落」模式，各机只显示本机英雄的选择界面）；各自存档（局外成长、货币归各自档）；敌人血量 ×1.5（主机上乘）；协议里所有消息带 `playerId`，不写死 2 人。

## 3. 组件

一个 mod：`Content\Mods\HadesOnline\`。

- **原生 `HadesOnline.dll`**（C++20，MSVC，静态 CRT，CMake，与上游一致）
  - `coop/`：从 HadesCoopMod `game/src` 并入的第二玩家创建代码（保留版权声明）。
  - `net/`：传输层接口 `ITransport`（`Host / Connect / Send(channel, reliable, bytes) / Poll / Close`）。第一实现用 ENet（MIT，源码并入 `third_party/enet`），默认 UDP 27016，支持局域网广播发现和手填地址。网络在后台线程收发，与 Lua 之间用无锁/加锁队列交换，Lua 状态只在游戏线程触碰。
  - `input/`：远端输入注入（S3 结论决定实现）。
  - `lua/`：导出给 Lua 的函数：
    - `OnlineHost(port)`、`OnlineConnect(addr, port)`、`OnlineDisconnect()`、`OnlineState()`
    - `OnlineSend(msgType, reliable, table)`：原生侧把 Lua 表编码成紧凑二进制（msgpack 子集：nil/bool/number/string/array/map）
    - `OnlinePoll()`：返回本帧收到的消息数组，由 Lua 每帧调用
    - `OnlineLog(text)`：写 `Documents\Saved Games\Hades\HadesOnline.log`
    - 以及并入的 `Coop*` 函数
- **Lua 脚本**
  - `scripts/coop/`：HadesCoopMod `game/scripts` 的分叉（英雄上下文、敌人索敌、伤害、掉落、UI）。联机模式下去掉同屏专属的部分（分屏相机、双手柄选择、P2 的本地 UI）。
  - `scripts/net/`：`Session.lua`（连接状态机、握手、版本校验）、`Sync*.lua`（英雄、敌人、房间、掉落各一个模块）、`Menu.lua`（主菜单「联机：创建 / 加入 / 连接设置」）。
- **第二阶段传输**：Steam P2P（通过游戏自带的 `steam_api64.dll` 调 `ISteamNetworkingMessages` 或旧版 `ISteamNetworking`，好友邀请 + NAT 穿透 + 中继）。实现为另一个 `ITransport`，上层不变。SDK 版本是否支持属于**待验证 S4**，不阻塞前面的里程碑。

## 4. 协议草案

通道：0 = 可靠有序（事件），1 = 不可靠（快照）。每条消息 `{t = 类型, p = playerId, ...}`。

| 类型 | 通道 | 方向 | 内容 |
|---|---|---|---|
| `Hello / Welcome` | 0 | 双向 | 协议版本、mod 版本、游戏 build、武器/信物/镜子配置摘要 |
| `Input` | 1 | 各自 → 对方 | 帧序号、按键位图、移动/瞄准向量（每帧，带最近 3 帧冗余） |
| `HeroSnap` | 1 | 各自 → 对方 | 位置、朝向、血量、状态标志（20 Hz） |
| `HeroEvent` | 0 | 各自 → 对方 | 获得/移除祝福、换武器、死亡、复活、用门、交互 |
| `EnemySpawn / EnemyDespawn` | 0 | 主机 → 客机 | 网络 id、单位名、位置、遭遇信息 |
| `EnemySnap` | 1 | 主机 → 客机 | 批量：网络 id、位置、朝向、血量、动画（10–15 Hz） |
| `EnemyFire` | 0 | 主机 → 客机 | 网络 id、武器名、目标/角度 |
| `RoomEnter` | 0 | 主机 → 客机 | 房间名、种子、遭遇、奖励类型、出口门 |
| `RoomReady / DoorOpen` | 0 | 双向 | 过门握手 |
| `RunStart / RunEnd` | 0 | 主机 → 客机 | 逃脱开始/结束（全灭或通关） |

对象 id：两边引擎各自分配 `ObjectId`，不相同。主机给每个要同步的对象发「网络 id」，两边各维护 `网络 id ↔ 本地 ObjectId` 表。

## 5. 仓库布局

```
hades-online/
  docs/DESIGN.md            本文
  upstream/                 三个上游仓库（git 子模块，钉住提交）
  native/                   HadesOnline.dll（CMakeLists.txt, src/{coop,net,input,lua}, third_party/enet）
  mod/HadesOnline/          meta.sjson, init.lua, scripts/{coop,net}, Localization.sjson
  tools/                    build.ps1, deploy.ps1（装到游戏的 x64 和 x64Vk、Content\Mods），package.ps1（给第二台电脑的 zip）
  LICENSE, NOTICE           MIT；NOTICE 写明并入了 TheNormalnij 的 MIT 代码
```

约定：不修改游戏自带文件，只往 `x64`/`x64Vk` 放加载器 DLL、往 `Content\Mods` 放 mod；`tools/deploy.ps1 -Uninstall` 能完全还原。Windows PowerShell 5.1 兼容（本机没有 `pwsh`）。

## 6. 里程碑

- **M0 可行性验证**（每项都要有日志或截图为证）
  - S1：编译 `HadesModLoader`、`HadesMainMenuAPI`、`HadesCoopMod`，部署到本机，确认游戏启动后加载器生效、主菜单出现 Co-op 项。
  - S2：最小 `HadesOnline.dll`：注册 `OnlineLog` 等 Lua 函数；ENet 在本机回环收发一条消息并写日志。
  - S3：**静态调查已完成（2026-12-09），结论：输入复制可行，采用。** 详见 `docs/S3-input-injection.md`。注入点：detour `sgg::GamePadState::Update`（`void __fastcall(sgg::GamePadState*)`），原函数返回后把远端帧的摇杆和按键写进一个没有实体手柄的槽位 V（如 3）的 `mCurrent[V]` 和按下计数，再用上游的 `AssignGamepad` 把傀儡玩家的 `mControllerIndex` 指到 V；不要置 `mStateOverrided`（会被 `GamePadHandler::Handle` 清空）。上一帧状态和按下/松开沿由引擎自己的拷贝得到。x64 与 x64Vk 的布局一致，只有地址不同，一律按符号名解析。`sgg::PlayerAI` 没有代码，不能用。备选是 Lua 层的 `Move / SetGoalAngle / FireWeaponFromUnit` 等。**仍需进游戏确认**：摇杆数值范围和 Y 轴方向、扳机是轴还是键、远端是键鼠玩家时的瞄准精度（可能要在开火前补 `SetGoalAngle`）、空槽位会不会触发“手柄断开”暂停、本机键鼠会不会被热切换到傀儡。原任务描述：用 PDB 列出输入相关符号（`sgg::InputHandler`、`sgg::GamePadHandler`、`sgg::PlayerUnit`、`sgg::Player` 的成员函数），判断「输入复制」的注入点；给出结论和备选。
  - S4：**已确认（2026-12-09）**。`x64\steam_api64.dll` 里有 `SteamAPI_SteamNetworkingMessages_SteamAPI_v002`、`SteamAPI_ISteamNetworkingMessages_SendMessageToUser / ReceiveMessagesOnChannel / AcceptSessionWithUser`，接口版本 `SteamNetworkingMessages002`、`SteamNetworkingSockets012`；也有 `ISteamMatchmaking_CreateLobby / JoinLobby / InviteUserToLobby`、`ISteamFriends_InviteUserToGame`，以及旧版 `ISteamNetworking_SendP2PPacket`。Steam P2P 传输在 API 层面可行；中继在本游戏 appid 下是否实际连通，要到 M4 运行时验证。
  - S5：同一台电脑能否同时开两个 Hades（决定单机调试流程；不行就用第二台电脑 + `package.ps1`）。
- **M1 连接与大厅**：主菜单创建/加入；握手；在冥府大厅看到对方角色移动（傀儡 + 位置同步）。
- **M2 一间战斗房**：房间与遭遇由主机决定；敌人镜像；伤害与死亡按第 2 节的权威划分。
- **M3 完整逃脱**：过门握手、各自祝福、商店、Boss、死亡与全灭、各自存档。
- **M4 打磨与 Steam 邀请**：断线处理、延迟平滑、Steam P2P 传输、打包发布。

## 6.1 M0 结论与由此做出的决定（2026-12-09）

证据见 `docs/M0-results.md`、`docs/S3-input-injection.md`。

- S1 通过：三个上游项目无补丁编译成功，在本机 DX 和 Vulkan 两个版本上都加载成功，主菜单出现 MainMenuAPI 的「Select gamemode」。代理 DLL 名是 `Xinput9_1_0.dll`。
- S2 通过：`HadesOnline.dll` 的 ENet 传输、编解码、Lua 接口在离线测试和游戏内自检中都通过。
- S5 结论：同一台电脑**不能**双开（第二个进程弹「Hades Already Running」）。游戏对游戏的测试必须用第二台电脑；单机上用离线测试程序、进程内自检和下面的「演示驱动 / 回声模式」。
- 决定 1（Lua 调用）：进程里有两份 Lua（引擎内置一份，`lua52.dll` 一份）。我们的原生代码改为**只调用引擎自己的 Lua C API**（按 PDB 符号解析成函数指针表），不再对引擎的 Lua 状态调用 `lua52.dll` 或静态链接的 Lua。离线测试程序在同一接口后面接真实的 Lua 库。
- 决定 2（路径）：本机「文档」被重定向到 OneDrive（`C:\Users\89718\OneDrive\文档\Saved Games\Hades`）。一律用 `SHGetKnownFolderPath(FOLDERID_Documents)`，不拼 `%USERPROFILE%\Documents`。
- 决定 3（与 CoopMod 的关系）：M1 起把 CoopMod 的原生代码和 Lua 脚本并入 `HadesOnline`，不再部署 `TN_CoopMod`（两者会重复注册函数和钩子）；`TN_MainMenuAPI` 继续作为依赖部署。并入的原生函数保留 `Coop*` 名字，减小分叉差异。
- 决定 4（输入通路留在原生侧）：本机输入的采集、发送、接收、注入都在原生侧完成（不可靠通道、定长二进制帧、小抖动缓冲），不经过 Lua 表。Lua 只开关模式。输入帧是与设备无关的「虚拟手柄帧」：移动向量、瞄准向量、按键位图；手柄玩家直接取本机槽位，键鼠玩家由按键和光标合成。
- 决定 5（单机调试手段）：`演示驱动`——原生侧按脚本生成输入帧（走圈、冲刺、攻击）直接喂给傀儡槽位，用来标定摇杆范围、方向、扳机；`回声模式`——本机输入经 ENet 回环加人工延迟后注入傀儡，傀儡延迟复制自己，用来验证采集 + 传输 + 注入整条链路。两者都由部署目录里的开关文件启用，默认关闭。
- 决定 6（连接生命周期）：游戏在读档时会重建 Lua 状态，所以连接和会话状态保存在原生侧，Lua 重建后用 `OnlineState()` 恢复。在主菜单完成连接和握手，再进存档选择。
- 存档安全：1 号存档位是用户 2023 年的真实存档。任何自动化测试只允许使用 2 号位：用户同意（2026-12-09）把 1 号位复制到 2 号位做测试档，`Profile2*.sav` 即该副本，可随意读写；1 号位不得打开。
- 补记（2026-12-09，M1 实测，详见 `docs/M1-results.md`）：
  - 主菜单期间游戏**不调用** Lua 的 `update()`，会话不能靠包装 `update()` 推进；改由 `GamePadState::Update` 钩子每 ≤30 ms 调用 Lua 全局函数 `HadesOnlineNativeTick()`，并 detour 引擎的 `lua_close`，状态销毁后不再调用。
  - 启动时第一个 Lua 状态里 `OnMenuOpened / OnAnyLoad / OnPreThingCreation / OnUsed` 还不存在（第二个状态里已存在）；对它们的调用经 `scripts/net/Deferred.lua` 推迟到被定义时。
  - 加载器自身 Lua 副本抛出的错误（如 `pcall(ModRequire, ...)` 触发 ModRequire 的 `luaL_error`）会让游戏以 0xC0000409 退出，印证决定 1；用户可编辑的 config.lua 改由 `OnlineLoadModFile`（引擎的 `luaL_loadbufferx`）加载。
  - 游戏存档会序列化所有非函数的 Lua 全局变量，模组状态只放模块局部表，全局只放函数。
- 补记（2026-12-09 晚，局内实测，详见 `docs/M1-results.md`「In-run verification」）：
  - 原生 tick 只在主菜单运行：读档时引擎在加载线程里也执行 Lua，主线程同时调用 `HadesOnlineNativeTick()` 会破坏 Lua 状态（`luaH_set` 崩溃）。现在每个新 Lua 状态默认关闭，由 Lua 在主菜单打开时用 `OnlineNativeTick(true)` 打开，第一次 `update()` 时关闭。
  - 标定结果：摇杆值域 ±1，Y 向上为正；冲刺 A(50)、攻击 X(52)=`Controls::Attack2`、特技 Y(53)=`Attack3`、施放 B(51)=`Attack1`。键盘斜向是等距角 26.57°。`Player.mCursorLocation` 是屏幕坐标，鼠标世界坐标用 `sgg::Cursor::GetWorldLocation`。傀儡忽略右摇杆，按朝向出招，接收端在攻击键按下时用 `Unit::SetCompleteAngle` 把傀儡转向鼠标方向；施放仍可能被手柄辅助瞄准拉偏（待定）。

- 决定 7（朝向由本人机器权威，2026-12-09 游戏内验证后）：输入复制下，傀儡按手柄规则开火，引擎的自动锁定（武器属性 `AutoLock` 等）会把开火方向拧向附近目标，所以键鼠玩家的瞄准在傀儡上不准（实测偏差 16–45°）。改为：(a) 每个输入帧携带本人英雄此刻的**实际朝向角**（引擎处理完本机输入和本机辅助瞄准之后的单位角度，手柄和键鼠玩家都一样），不再传鼠标方向；(b) 接收方每帧在引擎处理输入之前把傀儡朝向设为该角度（`sgg::Unit::SetCompleteAngle`），不只在按住开火键时；(c) 傀儡创建和换武器时，把它所有武器的自动锁定关掉（`SetWeaponProperty{ WeaponName, DestinationId = 傀儡, Property = "AutoLock", Value = false }`，以及数据里出现的 `AutoLockWithMouse`），让开火方向只取决于朝向。验收：回声模式下攻击、特殊攻击、投弹的本体与傀儡开火角度差 ≤ 5°。
- 决定 8（首次双机测试后，2026-12-10，0.2.1）：
  - 事实：(a) Hades 窗口在后台时主循环停止（`Window Inactive`），Lua tick 和菜单阶段的原生 tick 都不跑，但我们的网络线程照常收发、ENet 照常应答 ping；(b) 游戏崩溃后进程可能停在崩溃处理里，网络线程仍然活着；(c) 一方进图时另一方可能还在菜单（另一个 Lua 状态）。
  - 傀儡换装：没有有效的远端 loadout（无武器）时什么都不做，保留默认傀儡；每个 loadout 键只尝试一次（失败也记下键）；每秒最多换装一次。0.2.0 在这条路径上每帧重建傀儡，撑爆渲染资源（pc2 崩溃，pc1 写出 127 万行渲染错误）。
  - Loadout 消息在所有 Lua 状态都接收并 stash（菜单阶段也是），会话离开/丢失时清掉 stash。不新增消息类型，协议版本不变；mod 版本 0.2.1 与 0.2.0 互相拒绝。
  - 存活判定分两级：对端 Lua 消息静默超过 `PeerStallMs`（3 s）= “对端暂停”（软状态：会话保持 Connected，停止向傀儡注入输入并置中，日志记一次进入/恢复）；静默超过 `PeerTimeoutMs`（120 s）或传输层断开 = Lost。自己的主循环停顿（两次 tick 间隔 > 2 s）不计入对端的静默时间。客机握手超时放宽到 60 s，页面提示“主机的游戏窗口可能在后台”。
  - 停顿期间排队的事件：队列满时只丢不可靠通道的消息，可靠消息不丢；恢复后输入抖动缓冲必须直接跳到最新帧，不能回放停顿期间的旧输入。
  - 对端在另一张地图（最近一个 HeroSnap 的 map 与本机不同）时不向傀儡注入输入，日志记一次；房间同步属于 M2。
- 决定 9（只有主机存档，2026-12-11，用户提出；取代 §3 玩法规则里的“各自存档”和 M3 的“各自存档”）：
  - 规则：一次联机只有一个存档，即主机选的那个。客机没有存档的概念：进度、解锁、剧情、货币全部以主机存档为准，客机在联机里拿到的局外收益不写回自己的任何存档。“各自选祝福”不变（局内构筑仍然各归各的英雄）。
  - 流程：主机在 Online 页面按 Host 后自己选存档位；客机不再出现存档选择界面，连接后显示“等待主机存档”，收到后自动载入。主机把存档字节（`ProfileN.sav`，约 600 KB，以及 `ProfileN_Temp.sav`）和影响玩法的本机选项（如 `EasyMode`）通过可靠通道发给客机。
  - 客机载入的是主机存档的副本，所以两边从同一张地图、同一套解锁和局外成长开始；中途加入时，客机的英雄就是主机英雄当时的副本。
  - 客机自己的 4 个存档位绝不能被写：副本放在 mod 专用的位置。首选不经过 `ProfileN` 文件（引擎有 `sgg::ProgressManager::Load/LoadAsync/Restore(BinaryLoadData*)` 和 `NEXT_SAVE_NAME`，需验证能否用自定义存档名或内存缓冲载入，并让之后的自动存档也写到专用名字）；退路是只占用一个带 mod 标记文件的空存档位，遇到没有标记的存档就拒绝。
  - 同步时机：连接后一次；之后主机每次存档（进房间、回冥府）可以再发，用作客机重新同步或断线重连的基准。
  - 这不等于“同一局”：房间序列、敌人、随机数仍需主机权威同步（M2/M3 不变）。但两边 `GameState` 相同是它的前提，也顺带消掉 loadout 合法性检查、God Mode 不一致这类问题。
  - 待验证：自定义存档名/内存载入是否可行；Steam 云同步会不会把客机的副本传上去（两台用同一个 Steam 账号时尤其要查）；游戏内“退出到主菜单”“放弃本次逃脱”在客机上的行为。
- 决定 10（2026-12-11，修订决定 8 的 120 秒上限）：对端 Lua 消息静默不再导致 Lost。只要传输层连着（对端进程和网络线程还在），就一直是“对端暂停”；Lost 只来自传输层断开或对端发 Bye。原因：一个人操作两台电脑、或任一台上有别的窗口抢焦点时，Hades 在后台超过两分钟很常见（0.2.1 实测即因此断线）。`PeerTimeoutMs` 改为配置项，默认 0 = 不限。

- 决定 11（首次双机测试 0.3.0 之后，2026-12-11，0.3.1；证据见 `docs/M1-results.md`「0.3.1」）：
  - 事实：(a) 0.3.0 双机测试里“换装傀儡把本机英雄的武器改了”并不是换装造成的：同屏 fork 存档时，若主英雄 `IsDead`（冥府里跑完一局后总是如此），`SaveHooks` 把第一个活着的英雄——也就是傀儡——存成 `CurrentRun.Hero`，真主英雄放进 `CurrentRun.CoopWorkaroundMainHero`；读档时 `CoopInit`（OnPreThingCreation）比 `DoPatches` 把它换回来更早，于是本机“主英雄”先是上一局的傀儡表（默认剑，aspect 按本档 `LastWeaponUpgradeData.SwordWeapon` = 4），直到庭院的 `DeathAreaRoomTransition` 才换成真英雄（弓，aspect 3）。两台读同一个档，所以都先发 `SwordWeapon|4` 再发 `BowWeapon|3`，本机单元在下一次换图前一直拿着剑。(b) 同时确有一处泄漏：读档时第二英雄在英雄上下文建立之前创建，`EquipWeaponUpgrade/AddTraitToHero` 落到本机英雄上（多出 `SwordConsecrationTrait`，`GameState.LastInteractedWeaponUpgrade` 被改）。(c) pc1 被切到卧室：pc2 的英雄读档后从卧室门口（`HeroStartPoint`）走出来，它的 HeroSnap 把 pc1 上的傀儡瞬移进庭院卧室门 421119 的自动使用范围（`AutoActivate`，140），引擎对傀儡单元触发 `OnUsed`，fork 只拦 `UseEscapeDoor`，`DeathAreaSwitchRoom` 在傀儡上下文里执行，存档并换图。单机复现：把傀儡放到门上，1.3 s 后存档、进卧室。
  - 规则 1（傀儡只是显示）：在本机是傀儡的英雄不触发任何本机交互：Use、自动使用/触碰、门、武器架、NPC、拾取、祝福选择、换房间、使用提示都不行。唯一关口是 `CoopPlayers.InteractionAllowed(unitId)`：联机模式下（`SyncHero.Init` 打开）只有本机主英雄的单元可以，`UseHooks` 的所有 `OnUsed / OnActiveUseTarget / OnActiveUseTargetLost` 分支、`ControlHooks` 的非战斗按键（Gift、Codex、AdvancedTooltip……）都先问它，被拒的记一行日志（同一单元同一对象 5 秒一次）。同屏模式（没有 SyncHero）不受影响。远端玩家的交互以后（M2/M3）只通过显式消息到达本机。
  - 规则 2（给傀儡换装不碰本机）：傀儡的创建和换装不读不写本机英雄和本机 GameState。`HeroContext.RunAsHero` 在上下文元表还没装上时也把 `CurrentRun.Hero` 临时设成傀儡；`SyncHero` 的 `PuppetScope` 在每条路径（包括出错）上恢复 `LastWeaponUpgradeData[武器]`（aspect 覆盖）、`LastInteractedWeaponUpgrade`、`LastPickedTraitName`、`LastAwardTrait/LastAssistTrait`、`CurrentRun.TraitCache / InvulnerableFlags / PhasingFlags`、`CurrentRoom.AcquiredSlot`；没有远端 loadout 的默认傀儡不再用本机的信物/援助（`noDefaults`）。每次创建/换装/单元初始化之后比较本机 loadout 键、武器、祝福列表和上述 GameState 字段，不同就记 `[sync] ERROR: ... changed the LOCAL hero/GameState` 两个键都写上。联机模式下存档不再把傀儡存成 `CurrentRun.Hero`；`CoopInit` 优先取 `CoopWorkaroundMainHero`，冥府换图前若主英雄不是本局英雄就纠正（兼容 0.3.0 写的档）。两人同武器同 aspect 是正常情况。
  - 规则 3（后台继续跑）：引擎在失焦时（`WinSubProc` 处理 `WM_ACTIVATE` 记 “Window Inactive”，`sgg::App`+0x18 = 0）靠 `ConfigOptions::RequireFocusToUpdate`（默认 true）让 `ScreenManager::Update` 直接返回（不更新游戏、不调 Lua `update()`）、`App::Update` 暂停全部 FMOD 事件、渲染线程不画；全屏时 `WM_KILLFOCUS` 还会最小化窗口。会话存在时（`Connected`，含对端暂停和离线测试；由 Lua 用 `OnlineBackgroundRun` 通知原生）detour `ScreenManager::Update`，只在这一次调用期间把 `RequireFocusToUpdate` 置 false，所以模拟、Lua tick、输入复制继续，音频暂停和最小化保持原样；没有会话时行为与原版相同。窗口不在前台时，本机所有实体手柄槽每帧清零（引擎设置了 `SDL_JOYSTICK_ALLOW_BACKGROUND_EVENTS`，否则后台手柄会驱动本机英雄），发给对端的输入帧只保留朝向；键鼠事件 SDL 只发给有焦点的窗口。
  - 规则 4：已在 Hosting / Handshake / Connected 时再按 Host 什么也不做（日志记一次），不再重启主机。
  - 规则 5（补 0.3.0 的缺口）：本机处于客机模式时，若自己的存档界面让引擎读一个不是客机副本的存档（`SetDoLoadName` 钩子），先结束客机会话：发 Bye、断开、关客机模式（关保护、恢复 profile 名）、丢掉 stash 里的会话，然后照常读档，玩家自己的存档照常保存。主机显示客机离开并继续监听（0.3.0 行为）。
  - 协议版本仍为 3（没有新消息、没有改消息）；mod 版本 0.3.1，与 0.3.0 互相拒绝（mod version mismatch）。
  - 规则 3 的补充（实现时发现）：全屏失焦会最小化，而最小化时 The Forge 的主循环根本不调 `Update`，所以另 detour `handleMessages`，会话存在且窗口最小化时每 16 ms 调一次 `sgg::App::Update`（只模拟，不画）。任何一处读写出错就关闭该功能，退回原版行为。
- 决定 12（用户 2026-12-11 提出：最多 4 人；取代第 3 节的“2 人”）：
  - 规模：主机 + 最多 3 个客机。星形拓扑：客机只连主机，客机之间的 `Input / HeroSnap / Loadout / HeroEvent` 由主机按 `playerId` 转发（不可靠消息原样转发、保留原序号，不在主机上重排）。主机分配 `playerId` 1..4，1 是主机。
  - 每台电脑：1 个本机英雄 + 最多 3 个傀儡。傀儡的虚拟手柄槽按 `playerId` 固定分配（引擎 4 个手柄槽；本机用键鼠或实体手柄占 1 个，其余给傀儡；本机实体手柄所在槽与傀儡槽冲突时把傀儡挪到空槽）。原生的输入发送/注入/抖动缓冲、`SyncHero` 的 loadout、快照、纠正、统计全部按 `playerId` 建表；fork 里写死“第 2 人”的地方（`Hero2`、`GetHero(2)`、`SecondPlayerUI`、`DamageHooks`、`UIHooks`，约 25 处）改成遍历。
  - 会话：主机端按对端各有一套握手/存活状态；客机中途加入、离开只增删对应傀儡，不影响其他人。存档（决定 9）发给每个新加入的客机。敌人血量倍率 = 1 + 0.5 ×（人数 − 1），在主机上乘。
  - 以后所有协议（M2 的房间/敌人同步在内）都按 N 人设计：消息带 `playerId`，主机是唯一权威和唯一转发点。
  - 验证方式：用户只有两台电脑，3–4 人用单进程回环（一个游戏里跑主机 + 多个客机端）和自测覆盖，真实 4 人要等 Steam 好友联机。
- 决定 13（用户 2026-12-11 提出：主机建房，其他人通过 Steam 好友加入；原属 M4，提前）：
  - 传输：新增 `SteamTransport`，与 `EnetTransport` 并列在 `ITransport` 之后，上层不变。用游戏自带的 `steam_api64.dll`（SteamNetworkingSockets012、ISteamMatchmaking、ISteamFriends，扁平 C 接口，自己写最小声明，不引入也不分发 Steamworks SDK 头文件）。连接用 `ISteamNetworkingSockets::CreateListenSocketP2P / ConnectP2P`（按 SteamID，走 Steam 中继，不需要 IP 和端口映射）。
  - 发现与加入：主机建好友可见的大厅（`CreateLobby`，上限 4，大厅数据里写 mod 版本和协议版本）；主机在 Online 页面点“邀请好友”打开 Steam 邀请界面（`ActivateGameOverlayInviteDialog`），并设置 rich presence 让好友列表出现“加入游戏”。客机通过 `GameLobbyJoinRequested_t` / `GameRichPresenceJoinRequested_t` 回调得到大厅，进大厅读主机 SteamID 后 P2P 连接；游戏未启动时点加入，Steam 会带 `+connect_lobby` 启动，mod 启动后读启动参数自动加入。
  - 回调：游戏自己调用 `SteamAPI_RunCallbacks`，mod 用 `SteamAPI_RegisterCallback` 注册（需要与 `CCallbackBase` 二进制布局一致的对象）。若不可行，退路是自己轮询大厅状态。
  - 玩家名用 Steam 昵称（`GetFriendPersonaName`）。IP 直连保留为局域网/开发用的备选入口。
  - 前提：每人一个拥有 Hades 的 Steam 账号。pc1（…7244）与 pc2（…6585）是不同账号，可以在这两台上测。
  - 待验证：在本游戏 appid 下建大厅和中继连通是否实际可用；Steam overlay 未启用时的邀请途径；回调注册的二进制兼容。
- 决定 14（用户 2026-12-11 提出：别人的血条界面可以简化）：
  - 联机模式下不显示 fork 的第二玩家整套 HUD（右下角的血条、死亡抗拒、弹药等）。每个远端英雄只有头顶一条细血条加名字，跟随单位；血量来自 `HeroSnap`（已含血量，补上最大血量）。倒地/死亡用血条变灰表示。本机 HUD 不变。
  - 同屏模式（非联机）保留 fork 原有界面。
- 决定 15（0.3.1 留下的三个问题，定给 M2/M3）：
  - 本机英雄死亡而傀儡还活着时，fork 会把英雄上下文切给傀儡：联机模式下禁止。本机英雄的死亡只由本机处理；其余玩家都活着时的观战/复活规则在 M3 定。
  - 联机模式下存档不保存任何傀儡（`CurrentRun.Hero2` 等），读档时遇到旧档里的傀儡数据直接丢弃；傀儡永远由会话状态重建。
  - 需要“第二个英雄”参与的流程（出口门、祝福掉落）一律通过显式消息，由主机裁决，不靠傀儡触发本机交互。
- 决定 16（0.3.1 双机测试，2026-12-11：输入复制与帧率无关）：
  - 事实：输入帧是“发送端每个引擎帧一帧”，接收端每个引擎帧消费一帧。pc1 约 90 帧/秒，pc2 最小化时按 16 ms 一步约 61 帧/秒，pc2 上每 5 秒丢约 145 帧（`dropped`），缓冲深度顶在 6–7。两台电脑刷新率不同（60/144 Hz）时前台也会这样；被丢的帧里若正好有一次点按，对方就看不到那次攻击。
  - 规则：接收端每个引擎帧把“按发送端时间已到期”的帧全部取出合并成一帧再注入：摇杆、朝向、持续按住的键取最新一帧；“按下沿”取并集（合并区间内按下又松开的键，在这一帧里算按下，下一帧松开），所以点按不会丢。接收端比发送端快时重复最近一帧（没有新的按下沿）。发送端每帧带自己的时间戳（毫秒），接收端用它和抖动缓冲的目标延迟决定到期，不再用“一帧换一帧”。
  - 统计里把“合并掉的帧”和“真正丢失的帧”分开记。
- 决定 17（0.5.0 的流程，2026-12-11；配合决定 13）：
  - 主机不再等第一个客机：点 Host（或“Steam 建房”）后立刻进存档位选择并进入游戏，会话处于“主机、0 个客机”也算已建立；其他人随时加入（0.4.0 已支持中途加入：给新客机单独发存档、建傀儡）。原因：好友是陆续加入的，主机不该卡在菜单里。
  - 主机在游戏内的入口：暂停菜单之外另给一个固定按键/主菜单 Online 页面的“邀请好友”按钮；Steam overlay 打不开时，好友仍可从好友列表对主机点“加入游戏”（靠大厅 + rich presence）。
  - 客机收到加入请求（`GameLobbyJoinRequested_t` 或启动参数 `+connect_lobby`）时：在主菜单则自动进 Online 页面并加入；已经在自己的存档里游戏时不自动打断，屏幕上提示“回到主菜单后自动加入”，回到主菜单时处理挂起的请求。
  - 版本检查提前到大厅数据：大厅里的 mod 版本/协议号与本机不同时，不连接，直接在页面上说明哪一方需要更新。
  - 主机退出游戏时解散大厅；客机掉线后大厅还在，可以重新加入（重新发存档）。
- 决定 18（0.4.0 双机测试，2026-12-11：开火以本人电脑为准）：
  - 事实：点按全部送达（丢帧 0、过期 0），但弓的短点按在对方电脑的傀儡上少开火：pc1 零时长点击 10 次，pc2 上傀儡开火 0 次；每次按住 120 ms 的 10 次，开火 7 次，且最后一发比本人晚约 1.7 秒。反方向（pc2 点、pc1 看）10/10。与最小化无关。单靠“复制按键、让傀儡自己重演”对蓄力类武器不可靠。
  - 规则：先查清短按在傀儡上不出手的原因并修（比如按下与松开落在同一引擎帧、蓄力最短时间内松开的处理）。此外加一层保险：本人电脑每次武器开火，发一条可靠消息 `HeroFire {p, n, w, a, t}`（本人开火序号、武器名、角度、发送端时间）；接收端把它和傀儡自己重演出的开火按武器名、时间窗配对，窗口内没配上的，直接让傀儡开这一发（`FireWeaponFromUnit`，角度用消息里的）。傀儡多开的（本人没开）撤不回，只计数。
  - 原因（0.4.1 查明）：不是网络问题。弓只在松开时出手，且蓄力至少要到 0.12 秒（`MinChargeToFire` 0.2 × `ChargeTime` 0.6 秒）；本人电脑上按住不到 0.12 秒同样不出箭（本机鼠标 0/30/60/100/120/140/300 ms 各 5 次 → 0/0/0/0/2/5/5 箭）。蓄力按引擎帧累计，所以正好在门槛上的点按（约 120 ms）两台电脑会差一帧，一边出手一边不出手。上面“零时长 0/10”是本人也没出手；“晚 1.7 秒”是拿两台电脑没对过表的时钟比出来的。
  - 0.4.1 的实现：`HeroFire` 按上面的规则做了（配对窗口 300 ms）；强制补发蓄力武器时，把傀儡的 `MinChargeToFire` 临时设为 0，250 ms 后还原。另外 Start 键不再转发（否则手柄玩家按 Start 会在别人电脑上打开暂停菜单）。
  - 与 M2 的关系：敌人受到的伤害以后由“打出这一下的玩家自己的电脑”上报、主机裁决；傀儡的攻击在别人电脑上只是画面，不结算伤害。所以这里追求的是画面一致，不是数值。
- 决定 19（0.4.0 双机测试，2026-12-11：联机时暂停菜单不停世界）：
  - 事实：主机按 ESC 打开暂停菜单的 10 秒里，本机主循环停了（`own main loop paused for 10437 ms`），不发任何消息；对方看到“host stalled”，并停止注入该玩家的输入。
  - 规则：有会话时，暂停菜单只是盖在上面的界面，世界照常模拟、会话照常收发（做法参照决定 11 规则 3 的后台运行）；菜单开着时本机英雄的输入视为松开。做不到“世界照常模拟”时的底线：会话保持、其他人看到该玩家头顶标“(paused)”、它的傀儡原地不动，且不把它当成掉线或卡死。
- 决定 20（0.5.0 的实现设计，2026-12-11；落实决定 13、17）：
  - 两种传输同时开：新增 `CompositeTransport`（实现 `ITransport`，内部挂 ENet 和 Steam 两个子传输，对上层只露一套 peer 编号）。主机点 Host 时两边都监听；Steam 不可用（没装 Steam、离线、接口缺失）时只开 ENet，不算失败，页面上写明。客机的地址是 `steam:<SteamID64>` 时走 Steam，其余走 ENet。会话层、中继、协议不变，协议号仍为 5（0.4.1 与 0.5.0 可以用 IP 互连）。
  - `SteamTransport`：`ISteamNetworkingSockets` 的 `CreateListenSocketP2P(0)` / `ConnectP2P`；可靠消息用 Reliable|NoNagle，不可靠用 Unreliable|NoNagle；通道号由“可靠/不可靠”还原（协议里可靠恒为通道 0、不可靠恒为通道 1；若不成立，加 1 字节头）。主机只接受“当前是本大厅成员”的 SteamID 的连接，其余直接关掉（否则知道主机 SteamID 的任何人都能连上来拿到存档）。
  - `SteamLobby`（大厅只管发现与邀请，不传游戏数据）：主机建大厅（默认好友可见，上限 4；数据里写 `ho_ver`、`ho_proto`、`ho_host`），满 4 人时设为不可加入，离开/退出游戏时解散。客机进大厅 → 核对版本数据（不一致就退出大厅并在页面说明谁该更新）→ 取大厅所有者的 SteamID → `Session:Join("steam:…")`。大厅状态放在原生层，Lua 状态重建后还在。
  - 加入请求的四个来源：`GameLobbyJoinRequested_t` 回调（游戏运行中接受邀请或点“加入游戏”）；启动参数 `+connect_lobby <id>`（游戏没开时）；Online 页面上的“正在开房的好友”列表（轮询 `GetFriendGamePlayed`，不依赖 Steam overlay）；开发开关 `lobby.flag`（内容为大厅号，给两个账号不是好友时测试用）。
  - 回调：优先 `SteamAPI_RegisterCallback`（对象布局与 `CCallbackBase` 一致）；建大厅、进大厅这类“调用结果”用 `ISteamUtils::IsAPICallCompleted / GetAPICallResult` 轮询，不依赖回调注册。结构体布局：网络部分参照 Valve 开源的 GameNetworkingSockets（BSD-3）头文件，大厅部分按公开 API 文档自己写最小声明，都加 `static_assert`。不引入、不分发 Steamworks SDK。
  - 主机流程：Online 页面点 Host → 页面显示状态和玩家列表，按钮为“Invite friends”（开 Steam 邀请界面）、“Start game”（进存档位选择，0 个客机也可以）、“Back”。进游戏后再邀请：用 Steam 自带的好友列表（Shift+Tab → 好友 →“邀请加入游戏”），或者好友自己点“加入游戏”。
  - 主机状态机：新增“Hosting（0 个客机）”为正常状态，会话保持；最后一个客机离开后回到 Hosting，而不是 Lost。Hosting 且没有任何传输层连接时，暂停菜单和后台运行按原版处理（一个人等好友时可以暂停）；一旦有传输层连接进来（含握手未完成的），按决定 11 规则 3 和决定 19 处理，并且必须能把被暂停菜单停住的世界唤醒，让握手和存档发送继续。
  - 客机流程：在主菜单收到加入请求 → 自动进 Online 页面并加入；在自己的存档里 → 屏幕提示“回到主菜单后加入 <名字> 的游戏”，回主菜单时处理；已经在联机会话里 → 忽略并记日志。
  - 名字：`config.lua` 的 `Player.Name` 不是默认值 "Player" 时用它，否则用 Steam 昵称，再否则 "Player"。
  - 隐私与安全：日志和证据里不写好友的名字和 ID（只写数量）；只记录会话参与者。自动化测试一律用“仅邀请”的私有大厅，不向任何人发邀请。
  - 已知限制：中途加入的客机拿到的是主机磁盘上最近一次存档（最多落后一个房间），世界状态同步属于 M2。真实的中继连通只能双机验证。
- 决定 21（M2 的设计，2026-12-11；细化第 2、4 节，N 人）：
  - 第 0 步（S5，一直没做）：同一台电脑开两个 Hades（第二个直接从 `Hades.exe` 启动，没有 Steam，走 127.0.0.1）。能开的话，客机侧的逻辑就能在一台电脑上用真实的 mod 对真实的 mod 测，不再只靠模拟玩家。两个实例共用存档目录：第二个实例只能当客机（只写 `HadesOnline\Guest.*`），日志文件名按实例区分，1 号位写保护开着。
  - 跟随地图（“同一局”的基础）：主机每次进入新地图（开始逃脱、过门、死亡回大厅），在本机地图加载完成后把自己的 `CurrentRun`（去掉 `Hero`）发给所有客机（可靠、分块，复用存档传输的分块）；客机用它替换自己的 `CurrentRun`，保留自己的 `CurrentRun.Hero`，然后走游戏自己的换图路径（`LoadMap`）进同一个房间。主机开始新逃脱时，客机用游戏自己的建英雄函数为本机英雄建一份新的逃脱英雄。这样客机英雄的血量、武器、以后的祝福都留在自己的电脑上连续存在，不被主机的覆盖。0.3.0 的“整份存档”只在加入时发一次不变。
  - 客机不能自己换图：门、出口、开始逃脱的窗户对客机无效（提示“由主机决定”）；主机用门时先发 `RoomLeave`（客机提示“主机正在前往下一个房间”），到达后发 `RoomState`。过门握手、等人选祝福属于 M3。
  - 遭遇只在主机上运行：客机不生成敌人、不跑敌人 AI、不判定遭遇结束、不解锁出口，全部由主机的事件驱动。
  - 敌人镜像：主机给每个敌人一个网络号。`EnemySpawn`（网络号、单位名、位置、朝向、血量/护甲上限、精英属性）、`EnemySnap`（不可靠，约 15 Hz，批量：位置、朝向、血量、护甲）、`EnemyAnim`（主机上对敌人的 `SetAnimation`）、`EnemyFire`（主机上敌人的 `FireWeaponFromUnit`：武器名、目标的网络号或坐标、角度）、`EnemyDeath`、`EncounterEnd`。客机的镜像敌人照着走位、播动画、开同一发；弹道在各自电脑上模拟。
  - 伤害的归属（沿用决定 18 的原则）：敌人打英雄，由被打的那台电脑判定（只判本机英雄，傀儡无敌）。英雄打敌人，由打的那位玩家自己的电脑判定：客机本地照常算伤害、出数字和受击效果，但不改镜像敌人的血量，把 `EnemyHit {网络号, 伤害, 武器, 是否暴击}` 报给主机；主机把它记到真实的敌人身上，血量随 `EnemySnap` 回来，死亡只认 `EnemyDeath`。傀儡在任何电脑上打中敌人都不结算。主机上敌人仍然把所有英雄（含傀儡）当目标。
  - 敌人血量按人数加成：每多一名玩家 +50%（主机生成时乘）。
  - 倒地：本机英雄死亡（死亡抗拒用完）后不走原版的死亡流程，而是倒地（不可操作、无敌，别人看到灰色血条）；遭遇结束时以 50% 血量站起来；所有玩家都倒地时由主机结束逃脱，主机走原版死亡流程回大厅，客机按“跟随地图”跟回去。同屏分叉里已有的规则能用就沿用。M3 再细化。
  - M2 不做（M3）：各自的祝福和房间奖励（M2 里奖励只在主机上出现）、商店、NPC、混沌门、Boss 的阶段脚本、过门握手、局外进度的再同步。
  - 版本 0.6.0，协议号 6。分两段交付：先“第 0 步 + 跟随地图”（客机进到同一个房间，但看不到敌人），再做敌人镜像。
- 决定 22（M2 第一段的结果与第二段的细化，2026-12-11）：
  - 第一段已完成（提交 `dee9362`，0.6.0-dev，协议号 6）。单机双开成立：引擎用互斥量 `Local\sg_hades` 拒绝第二个实例，开发开关 `multiinstance.flag` 只在第二个实例里把这个名字在内存中改掉；第二个实例只能当客机（没有 Host 按钮、任何 `Profile*` 和 `activeProfile` 写入一律拒绝、被要求加载客机副本以外的存档就自杀），日志写到 `HadesOnline.2.log` / `Hades.2.log`。发布包不带这个开关。
  - 与决定 21 的出入：主机在 `LoadMap` 那一刻抓取 `CurrentRun`（客机从同一状态开始这个房间），自己加载完再发；大厅里换房间也跟随；主机死亡时客机只走死亡流程里英雄的那部分；第一段客机没有房间奖励。
  - 安全发现：引擎崩溃后会调用游戏自带的错误上报程序，它会去删 `Profile1.v.sav`（即使当前玩的是 2 号位）。开发守卫每次都拦住了。现在联机期间和带开发开关时不再调用错误上报程序；崩溃的原因（换图后把血条挂到上一张图的单位上）也已修掉。
  - 第二段（敌人镜像，协议号 7）在决定 21 之上补充：预先摆在地图里的敌人用客机地图里同号的单位当镜像；主机把自己抽到的随机结果（武器、精英属性、翻转）随 `EnemySpawn` 下发；`EnemyHit` 在主机上通过游戏自己的 `Damage` 结算，攻击者记为那位玩家的傀儡，倍率不重复计算；所有电脑上傀儡打敌人一律不计伤害；`EncounterStart` / `EncounterEnd` 在客机上只运行本机英雄的那部分效果；倒地规则对主机同样生效（还有人站着时遭遇继续，全员倒地才结束这一局）；`RoomState` 带上主机的随机种子。
  - 第二段不传：客机对敌人的状态效果、击退、祝福效果（客机在 M2 里没有祝福）；Boss、商店、NPC、混沌只要求不卡死不崩溃。
- 决定 23（M3 第一部分"队伍"，2026-12-12；用户要求：右上角显示每个玩家的名字和血量；每关结束选门要等所有人都选完，再从所有人的选择里随机定一个；选祝福时每个玩家各自独立；要测试四人）：
  - 玩家列表：每台电脑右上角一人一行（P1…P4、名字、血量，倒地/暂停注明，本机一行金色带 *），开门时每行后面显示此人投的门。别人的血量来自 HeroSnap，本机取自己的英雄。头顶的小血条保留。
  - 选门投票：主机开门（`DoUnlockRoomExits`）后发 `DoorsOpen`（门、门后房间、奖励、运行时生成的门的名字和位置）；客机照主机的样子在本机把门打开并显示奖励预览，混沌门/厄瑞玻斯门在最近的 SecretPoint 上按原版方式生成并映射到主机的门号。用门就是投票（`DoorVote`，可以改票），自己的房间奖励没拿之前不能投（原版 `CheckRoomExitsReady`）。开门那一刻在会话里的玩家全部投完后，主机从所有票里随机抽一票（选同一扇门的人越多越可能），发 `DoorChosen` 后从那扇门走，其他人照旧跟随地图。不设超时；有人离开会话就不再等他；开门之后才加入的人这一次不投。
  - 房间奖励每人一份：主机出房间奖励时发 `RoomReward`（类型、神）；祝福、石榴、代达罗斯之锤、赫尔墨斯、混沌、半人马之心，每个客机都在自己英雄旁边由原版 `SpawnRoomReward` 生成自己的一份，选项在自己电脑上按自己已有的祝福抽取。客机按主机的种子进房间，为免同样祝福的两人选项一模一样，客机抽选项前把随机数按玩家号错开（`RandomSynchronize`）。冥币、暗黑、宝石、钥匙、花蜜和商店仍是主机一份。顺带修了联机时主机自己的祝福神被换成随机神的问题（协作分支把 `ForceLootName` 清成了 nil）。
  - Boss：客机不再销毁地图里预置的 Boss 单位（以前镜像指向已销毁的单位，客机上 Boss 隐形、只看到姐妹站着）；Boss 的开场和战败对话由主机发 `BossText`/`BossTextEnd`，客机显示同一段，主机关掉对话时客机自动翻完；客机在 Boss 房的镜头跟随自己。
  - 测试：同机四开（实例 3、4 用各自的客机存档副本 `Guest3`/`Guest4`）。自动驾驶新增 `jump=<房间名>`（第一扇门直通该房间）、默认用剑，客机 `vote=host|random`。
- 顺序（2026-12-11）：0.3.1 缺陷修复 → 0.4.0 多人（决定 12）+ 简化血条（决定 14）→ 0.5.0 Steam 建房与好友加入（决定 13）→ M2 房间/敌人同步 → M3。把多人放在 M2 之前，是因为同步协议要按 N 人设计。

## 7. 主要风险

| 风险 | 应对 |
|---|---|
| 输入注入点找不到或副作用大 | S3 先验证；备选为 Lua 层事件复制 |
| 客机关闭敌人 AI 后，原版脚本里依赖 AI 线程的逻辑（Boss 阶段、遭遇结束判定）不触发 | 由主机事件显式驱动；Boss 逐个适配，放在 M3 |
| 两边随机数分歧导致房间/奖励不同 | 一律以主机下发为准，客机不自行抽取 |
| 客机存档被合作逃脱的状态污染 | 联机期间客机的逃脱状态不写档，结束时只把局外收益并入自己的档；进联机前自动备份存档 |
| 上游 CoopMod 的结构体布局只对特定引擎版本成立 | S1 在本机 build 上实测；上游有 `static_assert` 尺寸检查，崩溃时优先核对布局 |
