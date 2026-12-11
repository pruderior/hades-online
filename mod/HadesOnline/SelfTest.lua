--
-- Hades Online - MIT License, Copyright (c) Hades Online contributors
--
-- Dev-only loopback self-test (M0 / S2). Uses only plain Lua 5.2 and the
-- Online* functions, so the same file runs inside the game (via init.lua) and
-- in the native test executable (native/tests/net_selftest.cpp).
--
-- Transport slot 2 hosts on 127.0.0.1:27016, slot 3 connects to it (slot 1,
-- the real session slot, is not touched). A table with nested tables, strings,
-- numbers and booleans goes client -> host, the host echoes it back inside a
-- reply, both sides compare, and the result is logged as PASS or FAIL.
--

local PORT = 27016
local HOST_SLOT = 2
local CLIENT_SLOT = 3
local TIMEOUT_MS = 5000

local function describe(v)
	if type(v) == "string" then
		return '"' .. v .. '"'
	end
	return tostring(v)
end

-- returns true, or false + path of the first difference
local function deepEqual(a, b, path)
	path = path or "root"
	if type(a) ~= type(b) then
		return false, path .. ": type " .. type(a) .. " ~= " .. type(b)
	end
	if type(a) ~= "table" then
		if a == b then
			return true
		end
		return false, path .. ": " .. describe(a) .. " ~= " .. describe(b)
	end
	for k, v in pairs(a) do
		local ok, where = deepEqual(v, b[k], path .. "." .. tostring(k))
		if not ok then
			return false, where
		end
	end
	for k, _ in pairs(b) do
		if a[k] == nil then
			return false, path .. "." .. tostring(k) .. ": unexpected key"
		end
	end
	return true
end

local function makeSample()
	return {
		name = "Zagreus",
		greeting = "héllo, 冥府",
		hp = 50,
		maxHp = 50.5,
		negative = -123456,
		small = -7,
		big = 1099511627776, -- 2^40
		fraction = -0.25,
		zero = 0,
		alive = true,
		dead = false,
		boons = { "Zeus", "Athena", "Poseidon" },
		flags = { true, false, true },
		mixed = { 1, "two", 3.5, false, { five = 5 } },
		nested = { a = { b = { c = { d = "deep", n = 42 } } } },
		[7] = "integer key",
		[2.5] = "float key",
		empty = {},
		long = string.rep("x", 300),
	}
end

local function pollUntil(slot, predicate, timeoutMs, log)
	local deadline = OnlineTimeMs() + timeoutMs
	while OnlineTimeMs() < deadline do
		for _, ev in ipairs(OnlinePoll(slot)) do
			table.insert(log, ev)
			if predicate(ev) then
				return ev
			end
		end
		OnlineSleep(5)
	end
	return nil
end

