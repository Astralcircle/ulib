local gmod = gmod
local math_floor = math.floor
local pairs = pairs
local unpack = unpack
local type = type
local isstring = isstring
local isnumber = isnumber
local isbool = isbool
local isfunction = isfunction
local ErrorNoHaltWithStack = ErrorNoHaltWithStack
local GProtectedCall = ProtectedCall

do
	-- this is for addons that think every server only has ulx and supplies numbers for priorities instead of using the constants
	HOOK_MONITOR_HIGH = -2
	HOOK_HIGH = -1
	HOOK_NORMAL = 0
	HOOK_LOW = 1
	HOOK_MONITOR_LOW = 2

	PRE_HOOK = { -4 }
	PRE_HOOK_RETURN = { -3 }
	NORMAL_HOOK = { 0 }
	POST_HOOK_RETURN = { 3 }
	POST_HOOK = { 4 }
end

local NORMAL_HOOK = NORMAL_HOOK

-- Every priority maps to a bucket. Hooks run bucket by bucket, and in the order they were added inside a bucket.
-- Buckets 1-7 make up the normal list, 8 is POST_HOOK_RETURN and 9 is POST_HOOK.
local B_PRE_HOOK, B_MONITOR_HIGH, B_PRE_HOOK_RETURN, B_HIGH, B_NORMAL, B_LOW, B_MONITOR_LOW = 1, 2, 3, 4, 5, 6, 7
local B_POST_HOOK_RETURN, B_POST_HOOK = 8, 9

local BUCKETS = {
	[PRE_HOOK] = B_PRE_HOOK,
	[HOOK_MONITOR_HIGH] = B_MONITOR_HIGH,
	[PRE_HOOK_RETURN] = B_PRE_HOOK_RETURN,
	[HOOK_HIGH] = B_HIGH,
	[NORMAL_HOOK] = B_NORMAL,
	[HOOK_NORMAL] = B_NORMAL,
	[HOOK_LOW] = B_LOW,
	[HOOK_MONITOR_LOW] = B_MONITOR_LOW,
	[POST_HOOK_RETURN] = B_POST_HOOK_RETURN,
	[POST_HOOK] = B_POST_HOOK,
}

module("hook")

Author = "Srlion"
Version = "4.0.0"

-- event_name -> ev = {
--     [1] = list,   -- the hooks hook.Call runs, or false when the cache has to be rebuilt
--     [2] = post,   -- { [1] = POST_HOOK_RETURN list | false, [2] = POST_HOOK list | false }, or false if there are none
--     hooks = { [name] = hook },   -- the live hooks
--     order = { hook, ... },       -- the same hooks sorted by bucket, then by the time they were added
-- }
-- hook = { [1] = callable, real = function passed to hook.Add, name = name, priority = priority, bucket = bucket }
-- list = { [0] = hook count, hook, hook, ... } (lists are immutable once built)
local events = {}

local function new_event(event_name)
	local ev = { false, false, hooks = {}, order = {} }
	events[event_name] = ev
	return ev
end

-- Stable insert: goes after every hook of the same or an earlier bucket (which usually just means appending).
local function insert_hook(ev, hk)
	local order = ev.order
	local bucket = hk.bucket
	local pos = #order + 1
	while pos > 1 and order[pos - 1].bucket > bucket do
		order[pos] = order[pos - 1]
		pos = pos - 1
	end
	order[pos] = hk
end

local function remove_hook(ev, hk)
	local name, priority, hooks = hk.name, hk.priority, ev.hooks
	hooks[name] = nil

	local order = ev.order
	local n = #order
	for i = n, 1, -1 do
		if order[i] == hk then
			for j = i, n - 1 do
				order[j] = order[j + 1]
			end
			order[n] = nil
			break
		end
	end

	-- A list that is being iterated right now can still contain this hook, so it can't just disappear. If the hook was
	-- replaced by one with the same name and priority that one runs in its place, otherwise nothing runs.
	hk[1] = function(...)
		local current = hooks[name]
		if current and current.priority == priority then
			return current[1](...)
		end
	end

	ev[1] = false
end

