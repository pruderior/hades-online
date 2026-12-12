--
-- Hades Online - MIT License, Copyright (c) Hades Online contributors
--
-- User configuration. Edit this file in the installed mod folder
-- (<Hades>\Content\Mods\HadesOnline\config.lua) with Notepad, save it, and
-- restart the game. Keep the quotes around the address.
--
-- 0.5.0: STEAM (recommended; start Hades from Steam). HOST: main menu ->
--   Select gamemode -> Online -> "Host (Steam + IP)", then "Invite friends"
--   (Steam overlay) and "Start game" (also with no guest yet). FRIENDS join by
--   accepting the invitation, by "Join Game" on the host in the Steam friends
--   list, or with the "Join <name>'s game" button on their Online page.
--   Nothing in this file is needed for Steam join.
-- IP JOIN (still works; LAN or without Steam): the host's "Host" button also
--   listens on UDP 27016 (Host.Port below); when Windows asks, allow Hades on
--   PRIVATE networks. A guest sets Join.Address below to the host PC's IP
--   address, e.g. "192.168.1.23" ("ipconfig" on the host; over the internet the
--   host's public IP with UDP 27016 forwarded), then Online -> "Join <address>
--   (IP)". Errors are shown on the Online page and logged in
--   Documents\Saved Games\Hades\HadesOnline.log.
-- UP TO 4 PLAYERS (0.4.0): the host and up to 3 guests (through Steam, by IP,
--   or both mixed in one session). The Online page
--   lists the players (name, host / you, state). A 5th player is refused
--   ("the session is full"). A player can join or leave while the others play.
-- YOUR NAME: the others see your Steam name above your hero and in their
--   player list; set Player.Name below to show another name.
-- OTHER PLAYERS' HEALTH: a thin health bar with the player's name above each
--   other hero (grey when that player is down). Your own health is shown as
--   usual (bottom left).
-- ONE SAVE: only the host has a save. After connecting, the host picks a save
--   slot; the guest has no save-slot screen: its game receives a copy of the
--   host's save and loads it by itself. The guest's own saves are never used
--   or changed and the guest keeps no progress (the copy is kept in
--   Documents\Saved Games\Hades\HadesOnline\ and replaced next time).
--
-- 用户配置。用记事本编辑安装后的模组目录里的这个文件
-- （<Hades>\Content\Mods\HadesOnline\config.lua），保存后重启游戏。地址两边的引号要保留。
--
-- 0.5.0：STEAM（推荐；请从 Steam 启动 Hades）。主机：主菜单 -> 游戏模式 -> Online ->
--  「Host (Steam + IP)」，然后「Invite friends」（Steam 界面邀请）和「Start game」
--   （没有客机也可以开始）。好友接受邀请、在 Steam 好友列表里对主机点「加入游戏」，
--   或在自己的 Online 页面点「Join <名字>'s game」即可加入。Steam 加入不需要改本文件。
-- IP 加入（仍然可用；局域网或没有 Steam）：主机的「Host」按钮同时在 UDP 27016
--   （下面的 Host.Port）上等待；Windows 询问时允许 Hades 访问「专用网络」。客机把下面的
--   Join.Address 改成主机的 IP（例如 "192.168.1.23"；主机上运行 ipconfig；互联网上用
--   主机公网 IP 并转发 UDP 27016），然后 Online ->「Join <地址> (IP)」。错误显示在
--   Online 页面上，并写入 文档\Saved Games\Hades\HadesOnline.log。
-- 最多 4 人（0.4.0）：主机 + 最多 3 个客机。每个客机都把 Join.Address 填成主机的地址，
--   其余不变。Online 页面列出所有玩家（名字、主机 / 你、状态）。第 5 个人会被拒绝
--   （"the session is full"）。其他人游戏中途也可以加入或离开。
-- 你的名字：其他人会在你的英雄头顶和玩家列表里看到你的 Steam 昵称；想显示别的名字就设置
--   下面的 Player.Name。
-- 其他玩家的血量：每个其他英雄头顶有一条细血条和玩家名字（该玩家倒下时变灰）。
--   你自己的血量照常显示（左下角）。
-- 只有一个存档：只有主机有存档。连接后由主机选择存档位；客机没有存档选择界面，
--   客机的游戏会收到主机存档的副本并自动载入。客机自己的存档不会被使用或修改，
--   客机也不保留任何进度（副本放在 文档\Saved Games\Hades\HadesOnline\，下次被替换）。
--
return {
	-- Your name, shown to the other players above your hero (at most 20
	-- characters). "Player" (the default) = your Steam name (0.5.0); without
	-- Steam it is shown as "Player 2", "Player 3", ...
	-- 你的名字，显示在你的英雄头顶（最多 20 个字符）。默认 "Player" = 你的 Steam
	-- 昵称（0.5.0）；没有 Steam 时显示为 "Player 2"、"Player 3" 等。
	Player = {
		Name = "Player",
	},

	-- The host listens here (UDP). BindAddress "" = all network interfaces.
	Host = {
		Port = 27016,
		BindAddress = "",
	},

	-- The guest connects here: the HOST's IP address and port.
	-- 客机连接到这里：填写主机的 IP 地址和端口。
	Join = {
		Address = "127.0.0.1",
		Port = 27016,
	},

	-- Remote input (native). Every other player's hero is driven through its own
	-- controller slot (0..3); VirtualSlot is the first one used (then 2, 1, 0),
	-- never the slot of your own gamepad. Axis values were calibrated in game
	-- (M1); do not change them unless docs/M1-test-plan.md part C says so.
	Input = {
		VirtualSlot = 3,
		AxisScale = 1.0,     -- engine value of a fully deflected stick
		AxisYSign = 1,       -- 1 or -1: engine Y = canonical Y (up) * AxisYSign
		TriggerAxisL = 4,    -- GamepadButtonId carrying the left trigger value
		TriggerAxisR = 5,
		-- Other players' input is played by their own clock (0.4.0) with this
		-- delay: JitterDepth frames of 60 Hz (2 = 34 ms), or JitterMs if set.
		JitterDepth = 2,
		-- Facing sent to the other PC: "goal" (where the engine turns this hero
		-- to; matches attack directions) or "current" (diagnostics only).
		FacingSource = "goal",
	},

	-- Connection liveness. While the two games are connected, a peer whose game
	-- window is in the background (or loading) is only shown as "not responding";
	-- the session ends when the connection itself breaks or the other player
	-- leaves. PeerTimeoutMs = 0 (default): no time limit. A number of
	-- milliseconds (e.g. 120000) ends the session after that much silence.
	-- 连接存活：对方窗口在后台或正在读档时只显示“没有响应”，连接本身断开或对方退出时会话才结束。
	-- PeerTimeoutMs = 0（默认）：不限时；填毫秒数（如 120000）则静默这么久后断开。
	Session = {
		PeerTimeoutMs = 0,
	},

	-- 0.6.0 (M2): the guests follow the host's map; enemies are the host's. On the
	-- HOST, every enemy of a run room gets this much more health per extra player
	-- when it is set up (0.5 = +50%: 2 players x1.5, 4 players x2.5). 0 = off.
	-- 0.6.0（M2）：客机跟随主机的地图，敌人归主机。主机上每多一名玩家，敌人生成时血量
	-- 增加这么多（0.5 = +50%）。0 = 关闭。
	Room = {
		EnemyHealthPerPlayer = 0.5,
	},

	-- Puppet position correction (HeroSnap). Distances are in game units.
	Sync = {
		HeroSnapHz = 20,
		CorrectionDeadband = 24,   -- below this the puppet is left alone
		CorrectionFactor = 0.3,    -- fraction of the error removed per snapshot
		TeleportDistance = 300,    -- above this the puppet jumps to the snapshot
		LoadoutCheckMs = 1000,
		-- 0.6.0 (M2): the host's enemies on the guests' screens.
		EnemySnapHz = 15,            -- enemy position/health snapshots per second (host)
		EnemyRenderDelayMs = 100,    -- guests show enemies this far behind the host
		EnemyMoveMode = "move",      -- "move" (walk animation) or "teleport"
		EnemyTeleportDistance = 150, -- above this a guest's enemy jumps to its place (0.6.0: was 250)
	},
}
