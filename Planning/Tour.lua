---@type string, AGFNamespace
local _, ns = ...

if ns.broken then
	return
end
local Model = ns.Model
local State = ns.Planner.State
local NONE = {}
local Docks = ns.Planner.Travel.Docks
local Position = ns.Planner.Travel.Position
local Ident = ns.Planner.Routing.Ident
local Idents = ns.Planner.Routing.Idents
local MarkHead = ns.Planner.Routing.MarkHead
local Enter = ns.Planner.Steps.Enter
local TownPoint = ns.Planner.Steps.TownPoint
local Cost = ns.Planner.Travel.Cost
local CROSSING = ns.Planner.Travel.CROSSING
local StopTier = ns.Model.StopTier
local Ranks = ns.Planner.Routing.Ranks

--[[ The opt-in tour order (docs/design.md §4.6): the remaining stops of a route as one short walk from where the
     player stands. Every leg is priced with the offline yard estimate (Travel.lua), so a rebuild never waits on
     travel maths. Pickup before work, work before hand-in, the chain links Order.Dependencies knows and the quest
     log's limit stay hard rules. The search is bounded by a count of moves, never by a clock, so the same stops give
     the same tour. ]]

local WINDOW = 12 -- stops the search reorders; the rest keep their order behind them
local EFFORT = 2400 -- candidate moves one search may weigh
local PASSES = 6
local EPSILON = 0.5 -- yards a move must save to count
local TOWN_NEAR = 120 -- yards within which two talking stops are one place, whatever their towns
local TOWN_SPAN = 700 -- yards within which two talking stops of one town are one place
local TOWN_SHARE = 0.05 -- finishing a town before leaving it may lengthen the tour by this share...
local TOWN_YARDS = 150 -- ...or by this many yards on a short tour...
local TOWN_MOST = 400 -- ...and never by more than this
local SETTLE_SHARE = 0.15 -- a fresh tour replaces the committed one only when it saves this share...
local SETTLE_YARDS = 200 -- ...and this many yards
local MOVED_SHARE = 0.05 -- the same once the committed head is done...
local MOVED_YARDS = 100 -- ...and the player stands somewhere new
local OPENING = 0.75 -- the walk to the first free stop counts this much extra, so the tour opens nearby
local EARLY = 0.1 -- a slight lean towards doing the nearer stops first, between tours of about one length
local FRESH = 3 -- places in a full window kept for stops the committed tour does not know
local PARTY_LEAN = 300 -- yards a stop the party shares may cost to come from last to first

local sqrt, huge, max, min = math.sqrt, math.huge, math.max, math.min

local function Copy(list)
	local copy = {}
	for index = 1, #list do
		copy[index] = list[index]
	end
	return copy
end

-- The town a stop where the player talks to someone stands in; nil for work in the field.
---@param data AGFData
---@param step AGFStep
local function TownOf(data, step)
	local kind = step.kind
	if kind == "town" or kind == "trainer" then
		return step.hub or step.key
	elseif kind == "turnin" then
		return Model.Hub(data, step) or step.key
	end
	return nil
end

-- Whether `step` is work for now (0) or work past the player's level (1). A visit back is a ready hand-in.
local function Tier(data, log, player, step)
	if step.returns then
		return 0
	end
	return StopTier(data, log, player, step)
end

-- The yards along `path`, without the extra weight on its opening leg.
local function Length(t, path)
	local d, total, from = t.d, 0, 0
	for index = 1, t.n do
		local to = path[index]
		total = total + d[from][to]
		from = to
	end
	local opening = path[t.opened + 1]
	if opening then
		total = total - t.extra[opening]
	end
	return total + d[from][t.finish]
end

-- What the search lowers: the yards, with a slight lean towards early stops.
local function Score(t, path)
	local d, n = t.d, t.n
	local total, walked, from = 0, 0, 0
	for index = 1, n do
		local to = path[index]
		walked = walked + d[from][to]
		total = total + walked * EARLY / n
		from = to
	end
	return total + walked + d[from][t.finish]
end

local function Index(t, path)
	local pos = t.pos
	for index = 1, t.n do
		pos[path[index]] = index
	end
end

-- Whether the log stays within its limit along `path`.
local function Fits(t, path)
	local delta = t.delta
	if not delta then
		return true
	end
	local used, cap = t.used, t.cap
	for index = 1, t.n do
		used = used + delta[path[index]]
		if used > cap then
			return false
		end
	end
	return true
end

