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

## 7. 主要风险

| 风险 | 应对 |
|---|---|
| 输入注入点找不到或副作用大 | S3 先验证；备选为 Lua 层事件复制 |
| 客机关闭敌人 AI 后，原版脚本里依赖 AI 线程的逻辑（Boss 阶段、遭遇结束判定）不触发 | 由主机事件显式驱动；Boss 逐个适配，放在 M3 |
| 两边随机数分歧导致房间/奖励不同 | 一律以主机下发为准，客机不自行抽取 |
| 客机存档被合作逃脱的状态污染 | 联机期间客机的逃脱状态不写档，结束时只把局外收益并入自己的档；进联机前自动备份存档 |
| 上游 CoopMod 的结构体布局只对特定引擎版本成立 | S1 在本机 build 上实测；上游有 `static_assert` 尺寸检查，崩溃时优先核对布局 |