-- Rebuilds the cache of an event: one list for the normal hooks, plus the post hook lists if there are any.
local function build_list(ev)
	local order = ev.order
	local total = #order

	-- order is sorted by bucket, so the POST_HOOK_RETURN and POST_HOOK hooks are always at the end
	local n = total
	while n > 0 and order[n].bucket >= B_POST_HOOK_RETURN do
		n = n - 1
	end

	local list
	if n <= 4000 then -- unpack can't return more than about 8000 values
		list = { [0] = n, unpack(order, 1, n) }
	else
		list = { [0] = n }
		for i = 1, n do
			list[i] = order[i]
		end
	end

	local pr, po = false, false
	for i = n + 1, total do
		local hk = order[i]
		if hk.bucket == B_POST_HOOK_RETURN then
			if not pr then pr = { [0] = 0 } end
			local k = pr[0] + 1
			pr[k] = hk
			pr[0] = k
		else
			if not po then po = { [0] = 0 } end
			local k = po[0] + 1
			po[k] = hk
			po[0] = k
		end
	end

	ev[1] = list
	ev[2] = (pr or po) and { pr, po } or false
	return list
end

-- Builds the function that is stored in the hook: object names get validated on every call (and removed once they are
-- invalid, through hook.Remove as it is when the hook runs), and monitor/PRE_HOOK hooks are not allowed to return anything.
local function wrap(event_name, name, is_object, real_func, bucket)
	local func = real_func
	if is_object then
		func = function(...)
			local isvalid = name.IsValid
			if isvalid and isvalid(name) then
				return real_func(name, ...)
			end
			Remove(event_name, name)
		end
	end
	if bucket == B_PRE_HOOK or bucket == B_MONITOR_HIGH or bucket == B_MONITOR_LOW then
		local inner = func
		func = function(...) -- this is done to stop the function from returning anything
			inner(...)
		end
	end
	return func
end

function GetTable()
	local new_table = {}
	for event_name, ev in pairs(events) do
		local hooks = {}
		for name, hk in pairs(ev.hooks) do
			hooks[name] = hk.real
		end
		new_table[event_name] = hooks
	end
	return new_table
end

function Remove(event_name, name)
	local ev = events[event_name]
	local hk = ev and ev.hooks[name]
	if hk then
		remove_hook(ev, hk) -- anything that is registered has been validated when it was added
		return
	end

	if not isstring(event_name) then
		ErrorNoHaltWithStack("bad argument #1 to 'Remove' (string expected, got " .. type(event_name) .. ")")
		return
	end

	if not isstring(name) and (name == nil or isnumber(name) or isbool(name) or isfunction(name) or not name.IsValid) then
		ErrorNoHaltWithStack("bad argument #2 to 'Remove' (string expected, got " .. type(name) .. ")")
		return
	end

	-- the arguments are fine, there just is no such hook
end

function Add(event_name, name, func, priority)
	-- adding what is registered already, exactly like that, changes nothing (and it proves the arguments are valid)
	local ev = events[event_name]
	local hk = ev and ev.hooks[name]
	if hk and hk.real == func and (hk.priority == priority or (priority == nil and hk.priority == NORMAL_HOOK)) then
		return
	end

	if not isstring(event_name) then
		ErrorNoHaltWithStack("bad argument #1 to 'Add' (string expected, got " .. type(event_name) .. ")")
		return
	end
	if not isfunction(func) then
		ErrorNoHaltWithStack("bad argument #3 to 'Add' (function expected, got " .. type(func) .. ")")
		return
	end

	local is_object = not isstring(name)
	if is_object and (name == nil or isnumber(name) or isbool(name) or isfunction(name) or not name.IsValid) then
		ErrorNoHaltWithStack("bad argument #2 to 'Add' (string expected, got " .. type(name) .. ")")
		return
	end

	local bucket
	if priority == nil then
		priority, bucket = NORMAL_HOOK, B_NORMAL
	else
		if isnumber(priority) then
			if priority == priority then -- NaN is not a priority
				priority = math_floor(priority)
				if priority < -2 then priority = -2 end
				if priority > 2 then priority = 2 end
				bucket = BUCKETS[priority]
			end
		else
			bucket = BUCKETS[priority]
		end
		if not bucket then
			ErrorNoHaltWithStack("bad argument #4 to 'Add' (priority expected, got " .. type(priority) .. ")")
			-- we probably don't want to stop the function here because it's not a critical error
			priority, bucket = NORMAL_HOOK, B_NORMAL
		end
	end

	if not ev then ev = new_event(event_name) end

	-- most hooks need nothing but the function they were given
	local needs_wrap = is_object or bucket == B_PRE_HOOK or bucket == B_MONITOR_HIGH or bucket == B_MONITOR_LOW

	if hk then
		if hk.priority == priority then
			-- same hook, same priority: it keeps its place and only the function changes
			if hk.real ~= func then
				hk[1] = needs_wrap and wrap(event_name, name, is_object, func, bucket) or func
				hk.real = func
			end
			return
		end
		-- if priority is different then we consider it a new hook
		remove_hook(ev, hk)
	end

	hk = {
		needs_wrap and wrap(event_name, name, is_object, func, bucket) or func, -- [1] = the function that actually gets called
		real = func,
		name = name,
		priority = priority,
		bucket = bucket,
	}
	ev.hooks[name] = hk
	insert_hook(ev, hk)
	ev[1] = false