-- Whether every stop of `path` follows what it waits for.
local function Legal(t, path)
	local pos, before, block = t.pos, t.before, t.block
	Index(t, path)
	local last = -huge
	for index = 1, t.n do
		local v = path[index]
		local waits = before[v]
		if waits then
			for k = 1, #waits do
				if pos[waits[k]] > index then
					return false
				end
			end
		end
		if index > t.fixed then
			if block[v] < last then
				return false
			end
			last = block[v]
		end
	end
	return Fits(t, path)
end

-- The first and last place in `path` where stop `v` may go, in the current indexing.
local function Range(t, path, v)
	local pos, low, high = t.pos, t.fixed + 1, t.n
	local waits, frees = t.before[v], t.after[v]
	if waits then
		for k = 1, #waits do
			local p = pos[waits[k]]
			if p >= low then
				low = p + 1
			end
		end
	end
	if frees then
		for k = 1, #frees do
			local p = pos[frees[k]]
			if p <= high then
				high = p - 1
			end
		end
	end
	if t.blocks then
		local block, mine, at = t.block, t.block[v], pos[v]
		for p = at - 1, low, -1 do
			if block[path[p]] < mine then
				low = p + 1
				break
			end
		end
		for p = at + 1, high do
			if block[path[p]] > mine then
				high = p
				break
			end
		end
	end
	return low, high
end

-- Moves path[from] to stand at `to` in the result.
local function Move(path, from, to)
	local v = path[from]
	if from < to then
		for k = from, to - 1 do
			path[k] = path[k + 1]
		end
	else
		for k = from, to + 1, -1 do
			path[k] = path[k - 1]
		end
	end
	path[to] = v
end

local function Reverse(path, from, to)
	while from < to do
		path[from], path[to] = path[to], path[from]
		from, to = from + 1, to - 1
	end
end

-- Lowers the tour's length by moving single stops, pairs of stops and by turning stretches round, until no move
-- helps or the effort is spent.
local function Improve(t, path, effort)
	local d, n, finish, first = t.d, t.n, t.finish, t.fixed + 1
	local before, block, blocks = t.before, t.block, t.blocks
	local pos = t.pos
	Index(t, path)
	for _ = 1, PASSES do
		local better = false
		-- Single stops.
		for from = first, n do
			local v = path[from]
			local low, high = Range(t, path, v)
			if low < high then
				local a, b = path[from - 1] or 0, path[from + 1] or finish
				local row = d[v]
				local gain = row[a] + row[b] - d[a][b]
				local best, bestAdd = 0, gain - EPSILON
				for to = low, high do
					if to ~= from then
						local x, y
						if to < from then
							x, y = path[to - 1] or 0, path[to]
						else
							x, y = path[to], path[to + 1] or finish
						end
						local add = row[x] + row[y] - d[x][y]
						if add < bestAdd then
							best, bestAdd = to, add
						end
					end
				end
				effort = effort - (high - low)
				if best > 0 then
					Move(path, from, best)
					if Fits(t, path) then
						Index(t, path)
						better = true
					else
						Move(path, best, from)
					end
				end
			end
		end
		-- Turned stretches.
		for from = first, n - 1 do
			local a = path[from - 1] or 0
			local s = path[from]
			local limit = n
			local rowA, rowS = d[a], d[s]
			local head = rowA[s]
			for to = from + 1, n do
				local e = path[to]
				if blocks and block[e] ~= block[s] then
					break
				end
				local waits = before[e]
				if waits then
					local inside = false
					for k = 1, #waits do
						if pos[waits[k]] >= from then
							inside = true
							break
						end
					end
					if inside then
						break
					end
				end
				local b = path[to + 1] or finish
				local rowE = d[e]
				if rowA[e] + rowS[b] < head + rowE[b] - EPSILON then
					Reverse(path, from, to)
					if Fits(t, path) then
						Index(t, path)
						better = true
						limit = to
						break
					end
					Reverse(path, from, to)
				end
			end
			effort = effort - (limit - from)
		end
		-- Pairs of stops, either way round.
		for from = first, n - 1 do
			local s, e = path[from], path[from + 1]
			if not (blocks and block[s] ~= block[e]) then
				local low, high = Range(t, path, s)
				local low2, high2 = Range(t, path, e)
				if low2 - 1 > low and low2 <= from then
					low = low2 - 1
				end
				if low2 > from then
					low = from
				end
				if high2 - 1 < high then
					high = high2 - 1
				end
				if high < from then
					high = from
				end
				if high - low >= 1 then
					local a, b = path[from - 1] or 0, path[from + 2] or finish
					local rowS, rowE = d[s], d[e]
					local gain = rowS[a] + rowE[b] - d[a][b]
					local turn = true
					local waits = before[e]
					if waits then
						for k = 1, #waits do
							if waits[k] == s then
								turn = false
							end
						end
					end
					local best, bestAdd, flip = 0, gain - EPSILON, false
					for to = low, high do
						if to ~= from then
							local x, y
							if to < from then
								x, y = path[to - 1] or 0, path[to]
							else
								x, y = path[to + 1], path[to + 2] or finish
							end
							local cut = d[x][y]
							local add = rowS[x] + rowE[y] - cut
							if add < bestAdd then
								best, bestAdd, flip = to, add, false
							end
							if turn then
								add = rowE[x] + rowS[y] - cut
								if add < bestAdd then
									best, bestAdd, flip = to, add, true
								end
							end
						end
					end
					effort = effort - (high - low)
					if best > 0 then
						local kept = Copy(path)
						if best < from then
							Move(path, from, best)
							Move(path, from + 1, best + 1)
						else
							Move(path, from + 1, best + 1)
							Move(path, from, best)
						end
						if flip then
							path[best], path[best + 1] = e, s
						end
						if Legal(t, path) then
							better = true
						else
							for k = 1, n do
								path[k] = kept[k]
							end
							Index(t, path)
						end
					end
				end
			end
		end
		if not better or effort <= 0 then
			break
		end
	end
	return path
