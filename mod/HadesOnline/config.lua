--
-- Hades Online - MIT License, Copyright (c) Hades Online contributors
--
-- User configuration. Edit this file in the installed mod folder
-- (<Hades>\Content\Mods\HadesOnline\config.lua) with Notepad, save it, and
-- restart the game. Keep the quotes around the address.
--
-- HOST (the player who waits): nothing to change. Main menu -> Select gamemode
--   -> Online -> Host. The page shows "Hosting on UDP port 27016: waiting for
--   peer...". When Windows asks, allow Hades on PRIVATE networks (UDP 27016).
-- GUEST (the player who joins): set Join.Address below to the host PC's IP
--   address, e.g. "192.168.1.23" (on the host PC: run "ipconfig" and use the
--   IPv4 address of the network adapter both PCs share; over the internet use
--   the host's public IP with UDP 27016 forwarded to the host PC). Then start
--   the game: Select gamemode -> Online -> Join <address>. The Join button shows
--   the address it will use. Errors (no answer, version mismatch, refused) are
--   shown on the Online page and logged in
--   Documents\Saved Games\Hades\HadesOnline.log.
-- There is no address entry field in the menu yet (M1).
-- ONE SAVE: only the host has a save. After connecting, the host picks a save
--   slot; the guest has no save-slot screen: its game receives a copy of the
--   host's save and loads it by itself. The guest's own saves are never used
--   or changed and the guest keeps no progress (the copy is kept in
--   Documents\Saved Games\Hades\HadesOnline\ and replaced next time).
--
-- 用户配置。用记事本编辑安装后的模组目录里的这个文件
-- （<Hades>\Content\Mods\HadesOnline\config.lua），保存后重启游戏。地址两边的引号要保留。
--
-- 主机（等待的一方）：无需修改。主菜单 -> Select gamemode -> Online -> Host。
--   页面显示 "Hosting on UDP port 27016: waiting for peer..."。Windows 防火墙
--   询问时，允许 Hades 访问“专用网络”（UDP 27016）。
-- 客机（加入的一方）：把下面的 Join.Address 改成主机电脑的 IP 地址，例如
--   "192.168.1.23"（在主机电脑上运行 ipconfig，取两台电脑所在网络的 IPv4 地址；
--   通过互联网连接时用主机的公网 IP，并把 UDP 27016 端口转发到主机电脑）。然后启动
--   游戏：Select gamemode -> Online -> Join <地址>，按钮上显示的就是将要连接的地址。
--   连接失败（无应答、版本不一致、被拒绝）会显示在 Online 页面上，并写入
--   文档\Saved Games\Hades\HadesOnline.log。
-- M1 菜单里还没有地址输入框。
-- 只有一个存档：只有主机有存档。连接后由主机选择存档位；客机没有存档选择界面，
--   客机的游戏会收到主机存档的副本并自动载入。客机自己的存档不会被使用或修改，
--   客机也不保留任何进度（副本放在 文档\Saved Games\Hades\HadesOnline\，下次被替换）。
--
return {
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

	-- Remote input (native). VirtualSlot is the controller slot (0..3) the
	-- remote player's frames are written to; it must not be a slot used by a real
	-- gamepad on this PC. Axis values were calibrated in game (M1); do not change
	-- them unless docs/M1-test-plan.md part C says so.
	Input = {
		VirtualSlot = 3,
		AxisScale = 1.0,     -- engine value of a fully deflected stick
		AxisYSign = 1,       -- 1 or -1: engine Y = canonical Y (up) * AxisYSign
		TriggerAxisL = 4,    -- GamepadButtonId carrying the left trigger value
		TriggerAxisR = 5,
		JitterDepth = 2,     -- frames buffered before playback (1..8)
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

	-- Puppet position correction (HeroSnap). Distances are in game units.
	Sync = {
		HeroSnapHz = 20,
		CorrectionDeadband = 24,   -- below this the puppet is left alone
		CorrectionFactor = 0.3,    -- fraction of the error removed per snapshot
		TeleportDistance = 300,    -- above this the puppet jumps to the snapshot
		LoadoutCheckMs = 1000,
	},
}