local function run()
	local started = OnlineTimeMs()
	local failures = {}
	local function check(cond, what)
		if not cond then
			table.insert(failures, what)
			OnlineLog("SELFTEST check failed: " .. what)
		end
		return cond
	end

	OnlineLog("SELFTEST start: host 127.0.0.1:" .. PORT .. " (slot " .. HOST_SLOT .. "), client slot " .. CLIENT_SLOT)

	-- 1. codec round-trip without the network
	local sample = makeSample()
	local copy, bytes = OnlineCodecRoundTrip(sample)
	if check(copy, "codec round-trip returned error: " .. tostring(bytes)) then
		local ok, where = deepEqual(sample, copy)
		check(ok, "codec round-trip differs at " .. tostring(where))
		OnlineLog("SELFTEST codec round-trip: " .. tostring(bytes) .. " bytes, equal=" .. tostring(ok))
	end
	local bad, err = OnlineCodecRoundTrip({ f = print })
	check(bad == false and type(err) == "string", "codec must reject functions")
	OnlineLog("SELFTEST codec rejects function values: " .. tostring(err))

	-- 2. ENet loopback: connect
	local ok, herr = OnlineHost(PORT, HOST_SLOT, "127.0.0.1")
	if not check(ok, "OnlineHost failed: " .. tostring(herr)) then
		OnlineLog("SELFTEST FAIL (cannot host): " .. tostring(herr))
		return false
	end
	ok, herr = OnlineConnect("127.0.0.1", PORT, CLIENT_SLOT)
	check(ok, "OnlineConnect failed: " .. tostring(herr))

	local hostLog, clientLog = {}, {}
	local hostConn = pollUntil(HOST_SLOT, function(ev) return ev.kind == "connected" end, TIMEOUT_MS, hostLog)
	local clientConn = pollUntil(CLIENT_SLOT, function(ev) return ev.kind == "connected" end, TIMEOUT_MS, clientLog)
	check(hostConn, "host did not see the client connect")
	check(clientConn, "client did not connect")
	OnlineLog("SELFTEST connected: host state=" .. tostring(OnlineState(HOST_SLOT)) .. ", client state="
		.. tostring(OnlineState(CLIENT_SLOT)) .. ", " .. (OnlineTimeMs() - started) .. " ms")

	if hostConn and clientConn then
		-- 3. client -> host (reliable)
		local sent, serr = OnlineSend("SelfTestPing", true, sample, CLIENT_SLOT)
		check(sent, "client OnlineSend failed: " .. tostring(serr))
		local ping = pollUntil(HOST_SLOT, function(ev) return ev.kind == "msg" end, TIMEOUT_MS, hostLog)
		if check(ping, "host received nothing") then
			check(ping.msgType == "SelfTestPing", "host got msgType " .. tostring(ping.msgType))
			check(ping.channel == 0, "reliable message arrived on channel " .. tostring(ping.channel))
			local eq, where = deepEqual(sample, ping.data)
			check(eq, "host copy differs at " .. tostring(where))
			OnlineLog("SELFTEST host received " .. tostring(ping.msgType) .. " from peer " .. tostring(ping.peer)
				.. ", equal=" .. tostring(eq))

			-- 4. host -> client (reliable): echo inside a reply table
			local reply = { echo = ping.data, from = "host", count = 1, ok = true }
			sent, serr = OnlineSend(1001, true, reply, HOST_SLOT, ping.peer)
			check(sent, "host OnlineSend failed: " .. tostring(serr))
			local pong = pollUntil(CLIENT_SLOT, function(ev) return ev.kind == "msg" end, TIMEOUT_MS, clientLog)
			if check(pong, "client received nothing") then
				check(pong.msgType == 1001, "client got msgType " .. tostring(pong.msgType))
				local eq2, where2 = deepEqual(reply, pong.data)
				check(eq2, "client copy of reply differs at " .. tostring(where2))
				local eq3, where3 = deepEqual(sample, pong.data and pong.data.echo)
				check(eq3, "round trip differs at " .. tostring(where3))
				OnlineLog("SELFTEST client received " .. tostring(pong.msgType) .. ", reply equal=" .. tostring(eq2)
					.. ", echoed sample equal=" .. tostring(eq3))
			end
		end

		-- 5. unreliable channel (loopback should not drop; reported, not fatal)
		OnlineSend("Snap", false, { x = 1.5, y = -2 }, CLIENT_SLOT)
		local snap = pollUntil(HOST_SLOT, function(ev) return ev.kind == "msg" end, 1000, hostLog)
		OnlineLog("SELFTEST unreliable message: " .. (snap and ("received on channel " .. tostring(snap.channel)
			.. ", x=" .. tostring(snap.data and snap.data.x)) or "not received (allowed for unreliable)"))

		-- 6. disconnect is noticed by the host
		OnlineDisconnect(CLIENT_SLOT)
		local gone = pollUntil(HOST_SLOT, function(ev) return ev.kind == "disconnected" end, 3000, hostLog)
		check(gone, "host did not notice the client disconnect")
		OnlineLog("SELFTEST client disconnected; host noticed=" .. tostring(gone ~= nil) .. ", host state="
			.. tostring(OnlineState(HOST_SLOT)))
	end

	OnlineDisconnect(CLIENT_SLOT)
	OnlineDisconnect(HOST_SLOT)

	local elapsed = OnlineTimeMs() - started
	if #failures == 0 then
		OnlineLog("SELFTEST PASS (" .. elapsed .. " ms)")
		return true
	end
	OnlineLog("SELFTEST FAIL (" .. #failures .. " problem(s), " .. elapsed .. " ms): " .. table.concat(failures, "; "))
	return false
end

return run