end

local gamemode_cache
function Run(name, ...)
	if not gamemode_cache then
		gamemode_cache = gmod and gmod.GetGamemode() or nil
	end
	return Call(name, gamemode_cache, ...)
end

function ProtectedRun(name, ...)
	if not gamemode_cache then
		gamemode_cache = gmod and gmod.GetGamemode() or nil
	end
	return ProtectedCall(name, gamemode_cache, ...)
end

function Call(event_name, gm, ...)
	local ev = events[event_name]
	if not ev then -- fast path
		if not gm then return end
		local gm_func = gm[event_name]
		if not gm_func then return end
		return gm_func(gm, ...)
	end

	local list = ev[1] or build_list(ev)
	local post = ev[2]

	if not post then -- no post hooks: nothing to remember between the phases
		for i = 1, list[0] do
			local a, b, c, d, e, f = list[i][1](...)
			if a ~= nil then
				return a, b, c, d, e, f
			end
		end

		if gm then
			local gm_func = gm[event_name]
			if gm_func then
				local a, b, c, d, e, f = gm_func(gm, ...)
				return a, b, c, d, e, f
			end
		end

		return nil, nil, nil, nil, nil, nil
	end

	-- The event has post hooks, so we have to remember which hook returned what.
	-- post is read before anything runs: a call works on the hooks that existed when it started.
	local hook_name, a, b, c, d, e, f

	for i = 1, list[0] do
		local hk = list[i]
		local n_a, n_b, n_c, n_d, n_e, n_f = hk[1](...)
		if n_a ~= nil then
			hook_name = hk.name
			a, b, c, d, e, f = n_a, n_b, n_c, n_d, n_e, n_f
			break
		end
	end

	if not hook_name and gm then
		local gm_func = gm[event_name]
		if gm_func then
			hook_name = gm
			a, b, c, d, e, f = gm_func(gm, ...)
		end
	end

	local returned_values = { hook_name, a, b, c, d, e, f }

	local post_return_hooks = post[1]
	if post_return_hooks then
		for i = 1, post_return_hooks[0] do
			local hk = post_return_hooks[i]
			local n_a, n_b, n_c, n_d, n_e, n_f = hk[1](returned_values, ...)
			if n_a ~= nil then
				a, b, c, d, e, f = n_a, n_b, n_c, n_d, n_e, n_f
				returned_values = { hk.name, a, b, c, d, e, f }
				break
			end
		end
	end

	local post_hooks = post[2]
	if post_hooks then
		for i = 1, post_hooks[0] do
			post_hooks[i][1](returned_values, ...)
		end
	end

	return a, b, c, d, e, f
end

function ProtectedCall(event_name, gm, ...)
	local ev = events[event_name]
	if not ev then -- fast path
		if not gm then return end
		local gm_func = gm[event_name]
		if not gm_func then return end
		GProtectedCall(gm_func, gm, ...)
		return
	end

	local list = ev[1] or build_list(ev)
	local post = ev[2]

	for i = 1, list[0] do
		GProtectedCall(list[i][1], ...)
	end

	if gm then
		local gm_func = gm[event_name]
		if gm_func then
			GProtectedCall(gm_func, gm, ...)
		end
	end

	if post then
		-- nothing can return a value in a protected call, so post hooks always get an empty returned_values
		local returned_values = {}

		local post_return_hooks = post[1]
		if post_return_hooks then
			for i = 1, post_return_hooks[0] do
				GProtectedCall(post_return_hooks[i][1], returned_values, ...)
			end
		end

		local post_hooks = post[2]
		if post_hooks then
			for i = 1, post_hooks[0] do
				GProtectedCall(post_hooks[i][1], returned_values, ...)
			end
		end
	end
end
