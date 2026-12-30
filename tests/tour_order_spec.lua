-- Run from the repository root: luajit tests/tour_order_spec.lua
-- The opt-in tour order (docs/design.md §4.6): the remaining stops as one short walk that keeps the quest rules,
-- finishes a town within a small margin, holds the current stop across a walked zone change and plans afresh after
-- an arrival. tests/tour_laps_spec.lua walks the same order over the real data.
local harness = dofile("tests/harness.lua")
local ns = {}
local Shown = harness.shown(ns)
ns.Invalidate = function() end
ns.Setting = function()
	return false
end
local Model, Tour = ns.Model, ns.Planner.Tour
local checks = 0

local function equal(actual, expected, label)
	checks = checks + 1
	if actual ~= expected then
		error(("%s: expected %s, got %s"):format(label, tostring(expected), tostring(actual)), 2)
	end
end

local function Keys(steps)
	local keys = {}
	for index, step in ipairs(steps) do
		keys[index] = step.key
	end
	return table.concat(keys, " ")
end

local function Nth(steps, key)
	for index, step in ipairs(steps) do
		if step.key == key then
			return index
		end
	end
end

--[[ The search itself, on plain positions ]]

local plain = { quests = {}, maps = {} }
local walker = { level = 20, maxLevel = 60, side = 2 }
local origin = { x = 0, y = 0, continent = 1, known = true }
local function At(step)
	return step
end
local function Stop(key, x, y, id, level)
	plain.quests[id] = plain.quests[id] or { title = key, level = level or 20 }
	return {
		kind = "area",
		key = key,
		x = x,
		y = y,
		continent = 1,
		known = true,
		quests = { id },
		objectives = { { id = id, slot = 0 } },
	}