end

-- `order` made legal: each stop in turn once what it waits for and the blocks before it are placed.
local function Repair(t, order)
	local n, fixed = t.n, t.fixed
	local path, placed, waiting = {}, {}, {}
	for index = 1, fixed do
		path[index], placed[order[index]] = order[index], true
	end
	for index = fixed + 1, n do
		waiting[#waiting + 1] = order[index]
	end
	local used = t.used
	if t.delta then
		for index = 1, fixed do
			used = used + t.delta[path[index]]
		end
	end
	while #waiting > 0 do
		local lowest = huge
		for k = 1, #waiting do
			lowest = min(lowest, t.block[waiting[k]])
		end
		local pick
		for k = 1, #waiting do
			local v = waiting[k]
			if t.block[v] == lowest and (not t.delta or used + t.delta[v] <= t.cap) then
				local ready = true
				local waits = t.before[v]
				if waits then
					for w = 1, #waits do
						if not placed[waits[w]] then
							ready = false
							break
						end
					end
				end
				if ready then
					pick = k
					break
				end
			end
		end
		if not pick then
			return nil
		end
		local v = table.remove(waiting, pick)
		path[#path + 1], placed[v] = v, true
		if t.delta then
			used = used + t.delta[v]
		end
	end
	return path
end

-- Puts stop `v` into the partial `path` where it adds the fewest yards among the places it may take.
local function Insert(t, path, v, floor)
	local d, m = t.d, #path
	local low, high = max(floor or 0, t.fixed), m
	local waits, frees = t.before[v], t.after[v]
	local mine = t.block[v]
	for k = 1, m do
		local u = path[k]
		if k > t.fixed and t.block[u] < mine and k > low then
			low = k
		end
		if waits then
			for w = 1, #waits do
				if waits[w] == u and k > low then
					low = k
				end
			end
		end
	end
	for k = m, t.fixed + 1, -1 do
		local u = path[k]
		if t.block[u] > mine then
			high = k - 1
		end
		if frees then
			for w = 1, #frees do
				if frees[w] == u then
					high = k - 1
				end
			end
		end
	end
	if high < low then
		return false
	end
	local row, best, bestAdd = d[v], nil, huge
	for k = low, high do
		local x, y = path[k] or 0, path[k + 1] or t.finish
		local add = row[x] + row[y] - d[x][y]
		if add < bestAdd - 1e-6 then
			best, bestAdd = k, add
		end
	end
	table.insert(path, best + 1, v)
	return true
end

-- A tour grown by insertion: the stops farthest from the start first, each where it adds least.
local function Grown(t, seed)
	local path, rest = {}, {}
	for index = 1, t.fixed do
		path[index] = seed[index]
	end
	for index = t.fixed + 1, t.n do
		rest[#rest + 1] = seed[index]
	end
	local from = t.d[path[t.fixed] or 0]
	table.sort(rest, function(a, b)
		if from[a] ~= from[b] then
			return from[a] > from[b]
		end
		return a < b
	end)
	for _, v in ipairs(rest) do
		if not Insert(t, path, v) then
			return nil
		end
	end
	return Legal(t, path) and path or nil
end

-- A greedy walk from the start, taking `lead` first when given.
local function Walked(t, seed, lead)
	local path, placed, d = {}, {}, t.d
	local used = t.used
	for index = 1, t.fixed do
		path[index], placed[seed[index]] = seed[index], true
		used = used + (t.delta and t.delta[seed[index]] or 0)
	end
	local from = path[t.fixed] or 0
	for index = t.fixed + 1, t.n do
		local best, bestCost, bestBlock = nil, huge, huge
		local row = d[from]
		for k = t.fixed + 1, t.n do
			local v = seed[k]
			if not placed[v] and t.block[v] <= bestBlock and (not t.delta or used + t.delta[v] <= t.cap) then
				local ready = true
				local waits = t.before[v]
				if waits then
					for w = 1, #waits do
						if not placed[waits[w]] then
							ready = false
							break
						end
					end
				end
				local cost = (index == t.fixed + 1 and v == lead) and -1 or row[v]
				if ready and (t.block[v] < bestBlock or cost < bestCost) then
					best, bestCost, bestBlock = v, cost, t.block[v]
				end
			end
		end
		if not best then
			return nil
		end
		path[index], placed[best], from = best, true, best
		used = used + (t.delta and t.delta[best] or 0)
	end
	return path
end

-- How many times `path` comes back to a town it left.
local function Returns(t, path)
	local seen, count, last = {}, 0, nil
	for index = 1, t.n do
		local town = t.town[path[index]]
		if town and town ~= last then
			if seen[town] then
				count = count + 1
			end
			seen[town] = true
		end
		last = town
	end
	return count
end

-- Finishes a town before leaving it: a later stop of a town joins the earlier visit there, or the earlier visit
-- waits for the later one, while the tour stays within `limit` yards.
local function Gather(t, path, limit)
	if not t.towns then
		return path
	end
	local n, town = t.n, t.town
	local returns = Returns(t, path)
	local guard = 0
	while returns > 0 and guard < n do
		guard = guard + 1
		Index(t, path)
		local best, bestLength = nil, limit
		local function Try(from, to)
			if from == to or from <= t.fixed or to <= t.fixed then
				return
			end
			local low, high = Range(t, path, path[from])
			if to < low or to > high then
				return
			end
			local moved = Copy(path)
			Move(moved, from, to)
			local now = Length(t, moved)
			if now > bestLength then
				return
			end
			local left = Returns(t, moved)
			if left < returns and Fits(t, moved) then
				best, bestLength = moved, now
			end
		end
		local lastAt = {}
		for index = 1, n do
			local mine = town[path[index]]
			if mine then
				local was = lastAt[mine]
				if was and was < index - 1 then
					Try(index, was + 1)
					Try(was, index - 1)
					Try(was, index)
					Try(index, was)
				end
				lastAt[mine] = index
			end
		end
		if not best then
			break
		end
		path, returns = best, Returns(t, best)
	end
	return path
end

local function Margin(length)
	return min(TOWN_MOST, max(TOWN_YARDS, TOWN_SHARE * length))
end

-- Brings the party's shared stops earlier while that costs no more than their lean.
local function Favour(t, path)
	if not t.lean then
		return path
	end
	for v = t.fixed + 1, t.n do
		local lean = t.lean[v]
		if lean then
			Index(t, path)
			local from = t.pos[v]
			local low = Range(t, path, v)
			local was = Length(t, path)
			local best, bestScore = nil, 0
			for to = low, from - 1 do
				local moved = Copy(path)
				Move(moved, from, to)
				local score = Length(t, moved) - was - lean * (from - to) / t.n
				if score < bestScore - EPSILON and Fits(t, moved) then
					best, bestScore = moved, score
				end
			end
			path = best or path
		end
	end
	return path
end

-- The shortest tour the search finds from a few starts.
local function Solve(t, seed, light)
	local best = Improve(t, Copy(seed), light and EFFORT / 2 or EFFORT)
	local bestScore = Score(t, best)
	local function Try(path, effort)
		if path then
			Improve(t, path, effort)
			local score = Score(t, path)
			if score < bestScore - EPSILON then
				best, bestScore = path, score
			end
		end
	end
	Try(Grown(t, seed), EFFORT / 2)
	if not light and t.n - t.fixed > 3 then
		-- More starts: the nearest other stops a walk could open with.
		local from = t.d[seed[t.fixed] or 0]
		local opened = best[t.fixed + 1]
		local starts = {}
		for index = t.fixed + 1, t.n do
			local v = seed[index]
			if v ~= opened and t.block[v] == t.block[opened] then
				starts[#starts + 1] = v
			end
		end
		table.sort(starts, function(a, b)
			if from[a] ~= from[b] then
				return from[a] < from[b]
			end
			return a < b
		end)
		for k = 1, min(3, #starts) do
			Try(Walked(t, seed, starts[k]), EFFORT / 2)
		end
	end
	best = Favour(t, best)
	local length = Length(t, best)
	return Gather(t, best, length + Margin(length))
end

-- The committed tour over today's stops: known stops keep their places and new ones go where they add least.
local function Kept(t, seed, ranks, pin)
	local path, known, fresh = {}, {}, {}
	for index = 1, t.fixed do
		path[index] = seed[index]
	end
	for index = t.fixed + 1, t.n do
		local v = seed[index]
		if ranks[v] then
			known[#known + 1] = v
		else
			fresh[#fresh + 1] = v
		end
	end
	if #known == 0 then
		return nil
	end
	table.sort(known, function(a, b)
		if ranks[a] ~= ranks[b] then
			return ranks[a] < ranks[b]
		end
		return a < b
	end)
	for _, v in ipairs(known) do
		path[#path + 1] = v
	end
	-- With nothing fixed, an unfinished committed head stays the head.
	local floor = (pin and t.fixed == 0) and 1 or t.fixed
	for _, v in ipairs(fresh) do
		if not Insert(t, path, v, floor) and not Insert(t, path, v) then
			return nil
		end
	end
	if Legal(t, path) then
		return path
	end
	return Repair(t, path)
end

-- The place each stop of `route` had in the committed order. A hand-in whose work is done since keeps the place
-- its visit back had.
local function Committed(route, rank)
	local ranks = Ranks(route, rank)
	for index, step in ipairs(route) do
		if not ranks[index] and step.kind == "town" and not step.returns and #(step.handins or NONE) > 0 then
			ranks[index] = rank[step.key .. "<<"]
		end
	end
	return ranks
end

-- The search's tables for the first `n` stops of `route`.
local function Prepare(data, player, log, route, n, options)
	local at, fixed = options.at, options.fixed or 0
	local finish = n + 1
	local where, radius = {}, {}
	where[0], radius[0] = options.origin, 0
	where[finish], radius[finish] = options.finish or false, 0
	for v = 1, n do
		local step = route[v]
		where[v], radius[v] = at(step) or false, step.r or 0
	end
	local d = {}
	for v = 0, finish do
		d[v] = { [v] = 0 }
	end
	for a = 0, n do
		local pa, ra, row = where[a], radius[a], d[a]
		for b = a + 1, finish do
			local pb, cost = where[b], 0
			if b < finish or pb then
				if pa and pb and pa.continent == pb.continent then
					local dx, dy = pa.x - pb.x, pa.y - pb.y
					cost = sqrt(dx * dx + dy * dy)
				else
					cost = Cost(pa or nil, pb or nil)
				end
				-- Half of each ring comes off: an area is entered at its edge, and its work lies inside.
				cost = cost - (ra + radius[b]) * 0.5
				if cost < 0 then
					cost = 0
				end
			end
			row[b], d[b][a] = cost, cost
		end
	end

	local extra, head = {}, fixed
	for v = 1, n do
		extra[v] = 0
		if v > fixed then
			local cost = d[head][v]
			-- A crossing keeps its own price: the weight is about the walk.
			local more = cost < CROSSING and cost * OPENING or 0
			extra[v] = more
			d[head][v], d[v][head] = cost + more, cost + more
		end
	end

	-- Hard rules. One the given order already breaks cannot bind the search.
	local before, after = {}, {}
	local edges = options.edges
	for b = 1, n do
		for a in pairs(edges[b] or NONE) do
			if a < b then
				before[b] = before[b] or {}
				before[b][#before[b] + 1] = a
				after[a] = after[a] or {}
				after[a][#after[a] + 1] = b
			end
		end
	end

	-- Blocks: each continent once, in the order the route reaches them, and work for now before work above the
	-- player's level there. A caller's own grouping replaces the level tiers.
	local block, shores, count = {}, {}, 0
	local origin = options.origin
	if origin and origin.known and fixed == 0 then
		shores[origin.continent], count = 1, 1
	end
	for v = 1, n do
		local shore = where[v] and where[v].continent or ""
		if not shores[shore] then
			count = count + 1
			shores[shore] = count
		end
		local tier = options.group and options.group(route[v]) or Tier(data, log, player, route[v])
		block[v] = shores[shore] * 4 + tier
	end
	for v = n, 1, -1 do
		for _, a in ipairs(before[v] or NONE) do
			if block[a] > block[v] then
				block[a] = block[v]
			end
		end
	end
	local blocks = false
	for v = fixed + 2, n do
		if block[v] ~= block[fixed + 1] then
			blocks = true
			break
		end
	end

	-- The log's limit, checked only when some order could pass it.
	local delta, used, cap = nil, 0, options.cap or huge
	if cap < huge then
		for _ in pairs(log) do
			used = used + 1
		end
		local changes, grows, now, peak = {}, 0, used, used
		for v = 1, n do
			local step = route[v]
			local picks = 0
			for _, id in ipairs(Model.Pickups(step)) do
				if not options.picked or options.picked[id] then
					picks = picks + 1
				end
			end
			changes[v] = picks - #Model.Handins(step)
			grows = grows + picks
			now = now + changes[v]
			peak = max(peak, now)
		end
		if grows > 0 and used + grows > cap then
			delta, cap = changes, max(cap, peak)
		end
	end

	-- Towns.
	local town, towns, hubs = {}, false, {}
	for v = 1, n do
		local hub = TownOf(data, route[v])
		if hub and where[v] then
			hubs[v] = hub
			for u = 1, v - 1 do
				if hubs[u] and where[u].continent == where[v].continent then
					local gap = d[u][v]
					if gap <= TOWN_NEAR or (hubs[u] == hub and gap <= TOWN_SPAN) then
						town[v], towns = town[u], true
						break
					end
				end
			end
			town[v] = town[v] or v
		end
	end

	-- The party's shared quests lean earlier.
	local lean
	if player.party then
		for v = 1, n do
			for _, id in ipairs(route[v].quests or NONE) do
				if player.party[id] then
					lean = lean or {}
					lean[v] = PARTY_LEAN
					break
				end
			end
		end
	end

	return {
		n = n,
		fixed = fixed,
		finish = finish,
		d = d,
		extra = extra,
		opened = fixed,
		pos = {},
		before = before,
		after = after,
		block = block,
		blocks = blocks,
		delta = delta,
		used = used,
		cap = cap,
		town = town,
		towns = towns,
		lean = lean,
	}
end

-- The stops the search covers: the committed ones first while they hold, then the route's own, each with what it
-- waits for. Returns the route with those stops in front.
local function Window(route, edges, fixed, ranks, size, origin, at)
	if #route <= size then
		return route, edges
	end
	local order = {}
	for index = fixed + 1, #route do
		order[#order + 1] = index
	end
	if ranks then
		local known, fresh = {}, {}
		for _, index in ipairs(order) do
			table.insert(ranks[index] and known or fresh, index)
		end
		table.sort(known, function(a, b)
			if ranks[a] ~= ranks[b] then
				return ranks[a] < ranks[b]
			end
			return a < b
		end)
		-- The committed stops fill the window, less a few places for new ones nearer than its farthest stop.
		local room, early = size - fixed, {}
		if #fresh > 0 then
			local from = fixed > 0 and at(route[fixed]) or origin
			local far = 0
			for k = 1, min(room, #known) do
				far = max(far, Cost(from, at(route[known[k]])))
			end
			local near, reach = {}, {}
			for _, index in ipairs(fresh) do
				reach[index] = Cost(from, at(route[index]))
				if reach[index] <= far or #known < room then
					near[#near + 1] = index
				end
			end
			table.sort(near, function(a, b)
				if reach[a] ~= reach[b] then
					return reach[a] < reach[b]
				end
				return a < b
			end)
			for k = 1, min(#near, max(FRESH, room - #known)) do
				early[k] = near[k]
			end
		end
		order = {}
		local keep = max(0, room - #early)
		for k = 1, min(keep, #known) do
			order[#order + 1] = known[k]
		end
		for _, index in ipairs(early) do
			order[#order + 1] = index
		end
		for k = keep + 1, #known do
			order[#order + 1] = known[k]
		end
		for _, index in ipairs(fresh) do
			order[#order + 1] = index
		end
	end
	local taken, chosen = {}, {}
	for index = 1, fixed do
		taken[index], chosen[index] = true, index
	end
	local function Take(index)
		if taken[index] then
			return
		end
		taken[index] = true
		local waits = {}
		for a in pairs(edges[index] or NONE) do
			if a < index and not taken[a] then
				waits[#waits + 1] = a
			end
		end
		table.sort(waits)
		for _, a in ipairs(waits) do
			Take(a)
		end
		chosen[#chosen + 1] = index
	end
	-- A stop the player asked for is never left past the window.
	for index = fixed + 1, #route do
		if route[index].chosenQuest then
			Take(index)
		end
	end
	for _, index in ipairs(order) do
		if #chosen >= size then
			break
		end
		Take(index)
	end
	for index = 1, #route do
		if not taken[index] then
			chosen[#chosen + 1] = index
		end
	end
	local moved, place, shifted = {}, {}, {}
	for index, old in ipairs(chosen) do
		moved[index], place[old] = route[old], index
	end
	for index, old in ipairs(chosen) do
		shifted[index] = {}
		for a in pairs(edges[old] or NONE) do
			if a < old then
				shifted[index][place[a]] = true
			end
		end
	end
	return moved, shifted
end

-- Orders `route` as a tour. `options.fixed` leading stops stay where they are; `options.rank` is the committed
-- order by identity (Routing.Idents); `options.finish` a place the tour ends towards. Returns a new list, or `route`
-- itself when there is nothing to order.
---@param data AGFData
---@param player AGFPlayer
---@param log table<integer, AGFLogQuest>
---@param route AGFStep[]
---@param options AGFTourOptions
---@return AGFStep[]
local function Order(data, player, log, route, options)
	local fixed = min(options.fixed or 0, #route)
	if #route - fixed < 2 then
		return route
	end
	local ranks = options.rank and next(options.rank) and Committed(route, options.rank) or nil
	local edges = ns.Order.Dependencies(data, route)
	local size = max(WINDOW, fixed + 2)
	local byStep
	if ranks then
		byStep = {}
		for index, place in pairs(ranks) do
			byStep[route[index]] = place
		end
	end
	local list, shifted = Window(route, edges, fixed, ranks, size, options.origin, options.at)
	local n = min(#list, size)
	local setup = {
		at = options.at,
		origin = options.origin,
		finish = options.finish,
		fixed = fixed,
		edges = shifted,
		group = options.group,
		cap = options.cap,
		picked = options.picked,
	}
	local t = Prepare(data, player, log, list, n, setup)
	local given = {}
	for v = 1, n do
		given[v] = v
	end
	local seed = Legal(t, given) and given or Repair(t, given)
	if not seed then
		-- The blocks and the log's limit disagree: the limit wins.
		for v = 1, n do
			t.block[v] = 0
		end
		t.blocks = false
		seed = Legal(t, given) and given or Repair(t, given)
		if not seed then
			return route
		end
	end
	local path
	if byStep then
		local places = {}
		for v = 1, n do
			places[v] = byStep[list[v]]
		end
		-- While the committed head is unfinished it stays first. Once it is done the player has moved on, and the
		-- tour may choose its next stop again for a smaller saving.
		local pin = false
		for _, place in pairs(byStep) do
			if place <= 1 then
				pin = true
				break
			end
		end
		local kept = Kept(t, given, places, pin)
		if kept then
			path = kept
			if not options.steady then
				local was = Length(t, kept)
				local need = pin and max(SETTLE_SHARE * was, SETTLE_YARDS) or max(MOVED_SHARE * was, MOVED_YARDS)
				local hold = pin and fixed == 0 and places[kept[1]] ~= nil
				local start = seed
				if hold then
					t.fixed = 1
					local opened = { kept[1] }
					for v = 1, n do
						if seed[v] ~= kept[1] then
							opened[#opened + 1] = seed[v]
						end
					end
					start = Repair(t, opened) or kept
				end
				local trial = Improve(t, Copy(kept), EFFORT / 2)
				if was - Length(t, trial) >= need * 0.5 then
					local fresh = Solve(t, start, true)
					if Score(t, trial) < Score(t, fresh) then
						local length = Length(t, trial)
						fresh = Gather(t, trial, length + Margin(length))
					end
					if was - Length(t, fresh) >= need then
						path = fresh
					end
				end
				t.fixed = fixed
			end
		end
	end
	path = path or Solve(t, seed, options.light)
	local result = {}
	for index = 1, n do
		result[index] = list[path[index]]
	end
	for index = n + 1, #list do
		result[index] = list[index]
	end
	return result
end

-- The yards along `route` from `origin`, as the search prices them.
---@param route AGFStep[]
---@param origin? AGFPosition
---@param at fun(step: AGFStep): AGFPosition?
---@return number
local function Yards(route, origin, at)
	local total, from, r = 0, origin, 0
	for _, step in ipairs(route) do
		local to, s = at(step), step.r or 0
		total = total + max(0, Cost(from, to) - (r + s) * 0.5)
		from, r = to, s
	end
	return total
end

-- The held stop's key, for the followed card alone. The match is the key, as Shown's hold matches it.
---@param card string
---@return string?
local function Held(card)
	return State.tourCard == card and State.held or nil
end

-- Each identity's place in `card`'s committed tour.
---@param card string
---@return table<string, integer>
local function Places(card)
	local orders = State.committedOrders or State.tourOrders
	local rank = {}
	for index, ident in ipairs(orders and orders[card] or NONE) do
		rank[ident] = index
	end
	return rank
end

-- The stops of `candidates` Build must keep for `card`'s tour: the held one, then the committed ones.
---@param candidates AGFStep[]
---@param card string
---@return AGFStep[]
local function Reserve(candidates, card)
	local held, rank = Held(card), Places(card)
	local kept, place = {}, {}
	for _, step in ipairs(candidates) do
		local at = step.key == held and 0 or rank[Ident(step)] or rank[step.key .. "<<"] or rank[step.key]
		if at and at <= Model.MAX_STEPS - FRESH and step.kind ~= "trainer" and not step.entrance then
			kept[#kept + 1], place[step] = step, at
		end
	end
	table.sort(kept, function(a, b)
		if place[a] ~= place[b] then
			return place[a] < place[b]
		end
		return a.key < b.key
	end)
	return kept
end

-- Orders a finished list of stops (Build's) as `card`'s tour. `last` stops close the list in their own order, and the
-- tour ends towards the first of them. A full build commits the order; combat's cheap rebuild only keeps to it.
-- Without a known place for the player the list stands.
---@param data AGFData
---@param player AGFPlayer
---@param log table<integer, AGFLogQuest>
---@param steps AGFStep[]
---@param card string
---@param last? AGFStep[]
---@param group? fun(step: AGFStep): integer
---@return AGFStep[]
local function Card(data, player, log, steps, card, last, group)
	local docks = Docks(data, player.side)
	local origin = Position(data, player, docks)
	local result = Copy(steps)
	if origin and origin.known and #steps > 1 then
		local where = {}
		local function At(step)
			local position = where[step]
			if position == nil then
				position = Position(data, step.shapes and step.shapes[1] or step, docks) or false
				where[step] = position
			end
			return position or nil
		end
		local cap = player.logMax
		local function Valid(list)
			return ns.Order.Valid(data, list, cap, log)
		end
		local list, fixed = ns.Planner.Laps.LeadUrgent(steps, log, Valid), 0
		while list[fixed + 1] and ns.Planner.Laps.Urgent(log, list[fixed + 1]) do
			fixed = fixed + 1
		end
		local held = Held(card)
		for index = fixed + 1, held and #list or 0 do
			if list[index].key == held then
				local moved = Copy(list)
				table.insert(moved, fixed + 1, table.remove(moved, index))
				if index == fixed + 1 or Valid(moved) then
					list, fixed = moved, fixed + 1
				end
				break
			end
		end
		local tour = Order(data, player, log, list, {
			at = At,
			origin = origin,
			fixed = fixed,
			rank = Places(card),
			cap = cap,
			group = group,
			finish = last and last[1] and At(last[1]) or nil,
			light = true,
			steady = State.committedOrders == nil,
		})
		result = Copy(Valid(tour) and tour or list)
		if State.committedOrders then
			local order = Idents(result) --[[@as AGFOrder]]
			order.tour = true
			State.committedOrders[card] = order
		end
		local from = origin
		for index, step in ipairs(result) do
			step.here = nil
			if index == 1 then
				MarkHead(data, player, step, State.heldHere, State.camps)
			end
			if step.spots then
				TownPoint(data, step, from)
			elseif step.objectives then
				Enter(data, step, not step.here and from or nil)
			end
			from = Position(data, step, docks) or from
		end
	end
	for _, step in ipairs(last or NONE) do
		result[#result + 1] = step
	end
	return result
end

ns.Planner.Tour = {
	Card = Card,
	Held = Held,
	Order = Order,
	Reserve = Reserve,
	WINDOW = WINDOW,
	Yards = Yards,
}
