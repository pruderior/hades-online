# Hades Online

Online co-op mod for **Hades** (Supergiant Games, Steam, game version V1.38290): up to
4 players, the host makes a room, friends join through Steam. Current version: **0.6.21**
(prerelease). Design: [docs/DESIGN.md](docs/DESIGN.md).

[中文](#中文) · [English](#english)

---

## 中文

Hades（哈迪斯）的在线联机 mod，最多 4 人：主机建房，其他人通过 Steam 好友加入。当前版本
**0.6.21**（预发布）。

### 能做什么

- **只用主机的存档**：主机照常选存档位；客机没有选存档界面，收到主机存档的一份副本，
  从同一个地方、同样的进度开始。客机自己的存档不会被使用或修改。
- **跟着主机走**：主机开始逃脱，客机自动进入同一个房间；每个人保留自己的英雄（血量、
  武器、形态、信物、祝福）。
- **看得到队友的祝福**：队友的攻击、特殊攻击、魔法和冲刺带着他们自己祝福和代达罗斯之锤升级的效果（投射物、攻击特效、
  诅咒），每个房间都有；诅咒的强度、时长按出手的人自己祝福的稀有度和等级算，敌人身上的诅咒层数大家看到的一样。
  伤害仍然只由出手的人自己的电脑结算。
- **同一批敌人**：所有电脑上敌人、位置、攻击和死亡都相同；你自己的攻击会算数（由主机的
  游戏结算），敌人打你在你自己的电脑上判定。每多一个玩家，敌人血量 +50%（可在设置里改）。
- **选门投票**：房间的门打开后，每个人走到一扇门前按 **E**（「继续前进」）就是投票，可以
  改票。所有人都投完后，从所有票里随机抽一票（选同一扇门的人越多越可能），大家一起从那
  扇门走。要先拿自己的房间奖励才能投票。倒地的玩家不用投；第一票之后 2 分钟还没投的人不再等
  （最后 30 秒有提示）。第一个房间要等所有人拿完祝福才开打（最多 60 秒）。
- **奖励每人一份**：祝福、力量石榴、代达罗斯之锤、赫尔墨斯、混沌、半人马之心，每个玩家
  都有自己的一份，从自己的选项里选（按自己已有的祝福抽取）。冥币和卡戎的商店也是每人一
  份：各有各的钱包、商店、许愿井和净化池（冥河大厅的商店也一样：一个人买走的东西，别人回到大厅时仍然有自己的那份）。地上捡到的冥币（瓶子、敌人掉落）每个人都加。暗黑、宝石、钥匙、花蜜主机拿到时每个人画面上都加（只保存在主机的存档里）。
- **瓶子和柱子**：一个人打碎的瓶子、打坏的柱子，其他人那里也一起碎。
- **陷阱和机关**：地刺、飞镖、斧、锯、毒气等陷阱，爆炸方块，盗贼的雷，所有人看到的是同一份：同一时刻触发，谁踩都会触发；雷和方块爆炸时每个人那里都炸。
- **敌人的攻击预警和死亡爆炸**：敌人出手前的白光闪烁、抖动、变色和蓄力音效，客机也看得到、听得到；骷髅投弹手、战车、老鼠等死后留下的爆炸和毒池，每个人那里都有。
- **特殊遭遇战**：生存房的倒计时和开场警报、厄瑞玻斯之门的「不要受伤」、和塔纳托斯的击杀比拼，所有人都看得到同样的面板和演出。厄瑞玻斯里任何一个人被打中，全队一起算失败（安慰奖每人一份）；赢了塔纳托斯，每人一颗自己的半人马之心。
- **击杀触发的祝福**（阿瑞斯、波塞冬的击杀增益，阿佛洛狄忒的死亡虚弱等）：客机打死敌人时也会触发（之前只有主机的生效）。
- **地狱宝库**：所有人看到同一个宝箱，任何人都可以启动（钥匙从主机存档扣）和开箱；警报、倒计时面板和不断减少的奖励数值所有人一致。金币和生命每人一份；黑暗和宝石进主机存档，所有人的计数一起涨。
- **剧情角色**（西西弗斯、欧律狄刻、帕特罗克洛斯、石头）：每个玩家各自对话、各拿一份礼物，其他人会看到一行「谁拿了什么」。客机向西西弗斯要的黑暗进主机存档。送蜜露只有主机可以（存档是主机的）；石头例外，客机可以送，蜜露从主机存档扣。
- **Boss 阶段**：Boss 换阶段无敌时，客机也看得到护罩和「被挡下」的效果；阿勒克托的怒气条和狂暴、忒修斯和弥诺陶洛斯的狂暴、忒修斯战车损毁后下车和呼唤神力、九头蛇最后阶段的断颈、卡戎的掩体柱，每台电脑上都会发生。
- **同一个房间里的小东西**（0.6.20）：混沌门和厄瑞玻斯门从进房间起所有人都看得到（之前客机要等出口打开）；黑暗、宝石、钥匙、蜜露、Boss 奖励这类全队共享的房间奖励，每个人地上都有一份，谁先捡就算全队捡到；哪些瓶子是值钱的金瓶、瓶子的外观，所有人一致；钓鱼点所有人都有，谁先下竿这个房间的鱼归谁，客机钓到的鱼记进主机存档；其他玩家打出的伤害数字也看得到；通关时间和「限时」契约的倒计时以主机为准；阿斯忒里俄斯（小 Boss）提前离场时，客机不再误播「击败 Boss」的演出。
- **信物伙伴**（墨纪拉、塔纳托斯、阿喀琉斯和帕特罗克洛斯、西西弗斯、骷髅、杜莎）：谁召唤，所有人都看得到；召唤出来的骷髅和杜莎是全队共用的一个，它们的伤害和石化对所有人的敌人生效。客机的伙伴伤害现在也算数。
- **卡戎的禁品**：商店里有没有那个袋子由主机决定，所有人看到的是同一个；任何一个人拿了，全队一起进卡戎战。打赢后主机捡起会员卡，所有人都得到折扣。
- **祝福自带的额外伤害**（连锁闪电、剑气、反击、范围虚弱等）：客机打出来的现在也算到敌人身上（之前只有主机的算）。
- **右上角玩家列表**：每个人的名字、血条（和左下角同样的原版血条）和血量数字（自己那行金色带 *）、剩余的死亡抗拒
  次数；下面是伤害条（这次逃脱的总伤害和占比）、本房间伤害和 DPS（可在设置里关掉）。倒地/
  暂停会注明，开门时显示每个人投的门。别的玩家头顶还有名字和血条。逃脱结束回到冥王殿时显示
  赛后总结：每人总伤害、占比、最高 DPS、倒地和救人次数。
- **伤害来源面板**：按 `（数字 1 左边的键）在右上角玩家列表下面显示 / 隐藏。每个人这次逃脱的伤害按来源拆开：攻击、特殊攻击、投弹、冲刺、
  各种诅咒和祝福伤害（宿醉、厄运、闪电、裂隙……）、援助、伙伴，带数字和占比。任何时候都能开。
- **看队友的祝福**：打开游戏自带的祝福详情页面（默认 B 键），底部每个玩家一个页签，点页签或按数字键 1-4 切换，
  看到的就是那个玩家的祝福：图标、稀有度、等级和说明。自己的页签和原来完全一样。
- **冥王的黑暗**（极限措施 4 的第三阶段）：所有人都一样，每个人的视野都以自己的角色为中心变黑；冥王一倒，所有人的黑暗都消失。
  这是契约条件自带的机制，关掉极限措施 4 就没有。
- **Boss**：每个人都能看到 Boss、它的对话（主机关掉时所有人一起关）和被打败的画面。Boss 优先
  攻击 DPS 最高的玩家（统计最近 10 秒，可在设置里改），一直被追的人不输出时 Boss 会转去打输出
  最高的人；普通敌人还是打最近的玩家。Boss 战里场地的变化所有人都一样：提西福涅的场地缩小、冥王换阶段
  （场地、灯光、无敌时间）、冥王的隐身，以及冥王的治疗墓碑（谁都能打掉）。
- **掉线**：逃脱中有人掉线或游戏没有响应，主机让游戏暂停（几乎停住）等他重连，最多 180 秒
  （可在设置里改或关掉）；掉线的人重新加入同一次逃脱时拿回自己的英雄（祝福、血量等）。
- **崩溃后续玩**：每个客机在每个房间开始时、以及每 10 秒，把自己的英雄存到自己的硬盘上。
  客机游戏崩溃或被关掉：重新打开游戏再加入，拿回自己的英雄（最近 10 秒内的状态），其他人在
  暂停中等他。**主机**游戏崩溃：主机重新打开游戏、读档（存档在房间开始时）再开主机，客机重新
  加入，所有人从这个房间重新开始，各自是进这个房间时的英雄；之前的伤害统计也保留。这样也可以
  改天接着打同一次逃脱。
- **倒地**：血量归零（死亡抗拒用完）时倒地而不是死亡，本房间战斗结束时以一半血量站起来（战斗之外倒地 3 秒后就站起来）；
  所有人都倒地，这次逃脱对所有人结束：每个人都播放原版的死亡画面，回到冥王殿后显示赛后总结。主机倒地也一样，游戏不会结束（最终 Boss 战也是）。
  倒地的人跪在地上（自己和别人都看得到）。倒地期间不造成任何伤害（挂在敌人身上的持续伤害、光环也停），站起来后恢复。
- **救人**：走到倒地的队友旁边，按住 **E**（交互键，手柄也行）3 秒，队友以 10 点血站起来
  （时间和血量可在设置里改）。
- **多人设置**：游戏中按 ESC → 「Multiplayer settings」，或主菜单 → Online 页面右侧，点一下
  切换数值：敌人血量 / 敌人伤害每多一人加多少、救人按住几秒、救起来多少血、伤害统计开关、
  玩家描边（正常 / 细 / 粗 / 关，关掉画面更流畅）、DPS 统计秒数、掉线等待时间、
  房间奖励只留局内成长（0.6.21，见下）。规则以主机的为准
  （客机显示主机的设置；伤害统计和描边是每人自己的选择），保存在
  `Saved Games\Hades\HadesOnline\settings.txt`。
- **只留局内成长的奖励**（0.6.21，设置里的「Room rewards」，默认关，主机的规则）：打开后，房间奖励只会出
  祝福、石榴、半人马之心、代达罗斯之锤、金币、赫尔墨斯这些让这一局变强的东西，不再出黑暗、宝石、钥匙、蜜露；
  地狱宝库也只出金币和生命两种。Boss 自己的奖励、商店、钓鱼、混沌门、剧情房间不变。从下一个房间的出口开始生效。
- **手柄**：键盘鼠标和手柄都能用，和单机一样自动切换。
- **离开**：任何人可以随时退出；主机退出或回到主菜单时，客机会收到提示并回到主菜单。

### 还不支持 / 已知问题

- 和 Boss 以外的角色对话需要主机点击，客机等待。
- 其他玩家的武器在你的画面上虽然不造成伤害，仍会把敌人稍微击退。
- 卡戎商店的食物满血时买不了（原版规则，只会抖一下）。
- 开着中文输入法时 WASD / E 可能被输入法吞掉，请切到英文输入。

### 安装与游玩

1. 从 [Releases](../../releases) 页面下载 `HadesOnline-<版本>.zip`（每个玩家都要装同一个
   版本；0.6.x 不能和 0.5.x 连接）。
2. 关闭 Hades，解压到任意位置（不要解压进游戏目录），双击 `install.cmd`。
3. **从 Steam 启动 Hades**（Steam 加入需要 Steam 启动游戏）。装过旧版本直接装新版即可，安装器会替换旧文件。
4. 主机：主菜单 →「游戏模式」→ Online →「Host (Steam + IP)」，等朋友都加入后再按「Start game」选存档位（有人加入
   不会自动开始）。游戏开始后还想拉人：ESC →「Multiplayer settings」→「Invite Steam friends」。
5. 客机（主机的 Steam 好友）：打开同一个 Online 页面，点「Join …'s game」按钮；也可以用
   Steam 的「加入游戏」或邀请。
6. 包里的 `INSTALL.txt`（中英文）有完整说明、IP 直连方式和日志位置。

**先备份**「文档\Saved Games\Hades」（有的电脑上「文档」在 OneDrive 里），主机请用可以随便试
验的存档位。遇到问题请关闭游戏后，把 `文档\Saved Games\Hades\HadesOnline.log` 和
`Hades.log` 发回，并记下出问题的时间。

---

## English

Online co-op for Hades, up to 4 players: the host makes a room, friends join through Steam.
Current version **0.6.21** (prerelease).

### What it does

- **Only the host's save is used**: the host picks a save slot as usual; guests have no save
  slot screen and play a copy of the host's save, so everybody starts in the same place with
  the same progress. A guest's own saves are never used or changed.
- **Guests follow the host** into every room; each player keeps their own hero (health,
  weapon, aspect, keepsake, boons).
- **Your friends' boons show**: their attack, special, cast and dash carry the look of their own boons and Daedalus
  hammer upgrades (projectiles, attack effects, curses) in every room; a curse has the strength of the attacker's
  own boon (rarity, level), and everybody sees the same stack count on an enemy. Damage is still decided by the
  attacker's own PC.
- **The same enemies** on every PC (positions, attacks, deaths); your own hits count (the
  host's game applies them); enemies hit you on your own PC. Enemies have +50% health per
  extra player (a setting).
- **Door vote**: when a room's doors open, every player stands at a door and presses **E**
  (Proceed) to vote, and can change it. When everybody has voted, one vote is drawn at random
  (a door more players chose is more likely) and everybody goes through it. Take your own
  room reward first. A downed player does not vote; 2 minutes after the first vote, the vote
  closes without those who have not voted (a warning 30 s before). The first room's fight
  starts when everybody has taken their boon (at most 60 s).
- **Rewards per player**: boon, Pom of Power, Daedalus hammer, Hermes, Chaos, Centaur heart:
  every player gets their own and picks from their own choices. Obols and Charon's shop are
  per player too (own purse, shop, well and purging pool; also the shop of the Styx hub: what one player bought is
  still there for the others when the party comes back). Obols picked up from the floor (urns, enemy
  drops) go to every player. Darkness, gems, keys and nectar the host gains are added on every screen (kept
  in the host's save only). An urn or pillar broken by one player breaks for the others too.
- **Traps and hazards** (spike, dart, axe, saw and gas traps, blast cubes, the thieves' mines) are one set for
- **Attack warnings and death explosions**: an enemy's white flash, shake, tint and wind-up sound before an attack show on every PC; what a grenadier, a chariot or a rat leaves when it dies (blast, puddle) goes off on every PC.
- **Special encounters**: the survival room's countdown and alarm, Erebus' "don't get hit" and the kill race against Thanatos show the same panel and presentation to everybody. In Erebus a hit on any player fails it for the party (one consolation prize per player); when the party beats Thanatos, every player gets a Centaur Heart of their own.
- **On-kill boons** (Ares' and Poseidon's kill buffs, Aphrodite's weaken on death and the like) fire for a guest's kills too (before, only for the host's).
- **Infernal Trove**: everybody sees the same chest; any player can start it (the host's save pays the key) and open it; the alarm, the timer panel and the falling reward show for everybody. Obols and health are one share per player; Darkness and gems go to the host's save and everybody's counter.
- **Story characters** (Sisyphus, Eurydice, Patroclus, Bouldy): each player talks to them and takes their own gift; the others see one line saying who took what. Darkness a guest takes from Sisyphus goes to the host's save. Giving nectar is the host's alone (the save is the host's); Bouldy is the exception, the host's save pays.
- **Boss stages**: while a boss is invulnerable during a stage change, guests see the bubble and the "blocked" effect; Alecto's rage meter and rage, Theseus' and Asterius' rage, Theseus leaving his broken chariot and calling a god, the Hydra's neck in its last stage and Charon's cover pillars happen on every PC.
- **The small things of a room** (0.6.20): the Chaos gate and the Erebus gate show for everybody from the room's start (before, a guest saw them only once the exits opened); a room reward that is the party's (Darkness, gems, a key, nectar, a boss's reward) lies on every player's floor, and whoever takes theirs first takes it for the party; which urns are the valuable golden ones, and every urn's look, are the same for everybody; the fishing spot stands for everybody, the first to cast takes the room's catch, and a guest's fish is recorded in the host's save; other players' damage numbers show; the run time and the Tight Deadline countdown are the host's; when Asterius (the mini-boss) walks out early, guests no longer see the boss-defeat presentation.
  everybody: they go off at the same moment for all, whoever steps on them; a mine or cube blows up on every screen.
- **Keepsake companions** (Megaera, Thanatos, Achilles and Patroclus, Sisyphus, Skelly, Dusa): whoever calls one,
  everybody sees it; a summoned Skelly or Dusa is one unit for the whole party. A guest's companion now deals damage.
- **Charon's forbidden item**: the host's game decides whether the shop has the bag, and everybody sees the same one;
  whoever takes it, the whole party goes to the fight with Charon. When the host picks up the card afterwards,
  everybody gets the discount.
- **Extra damage a boon brings** (chain lightning, a sword wave, a retaliation, an area weaken ...): a guest's now
  reaches the enemies too (before, only the host's did).
- **Player list** at the top right: name, health bar (the game's own, as at the bottom left) with numbers (yours in gold with *),
  Death Defiances left; under it a damage bar (this escape's total and share), this room's
  damage and DPS (a setting); down/paused, and each player's door vote. Name and health bar
  above the other heroes too. Back in the House after an escape: a summary (each player's
  damage, share, peak DPS, times down, revives).
- **Damage sources panel**: the backquote key (left of 1) shows / hides it under the player list. Each player's damage
  this escape by source: attack, special, cast, dash, each curse and boon damage (hangover, doom, lightning, rift ...),
  Call, companion, with numbers and shares. Available at any time.
- **The teammates' boons**: the game's own boon details screen (B by default) has a tab per player at the bottom;
  click a tab or press 1-4, and the screen shows that player's boons: icons, rarity, level, descriptions. Your own
  tab is the screen as it always was.
- **Hades' darkness** (the third phase with Extreme Measures 4) is the same for everybody: each player's view goes
  dark around their own hero, and it ends for everybody when Hades falls. It is that Pact condition's own mechanic:
  without Extreme Measures 4 there is none.
- **Bosses**: everybody sees the boss, its dialogue (closed for everybody when the host closes
  it) and its defeat. A boss goes for the player with the highest DPS (last 10 s, a setting),
  so a chased player who stops attacking loses it; the other enemies keep going for the
  nearest player. What a boss does to the room is the same for everybody: Tisiphone's shrinking arena, Hades'
  phase changes (arena, lights, the invulnerable moment), his vanishing, and his heal tombstones (anybody can
  break them).
- **Dropped players**: when a player loses the connection or stops answering during an
  escape, the host holds the game (nearly stopped) for up to 180 s (a setting, or off) until
  they are back; joining the same escape again gives them their own hero back.
- **Resume after a crash**: every guest keeps its own hero on its own disk at each room's start
  and every 10 s. A guest whose game crashed or was closed starts it again and joins: it gets
  its own hero back (as of the last 10 s) while the others wait. When the HOST's game crashes,
  the host starts it again and loads its save (made at the room's start); the guests join again
  and everybody starts that room again, each with their own hero as it came into the room.
  Damage stats up to that room stay too. An escape can also go on another day this way.
- **Down, not dead** while another player is up; everybody stands up with half health when the
  room's fight ends (down outside a fight: after 3 s); when everybody is down, the escape is over for all.
  Everybody then sees the game's death presentation, and the summary in the House. The same for the host:
  its fall does not end the game (the final boss fight too). A downed hero kneels (seen by everybody).
  A downed player deals no damage (what it left on the enemies, damage over time and auras, stops too) until it stands up.
- **Revive**: stand next to a downed player and hold **E** (Interact, also on a pad) for 3 s:
  they stand up with 10 health (time and health are settings).
- **Only rewards with run growth** (0.6.21, "Room rewards" in the settings, off by default, the host's rule): when
  on, the rooms offer only what makes this escape stronger (boons, Poms, Centaur Hearts, Daedalus Hammers, obols,
  Hermes); no Darkness, gems, keys or nectar. An Infernal Trove offers only obols or health. A boss's own reward,
  shops, fishing, Chaos gates and story rooms stay as they are. It applies from the next room's exits on.
- **Multiplayer settings**: in a game ESC -> "Multiplayer settings", or main menu -> Online
  page, right column; click to change: enemy health / enemy damage per extra player, revive
  hold time, revive health, damage stats on/off, player outlines (normal / thin / thick / off;
  off draws smoother), DPS window, the hold for dropped players, room rewards of run growth only (0.6.21, below).
  The host's rules apply (guests see them; damage stats and outlines are each player's own), saved in
  `Saved Games\Hades\HadesOnline\settings.txt`.
- **Gamepad**: keyboard/mouse and a gamepad both work, switching as in single player.
- **Leaving**: anybody can quit at any time; when the host quits or goes back to its main menu,
  the guests are told and go back to theirs.

### Not yet / known

- Dialogue with characters other than bosses needs the host's clicks; the guests wait.
- The other players' weapons still push enemies back a little on your screen although they deal no damage there.
- Charon's food cannot be bought at full health (the game's own rule: it only shakes).
- A Chinese input method can swallow WASD / E: switch to English input.

### Install and play

1. Download `HadesOnline-<version>.zip` from [Releases](../../releases) (every player needs
   the same version; 0.6.x does not connect to 0.5.x).
2. Close Hades, unzip anywhere (not into the game folder), double-click `install.cmd`.
3. **Start Hades from Steam** (joining through Steam needs it). Over an older version: just install the new one.
4. Host: main menu -> "Select gamemode" -> Online -> "Host (Steam + IP)"; once your friends are in, press
   "Start game" and pick a save slot (a guest joining does not start it). To invite more during the game:
   ESC -> "Multiplayer settings" -> "Invite Steam friends".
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