end
local function Visit(key, x, y, hub, pickups, handins)
	local quests = {}
	for _, list in ipairs({ pickups, handins }) do
		for _, id in ipairs(list) do
			plain.quests[id] = plain.quests[id] or { title = key, level = 20 }
			quests[#quests + 1] = id
		end
	end
	return {
		kind = "town",
		key = key,
		hub = hub,
		x = x,
		y = y,
		continent = 1,
		known = true,
		quests = quests,
		pickups = pickups,
		handins = handins,
	}
end
local function Order(steps, extra, log)
	local options = { at = At, origin = origin }
	for name, value in pairs(extra or {}) do
		options[name] = value
	end
	return Tour.Order(plain, walker, log or {}, steps, options)
end
local function Rank(steps)
	local rank = {}
	for index, ident in ipairs(ns.Planner.Routing.Idents(steps)) do
		rank[ident] = index
	end
	return rank
end

-- The nearest stop is a little to the east; the short walk clears the west first.
do
	local a, b, c, d = Stop("a", 300, 0, 1), Stop("b", -350, 0, 2), Stop("c", 700, 0, 3), Stop("d", 1100, 0, 4)
	local greedy = { a, c, d, b }
	local tour = Order(greedy)
	equal(Keys(tour), "b a c d", "shorter: the lone stop first")
	equal(Tour.Yards(tour, origin, At) < Tour.Yards(greedy, origin, At), true, "shorter: fewer yards")
	equal(Keys(Order(greedy)), Keys(tour), "shorter: the same stops give the same tour")
	equal(Keys(Order(greedy, { fixed = 1 })):sub(1, 1), "a", "fixed: the leading stop stays")
	equal(
		Keys(Order({ b, a, c }, { finish = { x = -400, y = 0, continent = 1, known = true } })):sub(-1),
		"b",
		"finish: ends near it"
	)
	local one = { a }
	equal(Order(one), one, "one stop: nothing to order")
end

-- Pickup before work, work before hand-in, and the chain links.
do
	local take = Visit("take", 900, 0, "far", { 10 }, {})
	local work = Stop("work", 500, 0, 10)
	local hand = Visit("hand", 100, 0, "near", {}, { 10 })
	local other = Stop("other", 300, 200, 11)
	local tour = Order({ take, work, hand, other })
	equal(ns.Order.Valid(plain, tour), true, "rules: the order is valid")
	equal(Nth(tour, "take") < Nth(tour, "work") and Nth(tour, "work") < Nth(tour, "hand"), true, "rules: in order")

	local offer = Visit("offer", 800, 0, "far", { 12 }, {})
	local closer = Visit("closer", 100, 0, "near", {}, { 13 })
	plain.quests[12].availableUntilCompleted = 13
	tour = Order({ offer, closer, other })
	equal(Nth(tour, "offer") < Nth(tour, "closer"), true, "rules: an offer before the hand-in that closes it")

	local first = Visit("first", 800, 0, "far", { 14 }, {})
	local second = Visit("second", 100, 0, "near", { 15 }, {})
	plain.quests[15].availableStartingWith = 14
	tour = Order({ first, second, other })
	equal(Nth(tour, "first") < Nth(tour, "second"), true, "rules: an offer after the one that opens it")
end

-- The quest log's limit.
do
	local log = { [20] = { id = 20, level = 20, complete = true } }
	local hand = Visit("hand", 800, 0, "far", {}, { 20 })
	local take = Visit("take", 100, 0, "near", { 21 }, {})
	equal(Keys(Order({ hand, take })), "take hand", "log: with room the near pickup leads")
	equal(Keys(Order({ hand, take }, { cap = 1 }, log)), "hand take", "log: full, the hand-in frees a place first")
end

-- Work above the player's level waits, and each continent is done once.
do
	local high = Stop("high", 100, 0, 30, 40)
	local low, low2 = Stop("low", 900, 0, 31), Stop("low2", 1200, 0, 32)
	equal(Keys(Order({ low, low2, high })), "low low2 high", "tiers: work above the level waits")
	local sea1, sea2 = Stop("sea1", 0, 0, 33), Stop("sea2", 100, 0, 34)
	sea1.continent, sea2.continent = 2, 2
	local tour = Order({ low, sea1, low2, sea2 })
	equal(
		tour[1].continent == 1 and tour[2].continent == 1 and tour[3].continent == 2,
		true,
		"continents: one at a time"
	)
end

-- A town is finished before leaving it when that costs little, and left when it costs much.
do
	local a = Visit("a", 1000, 0, "town", {}, { 40 })
	local b = Visit("b", 1400, 0, "town", {}, { 41 })
	local mid = Stop("mid", 1200, 0, 42)
	local finish = { x = 2000, y = 0, continent = 1, known = true }
	equal(Keys(Order({ a, mid, b }, { finish = finish })), "a mid b", "town: a long way back is not worth it")
	b.x, mid.x = 1100, 1050
	equal(Keys(Order({ a, mid, b }, { finish = finish })), "mid a b", "town: a short way back finishes the town")
end

-- The committed tour holds against small savings and gives way to large ones.
do
	local a, b, c, d = Stop("a", 200, 0, 50), Stop("b", 1000, 0, 51), Stop("c", 1000, 60, 52), Stop("d", 3000, 0, 53)
	local committed = { a, c, b, d }
	equal(Keys(Order({ a, b, c, d }, { rank = Rank(committed) })), "a c b d", "steady: a small saving keeps the tour")
	local fresh = Stop("fresh", 100, 0, 54)
	equal(Keys(Order({ fresh, a, b, c, d }, { rank = Rank(committed) })):sub(1, 1), "a", "steady: the head stays")
	local e, f = Stop("e", 2000, 0, 55), Stop("f", 4000, 0, 56)
	local zigzag = { a, f, b, e, d }
	equal(Keys(Order(zigzag, { rank = Rank(zigzag) })), "a b e d f", "steady: a large saving replaces the tour")
	equal(Keys(Order(zigzag, { rank = Rank(zigzag), steady = true })), "a f b e d", "steady: combat keeps the tour")
end

-- Past the window every stop is still there once, after what it waits for.
do
	local steps = {}
	for index = 1, Tour.WINDOW + 8 do
		steps[index] = Stop("s" .. index, (index * 397) % 2000, (index * 911) % 2000, 100 + index)
	end
	steps[#steps].chosenQuest = true
	local tour = Order(steps)
	equal(#tour, #steps, "window: every stop kept")
	equal(Nth(tour, steps[#steps].key) <= Tour.WINDOW, true, "window: a chosen quest is inside it")
	local seen = {}
	for _, step in ipairs(tour) do
		equal(seen[step], nil, "window: " .. step.key .. " once")
		seen[step] = true
	end
end

--[[ Whole plans over a small world ]]

-- Two zones side by side on one continent, and a third across the sea. Each zone is 4000 yards wide.
local function World()
	local world = {
		quests = {},
		zones = {},
		maps = {
			[1] = { name = "West", continent = 0, cx = 0, cy = 0, sx = 4000, sy = 4000 },
			[2] = { name = "East", continent = 0, cx = 0, cy = -4000, sx = 4000, sy = 4000 },
			[3] = { name = "Isle", continent = 1, cx = 0, cy = 0, sx = 4000, sy = 4000 },
		},
		continents = { [0] = { x = 0, y = 0 }, [1] = { x = -20000, y = 0 } },
		hubs = {},
	}
	for map, info in pairs(world.maps) do
		world.zones[map] = { name = info.name, min = 10, max = 30 }
	end
	return world
end
local function Quest(world, id, map, x, y, work)
	world.hubs[id] = { name = "Town " .. id }
	local place = { map = map, x = x, y = y, name = "Giver " .. id, hub = id }
	world.quests[id] = {
		title = "Quest " .. id,
		level = 20,
		min = 10,
		side = 2,
		zone = map,
		xp = 1000,
		start = place,
		finish = place,
		obj = work and { { 0, work[1] * 1000, work[2] * 1000, 40 } } or nil,
		need = work and { [0] = 5 } or nil,
	}
	return world.quests[id]
end
local function Carried(id, done)
	return {
		id = id,
		title = "Quest " .. id,
		level = 20,
		complete = done,
		objectives = done and {} or { { type = "monster", done = false, have = 0, need = 5 } },
	}
end
local function Player(map, x, y, extra)
	local player = { level = 20, maxLevel = 60, side = 2, raceBit = 2, classBit = 1, map = map, x = x, y = y }
	player.logMax, player.worldEntry = 40, 1
	for name, value in pairs(extra or {}) do
		player[name] = value
	end
	return player
end
local function Prefs(journey, tour)
	return { quests = true, dungeons = false, skipped = {}, journey = journey, tourOrder = tour ~= false }
end
local function Build(world, player, log, prefs, last, combat)
	return (
		Shown.Build({
			data = world,
			player = player,
			completed = {},
			log = log,
			prefs = prefs,
			last = last,
			held = last and last.steps[1] and last.steps[1].key or nil,
			combat = combat,
		})
	)
end

-- More stops than a route shows: the one held in the west stays first after walking east, where nearer stops
-- would fill the route.
do
	local world, log, tracked = World(), {}, {}
	Quest(world, 1, 1, 0.1, 0.5)
	log[1], tracked[1] = Carried(1, true), true
	for index = 1, 16 do
		local id = index + 1
		Quest(world, id, 2, 0.2 + (index % 4) * 0.18, 0.15 + math.floor((index - 1) / 4) * 0.2)
		log[id], tracked[id] = Carried(id, true), true
	end
	Quest(world, 30, 3, 0.5, 0.5)
	Quest(world, 31, 3, 0.7, 0.5)
	log[30], log[31], tracked[30], tracked[31] = Carried(30, true), Carried(31, true), true, true
	local west = Player(1, 0.1, 0.5, { tracked = tracked })
	local east = Player(2, 0.5, 0.5, { tracked = tracked })

	local plainPrefs = Prefs("turnins", false)
	local before = Build(world, west, log, plainPrefs)
	local head = before.steps[1].key
	equal(before.steps[1].map, 1, "walk: the western hand-in leads")
	equal(before.orders.turnins, nil, "default: no order is committed")
	equal(Build(world, east, log, plainPrefs, before).steps[1].key ~= head, true, "default: nearer stops crowd it out")

	for _, journey in ipairs({ "turnins", "carry", "tracked" }) do
		local prefs = Prefs(journey)
		local first = Build(world, west, log, prefs)
		equal(first.journey, journey, journey .. ": chosen")
		equal(first.steps[1].key, head, journey .. ": the western hand-in leads")
		equal(first.orders[journey].tour, true, journey .. ": the tour is committed")
		equal(Build(world, east, log, prefs).steps[1].map, 2, journey .. ": a fresh plan leads in the east")

		local walked = Build(world, east, log, prefs, first)
		equal(walked.arrived, nil, journey .. ": walking is no arrival")
		equal(walked.steps[1].key, head, journey .. ": the held stop stays after walking east")
		equal(Build(world, east, log, prefs, walked).steps[1].key, head, journey .. ": and after another rebuild")

		local fight = Build(world, east, log, prefs, walked, true)
		equal(fight.steps[1].key, head, journey .. ": the held stop stays in combat")
		equal(ns.Planner.State.tourOrders, nil, journey .. ": combat leaves no planner state")
		equal(Build(world, east, log, prefs, fight).steps[1].key, head, journey .. ": and after combat")

		local landed = Build(world, Player(2, 0.5, 0.5, { tracked = tracked, worldEntry = 2 }), log, prefs, first)
		equal(landed.arrived, true, journey .. ": a loading screen is an arrival")
		equal(landed.steps[1].map, 2, journey .. ": planned from the landing")

		local sailed = Build(world, Player(3, 0.5, 0.5, { tracked = tracked }), log, prefs, first)
		equal(sailed.arrived, true, journey .. ": another continent is an arrival")
		equal(sailed.steps[1].map, 3, journey .. ": planned from the other continent")

		-- Once the held stop is done the route moves on.
		local kept = log[1]
		log[1] = nil
		equal(Build(world, east, log, prefs, walked).steps[1].map, 2, journey .. ": a finished stop lets go")
		log[1] = kept
	end
end

-- A zone card in the tour order keeps the quest rules and the log's limit.
do
	local world, log = World(), {}
	Quest(world, 1, 1, 0.2, 0.2, { 0.7, 0.3 })
	Quest(world, 2, 1, 0.8, 0.2, { 0.3, 0.7 })
	Quest(world, 3, 1, 0.5, 0.8, { 0.6, 0.5 })
	Quest(world, 4, 1, 0.9, 0.9, { 0.2, 0.8 })
	Quest(world, 5, 1, 0.1, 0.6)
	Quest(world, 6, 1, 0.4, 0.4, { 0.8, 0.7 })
	world.quests[1].next, world.quests[6].pre = 6, { 1 }
	log[4], log[5] = Carried(4, false), Carried(5, true)
	local player = Player(1, 0.5, 0.5, { logMax = 3 })
	local prefs = Prefs("zone:1")
	local route = Build(world, player, log, prefs)
	equal(route.journey, "zone:1", "zone: chosen")
	equal(#route.steps > 3, true, "zone: several stops")
	equal(ns.Order.Valid(world, route.steps, player.logMax, log), true, "zone: the order is valid")
	local taken, done = { [4] = true, [5] = true }, { [5] = true }
	for _, step in ipairs(route.steps) do
		for _, id in ipairs(Model.Objectives(step)) do
			equal(taken[id], true, "zone: " .. id .. " taken before its work")
			done[id] = true
		end
		for _, id in ipairs(Model.Handins(step)) do
			equal(done[id], true, "zone: " .. id .. " done before its hand-in")
		end
		for _, id in ipairs(Model.Pickups(step)) do
			taken[id] = true
		end
	end
	equal(taken[6], nil, "zone: the next link waits for its chain")
	equal(Keys(Build(world, player, log, prefs, route).steps), Keys(route.steps), "zone: a rebuild keeps the route")

	-- Both settings on: the tour wins. Turning it off drops what the tour committed.
	prefs.optimisedRoute = true
	equal(Build(world, player, log, prefs).orders["zone:1"].tour, true, "both on: the tour wins")
	prefs.tourOrder = false
	equal(Build(world, player, log, prefs, route).orders["zone:1"].tour, nil, "tour off: the planned order again")
	prefs.optimisedRoute = false
	equal(Build(world, player, log, prefs, route).orders["zone:1"], nil, "both off: no committed order")

	-- An expiring quest still leads.
	log[5].expiring = true
	local urgent = Build(world, player, log, Prefs("zone:1"), route)
	equal(Model.Handins(urgent.steps[1])[1], 5, "urgent: the expiring hand-in leads")
end

-- The followed dungeon card ends at the entrance.
do
	local world, log = World(), {}
	world.instances = { [70] = { name = "Uldaman" } }
	for index, spot in ipairs({ { 0.3, 0.5 }, { 0.8, 0.5 }, { 0.6, 0.8 } }) do
		Quest(world, index, 1, spot[1], spot[2]).dungeon = 70
	end
	Quest(world, 9, 1, 0.5, 0.5).dungeon = 70
	log[9] = { id = 9, title = "Inside", level = 20, objectives = {} }
	local prefs = Prefs("dungeon:70")
	prefs.dungeons = true
	local route = Model.Plan(world, Player(1, 0.5, 0.5), {}, log, prefs, nil, nil, nil, {
		dungeonEntrances = { [70] = { map = 1, x = 0.1, y = 0.5 } },
	})
	equal(route.journey, "dungeon:70", "dungeon: chosen")
	equal(route.orders["dungeon:70"].tour, true, "dungeon: the tour is committed")
	equal(route.steps[#route.steps].key, "entrance:70", "dungeon: the entrance closes the card")
	equal(route.steps[#route.steps - 1].key, "town:1", "dungeon: the tour ends near the entrance")
end

--[[ The whole addon ]]

local corpus = harness.data()
local function Done(id)
	local quest = corpus.quests[id]
	return { id = id, title = quest.title, level = quest.level, complete = true }
end
local function Load(options)
	local h = harness.load({
		spf = options.spf,
		db = { autoStart = false, tourOrder = options.tour, maxQuestLevelOffset = 10 },
		charDB = { journey = options.journey or "turnins" },
		player = { level = 50, faction = "Horde", raceID = 2, classID = 3, map = 1413, x = 0.515, y = 0.31 },
		log = options.log or { Done(845), Done(843), Done(2975), Done(94226) },
		setup = options.setup,
	})
	h.flush()
	return h
end
local function Move(h, map, x, y, event)
	h.MovePlayer(map, x, y)
	h.fire(event or "ZONE_CHANGED_NEW_AREA", false, false)
	h.flush()
	return h.ns.Route()
end

-- The setting is off until the player turns it on.
do
	local h = Load({})
	equal(h.ns.Setting("tourOrder"), false, "setting: off by default")
	equal(h.ns.Prefs().tourOrder, false, "setting: the planner reads nearest")
	equal(h.ns.Route().orders.turnins, nil, "setting: nothing committed by default")
	h.ns.SetSetting("tourOrder", true)
	h.flush()
	equal(h.ns.Prefs().tourOrder, true, "setting: the planner reads the tour")
	equal(h.ns.Route().orders.turnins.tour, true, "setting: turning it on rebuilds as a tour")
	equal(table.concat(h.ns.ReportLines(), "\n"):find("tour order", 1, true) ~= nil, true, "setting: reported")
	h.ns.SetSetting("tourOrder", false)
	h.flush()
	equal(h.ns.Route().orders.turnins, nil, "setting: turning it off lets the tour go")
	equal(#h.errors, 0, table.concat(h.errors, "\n"))
end

-- Walking from the Barrens into Feralas with a full log keeps The Zhevra, guided or not.
for _, spf in ipairs({ false, "subscribe" }) do
	for _, journey in ipairs({ "turnins", "carry" }) do
		local tag = journey .. (spf and " guided" or "")
		local log = { Done(845) }
		for _, id in ipairs({
			10,
			351,
			1104,
			1146,
			1149,
			1196,
			1362,
			1367,
			1368,
			1560,
			2766,
			2822,
			2882,
			2902,
			2954,
			3161,
			3567,
			3844,
			3845,
			4243,
			4383,
			4770,
			5381,
			5501,
			5741,
			5881,
			6161,
		}) do
			log[#log + 1] = Done(id)
		end
		local h = Load({ tour = true, spf = spf or nil, journey = journey, log = log })
		local before = h.ns.Route()
		local head = before.steps[1].key
		equal(before.steps[1].map, 1413, tag .. ": The Zhevra leads")
		if spf then
			equal(h.ns.StartRoute(), true, tag .. ": guidance starts")
			h.flush()
		end
		local after = Move(h, 1444, 0.756, 0.44)
		equal(after ~= before, true, tag .. ": the zone change rebuilds")
		equal(after.steps[1].key, head, tag .. ": the held stop stays")
		equal(h.ns.Guidance.CurrentStep().key, head, tag .. ": guidance keeps it")
		h.SetCombat(true)
		h.ns.Invalidate()
		h.flush()
		equal(h.ns.Route().steps[1].key, head, tag .. ": kept in combat")
		h.SetCombat(false)
		h.flush()
		equal(h.ns.Route().steps[1].key, head, tag .. ": kept after combat")
		equal(#h.errors, 0, table.concat(h.errors, "\n"))
	end
end

-- A loading screen onto another map, and another continent, plan from the landing.
do
	local h = Load({ tour = true })
	equal(h.ns.Route().steps[1].key, "turnin:845", "arrival: The Zhevra leads")
	equal(Move(h, 1444, 0.756, 0.44).steps[1].key, "turnin:845", "arrival: walking keeps it")
	Move(h, 1413, 0.515, 0.31)
	equal(Move(h, 1444, 0.756, 0.44, "PLAYER_ENTERING_WORLD").steps[1].map, 1444, "arrival: from the landing")
	equal(Move(h, 1434, 0.278, 0.771).steps[1].map, 1434, "arrival: from the other continent")
	equal(#h.errors, 0, table.concat(h.errors, "\n"))
end

-- A quest only the client's map point places keeps that point across a walked zone change.
do
	local points = { [1413] = { x = 0.5223, y = 0.3101 }, [1444] = { x = 0.5, y = 0.5 } }
	local function Points(host)
		host.G.C_QuestLog.GetQuestsOnMap = function(map)
			local point = points[map]
			return point and { { questID = 999001, x = point.x, y = point.y } } or {}
		end
	end
	local function Unknown()
		return { { id = 999001, title = "Unknown", level = 20, complete = true }, Done(2975) }
	end
	local h = Load({ tour = true, log = Unknown(), setup = Points })
	local head = h.ns.Route().steps[1]
	equal(head.map, 1413, "point: placed in the Barrens")
	local after = Move(h, 1444, 0.756, 0.44)
	equal(h.ns.Snapshot().log[999001].poi.map, 1413, "point: still read in the Barrens")
	equal(after.steps[1].key, head.key, "point: the held stop stays")
	Move(h, 1411, 0.5, 0.5)
	equal(h.ns.Snapshot().log[999001].poi.map, 1413, "point: not lost in a zone without one")
	Move(h, 1444, 0.756, 0.44, "PLAYER_ENTERING_WORLD")
	equal(h.ns.Snapshot().log[999001].poi.map, 1444, "point: a loading screen reads it afresh")
	equal(#h.errors, 0, table.concat(h.errors, "\n"))

	local plainHost = Load({ log = Unknown(), setup = Points })
	Move(plainHost, 1444, 0.756, 0.44)
	equal(plainHost.ns.Snapshot().log[999001].poi.map, 1444, "point: the default reads the new zone first")
end

print(("tour_order_spec: %d checks passed"):format(checks))
