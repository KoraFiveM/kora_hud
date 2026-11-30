-- Guards the NUI transport contract in client/hud.lua.
--
-- kora_hud owns its own ui_page, so its NUI I/O MUST use the raw natives. Going
-- through Kora.nui.* routes the call into kora_lib's Lua VM (every Kora.* access is a
-- cross-resource export call), which posts messages into kora_lib's frame and
-- publishes callbacks at https://kora_lib/<name> while this resource's page
-- fetches https://kora_hud/<name> -- a permanent 404 that leaves the HUD stuck on
-- DEFAULT_VISIBLE=false. That regression is invisible in-game until someone
-- restarts the resource, so it is pinned here instead.

local scriptDir = debug.getinfo(1, 'S').source:match('@?(.*/)') or './'
local testDir = scriptDir .. '../'
local repoRoot = testDir .. '../../'
package.path = testDir .. '?.lua;' .. package.path

local harness = require('harness')
local hudSource = arg[1] or repoRoot .. 'client/hud.lua'

-- Any Kora.nui.<anything> access explodes with an explanatory message, so a
-- reintroduced Kora.nui.send/registerCallback fails this suite loudly rather
-- than silently shipping a dead HUD.
local FORBIDDEN_NUI = setmetatable({}, {
    __index = function(_, key)
        error(("Kora.nui.%s would run in kora_lib's VM and target kora_lib's frame, not kora_hud's -- "
            .. 'use the raw SendNUIMessage/RegisterNUICallback natives'):format(tostring(key)), 2)
    end,
})

-- json is an FXServer global with no plain-Lua equivalent. Encoded values are
-- stashed behind an opaque token rather than really serialised: the exact bytes
-- in the KVP blob are not what these tests are about, the round trip and the
-- VALIDATION either side of it are.
--
-- Module scope, NOT per-loadHud: a KVP value outlives a resource restart, so a
-- reload handed a previous instance's `kvp` table has to be able to decode what
-- that instance wrote -- which is exactly the seeding path under test.
local encodedJson, nextEncodedJson = {}, 0
_G.json = {
    encode = function(value)
        nextEncodedJson = nextEncodedJson + 1
        local token = ('json:%d'):format(nextEncodedJson)
        encodedJson[token] = value
        return token
    end,
    decode = function(token)
        local value = encodedJson[token]
        if value == nil then error('malformed json', 0) end
        return value
    end,
}

---@param opts table|nil  -- { snapshotError, bridgePush, inVehicle, dynamicHud, maxHealth, speedUnit }
local function loadHud(opts)
    opts = opts or {}
    local sent, callbacks, threads = {}, {}, {}
    local cacheHandlers, bridgeHandlers, loginHandlers, configBindings = {}, {}, {}, {}
    local snapshots, vehicle = 0, opts.inVehicle and 42 or nil
    local seatbelt = false
    local loggedIn = opts.loggedIn ~= false
    local exported = {}
    -- Every ms value any thread has ever passed to Wait, so a reintroduced
    -- per-frame loop is a test failure rather than a resmon surprise.
    local waits = {}
    -- Mock game clock in ms, advanced explicitly by tick().
    local clock = 0
    -- Every Kora.cache.<fn>() read, by key. Each one is a cross-resource export
    -- call, so "how many of these happen per update" IS this resource's cost
    -- while the player is moving -- pinned below.
    local cacheReads = { health = 0, armour = 0, stamina = 0, ped = 0, vehicle = 0 }
    -- Vehicle telemetry is deduplicated before it goes on the wire, so a mock
    -- that reports the same reading forever can't tell a live sampler from a
    -- dead one. Move one field per sample, the way a driven car does.
    local vehicleSamples = 0
    local vehicleHandles = {}
    -- Console commands, NUI focus, the per-player layout KVP store and every
    -- DisplayRadar call, so the layout editor and the minimap policy can be
    -- driven and asserted rather than merely loaded.
    local commands, kvp, radar, notices = {}, opts.kvp or {}, {}, {}
    local nuiFocus = { keyboard = false, mouse = false }
    local nativeCalls, eventHandlers = {}, {}
    local healthHandle, stopPhase

    _G.SendNUIMessage = function(message) sent[#sent + 1] = message end
    _G.RegisterNUICallback = function(name, handler) callbacks[name] = handler end
    -- The runtime `exports('name', fn)` registrar (callable, unlike the
    -- `exports.<resource>` consumer side) -- hud.lua registers show/hide here.
    _G.exports = setmetatable({}, { __call = function(_, name, fn) exported[name] = fn end })
    _G.GetEntityMaxHealth = function() return opts.maxHealth or 200 end
    _G.GetPlayerStamina = function() return 100 end
    _G.PlayerId = function() return 3 end
    _G.GetPlayerServerId = function(playerId)
        harness.assertEqual(playerId, 3, 'the ID command must resolve the local player only')
        return opts.serverId or 17
    end

    -- client/hud.lua requests the minimap scaleform at load time (to suppress
    -- the engine's own health/armour cluster via SETUP_HEALTH_ARMOUR) and then
    -- reissues the method every tick. Unmocked, the load-time
    -- RequestScaleformMovie aborts the whole chunk, which fails every
    -- assertion in this file rather than just the scaleform behaviour.
    -- Console commands and the per-player layout store. KVP is a table rather
    -- than a stub pair so a write/read round trip can actually be asserted --
    -- the saved layout is HUD geometry read back on the next boot, so "it was
    -- persisted" is the interesting part, not "SetResourceKvp was called".
    _G.RegisterCommand = function(name, handler) commands[name] = handler end
    _G.SetNuiFocus = function(keyboard, mouse)
        nativeCalls[#nativeCalls + 1] = { kind = 'focus', keyboard = keyboard, mouse = mouse }
        nuiFocus = { keyboard = keyboard, mouse = mouse }
    end
    _G.GetResourceKvpString = function(key) return kvp[key] end
    _G.SetResourceKvp = function(key, value) kvp[key] = value end
    _G.DeleteResourceKvp = function(key) kvp[key] = nil end
    _G.DisplayRadar = function(show)
        radar[#radar + 1] = show
        nativeCalls[#nativeCalls + 1] = { kind = 'radar', value = show }
    end
    _G.GetCurrentResourceName = function() return 'kora_hud' end
    _G.AddEventHandler = function(name, handler)
        eventHandlers[name] = eventHandlers[name] or {}
        table.insert(eventHandlers[name], handler)
    end
    _G.RequestScaleformMovie = function(movie)
        nativeCalls[#nativeCalls + 1] = { kind = 'request', value = movie }
        if opts.scaleformError then error('scaleform request unavailable', 0) end
        return 'scaleform:' .. tostring(movie)
    end
    _G.BeginScaleformMovieMethod = function(handle, method)
        harness.assertEqual(method, 'SETUP_HEALTH_ARMOUR', 'the HUD owns only the existing minimap method')
        healthHandle = handle
    end
    _G.ScaleformMovieMethodAddParamInt = function(mode)
        nativeCalls[#nativeCalls + 1] = { kind = 'health', value = mode, handle = healthHandle }
    end
    _G.SetScaleformMovieAsNoLongerNeeded = function(handle)
        nativeCalls[#nativeCalls + 1] = { kind = 'release', value = handle, phase = stopPhase }
    end
    _G.EndScaleformMovieMethod = function() end
    _G.CreateThread = function(callback)
        local thread = coroutine.create(callback)
        threads[#threads + 1] = thread
        -- Runs to the first Wait(); a sampling thread suspends there.
        assert(coroutine.resume(thread))
    end
    _G.Wait = function(ms)
        waits[#waits + 1] = ms
        coroutine.yield()
    end
    -- The scheduler decides what is due from the game clock, so the clock is
    -- what a test advances (see `tick` below) -- not the number of resumes.
    _G.GetGameTimer = function() return clock end
    local paused = false
    _G.IsPauseMenuActive = function() return paused end

    _G.Config = {
        hud = {
            dynamic = opts.dynamicHud == true,
            elements = opts.elements or {
                mic = true, cash = true, bank = true, hungerThirst = true,
                stamina = true, stress = true, vehicle = true,
            },
            money = opts.money or { scrollAccounts = false, scrollAccountsTime = 5000 },
            speedUnit = opts.speedUnit,
            gaugeShape = opts.gaugeShape,
            -- 'always' means client/hud.lua never touches DisplayRadar at all,
            -- which is the shipped default and the only mode where no radar
            -- native is called; the modes that DO take control are covered by
            -- their own cases below.
            minimap = opts.minimap or 'always',
            hideMinimapWhenForcedHidden = opts.hideMinimapWhenForcedHidden,
            minimapToggle = opts.minimapToggle,
            minimapVehicleOnly = opts.minimapVehicleOnly,
            hideOnPauseMenu = opts.hideOnPauseMenu,
        },
        layout = opts.layout or { movable = true, command = 'hudlayout', kvpKey = 'kora_hud:layout' },
        voice = { enabled = true, interval = 200 },
        poll = {
            vitalsInterval = opts.vitalsInterval or 100,
            playerInterval = 100,
            vehicleInterval = 250,
            bridgeInterval = 500,
            minimapInterval = 250,
        },
    }

    _G.HudBridge = {
        isLoggedIn = function() return loggedIn end,
        onLoginChange = function(handler) loginHandlers[#loginHandlers + 1] = handler end,
        getSnapshot = function()
            if opts.snapshotError then error('kora_core export not resolvable', 0) end
            snapshots = snapshots + 1
            return { job = {}, gang = nil, cash = 0, bank = 0, hunger = 100, thirst = 100, stress = 0,
                     seatbelt = seatbelt, status = {} }
        end,
        getSeatbelt = function() return seatbelt end,
    }
    -- Only the adapters that can push implement this (the stub does not).
    if opts.bridgePush then
        _G.HudBridge.onChange = function(handler) bridgeHandlers[#bridgeHandlers + 1] = handler end
    end

    _G.Vehicle = {
        -- Reads the handle it is HANDED, not the cache: client/hud.lua already
        -- has the vehicle from Kora.cache.onChange and must not pay for an
        -- export call to re-ask for it four times a second.
        getSnapshot = function(handle)
            vehicleHandles[#vehicleHandles + 1] = handle
            if not handle then return nil end
            vehicleSamples = vehicleSamples + 1
            local speed = opts.staticVehicle and 60 or (59 + vehicleSamples)
            return { speed = speed, fuel = 50, engineOn = true, headlights = 'low' }
        end,
    }
    -- client/voice.lua owns no thread: the HUD's scheduler calls Voice.sample()
    -- while Voice.isActive(). The mock mirrors that contract so the voice task
    -- participates in scheduling exactly as it does live.
    local voiceActive, voiceSamples = false, 0
    local voiceModeHandler
    _G.Voice = {
        isTalking = function() return false end,
        currentMode = function() return { index = 2, name = 'normal', label = 'Normal', range = 12.0 } end,
        onChange = function() end,
        onModeChange = function(handler) voiceModeHandler = handler end,
        setActive = function(value) voiceActive = value == true end,
        isActive = function() return voiceActive end,
        sample = function() voiceSamples = voiceSamples + 1 end,
    }

    _G.HudCompat = { state = {}, attach = function() end }

    _G.Kora = {
        nui = FORBIDDEN_NUI,
        locale = { getResourceLocale = function() return opts.locale end },
        require = { current = function(path) return dofile(repoRoot .. path) end },
        cache = {
            onChange = function(key, handler)
                cacheHandlers[key] = cacheHandlers[key] or {}
                table.insert(cacheHandlers[key], handler)
            end,
            health = function() cacheReads.health = cacheReads.health + 1; return 200 end,
            ped = function() cacheReads.ped = cacheReads.ped + 1; return 42 end,
            armour = function() cacheReads.armour = cacheReads.armour + 1; return 0 end,
            stamina = function() cacheReads.stamina = cacheReads.stamina + 1; return 100 end,
            vehicle = function() cacheReads.vehicle = cacheReads.vehicle + 1; return vehicle end,
            playerId = function() return 3 end,
        },
        theme = { tokens = function() return { bg = '0 0% 0%' } end },
        status = { onChange = function() end, getActive = function() return {} end },
        notify = { send = function(payload) notices[#notices + 1] = payload end },
        config = {
            bind = function(resource, path, handler)
                configBindings[resource] = { path = path, handler = handler }
            end,
        },
    }

    -- Client-local events (TriggerEvent) and the export caller, so the /ui
    -- registry's owner checks and apply broadcasts can be asserted.
    local events = {}
    local invoker = opts.invoker
    _G.TriggerEvent = function(name, ...)
        events[#events + 1] = { name = name, args = { ... } }
    end
    _G.GetInvokingResource = function() return invoker end
    _G.GetResourceState = function() return 'missing' end
    _G.Config.uiEditor = opts.uiEditor

    -- client/uiregistry.lua loads before hud.lua (fxmanifest order).
    _G.HudUi = nil
    if opts.noRegistry ~= true then dofile(repoRoot .. 'client/uiregistry.lua') end
    _G.RegisterNetEvent = _G.AddEventHandler
    local ok, err = pcall(dofile, hudSource)
    if ok and opts.deferNuiReady ~= true then
        callbacks['kora_hud:ready']({}, function() end)
    end

    local function actions()
        local names = {}
        for _, message in ipairs(sent) do names[#names + 1] = message.action end
        return names
    end

    local function contains(action)
        for _, message in ipairs(sent) do
            if message.action == action then return true end
        end
        return false
    end

    local function countAction(action)
        local n = 0
        for _, message in ipairs(sent) do
            if message.action == action then n = n + 1 end
        end
        return n
    end

    return {
        loaded = ok, loadError = err,
        sent = sent, actions = actions, contains = contains, countAction = countAction,
        callbacks = callbacks,
        snapshots = function() return snapshots end,
        threadCount = function() return #threads end,
        reset = function() for i = #sent, 1, -1 do sent[i] = nil end end,
        -- Advances the mock clock past every default interval, then resumes
        -- whatever is still suspended -- i.e. one more scheduler pass.
        tick = function(advanceMs)
            clock = clock + (advanceMs or 300)
            for _, thread in ipairs(threads) do
                if coroutine.status(thread) == 'suspended' then assert(coroutine.resume(thread)) end
            end
        end,
        -- Threads still parked on a Wait, i.e. what FiveM's scheduler would be
        -- walking every frame. Distinct from threadCount(), which counts every
        -- thread ever created including the one-shot start-up one.
        liveThreads = function()
            local live = 0
            for _, thread in ipairs(threads) do
                if coroutine.status(thread) == 'suspended' then live = live + 1 end
            end
            return live
        end,
        voiceSamples = function() return voiceSamples end,
        pushVoiceMode = function(mode)
            if voiceModeHandler then voiceModeHandler(mode) end
        end,
        setVehicle = function(value)
            vehicle = value
            for _, handler in ipairs(cacheHandlers.vehicle or {}) do handler(value) end
        end,
        setSeatbelt = function(value) seatbelt = value end,
        waits = function() return waits end,
        cacheReads = function() return cacheReads end,
        vehicleHandles = function() return vehicleHandles end,
        -- Drives one kora_lib cache change notification, exactly as kora_lib's own
        -- modules/cache setValue does: handler(newValue, oldValue).
        pushCache = function(key, value, old)
            for _, handler in ipairs(cacheHandlers[key] or {}) do handler(value, old) end
        end,
        exported = exported,
        events = events,
        fire = function(name, ...)
            for _, handler in ipairs(eventHandlers[name] or {}) do handler(...) end
        end,
        setInvoker = function(name) invoker = name end,
        commands = commands,
        kvp = kvp,
        radar = radar,
        notices = notices,
        nuiFocus = function() return nuiFocus end,
        nativeCalls = nativeCalls,
        takeOtherFocus = function() SetNuiFocus(true, true) end,
        stopResource = function(resource)
            -- Cfx fires the shared event before retiring this resource's
            -- handlers, then delivers the queued client event to survivors.
            stopPhase = 'onResourceStop'
            for _, handler in ipairs(eventHandlers.onResourceStop or {}) do handler(resource) end
            if resource == 'kora_hud' then eventHandlers = {} end
            stopPhase = 'onClientResourceStop'
            for _, handler in ipairs(eventHandlers.onClientResourceStop or {}) do handler(resource) end
            stopPhase = nil
        end,
        setLoggedIn = function(value)
            loggedIn = value
            for _, handler in ipairs(loginHandlers) do handler(value) end
        end,
        applyConfig = function(resource, settings)
            local binding = configBindings[resource]
            harness.assertTrue(binding ~= nil, 'missing kora_lib config binding for ' .. resource)
            binding.handler(settings)
        end,
        setPaused = function(value) paused = value end,
        -- The most recent kora_hud:visibility payload, or nil if none was sent.
        lastVisibility = function()
            for i = #sent, 1, -1 do
                if sent[i].action == 'kora_hud:visibility' then return sent[i].data end
            end
            return nil
        end,
        pushBridge = function(snapshot)
            for _, handler in ipairs(bridgeHandlers) do handler(snapshot) end
        end,
        cacheKeys = function()
            local keys = {}
            for key in pairs(cacheHandlers) do keys[#keys + 1] = key end
            table.sort(keys)
            return keys
        end,
    }
end

harness.test('HUD waits for the browser and then sends the bundled English catalog', function()
    local hud = loadHud({ deferNuiReady = true })
    harness.assertTrue(hud.loaded, tostring(hud.loadError))
    hud.tick()
    hud.fire('kora_lib:client:localeChanged')
    hud.fire('kora_hud:client:seatbeltSound', 'test.wav', 0.5)
    harness.assertEqual(#hud.sent, 0, 'startup tick, locale event and seatbelt sound must await the browser')
    hud.callbacks['kora_hud:ready']({}, function() end)
    for _, message in ipairs(hud.sent) do
        if message.action == 'kora_hud:locales' then
            harness.assertEqual(type(message.data), 'table')
            harness.assertTrue(next(message.data) ~= nil, 'English catalog is empty')
            return
        end
    end
    error('ready callback did not send the catalog')
end)

harness.test('kora_hud registers kora_hud:ready on the raw native, not through the kora_lib proxy', function()
    local hud = loadHud()
    harness.assertTrue(hud.loaded, 'client/hud.lua should load cleanly: ' .. tostring(hud.loadError))
    harness.assertEqual(type(hud.callbacks['kora_hud:ready']), 'function',
        'kora_hud:ready must be registered via the raw RegisterNUICallback so it resolves at https://kora_hud/')
end)

harness.test('kora_hud never routes NUI through Kora.nui (which targets kora_lib\'s frame)', function()
    -- FORBIDDEN_NUI raises on any access, so a clean load is itself the proof.
    local hud = loadHud()
    harness.assertTrue(hud.loaded, 'a Kora.nui.* call would abort the chunk: ' .. tostring(hud.loadError))
    harness.assertTrue(hud.contains('kora_hud:config'), 'initial state should reach the frame via SendNUIMessage')
end)

harness.test('a bridge that throws at load cannot take the HUD down with it', function()
    -- Every bridge read in the chunk (initial snapshot, the polling fallback)
    -- is pcall-guarded, so a mid-restart kora_core degrades to default data
    -- instead of aborting the chunk -- and the kora_hud:ready callback (kept
    -- FIRST in the chunk as a last line of defence) still answers, so the
    -- page can never 404 forever on its ready ping.
    local hud = loadHud({ snapshotError = true })
    harness.assertTrue(hud.loaded, 'a throwing bridge must not abort the chunk: ' .. tostring(hud.loadError))
    harness.assertEqual(type(hud.callbacks['kora_hud:ready']), 'function',
        'kora_hud:ready must be registered before anything that can throw')

    local replies = 0
    hud.callbacks['kora_hud:ready']({}, function() replies = replies + 1 end)
    harness.assertEqual(replies, 1,
        'the handler must always answer exactly once, or the page fetch hangs forever')
    harness.assertTrue(hud.contains('kora_hud:visibility'),
        'the ready ping must still deliver the visibility push on default data')
end)

harness.test('the ready callback is idempotent and re-pushes the full initial state', function()
    local hud = loadHud()
    hud.reset()

    local replies = 0
    local function cb() replies = replies + 1 end

    hud.callbacks['kora_hud:ready']({}, cb)
    local first = table.concat(hud.actions(), ',')
    harness.assertTrue(hud.contains('kora_hud:config'), 'ready should push the element config')
    harness.assertFalse(hud.contains('kora_hud:theme'), 'kora_theme owns theme transport')
    harness.assertTrue(hud.contains('kora_hud:visibility'), 'ready should push current visibility')

    hud.reset()
    hud.callbacks['kora_hud:ready']({}, cb)
    harness.assertEqual(table.concat(hud.actions(), ','), first,
        'a second ping (page remount / nui_reload) must produce the same push')
    harness.assertEqual(replies, 2, 'every ping gets exactly one reply')
end)

harness.test('the HUD forwards the dynamic gauge option to the NUI', function()
    local hud = loadHud({ dynamicHud = true })
    local config
    for _, message in ipairs(hud.sent) do
        if message.action == 'kora_hud:config' then config = message.data end
    end

    harness.assertTrue(config ~= nil, 'initial state should include the HUD config')
    harness.assertTrue(config.dynamic, 'Config.hud.dynamic should reach the gauge components')
end)

harness.test('the HUD applies and forwards the configured speed unit', function()
    local cases = {
        { configured = 'kmh', expectedUnit = 'kmh', expectedSpeed = 60 },
        { configured = 'mph', expectedUnit = 'mph', expectedSpeed = 37 },
        { configured = 'invalid', expectedUnit = 'kmh', expectedSpeed = 60 },
    }

    for _, case in ipairs(cases) do
        local hud = loadHud({
            bridgePush = true,
            inVehicle = true,
            staticVehicle = true,
            speedUnit = case.configured,
        })
        local config
        local vehicle
        for _, message in ipairs(hud.sent) do
            if message.action == 'kora_hud:config' then config = message.data end
            if message.action == 'kora_hud:vehicle' then vehicle = message.data end
        end

        harness.assertEqual(config.speedUnit, case.expectedUnit,
            'the NUI must receive the validated speed unit')
        harness.assertEqual(vehicle.speed, case.expectedSpeed,
            'vehicle speed must be rounded in the selected display unit')
        harness.assertEqual(vehicle.speedUnit, case.expectedUnit,
            'the converted speed and its rendered unit must travel together')
    end
end)

harness.test('a live kora_lib config update refreshes the speedometer without a HUD restart', function()
    local hud = loadHud({ bridgePush = true, inVehicle = true, staticVehicle = true, speedUnit = 'kmh' })
    hud.reset()
    hud.applyConfig('kora_hud', {
        hud = {
            dynamic = false,
            elements = { mic = true, vehicle = true },
            money = { scrollAccounts = false },
            minimap = 'vehicle',
            speedUnit = 'mph',
        },
        voice = { enabled = true, interval = 300 },
        poll = { vitalsInterval = 200, playerInterval = 200, vehicleInterval = 400, bridgeInterval = 500, minimapInterval = 400 },
        layout = { movable = true, command = 'hudlayout', kvpKey = 'kora_hud:layout' },
    })

    local config, vehicle
    for _, message in ipairs(hud.sent) do
        if message.action == 'kora_hud:config' then config = message.data end
        if message.action == 'kora_hud:vehicle' then vehicle = message.data end
    end
    harness.assertEqual(config.speedUnit, 'mph', 'the replacement active config should reach the browser')
    harness.assertEqual(vehicle.speed, 37, 'the current vehicle should use the new unit immediately')
    harness.assertEqual(vehicle.speedUnit, 'mph', 'the live vehicle payload must carry the new label')
end)

for _, channelCase in ipairs({
    { name = 'vitals', action = 'kora_hud:vitals', field = 'stamina', startupInterval = 150 },
    { name = 'player', action = 'kora_hud:update', field = 'cash', startupInterval = 100 },
}) do
    harness.test('live poll changes update the ' .. channelCase.name .. ' channel cooldown', function()
        local hud = loadHud({ bridgePush = true, vitalsInterval = 150 })
        harness.assertTrue(hud.loaded, tostring(hud.loadError))
        local threadsBefore = hud.threadCount()

        local function pushValue(value)
            if channelCase.name == 'vitals' then
                hud.pushCache('stamina', value)
            else
                hud.pushBridge({ job = {}, cash = value, bank = 0, hunger = 100, thirst = 100, stress = 0 })
            end
        end

        for _, intervalMs in ipairs({ 1000, 50 }) do
            -- Let the previous cooldown expire before starting a new burst.
            hud.tick(1000)
            hud.applyConfig('kora_hud', {
                poll = { vitalsInterval = intervalMs, playerInterval = intervalMs },
            })
            hud.reset()

            pushValue(80)
            harness.assertEqual(hud.countAction(channelCase.action), 1, 'the leading change is immediate')
            pushValue(70)
            pushValue(60)
            harness.assertEqual(hud.countAction(channelCase.action), 1, 'the burst must be coalesced')

            local elapsed = 0
            if intervalMs > channelCase.startupInterval then
                hud.tick(channelCase.startupInterval)
                elapsed = channelCase.startupInterval
                harness.assertEqual(hud.countAction(channelCase.action), 1,
                    'the startup interval must not release a burst after a live change to 1000ms')
            end
            hud.tick(intervalMs - elapsed - 1)
            harness.assertEqual(hud.countAction(channelCase.action), 1, 'nothing sends before the new deadline')
            hud.tick(1)
            harness.assertEqual(hud.countAction(channelCase.action), 2, 'the burst flushes at the new deadline')
            harness.assertEqual(hud.sent[#hud.sent].data[channelCase.field], 60, 'the latest burst value is sent')

            pushValue(50)
            hud.tick(intervalMs - 1)
            harness.assertEqual(hud.countAction(channelCase.action), 2, 'the trailing flush starts a new cooldown')
            hud.tick(1)
            harness.assertEqual(hud.countAction(channelCase.action), 3, 'subsequent cooldowns use the live interval')
            harness.assertEqual(hud.threadCount(), threadsBefore, 'live updates must reuse the scheduler')
        end
    end)
end

harness.test('a live config update refreshes the mounted HUD while it is hidden', function()
    local hud = loadHud({ bridgePush = true, loggedIn = false, speedUnit = 'kmh' })
    hud.reset()

    hud.applyConfig('kora_hud', {
        hud = {
            dynamic = false,
            elements = { mic = true, vehicle = true },
            money = { scrollAccounts = false },
            minimap = 'vehicle',
            speedUnit = 'mph',
        },
        voice = { enabled = true, interval = 300 },
        poll = { vitalsInterval = 200, playerInterval = 200, vehicleInterval = 400, bridgeInterval = 500, minimapInterval = 400 },
        layout = { movable = true, command = 'hudlayout', kvpKey = 'kora_hud:layout' },
    })

    local config
    for _, message in ipairs(hud.sent) do
        if message.action == 'kora_hud:config' then config = message.data end
    end

    harness.assertTrue(config ~= nil,
        'a mounted-but-hidden HUD must receive its updated configuration')
    harness.assertEqual(config.speedUnit, 'mph',
        'the next visible HUD frame must use the newly selected speed unit')
end)

harness.test('HUD startup no longer depends on kora_lib theme derivation', function()
    local hud = loadHud()
    Kora.theme.tokens = function() error('kora_lib restarting', 0) end
    hud.reset()

    hud.callbacks['kora_hud:ready']({}, function() end)
    harness.assertFalse(hud.contains('kora_hud:theme'), 'the HUD must not duplicate kora_theme messages')
    harness.assertTrue(hud.contains('kora_hud:visibility'),
        'visibility must still be sent -- it is what makes the HUD render at all')
end)

harness.test('the HUD sends the ped-specific maximum health for percentage conversion', function()
    local hud = loadHud({ maxHealth = 175 })
    local latest
    for _, message in ipairs(hud.sent) do
        if message.action == 'kora_hud:vitals' then latest = message.data end
    end

    harness.assertTrue(latest ~= nil, 'initial state should include the vitals channel')
    harness.assertEqual(latest.maxHealth, 175,
        'female freemode peds use a 175 maximum rather than the male 200 maximum')
end)

harness.test('bridge fields are pushed via HudBridge.onChange, never polled', function()
    local hud = loadHud({ bridgePush = true })
    hud.reset()

    local before = hud.snapshots()
    hud.tick()   -- nothing should be sampling the bridge on a timer
    harness.assertEqual(hud.snapshots(), before,
        'no thread may poll getSnapshot when the adapter can push')
    harness.assertEqual(hud.countAction('kora_hud:update'), 0, 'a tick alone must not push an update')

    hud.pushBridge({ job = {}, cash = 999, hunger = 100, thirst = 100, stress = 0,
                     seatbelt = false, status = {} })
    harness.assertEqual(hud.countAction('kora_hud:update'), 1, 'a delta from the adapter pushes immediately')
end)

harness.test('an adapter without onChange still gets the documented polling fallback', function()
    -- shared/bridge.lua documents onChange as OPTIONAL; the stub omits it.
    local hud = loadHud({ bridgePush = false })
    hud.reset()

    local before = hud.snapshots()
    hud.tick()
    harness.assertTrue(hud.snapshots() > before, 'the stub adapter must still be polled')
    harness.assertTrue(hud.countAction('kora_hud:update') > 0, 'polling should still push updates')
end)

harness.test('no vehicle telemetry thread runs while on foot', function()
    local hud = loadHud({ bridgePush = true })
    hud.reset()

    hud.tick()
    harness.assertEqual(hud.countAction('kora_hud:vehicle'), 0,
        'on foot nothing should be sampling or pushing vehicle telemetry')
end)

harness.test('entering a vehicle starts the sampling thread, leaving stops it', function()
    local hud = loadHud({ bridgePush = true })
    harness.assertTrue(hud.contains('kora_hud:visibility'), 'sanity: the hud loaded')
    hud.reset()

    hud.setVehicle(42)
    harness.assertTrue(hud.countAction('kora_hud:vehicle') > 0, 'entering a vehicle pushes telemetry')

    hud.reset()
    hud.tick()
    harness.assertTrue(hud.countAction('kora_hud:vehicle') > 0, 'the thread keeps sampling while driving')

    -- Leaving: the loop condition goes false, so it drains and stops.
    hud.setVehicle(nil)
    hud.tick()
    hud.reset()
    hud.tick()
    harness.assertEqual(hud.countAction('kora_hud:vehicle'), 0,
        'the sampling thread must stop once the player is out of the vehicle')
end)

harness.test('seatbelt stays live while driving even though no adapter can push it', function()
    -- Seatbelt is a local keybind the adapter owns, not framework player data,
    -- so HudBridge.onChange never fires for it -- the vehicle tick refreshes it.
    local hud = loadHud({ bridgePush = true, inVehicle = true })
    hud.setSeatbelt(true)
    hud.reset()

    local before = hud.snapshots()
    hud.tick()
    local latest
    for _, message in ipairs(hud.sent) do
        if message.action == 'kora_hud:vehicle' then latest = message.data end
    end
    harness.assertTrue(latest ~= nil, 'the vehicle tick should be running')
    harness.assertTrue(latest.seatbelt, 'a seatbelt toggle must reach the NUI while driving')
    harness.assertEqual(latest.headlights, 'low', 'headlight status must reach the NUI while driving')
    harness.assertEqual(hud.snapshots(), before,
        'the vehicle tick must not rebuild the full bridge snapshot just to read seatbelt state')
end)

harness.test('harness icon and progress-bar clearance ride the vehicle payload', function()
    local hud = loadHud({ bridgePush = true, inVehicle = true })
    local attached = false
    HudBridge.getHarness = function() return attached end
    local function latest()
        local data
        for _, message in ipairs(hud.sent) do
            if message.action == 'kora_hud:vehicle' then data = message.data end
        end
        return data
    end
    hud.reset(); hud.tick()
    local first = latest()
    harness.assertTrue(first ~= nil, 'the vehicle tick should be running')
    harness.assertEqual(first.harness, nil, "'attached' mode sends no icon while no harness is on")
    harness.assertFalse(first.progress, 'no progress bar API means no clearance')
    attached = true
    hud.reset(); hud.tick()
    harness.assertEqual(latest().harness, true, 'an attached harness must reach the NUI while driving')
    Config.seatbelt = { harnessIcon = 'off' }
    hud.reset(); hud.tick()
    harness.assertEqual(latest().harness, nil, "'off' hides the icon")
    Config.seatbelt = { harnessIcon = 'always' }
    attached = false
    hud.reset(); hud.tick()
    harness.assertEqual(latest().harness, false, "'always' sends the not-attached state")
    Kora.progressbar = { isActive = function() return true end }
    hud.reset(); hud.tick()
    harness.assertTrue(latest().progress, 'an active kora_lib bar is reported')
    Config.hud.avoidProgressBar = false
    hud.reset(); hud.tick()
    harness.assertFalse(latest().progress, 'avoidProgressBar = false turns the clearance off')
    Kora.progressbar, Config.seatbelt, Config.hud.avoidProgressBar = nil, nil, nil
    HudBridge.getHarness = nil
end)

harness.test('a player already in a vehicle at resource start gets telemetry', function()
    -- Kora.cache.onChange only observes FUTURE transitions, so `ensure kora_hud`
    -- mid-drive needs an explicit arm at startup.
    local hud = loadHud({ bridgePush = true, inVehicle = true })
    hud.reset()

    hud.tick()
    harness.assertTrue(hud.countAction('kora_hud:vehicle') > 0,
        'restarting mid-drive must not leave the vehicle panel dead until the player gets out')
end)

harness.test('a login shows the HUD and a logout hides it', function()
    local hud = loadHud({ loggedIn = false })
    harness.assertEqual(hud.lastVisibility(), false, 'logged out at start means the HUD starts hidden')
    hud.reset()

    hud.setLoggedIn(true)
    harness.assertEqual(hud.lastVisibility(), true, 'a login transition must push visibility true')
    harness.assertTrue(hud.countAction('kora_hud:update') > 0,
        'showing must also push a fresh data snapshot, not leave stale defaults on screen')

    hud.reset()
    hud.setLoggedIn(false)
    harness.assertEqual(hud.lastVisibility(), false, 'a logout transition must push visibility false')
end)

harness.test('the hide export force-hides the HUD and show restores it', function()
    local hud = loadHud()
    harness.assertEqual(type(hud.exported.hide), 'function', 'exports.kora_hud:hide must be registered')
    harness.assertEqual(type(hud.exported.show), 'function', 'exports.kora_hud:show must be registered')
    hud.reset()

    hud.exported.hide()
    harness.assertEqual(hud.lastVisibility(), false, 'hide() must push visibility false while logged in')
    harness.assertEqual(hud.exported.isVisible(), false, 'isVisible() reflects the forced hide')

    hud.reset()
    hud.exported.show()
    harness.assertEqual(hud.lastVisibility(), true, 'show() must clear the override and re-show')
    harness.assertEqual(hud.exported.isVisible(), true, 'isVisible() reflects the restore')
end)

harness.test('a login cannot undo another resource\'s forced hide', function()
    local hud = loadHud({ loggedIn = false })
    hud.exported.hide()
    hud.reset()

    hud.setLoggedIn(true)
    harness.assertEqual(hud.lastVisibility(), nil,
        'logging in while force-hidden must not push visibility true')
    harness.assertEqual(hud.exported.isVisible(), false, 'still hidden until show() clears the override')

    hud.exported.show()
    harness.assertEqual(hud.lastVisibility(), true, 'show() after login reveals the HUD')
end)

harness.test('show cannot reveal the HUD while logged out', function()
    local hud = loadHud({ loggedIn = false })
    hud.reset()

    hud.exported.show()
    harness.assertEqual(hud.lastVisibility(), nil, 'show() clears the override but login still gates')
    harness.assertEqual(hud.exported.isVisible(), false, 'the HUD stays hidden during character select')
end)

harness.test('every periodic job shares ONE thread', function()
    -- FiveM's scheduler walks every live coroutine each frame to decide what
    -- to resume, so "a loop per job" is a permanent per-frame cost that scales
    -- with the number of jobs. Vitals, player data, vehicle telemetry, the mic
    -- sample and the minimap re-assert all run on one thread.
    local hud = loadHud({ bridgePush = true, inVehicle = true })
    hud.tick()
    hud.pushCache('stamina', 50)
    hud.pushBridge({ job = {}, cash = 1, hunger = 100, thirst = 100, stress = 0, seatbelt = false, status = {} })
    hud.tick()

    harness.assertEqual(hud.liveThreads(), 1,
        'driving, talking, sprinting and receiving deltas at once is still one parked thread')
end)

harness.test('a hidden HUD parks no thread at all', function()
    local hud = loadHud({ bridgePush = true, loggedIn = false })
    harness.assertEqual(hud.liveThreads(), 0, 'nothing periodic may run during character select')

    hud.setLoggedIn(true)
    harness.assertEqual(hud.liveThreads(), 1, 'showing the HUD starts the one scheduler thread')

    hud.exported.hide()
    hud.tick()
    harness.assertEqual(hud.liveThreads(), 0,
        'hiding lets the scheduler exit rather than leaving it spinning on nothing')

    hud.exported.show()
    harness.assertEqual(hud.liveThreads(), 1, 'and showing again brings it back')
end)

harness.test('the mic is sampled on the shared scheduler, and only while visible', function()
    local hud = loadHud({ bridgePush = true })
    local before = hud.voiceSamples()
    hud.tick()
    harness.assertTrue(hud.voiceSamples() > before, 'the scheduler drives Voice.sample()')

    hud.exported.hide()
    local hidden = hud.voiceSamples()
    hud.tick()
    hud.tick()
    harness.assertEqual(hud.voiceSamples(), hidden, 'a hidden HUD must not sample the voice native')
end)

harness.test('a proximity mode change reaches the mic indicator on the vitals channel', function()
    local hud = loadHud({ bridgePush = true })
    hud.reset()

    hud.pushVoiceMode({ index = 3, name = 'shout', label = 'Shout', range = 35.0 })

    local latest
    for _, message in ipairs(hud.sent) do
        if message.action == 'kora_hud:vitals' then latest = message.data end
    end
    harness.assertTrue(latest ~= nil, 'a range change should push the mic indicator state immediately')
    harness.assertEqual(latest.voiceMode.label, 'Shout', 'the mode label reaches the NUI')
    harness.assertEqual(latest.voiceMode.range, 35.0, 'the metre range reaches the NUI')
end)

harness.test('a disabled element is never subscribed to, not merely never drawn', function()
    -- Stamina is the highest-frequency notification the HUD receives and each
    -- one is a cross-resource funcref invocation, so a server that does not
    -- render the ring should not be paying to receive and discard it. Same
    -- reasoning for the vehicle sampler.
    local hud = loadHud({
        bridgePush = true,
        inVehicle = true,
        elements = { mic = false, cash = true, bank = true, hungerThirst = true,
                     stamina = false, stress = true, vehicle = false },
    })

    harness.assertEqual(table.concat(hud.cacheKeys(), ','), 'armour,health,ped',
        'stamina and vehicle must not be subscribed when nothing renders them')

    hud.reset()
    hud.tick()
    hud.tick()
    harness.assertEqual(hud.countAction('kora_hud:vehicle'), 0, 'no vehicle telemetry is sampled or sent')
    harness.assertEqual(hud.voiceSamples(), 0, 'no mic sampling with the indicator switched off')
end)

harness.test('no HUD thread runs on a per-frame Wait(0)', function()
    -- The whole resource is written against a per-frame budget: every loop it
    -- owns is an interval, including the minimap scaleform re-assert that used
    -- to be a Wait(0) spin. A 0 (or nil, which Wait rejects in FiveM) here
    -- means something went back to running 60 times a second.
    local hud = loadHud({ bridgePush = true })
    hud.tick()
    hud.tick()

    for _, ms in ipairs(hud.waits()) do
        harness.assertTrue(type(ms) == 'number' and ms > 0,
            ('every HUD loop must wait a real interval, got %s'):format(tostring(ms)))
    end
end)

harness.test('a vitals change costs zero cross-resource cache reads', function()
    -- Every Kora.cache.<fn>() is an export call. The old push read four of them
    -- (health/ped/armour/stamina) EVERY time stamina moved -- ten times a
    -- second for the whole length of a sprint. The change handlers are handed
    -- the new value as an argument; there is nothing left to go and ask for.
    local hud = loadHud({ bridgePush = true })
    hud.reset()

    local before = hud.cacheReads()
    local baseline = { health = before.health, armour = before.armour,
                       stamina = before.stamina, ped = before.ped, vehicle = before.vehicle }

    for value = 99, 90, -1 do hud.pushCache('stamina', value) end
    hud.tick()

    local after = hud.cacheReads()
    for key, count in pairs(baseline) do
        harness.assertEqual(after[key], count,
            ('a stamina tick must not read Kora.cache.%s across the export boundary'):format(key))
    end
end)

harness.test('stamina goes out on the vitals channel, not with job/gang/status', function()
    local hud = loadHud({ bridgePush = true })
    hud.reset()

    hud.pushCache('stamina', 42)
    harness.assertEqual(hud.countAction('kora_hud:vitals'), 1, 'a stamina change pushes vitals')
    harness.assertEqual(hud.countAction('kora_hud:update'), 0,
        'the job label, gang table and status list must not be re-serialized for a stamina tick')

    local latest
    for _, message in ipairs(hud.sent) do
        if message.action == 'kora_hud:vitals' then latest = message.data end
    end
    harness.assertEqual(latest.stamina, 42, 'the pushed value is the one the cache handed us')
    harness.assertTrue(latest.job == nil, 'player data has no business on the fast channel')
end)

harness.test('a burst of changes inside one interval collapses into a single message', function()
    -- Leading edge: the first change is immediate (no added latency on a
    -- one-off), everything arriving before the interval elapses is coalesced.
    local hud = loadHud({ bridgePush = true })
    hud.reset()

    hud.pushCache('stamina', 80)
    harness.assertEqual(hud.countAction('kora_hud:vitals'), 1, 'the first change must not wait for the interval')

    for value = 79, 70, -1 do hud.pushCache('stamina', value) end
    harness.assertEqual(hud.countAction('kora_hud:vitals'), 1, 'ten more changes inside the interval add no messages')

    hud.tick()
    harness.assertEqual(hud.countAction('kora_hud:vitals'), 2, 'the interval elapsing sends the latest value once')
end)

harness.test('sub-unit drift never reaches the wire', function()
    -- GetPedArmour/GetPlayerStamina are floats, so kora_lib's cache reports a
    -- change for movement far below what a 44px ring can render. Rounding on
    -- the way in is what lets the throttle actually go idle.
    local hud = loadHud({ bridgePush = true })
    hud.reset()

    hud.pushCache('stamina', 90.4)
    harness.assertEqual(hud.countAction('kora_hud:vitals'), 1, 'the first whole-unit value is sent')
    hud.tick()
    hud.reset()

    hud.pushCache('stamina', 90.1)
    hud.pushCache('stamina', 89.8)
    hud.pushCache('stamina', 90.3)
    harness.assertEqual(hud.countAction('kora_hud:vitals'), 0,
        'drift that rounds to the same whole unit must not send anything')
end)

harness.test('maximum health is resolved on a ped change, not on every push', function()
    local hud = loadHud({ bridgePush = true, maxHealth = 200 })
    hud.reset()

    _G.GetEntityMaxHealth = function() return 175 end
    hud.pushCache('ped', 77)

    local latest
    for _, message in ipairs(hud.sent) do
        if message.action == 'kora_hud:vitals' then latest = message.data end
    end
    harness.assertTrue(latest ~= nil, 'a ped change must refresh the vitals')
    harness.assertEqual(latest.maxHealth, 175, 'a respawn onto a different ped model updates the maximum')
end)

harness.test('an unchanged vehicle reading is sampled but not re-sent', function()
    -- Idling at a red light, or parked with the engine running, produces the
    -- same reading every tick. Sampling is unavoidable (no event carries speed
    -- or fuel); sending is not.
    local hud = loadHud({ bridgePush = true, inVehicle = true, staticVehicle = true })
    hud.tick()
    hud.reset()

    local sampledBefore = #hud.vehicleHandles()
    hud.tick()
    hud.tick()

    harness.assertTrue(#hud.vehicleHandles() > sampledBefore, 'the sampler must keep running')
    harness.assertEqual(hud.countAction('kora_hud:vehicle'), 0,
        'a reading identical to the last one sent is not worth a NUI message')
end)

harness.test('the vehicle sampler is handed the cached handle rather than re-reading it', function()
    local hud = loadHud({ bridgePush = true, inVehicle = true })
    hud.tick()

    local handles = hud.vehicleHandles()
    harness.assertTrue(#handles > 0, 'sanity: the sampler ran')
    for _, handle in ipairs(handles) do
        harness.assertEqual(handle, 42, 'every sample must use the handle Kora.cache.onChange pushed')
    end
end)

harness.test('a hidden HUD does no work for a change nobody can see', function()
    -- Stamina keeps ticking through character select and cutscenes. The mirror
    -- must stay current (a later show has to paint real values) but nothing
    -- should reach the wire, and no throttle thread should be started to find
    -- that out.
    local hud = loadHud({ bridgePush = true, loggedIn = false })
    hud.reset()

    local threadsBefore = hud.threadCount()
    for value = 99, 90, -1 do hud.pushCache('stamina', value) end

    harness.assertEqual(hud.countAction('kora_hud:vitals'), 0, 'a hidden HUD sends nothing')
    harness.assertEqual(hud.threadCount(), threadsBefore, 'and starts no thread to send nothing with')

    hud.setLoggedIn(true)
    local latest
    for _, message in ipairs(hud.sent) do
        if message.action == 'kora_hud:vitals' then latest = message.data end
    end
    harness.assertTrue(latest ~= nil, 'showing the HUD paints it immediately')
    harness.assertEqual(latest.stamina, 90, 'with the value the mirror tracked while hidden')
end)

harness.test('the HUD subscribes to exactly the cache keys it mirrors', function()
    local hud = loadHud({ bridgePush = true })
    harness.assertEqual(table.concat(hud.cacheKeys(), ','), 'armour,health,ped,stamina,vehicle',
        'a new subscription here is a new hot path -- add it deliberately')
end)

local function configPayload(hud)
    local latest
    for _, message in ipairs(hud.sent) do
        if message.action == 'kora_hud:config' then latest = message.data end
    end
    return latest
end

harness.test('the layout editor requires an explicit confirm or cancel to release focus', function()
    local hud = loadHud({ bridgePush = true })

    harness.assertTrue(hud.commands.hudlayout ~= nil, 'the configured command is registered')
    harness.assertFalse(hud.nuiFocus().mouse, 'the HUD holds no focus during normal play')

    hud.reset()
    hud.commands.hudlayout()

    harness.assertTrue(hud.nuiFocus().mouse, 'entering the editor takes mouse focus so sections can be dragged')
    harness.assertTrue(hud.contains('kora_hud:layoutMode'), 'and tells the NUI to render the editor')

    hud.commands.hudlayout()
    harness.assertTrue(hud.nuiFocus().mouse, 'running the command again cannot bypass the confirmation choice')

    hud.callbacks['kora_hud:finishLayout']({ confirmed = false }, function() end)
    harness.assertFalse(hud.nuiFocus().mouse, 'cancel hands focus straight back -- a stuck cursor is a stuck player')
    harness.assertEqual(hud.kvp['kora_hud:layout'], nil, 'cancel persists none of the previewed layout')
end)

harness.test('the id command toggles the local player ID badge', function()
    local hud = loadHud({ bridgePush = true, serverId = 42 })
    hud.reset()

    hud.commands.id()
    harness.assertTrue(hud.contains('kora_hud:playerId'), 'the first use tells the NUI to show an ID badge')
    harness.assertEqual(hud.sent[#hud.sent].data, 42, 'the badge receives this player\'s server ID')

    hud.reset()
    hud.commands.id()
    harness.assertTrue(hud.contains('kora_hud:playerId'), 'the second use tells the NUI to hide the badge')
    harness.assertEqual(hud.sent[#hud.sent].data, nil, 'hiding deliberately sends no ID value')
end)

harness.test('a submitted layout is persisted as viewport fractions', function()
    local hud = loadHud({ bridgePush = true })

    hud.commands.hudlayout()
    hud.callbacks['kora_hud:finishLayout']({
        confirmed = true,
        offsets = { gauges = { x = 0.1, y = 0.074 } },
        scales = { gauges = 1.25 },
        justifications = { gauges = 'left' },
    }, function() end)

    local stored = hud.kvp['kora_hud:layout']
    harness.assertTrue(stored ~= nil, 'the layout reaches this player\'s own KVP store')

    -- Reloading with that KVP already present is the real test: the offsets have
    -- to be seeded into the FIRST config push, or the HUD paints at the default
    -- position and then visibly jumps.
    local reloaded = loadHud({ bridgePush = true, kvp = hud.kvp })
    local config = configPayload(reloaded)
    harness.assertTrue(config ~= nil, 'the config push happened')
    harness.assertEqual(config.layout.offsets.gauges.x, 0.1, 'the saved offset is seeded on load')
    harness.assertEqual(config.layout.offsets.gauges.y, 0.074, 'vitals can be saved below the default editor anchor')
    harness.assertEqual(config.layout.scales.gauges, 1.25, 'and its resized scale is seeded too')
    harness.assertEqual(config.layout.justifications.gauges, 'left', 'and its chosen alignment is seeded too')
end)

harness.test('gauge bottom anchoring defaults on and can be disabled per player', function()
    local hud = loadHud({ bridgePush = true })
    harness.assertTrue(configPayload(hud).layout.gaugesBottomAnchored,
        'a player with no saved layout gets the bottom-anchored gauge row')

    hud.commands.hudlayout()
    hud.callbacks['kora_hud:finishLayout']({
        confirmed = true,
        offsets = {},
        gaugesBottomAnchored = false,
    }, function() end)

    local config = configPayload(loadHud({ bridgePush = true, kvp = hud.kvp }))
    harness.assertFalse(config.layout.gaugesBottomAnchored,
        'turning off the anchor survives a reconnect')
end)

harness.test('gauge icon choices persist and are validated per vital', function()
    local hud = loadHud({ bridgePush = true })
    local choices = configPayload(hud).layout.gaugeIconSettings
    harness.assertEqual(#choices, 6, 'the editor receives one icon dropdown per vital')
    harness.assertEqual(choices[1].key, 'healthIcon', 'the layout setting is keyed by vital')
    harness.assertEqual(choices[1].default, 'heart', 'existing players keep their original icons')

    hud.commands.hudlayout()
    hud.callbacks['kora_hud:finishLayout']({
        confirmed = true,
        settings = {
            gauges = {
                healthIcon = 'heartPulse',
                armourIcon = 'shieldPlus',
                staminaIcon = 'footprints',
                hungerIcon = 'apple',
                thirstIcon = 'glassWater',
                stressIcon = 'cloudLightning',
                unknownIcon = 'heart',
            },
        },
    }, function() end)
    local reloaded = loadHud({ bridgePush = true, kvp = hud.kvp })
    local saved = configPayload(reloaded).layout.settings.gauges
    harness.assertEqual(saved.healthIcon, 'heartPulse', 'the saved icon is sent to the next NUI session')
    harness.assertEqual(saved.armourIcon, 'shieldPlus')
    harness.assertEqual(saved.staminaIcon, 'footprints')
    harness.assertEqual(saved.hungerIcon, 'apple')
    harness.assertEqual(saved.thirstIcon, 'glassWater')
    harness.assertEqual(saved.stressIcon, 'cloudLightning')
    harness.assertEqual(saved.unknownIcon, nil, 'unknown keys are discarded')

    local classic = loadHud({ bridgePush = true, kvp = hud.kvp, uiEditor = { enabled = false } })
    classic.commands.hudlayout()
    classic.callbacks['kora_hud:finishLayout']({ confirmed = true }, function() end)
    local preserved = loadHud({ bridgePush = true, kvp = classic.kvp })
    harness.assertEqual(configPayload(preserved).layout.settings.gauges.healthIcon, 'heartPulse',
        'saving in the classic editor preserves preferences it cannot edit')

    reloaded.commands.hudlayout()
    reloaded.callbacks['kora_hud:finishLayout']({
        confirmed = true,
        settings = { gauges = { healthIcon = 'shield', armourIcon = true, thirstIcon = 'missing' } },
    }, function() end)
    local reset = loadHud({ bridgePush = true, kvp = reloaded.kvp })
    harness.assertEqual(configPayload(reset).layout.settings.gauges, nil, 'invalid icon choices fall back to defaults')
end)

harness.test('layout alignment is validated without changing component placement', function()
    local hud = loadHud({ bridgePush = true })
    hud.commands.hudlayout()
    hud.callbacks['kora_hud:finishLayout']({
        confirmed = true,
        offsets = { identity = { x = 2, y = 0 } },
        justifications = { identity = 'left', status = 'not-an-alignment' },
    }, function() end)

    local reloaded = loadHud({ bridgePush = true, kvp = hud.kvp })
    local config = configPayload(reloaded)
    harness.assertEqual(config.layout.justifications.identity, 'left', 'left alignment is persisted')
    harness.assertEqual(config.layout.offsets.identity.x, 0, 'content alignment does not change the component\'s right-anchored travel bounds')
    harness.assertEqual(config.layout.justifications.status, nil, 'unknown alignment values are ignored')
end)

harness.test('a component can be resized without moving it', function()
    local hud = loadHud({ bridgePush = true })

    hud.commands.hudlayout()
    hud.callbacks['kora_hud:finishLayout']({
        confirmed = true,
        offsets = {},
        scales = { status = 1.4 },
    }, function() end)

    local config = configPayload(loadHud({ bridgePush = true, kvp = hud.kvp }))
    harness.assertEqual(config.layout.scales.status, 1.4, 'the chosen scale survives a reload')
    harness.assertEqual(config.layout.offsets.status.x, 0, 'resizing alone keeps the shipped horizontal position')
    harness.assertEqual(config.layout.offsets.status.y, 0, 'resizing alone keeps the shipped vertical position')
end)

harness.test('the chat input layout is saved with the HUD layout', function()
    local hud = loadHud({ bridgePush = true })

    hud.commands.hudlayout()
    hud.callbacks['kora_hud:finishLayout']({
        confirmed = true,
        offsets = { chatInput = { x = 9, y = -9 } },
        scales = { chatInput = 1.25 },
    }, function() end)

    local config = configPayload(loadHud({ bridgePush = true, kvp = hud.kvp }))
    harness.assertEqual(config.layout.offsets.chatInput.x, 0.95,
        'the chat composer can reach the far right of the viewport')
    harness.assertEqual(config.layout.offsets.chatInput.y, -0.95,
        'and the top edge while retaining a recovery margin')
    harness.assertEqual(config.layout.scales.chatInput, 1.25,
        'and its size is retained for kora_chat to apply')
end)

harness.test('a submitted layout is re-validated, never merely stored', function()
    local hud = loadHud({ bridgePush = true })

    hud.commands.hudlayout()
    hud.callbacks['kora_hud:finishLayout']({
        confirmed = true,
        offsets = {
            gauges = { x = 9.0, y = -9.0 },           -- far off screen
            status = { x = 'left', y = 0 },            -- not a number at all
            [17] = { x = 0.1, y = 0.1 },               -- not a section id
            ['this-key-is-far-too-long-to-be-a-real-section-id'] = { x = 0.1, y = 0.1 },
        },
        scales = {
            gauges = 9.0,
            identity = 0.1,
            status = 'large',
        },
    }, function() end)

    local config = configPayload(loadHud({ bridgePush = true, kvp = hud.kvp }))
    harness.assertEqual(config.layout.offsets.gauges.x, 0.5,
        'the bottom-centre gauges can travel across the full screen width')
    harness.assertEqual(config.layout.offsets.gauges.y, -0.95,
        'and nearly to the top edge without becoming unrecoverable')
    harness.assertEqual(config.layout.offsets.status, nil, 'a non-numeric offset is dropped, not coerced')
    harness.assertEqual(config.layout.offsets[17], nil, 'a non-string section id is dropped')
    harness.assertEqual(config.layout.scales.gauges, 1.5, 'an oversized component scale is clamped')
    harness.assertEqual(config.layout.scales.identity, 0.75, 'an undersized component scale is clamped')
    harness.assertEqual(config.layout.scales.status, nil, 'a non-numeric component scale is dropped')
end)

harness.test('corner-pinned sections can cross the full screen', function()
    local hud = loadHud({ bridgePush = true })

    hud.commands.hudlayout()
    hud.callbacks['kora_hud:finishLayout']({
        confirmed = true,
        offsets = {
            identity = { x = -9.0, y = -9.0 },
            status = { x = -9.0, y = 9.0 },
        },
    }, function() end)

    local config = configPayload(loadHud({ bridgePush = true, kvp = hud.kvp }))
    harness.assertEqual(config.layout.offsets.identity.x, -0.95, 'bottom-right sections reach the far left')
    harness.assertEqual(config.layout.offsets.identity.y, -0.95, 'bottom-right sections reach the top')
    harness.assertEqual(config.layout.offsets.status.x, -0.95, 'top-right sections reach the far left')
    harness.assertEqual(config.layout.offsets.status.y, 1.0, 'top-right sections reach the bottom edge')
end)

harness.test('a corrupt stored layout costs the layout, not the HUD', function()
    -- A player can edit their own KVP file, and an older version of this
    -- resource may have written a different shape.
    local hud = loadHud({ bridgePush = true, kvp = { ['kora_hud:layout'] = 'not json at all' } })

    harness.assertTrue(hud.loaded, 'client/hud.lua still loads: ' .. tostring(hud.loadError))
    local config = configPayload(hud)
    harness.assertEqual(next(config.layout.offsets), nil, 'and simply reports no saved offsets')
end)

harness.test('the reset command clears the stored layout', function()
    local hud = loadHud({ bridgePush = true })
    hud.commands.hudlayout()
    hud.callbacks['kora_hud:finishLayout']({
        confirmed = true,
        offsets = { gauges = { x = 0.1, y = 0.1 } },
        scales = { gauges = 1.2 },
    }, function() end)
    harness.assertTrue(hud.kvp['kora_hud:layout'] ~= nil, 'sanity: something was stored')

    hud.commands.hudlayoutreset()
    harness.assertEqual(hud.kvp['kora_hud:layout'], nil,
        'reset is the way out for a player whose layout put a section somewhere unreachable')
end)

harness.test('a pinned layout accepts nothing', function()
    local hud = loadHud({ bridgePush = true, layout = { movable = false, command = 'hudlayout', kvpKey = 'kora_hud:layout' } })

    -- A finish callback sent while no editor is open must have no authority to
    -- persist layout data, even if it claims to be a confirmation.
    hud.callbacks['kora_hud:finishLayout']({
        confirmed = true,
        offsets = { gauges = { x = 0.1, y = 0.1 } },
    }, function() end)
    harness.assertEqual(hud.kvp['kora_hud:layout'], nil, 'movable = false stores nothing')

    hud.commands.hudlayout()
    harness.assertFalse(hud.nuiFocus().mouse, 'and never takes focus for an editor it will not honour')
    harness.assertEqual(#hud.notices, 1, 'the player is told why the command did nothing')
end)

harness.test("minimap 'always' never touches the radar at all", function()
    local hud = loadHud({ bridgePush = true, minimap = 'always' })
    hud.tick()

    harness.assertEqual(#hud.radar, 0,
        'asserting DisplayRadar(true) on an interval would silently override another resource hiding it for a cutscene')
end)

harness.test("minimap 'vehicle' follows the player in and out of a vehicle", function()
    local hud = loadHud({ bridgePush = true, minimap = 'vehicle' })
    hud.tick()

    harness.assertEqual(hud.radar[#hud.radar], false, 'hidden on foot')

    local before = #hud.radar
    hud.tick()
    harness.assertEqual(#hud.radar, before, 'and not re-asserted every pass while the answer has not changed')

    hud.setVehicle(42)
    hud.tick()
    harness.assertEqual(hud.radar[#hud.radar], true, 'shown once they are in one')
end)

harness.test('a vehicle-only minimap reads the cache at most once, then follows the mirror', function()
    local hud = loadHud({ bridgePush = true, minimap = 'vehicle', inVehicle = true })
    local before = hud.cacheReads().vehicle
    hud.tick()
    harness.assertTrue(hud.cacheReads().vehicle - before <= 1, 'the first visibility check seeds the mirror')
    before = hud.cacheReads().vehicle
    for _ = 1, 10 do hud.tick() end
    harness.assertEqual(hud.cacheReads().vehicle - before, 0,
        'later visibility checks must not cross the export boundary every 250ms')
    harness.assertEqual(hud.radar[#hud.radar], true, 'shown while in a vehicle')

    hud.setVehicle(nil)
    harness.assertEqual(hud.radar[#hud.radar], false, 'leaving the vehicle hides the radar on the change itself')
end)

harness.test('hiding the HUD hands the radar back', function()
    local hud = loadHud({ bridgePush = true, minimap = 'vehicle' })
    hud.tick()
    harness.assertEqual(hud.radar[#hud.radar], false, 'sanity: the radar was forced off')

    hud.setLoggedIn(false)
    harness.assertEqual(hud.radar[#hud.radar], true,
        'the scheduler stops with the HUD, so a hidden HUD must not leave the radar off with nothing left to restore it')
end)

harness.test('hide() keeps the radar off when hideMinimapWhenForcedHidden is on (default)', function()
    local hud = loadHud({ bridgePush = true, minimap = 'vehicle' })
    hud.tick()
    hud.exported.hide()
    harness.assertEqual(hud.radar[#hud.radar], false, 'a menu must not turn the radar on for a player on foot')
    for _, shown in ipairs(hud.radar) do
        harness.assertFalse(shown, 'the radar is never switched on while forced hidden')
    end
end)

harness.test('hide() hands the radar back when hideMinimapWhenForcedHidden is false', function()
    local hud = loadHud({ bridgePush = true, minimap = 'vehicle', hideMinimapWhenForcedHidden = false })
    hud.tick()
    hud.exported.hide()
    harness.assertEqual(hud.radar[#hud.radar], true, 'old behaviour: released to visible')
end)

harness.test("show() re-applies the minimap mode in 'vehicle'", function()
    local hud = loadHud({ bridgePush = true, minimap = 'vehicle', inVehicle = true })
    hud.tick()
    hud.exported.hide()
    harness.assertEqual(hud.radar[#hud.radar], false, 'held off while hidden, even in a vehicle')
    hud.exported.show()
    hud.tick()
    harness.assertEqual(hud.radar[#hud.radar], true, 'the vehicle mode shows it again after show()')

    hud.setVehicle(nil)
    hud.exported.hide()
    hud.exported.show()
    hud.tick()
    harness.assertEqual(hud.radar[#hud.radar], false, 'on foot it stays hidden after show()')
end)

harness.test("show() leaves 'never' hidden and restores 'always'", function()
    local never = loadHud({ bridgePush = true, minimap = 'never' })
    never.tick()
    never.exported.hide()
    never.exported.show()
    never.tick()
    harness.assertEqual(never.radar[#never.radar], false, "'never' stays hidden")

    local always = loadHud({ bridgePush = true, minimap = 'always' })
    always.tick()
    harness.assertEqual(#always.radar, 0, "'always' is untouched until something hides the HUD")
    always.exported.hide()
    harness.assertEqual(always.radar[#always.radar], false, 'hidden with the HUD')
    always.exported.show()
    harness.assertEqual(always.radar[#always.radar], true, 'handed back on show()')

    local optedOut = loadHud({ bridgePush = true, minimap = 'always', hideMinimapWhenForcedHidden = false })
    optedOut.exported.hide()
    optedOut.exported.show()
    harness.assertEqual(#optedOut.radar, 0, "'always' with the option off never touches the radar")
end)

harness.test('logout while force hidden still releases the held radar', function()
    local hud = loadHud({ bridgePush = true, minimap = 'vehicle' })
    hud.tick()
    hud.exported.hide()
    hud.setLoggedIn(false)
    harness.assertEqual(hud.radar[#hud.radar], true, 'a logged-out player must not be left without a radar')
end)


harness.test('stopping while force hidden releases the held radar', function()
    local hud = loadHud({ bridgePush = true, minimap = 'vehicle' })
    hud.tick()
    hud.exported.hide()
    hud.stopResource('kora_hud')
    harness.assertEqual(hud.radar[#hud.radar], true, 'a stopped resource must not leave the radar forced off')
end)

harness.test('the minimap toggle changes nothing until a player uses it', function()
    local hud = loadHud({ bridgePush = true, minimap = 'always' })
    hud.tick()
    harness.assertEqual(#hud.radar, 0, 'default config leaves the radar alone')
    harness.assertTrue(hud.commands.minimap ~= nil, 'the /minimap command is registered')
end)

harness.test("toggling hides the radar in 'always' mode and hands it back", function()
    local hud = loadHud({ bridgePush = true, minimap = 'always' })
    hud.commands.minimap()
    harness.assertEqual(hud.radar[#hud.radar], false, 'hidden at once')
    hud.tick()
    hud.commands.minimap()
    harness.assertEqual(hud.radar[#hud.radar], true, 'handed back when shown again')
    local count = #hud.radar
    hud.tick()
    harness.assertEqual(#hud.radar, count, 'and left alone afterwards')
    harness.assertEqual(#hud.notices, 2, 'each toggle notifies')
end)

harness.test("the player's hidden choice wins over 'vehicle' mode and can not force the map on", function()
    local hud = loadHud({ bridgePush = true, minimap = 'vehicle', inVehicle = true })
    hud.tick()
    harness.assertEqual(hud.radar[#hud.radar], true, 'sanity: shown in a vehicle')
    hud.commands.minimap()
    harness.assertEqual(hud.radar[#hud.radar], false, 'hidden even in a vehicle')
    hud.tick()
    harness.assertEqual(hud.radar[#hud.radar], false, 'the visibility loop does not undo it')
    hud.commands.minimap()
    harness.assertEqual(hud.radar[#hud.radar], true, 'shown again in a vehicle')

    hud.setVehicle(nil)
    hud.tick()
    hud.commands.minimap()
    harness.assertEqual(hud.radar[#hud.radar], true, 'toggling on on foot shows it (allowOnFoot)')
end)

harness.test("the toggle turns the minimap on while on foot in 'vehicle' mode and it persists", function()
    local hud = loadHud({ bridgePush = true, minimap = 'vehicle' })
    hud.tick()
    harness.assertEqual(hud.radar[#hud.radar], false, 'sanity: hidden on foot')
    hud.commands.minimap()
    harness.assertEqual(hud.radar[#hud.radar], true, 'shown on foot after the toggle')
    hud.tick()
    harness.assertEqual(hud.radar[#hud.radar], true, 'the visibility loop keeps it')
    hud.commands.minimap()
    harness.assertEqual(hud.radar[#hud.radar], false, 'toggling again hides it')
    hud.commands.minimap()
    local reloaded = loadHud({ bridgePush = true, minimap = 'vehicle', kvp = hud.kvp })
    reloaded.tick()
    harness.assertEqual(reloaded.radar[#reloaded.radar], true, 'the on-foot choice survives a reconnect')
end)

harness.test("allowOnFoot = false keeps the toggle from forcing the map on in 'vehicle' mode", function()
    local hud = loadHud({ bridgePush = true, minimap = 'vehicle', minimapToggle = { allowOnFoot = false } })
    hud.tick()
    hud.commands.minimap()
    hud.tick()
    harness.assertEqual(hud.radar[#hud.radar], false, 'still hidden on foot')
end)

harness.test("'never' is not overridden by the on-foot toggle", function()
    local hud = loadHud({ bridgePush = true, minimap = 'never' })
    hud.tick()
    hud.commands.minimap()
    hud.tick()
    harness.assertEqual(hud.radar[#hud.radar], false)
end)

harness.test('a hidden minimap stays hidden through hide()/show() menus', function()
    local hud = loadHud({ bridgePush = true, minimap = 'vehicle', inVehicle = true })
    hud.tick()
    hud.commands.minimap()
    hud.exported.hide()
    hud.exported.show()
    hud.tick()
    harness.assertEqual(hud.radar[#hud.radar], false, 'the choice survives a menu round trip')
end)

harness.test('the minimap choice is remembered in KVP unless remember is off', function()
    local hud = loadHud({ bridgePush = true, minimap = 'always' })
    hud.commands.minimap()
    harness.assertEqual(hud.kvp['kora_hud:minimapHidden'], 'hidden')

    local reloaded = loadHud({ bridgePush = true, minimap = 'always', kvp = hud.kvp })
    reloaded.tick()
    harness.assertEqual(reloaded.radar[#reloaded.radar], false, 'a saved hidden choice applies on boot')

    local volatile = loadHud({ bridgePush = true, minimap = 'always', minimapToggle = { remember = false } })
    volatile.commands.minimap()
    harness.assertEqual(volatile.kvp['kora_hud:minimapHidden'], nil, 'remember = false writes nothing')
end)

harness.test('defaultVisible = false starts hidden but a saved choice wins', function()
    local hidden = loadHud({ bridgePush = true, minimap = 'always', minimapToggle = { defaultVisible = false } })
    hidden.tick()
    harness.assertEqual(hidden.radar[#hidden.radar], false, 'starts hidden')

    local saved = loadHud({ bridgePush = true, minimap = 'always', minimapToggle = { defaultVisible = false },
        kvp = { ['kora_hud:minimapHidden'] = 'visible' } })
    saved.tick()
    harness.assertEqual(#saved.radar, 0, 'the saved visible choice beats the default')
end)

harness.test('enabled = false disables the toggle and ignores a saved hidden choice', function()
    local hud = loadHud({ bridgePush = true, minimap = 'always', minimapToggle = { enabled = false },
        kvp = { ['kora_hud:minimapHidden'] = 'hidden' } })
    hud.tick()
    hud.commands.minimap()
    harness.assertEqual(#hud.radar, 0, 'the radar is never touched')
    harness.assertEqual(hud.notices[1].type, 'error', 'the player is told it is disabled')
end)

harness.test('hiding or logging out closes the owned editor without saving its preview', function()
    for _, action in ipairs({ 'hide', 'logout' }) do
        local saved = json.encode({ offsets = { identity = { x = 0.1, y = 0.2 } } })
        local hud = loadHud({ bridgePush = true, kvp = { ['kora_hud:layout'] = saved } })
        harness.assertTrue(hud.loaded, tostring(hud.loadError))
        hud.commands.hudlayout()
        hud.reset()
        if action == 'hide' then hud.exported.hide() else hud.setLoggedIn(false) end
        harness.assertFalse(hud.nuiFocus().keyboard, action .. ' releases editor keyboard focus')
        harness.assertFalse(hud.nuiFocus().mouse, action .. ' releases editor mouse focus')
        harness.assertEqual(hud.sent[1].action, 'kora_hud:layoutMode', 'close editing before hiding the page')
        harness.assertEqual(hud.sent[1].data, false, 'the editor exits its mode')
        harness.assertEqual(hud.sent[2].action, 'kora_hud:visibility', 'existing visibility wire follows the close')
        harness.assertEqual(hud.exported.isVisible(), false, 'the HUD is hidden')
        local replies = 0
        hud.callbacks['kora_hud:finishLayout']({ confirmed = true, offsets = { identity = { x = 0.4, y = 0.3 } } },
            function() replies = replies + 1 end)
        harness.assertEqual(replies, 1, 'a late finish callback still receives its normal reply')
        harness.assertEqual(hud.kvp['kora_hud:layout'], saved, 'a closed editor cannot overwrite saved geometry')
        hud.exported.show()
        if action == 'logout' then hud.setLoggedIn(true) end
        hud.commands.hudlayout()
        harness.assertTrue(hud.nuiFocus().keyboard, 'the visible HUD can reopen its editor')
        hud.callbacks['kora_hud:finishLayout']({ confirmed = false }, function() end)
        harness.assertFalse(hud.nuiFocus().keyboard, 'the normal cancel path still closes focus')
        harness.assertEqual(hud.kvp['kora_hud:layout'], saved, 'cancel still preserves the saved layout')
    end
end)

harness.test('a hidden HUD cannot acquire editing focus or clear another resource focus', function()
    _G.visible = true
    local hud = loadHud({ bridgePush = true, loggedIn = false })
    harness.assertTrue(hud.loaded, tostring(hud.loadError))
    harness.assertEqual(_G.visible, true, 'HUD visibility remains private and never overwrites a global')
    _G.visible = nil
    hud.takeOtherFocus()
    hud.reset()
    local before = #hud.nativeCalls
    hud.commands.hudlayout()
    hud.exported.hide()
    hud.exported.hide()
    hud.setLoggedIn(false)
    harness.assertEqual(#hud.nativeCalls, before, 'already-hidden operations do not change unrelated native state')
    harness.assertEqual(hud.countAction('kora_hud:layoutMode'), 0, 'a hidden command never opens an invisible editor')
    harness.assertTrue(hud.nuiFocus().keyboard, 'another resource keeps keyboard focus')
    harness.assertTrue(hud.nuiFocus().mouse, 'another resource keeps mouse focus')
    hud.kvp['kora_hud:layout'] = 'old layout'
    hud.commands.hudlayoutreset()
    harness.assertEqual(#hud.nativeCalls, before, 'reset clears focus only if this HUD owns an editor')
    harness.assertEqual(hud.kvp['kora_hud:layout'], nil, 'reset still clears the saved layout')
    harness.assertTrue(hud.contains('kora_hud:layoutReset'), 'reset still sends the existing reset message')
    harness.assertEqual(hud.notices[#hud.notices].type, 'success', 'reset still reports success')
end)

harness.test('own stop restores the owned minimap state before releasing its scaleform once', function()
    local hud = loadHud({ bridgePush = true, minimap = 'vehicle', inVehicle = false })
    harness.assertTrue(hud.loaded, tostring(hud.loadError))
    harness.assertEqual(hud.nativeCalls[1].kind, 'request', 'the existing load requests one minimap handle')
    harness.assertEqual(hud.nativeCalls[1].value, 'minimap', 'only the HUD minimap scaleform is requested')
    harness.assertEqual(hud.radar[#hud.radar], false, 'the HUD currently owns a hidden radar')
    hud.commands.hudlayout()
    hud.reset()
    local before = #hud.nativeCalls
    local clientStops = 0
    AddEventHandler('onClientResourceStop', function() clientStops = clientStops + 1 end)
    hud.stopResource('another-resource')
    harness.assertEqual(clientStops, 1, 'a surviving HUD VM observes another resource post-stop')
    harness.assertEqual(#hud.nativeCalls, before, 'a foreign stop changes none of the HUD native state')
    harness.assertEqual(#hud.sent, 0, 'a foreign stop sends no HUD messages')
    harness.assertTrue(hud.nuiFocus().keyboard, 'a foreign stop leaves the editor open')
    hud.stopResource('kora_hud')
    harness.assertEqual(clientStops, 1, 'retired HUD handlers cannot receive their queued own post-stop')
    harness.assertEqual(hud.exported.isVisible(), false, 'own stop hides the HUD and stops its scheduler')
    harness.assertEqual(#hud.nativeCalls, before + 4, 'stop closes focus, restores health/radar, then releases the handle')
    harness.assertEqual(hud.nativeCalls[before + 1].kind, 'focus', 'release owned focus first')
    harness.assertEqual(hud.nativeCalls[before + 1].keyboard, false, 'released keyboard focus')
    harness.assertEqual(hud.nativeCalls[before + 2].kind, 'health', 'restore health while the handle is valid')
    harness.assertEqual(hud.nativeCalls[before + 2].value, 0, 'restore the existing engine health mode')
    harness.assertEqual(hud.nativeCalls[before + 2].handle, 'scaleform:minimap', 'restore the requested handle')
    harness.assertEqual(hud.nativeCalls[before + 3].kind, 'radar', 'restore the HUD-owned hidden radar')
    harness.assertEqual(hud.nativeCalls[before + 3].value, true, 'existing release returns radar display')
    harness.assertEqual(hud.nativeCalls[before + 4].kind, 'release', 'release after restoring consumers')
    harness.assertEqual(hud.nativeCalls[before + 4].phase, 'onResourceStop', 'release during synchronous pre-stop')
    harness.assertEqual(hud.nativeCalls[before + 4].value, 'scaleform:minimap', 'release exactly the requested handle')
    harness.assertEqual(#hud.sent, 0, 'stop releases native state without sending to the closing UI frame')
    local stopped = #hud.nativeCalls
    local sampled = hud.voiceSamples()
    hud.stopResource('kora_hud')
    hud.tick(1000)
    harness.assertEqual(#hud.nativeCalls, stopped, 'repeat stop and the parked scheduler never reuse the released handle')
    harness.assertEqual(hud.voiceSamples(), sampled, 'the hidden scheduler no longer samples voice')
    harness.assertEqual(hud.liveThreads(), 0, 'the existing scheduler exits at its next controlled wake')
end)

harness.test('stop releases only acquired HUD assets and preserves unowned focus and radar', function()
    for _, mode in ipairs({ 'always', 'vehicle', 'never' }) do
        -- Option off: the HUD never touched the radar here, which is what this
        -- case pins. The held-radar release on stop is covered separately.
        local hud = loadHud({ bridgePush = true, minimap = mode, inVehicle = true, hideMinimapWhenForcedHidden = false })
        harness.assertTrue(hud.loaded, tostring(hud.loadError))
        hud.exported.hide()
        hud.takeOtherFocus()
        local before, radarBefore = #hud.nativeCalls, #hud.radar
        hud.stopResource('kora_hud')
        harness.assertEqual(#hud.nativeCalls, before + 1, 'an already-hidden HUD releases only its scaleform')
        harness.assertEqual(hud.nativeCalls[#hud.nativeCalls].kind, 'release', 'own stop releases the acquired handle')
        harness.assertEqual(#hud.radar, radarBefore, 'a handed-back or untouched radar is not changed again')
        harness.assertTrue(hud.nuiFocus().keyboard, 'stop preserves unowned keyboard focus')
        harness.assertTrue(hud.nuiFocus().mouse, 'stop preserves unowned mouse focus')
        hud.stopResource('kora_hud')
        harness.assertEqual(#hud.nativeCalls, before + 1, 'the handle is not released twice')
    end
    local hud = loadHud({ bridgePush = true, minimap = 'always', scaleformError = true })
    harness.assertTrue(hud.loaded, 'an existing protected request failure still permits HUD startup')
    hud.takeOtherFocus()
    local before = #hud.nativeCalls
    hud.stopResource('kora_hud')
    harness.assertEqual(#hud.nativeCalls, before, 'a failed acquisition produces no release or unowned focus changes')
    harness.assertEqual(#hud.radar, 0, 'always mode continues to leave radar ownership alone')
    harness.assertEqual(hud.exported.isVisible(), false, 'the HUD still closes on own stop')
end)

harness.test('the pause menu hides the NUI and restores it, one message per change', function()
    local hud = loadHud()
    hud.tick()
    hud.reset()
    hud.setPaused(true)
    hud.tick()
    harness.assertEqual(hud.lastVisibility(), false, 'opening the pause menu hides the NUI')
    harness.assertEqual(hud.exported.isVisible(), true, 'the HUD itself is still visible for everything else')
    hud.reset()
    hud.tick(); hud.tick()
    harness.assertEqual(hud.countAction('kora_hud:visibility'), 0, 'no repeated visibility messages while paused')
    hud.setPaused(false)
    hud.tick()
    harness.assertEqual(hud.lastVisibility(), true, 'closing the pause menu shows the NUI again')
    harness.assertEqual(hud.countAction('kora_hud:visibility'), 1, 'exactly one message on close')
end)

harness.test('closing the pause menu does not undo another hide reason', function()
    local hud = loadHud()
    hud.tick()
    hud.setPaused(true)
    hud.tick()
    hud.exported.hide()
    hud.setPaused(false)
    hud.tick()
    harness.assertEqual(hud.lastVisibility(), false, 'forced hide survives the pause menu closing')
    hud.exported.show()
    harness.assertEqual(hud.lastVisibility(), true, 'show() restores once nothing hides it')
end)

harness.test('showing while the pause menu is open keeps the NUI hidden', function()
    local hud = loadHud({ loggedIn = false })
    hud.setPaused(true)
    hud.setLoggedIn(true)
    harness.assertEqual(hud.lastVisibility(), false, 'login during pause is not drawn over the map')
end)

harness.test('hideOnPauseMenu = false leaves the HUD alone and is live', function()
    local hud = loadHud({ hideOnPauseMenu = false })
    hud.tick()
    hud.reset()
    hud.setPaused(true)
    hud.tick()
    harness.assertEqual(hud.countAction('kora_hud:visibility'), 0, 'option off: nothing sent')
    local live = loadHud()
    live.tick()
    live.setPaused(true)
    live.tick()
    harness.assertEqual(live.lastVisibility(), false, 'sanity: on by default')
end)

-- Per-player "Minimap only in vehicle" (Config.hud.minimapVehicleOnly).
local function saveVehicleOnly(hud, value)
    hud.commands.hudlayout()
    hud.callbacks['kora_hud:finishLayout']({ confirmed = true, offsets = {}, minimapVehicleOnly = value }, function() end)
end

harness.test('minimap-only-in-vehicle is off by default and leaves the radar alone', function()
    local hud = loadHud({ bridgePush = true, minimap = 'always' })
    hud.tick()
    harness.assertEqual(#hud.radar, 0, 'default config still never touches DisplayRadar')
    local layout = configPayload(hud).layout
    harness.assertFalse(layout.minimapVehicleOnly, 'effective value is the server default')
    harness.assertFalse(layout.minimapVehicleOnlyDefault, 'default is false')
    harness.assertTrue(layout.minimapVehicleOnlyAllowed, 'players may change it by default')
end)

harness.test('the server default hides the radar on foot and shows it in a vehicle, even with minimap = always', function()
    local hud = loadHud({ bridgePush = true, minimap = 'always', minimapVehicleOnly = { default = true } })
    hud.tick()
    harness.assertEqual(hud.radar[#hud.radar], false, 'hidden on foot')
    local count = #hud.radar
    hud.tick()
    harness.assertEqual(#hud.radar, count, 'DisplayRadar is only called on change')
    hud.setVehicle(42)
    hud.tick()
    harness.assertEqual(hud.radar[#hud.radar], true, 'shown in a vehicle (driver or passenger)')
    count = #hud.radar
    hud.tick()
    harness.assertEqual(#hud.radar, count, 'and not re-asserted')
    hud.setVehicle(nil)
    hud.tick()
    harness.assertEqual(hud.radar[#hud.radar], false, 'hidden again on foot')
end)

harness.test("'never' and the player's own hide choice still win over minimap-only-in-vehicle", function()
    local never = loadHud({ bridgePush = true, minimap = 'never', inVehicle = true, minimapVehicleOnly = { default = true } })
    never.tick()
    harness.assertEqual(never.radar[#never.radar], false, "'never' hides it even in a vehicle")

    local hud = loadHud({ bridgePush = true, minimap = 'always', inVehicle = true, minimapVehicleOnly = { default = true } })
    hud.tick()
    harness.assertEqual(hud.radar[#hud.radar], true, 'sanity: shown in a vehicle')
    hud.commands.minimap()
    harness.assertEqual(hud.radar[#hud.radar], false, '/minimap hides it in a vehicle')
    hud.tick()
    harness.assertEqual(hud.radar[#hud.radar], false, 'the visibility task does not undo it')
end)

harness.test('a player can switch minimap-only-in-vehicle on in /hudlayout and it survives a reconnect', function()
    local hud = loadHud({ bridgePush = true, minimap = 'always' })
    hud.tick()
    harness.assertEqual(#hud.radar, 0, 'sanity: untouched before the choice')
    saveVehicleOnly(hud, true)
    harness.assertEqual(hud.radar[#hud.radar], false, 'applies at once on confirm, on foot')

    local reloaded = loadHud({ bridgePush = true, minimap = 'always', kvp = hud.kvp })
    harness.assertTrue(configPayload(reloaded).layout.minimapVehicleOnly, 'the saved choice is seeded on load')
    reloaded.tick()
    harness.assertEqual(reloaded.radar[#reloaded.radar], false, 'and applied after a reconnect')
    reloaded.setVehicle(42)
    reloaded.tick()
    harness.assertEqual(reloaded.radar[#reloaded.radar], true, 'in a vehicle it shows')
end)

harness.test('the choice is only stored once it differs from the server default', function()
    local hud = loadHud({ bridgePush = true, minimap = 'always' })
    saveVehicleOnly(hud, false)
    local config = configPayload(loadHud({ bridgePush = true, kvp = hud.kvp }))
    harness.assertFalse(config.layout.minimapVehicleOnly, 'false stays the effective value')
    local follows = loadHud({ bridgePush = true, kvp = hud.kvp, minimapVehicleOnly = { default = true } })
    harness.assertTrue(configPayload(follows).layout.minimapVehicleOnly,
        'a player who never chose follows a later change of the server default')
end)

harness.test('/hudlayoutreset puts minimap-only-in-vehicle back to the server default', function()
    local hud = loadHud({ bridgePush = true, minimap = 'always' })
    saveVehicleOnly(hud, true)
    harness.assertEqual(hud.radar[#hud.radar], false, 'sanity: on foot with the option on')
    hud.commands.hudlayoutreset()
    harness.assertEqual(hud.radar[#hud.radar], true, 'the radar is handed back at once')
    harness.assertEqual(hud.kvp['kora_hud:layout'], nil, 'the saved layout is gone')
    local reloaded = loadHud({ bridgePush = true, kvp = hud.kvp })
    harness.assertFalse(configPayload(reloaded).layout.minimapVehicleOnly, 'and stays at the default')
end)

harness.test('allowPlayerChange = false forces the default and hides the switch', function()
    local seeded = loadHud({ bridgePush = true })
    saveVehicleOnly(seeded, true)
    harness.assertTrue(seeded.kvp['kora_hud:layout'] ~= nil, 'sanity: an earlier choice is saved')

    local locked = loadHud({ bridgePush = true, minimap = 'always', kvp = seeded.kvp,
        minimapVehicleOnly = { default = false, allowPlayerChange = false } })
    locked.tick()
    local layout = configPayload(locked).layout
    harness.assertFalse(layout.minimapVehicleOnlyAllowed, 'the editor hides the switch')
    harness.assertFalse(layout.minimapVehicleOnly, 'the saved choice is ignored')
    harness.assertEqual(#locked.radar, 0, 'so the radar stays untouched')

    saveVehicleOnly(locked, true)
    harness.assertEqual(#locked.radar, 0, 'a submitted value is ignored too')

    local lockedOn = loadHud({ bridgePush = true, minimap = 'always', inVehicle = false,
        minimapVehicleOnly = { default = true, allowPlayerChange = false } })
    lockedOn.tick()
    harness.assertEqual(lockedOn.radar[#lockedOn.radar], false, 'a forced default of true hides the radar on foot')
    saveVehicleOnly(lockedOn, false)
    lockedOn.tick()
    harness.assertEqual(lockedOn.radar[#lockedOn.radar], false, 'and a player can not opt out')
end)

-- ---------------------------------------------------------------------------
-- Unified /ui editor (client/uiregistry.lua + hud.lua integration)
-- ---------------------------------------------------------------------------

local CHAT_DEF = {
    id = 'chatInput', label = 'Chat', group = 'Chat',
    rect = { x = 0.01, y = 0.01, w = 0.25, h = 0.045 },
    hideable = false, scaleMin = 0.75, scaleMax = 1.5,
    settings = {
        { key = 'fadeSeconds', label = 'Fade after', type = 'range', min = 0, max = 60, step = 1, default = 8 },
        { key = 'feedWhenClosed', label = 'Messages while closed', type = 'toggle', default = true },
        { key = 'mode', type = 'select', options = { 'a', 'b' }, default = 'a' },
    },
}

local function lastApply(hud, id)
    for index = #hud.events, 1, -1 do
        local event = hud.events[index]
        if event.name == 'kora_hud:ui:apply' and event.args[2] == id then return event end
    end
end

local function countEvents(hud, name)
    local n = 0
    for _, event in ipairs(hud.events) do if event.name == name then n = n + 1 end end
    return n
end

harness.test('/ui, its alias and the reset command are registered next to /hudlayout', function()
    local hud = loadHud({ bridgePush = true, uiEditor = { aliases = { 'hudsettings' } } })
    harness.assertTrue(hud.commands.ui ~= nil, '/ui exists')
    harness.assertTrue(hud.commands.hudsettings ~= nil, 'the /hudsettings alias exists')
    harness.assertTrue(hud.commands.hudlayout ~= nil, '/hudlayout keeps working')
    harness.assertTrue(hud.commands.uireset ~= nil, '/uireset exists')

    local off = loadHud({ bridgePush = true, uiEditor = { enabled = false } })
    harness.assertEqual(off.commands.ui, nil, 'a disabled editor registers no /ui')
    harness.assertTrue(off.commands.hudlayout ~= nil, 'and leaves /hudlayout as it was')
    harness.assertEqual(off.exported.registerUiElement and select(1, off.exported.registerUiElement(CHAT_DEF)), false,
        'and refuses registrations')
end)

harness.test('registration is owned by the invoking resource and answered with the saved layout', function()
    local hud = loadHud({ bridgePush = true, invoker = 'kora_chat' })
    local ok = hud.exported.registerUiElement(CHAT_DEF)
    harness.assertTrue(ok, 'a valid definition registers')
    local apply = lastApply(hud, 'chatInput')
    harness.assertTrue(apply ~= nil, 'the owner is told its layout straight away')
    harness.assertEqual(apply.args[1], 'kora_chat', 'addressed to the owner')
    harness.assertEqual(apply.args[3].settings.fadeSeconds, 8, 'with schema defaults filled in')
    harness.assertEqual(apply.args[3].scale, 1, 'and the shipped scale')

    hud.setInvoker('kora_inventory')
    local taken, why = hud.exported.registerUiElement(CHAT_DEF)
    harness.assertFalse(taken, 'another resource cannot claim the same id')
    harness.assertEqual(why, 'id taken', 'and is told why')
    harness.assertFalse(hud.exported.updateUiElement('chatInput', { rect = { x = 0, y = 0, w = 0.5, h = 0.5 } }),
        'nor change its geometry')
    harness.assertFalse(hud.exported.registerUiElement({ id = 'gauges', rect = { x = 0, y = 0, w = 0.1, h = 0.1 } }),
        'built-in HUD sections cannot be registered from outside')
    harness.assertFalse(hud.exported.registerUiElement({ id = 'minimap', rect = { x = 0, y = 0, w = 0.1, h = 0.1 } }),
        'nor can the minimap')
    harness.assertFalse(hud.exported.registerUiElement({ id = 'v', rect = { x = 0, y = 0, w = 0.1, h = 0.1 } }),
        'reserved blob keys are refused')
    harness.assertFalse(hud.exported.registerUiElement({ id = 'bad id!', rect = { x = 0, y = 0, w = 0.1, h = 0.1 } }),
        'malformed ids are refused')
    harness.assertFalse(hud.exported.registerUiElement({ id = 'nobox' }), 'a definition without a rect is refused')

    hud.setInvoker(nil)
    harness.assertFalse(hud.exported.registerUiElement({ id = 'anon', rect = { x = 0, y = 0, w = 0.1, h = 0.1 } }),
        'a call with no invoking resource is refused')
end)

harness.test('per-owner and total registration limits hold', function()
    local hud = loadHud({ bridgePush = true, invoker = 'spammer' })
    local accepted = 0
    for index = 1, 20 do
        if hud.exported.registerUiElement({ id = 'el' .. index, rect = { x = 0, y = 0, w = 0.1, h = 0.1 } }) then
            accepted = accepted + 1
        end
    end
    harness.assertEqual(accepted, 12, 'one resource registers at most 12 elements')
end)

harness.test('preview reaches the owner only while editing, re-validated', function()
    local hud = loadHud({ bridgePush = true, invoker = 'kora_chat' })
    hud.exported.registerUiElement(CHAT_DEF)
    local before = countEvents(hud, 'kora_hud:ui:apply')

    hud.callbacks['kora_hud:uiPreview']({ elements = { chatInput = { x = 0.2, y = 0.1 } } }, function() end)
    harness.assertEqual(countEvents(hud, 'kora_hud:ui:apply'), before, 'nothing is previewed with the editor closed')

    hud.commands.ui()
    harness.assertTrue(hud.contains('kora_hud:uiElements'), 'opening sends the element list')
    harness.assertTrue(countEvents(hud, 'kora_hud:ui:editing') >= 1, 'and tells owners the editor opened')
    hud.callbacks['kora_hud:uiPreview']({ elements = {
        chatInput = { x = 7, y = -0.3, scale = 9, hidden = true, settings = { fadeSeconds = 12.4, feedWhenClosed = 'yes', mode = 'zzz', extra = 1 } },
        unknown = { x = 0.1, y = 0.1 },
    } }, function() end)
    local apply = lastApply(hud, 'chatInput')
    harness.assertEqual(apply.args[4], 'preview', 'the preview is marked as one')
    local layout = apply.args[3]
    harness.assertEqual(layout.x, 1, 'offsets are clamped')
    harness.assertEqual(layout.scale, 1.5, 'scale is clamped into the element range')
    harness.assertFalse(layout.hidden, 'a non-hideable element is never hidden')
    harness.assertEqual(layout.settings.fadeSeconds, 12, 'range values are stepped')
    harness.assertEqual(layout.settings.feedWhenClosed, true, 'a non-boolean toggle falls back to its default')
    harness.assertEqual(layout.settings.mode, 'a', 'an unknown select value falls back to its default')
    harness.assertEqual(layout.settings.extra, nil, 'unknown keys never reach the owner')
    harness.assertEqual(lastApply(hud, 'unknown'), nil, 'unregistered ids are ignored')
end)

harness.test('save persists hidden and settings; cancel reverts owners to the saved layout', function()
    local hud = loadHud({ bridgePush = true, invoker = 'kora_chat' })
    hud.exported.registerUiElement(CHAT_DEF)

    hud.commands.ui()
    hud.callbacks['kora_hud:finishLayout']({
        confirmed = true,
        offsets = { chatInput = { x = 0.1, y = 0.2 }, gauges = { x = 0.1, y = -0.1 } },
        hidden = { status = true, chatInput = true, gauges = 'yes' },
        settings = { chatInput = { fadeSeconds = 20, bogus = 3 }, gauges = { anything = 1 } },
    }, function() end)
    harness.assertFalse(hud.nuiFocus().mouse, 'save releases focus')
    local saved = lastApply(hud, 'chatInput').args[3]
    harness.assertEqual(saved.x, 0.1, 'the owner gets the saved offset')
    harness.assertEqual(saved.settings.fadeSeconds, 20, 'and its saved setting')

    local reloaded = loadHud({ bridgePush = true, kvp = hud.kvp, invoker = 'kora_chat' })
    reloaded.exported.registerUiElement(CHAT_DEF)
    local config = configPayload(reloaded)
    harness.assertTrue(config.layout.hidden.status, 'a hidden HUD section survives a reconnect')
    harness.assertEqual(config.layout.hidden.gauges, nil, 'hidden must be exactly true')
    harness.assertEqual(config.layout.hidden.chatInput, nil, 'a non-hideable element cannot be stored hidden')
    harness.assertTrue(config.layout.editor.enabled, 'the page is told the editor is on')
    local blob = reloaded.kvp['kora_hud:layout']
    harness.assertEqual(json.decode(blob).v, 2, 'the blob is versioned')
    harness.assertEqual(json.decode(blob).chatInput.settings.bogus, nil, 'unknown settings are not stored')
    harness.assertEqual(json.decode(blob).gauges.settings, nil, 'unknown gauge settings are not stored')
    harness.assertEqual(lastApply(reloaded, 'chatInput').args[3].settings.fadeSeconds, 20,
        'a re-registering owner gets its saved settings back')

    reloaded.commands.ui()
    reloaded.callbacks['kora_hud:uiPreview']({ elements = { chatInput = { x = 0.5, y = 0.5 } } }, function() end)
    reloaded.callbacks['kora_hud:finishLayout']({ confirmed = false }, function() end)
    harness.assertEqual(lastApply(reloaded, 'chatInput').args[3].x, 0.1, 'cancel puts the owner back on its saved layout')
end)

harness.test('the gauge shape is a validated built-in setting with a configurable default', function()
    local hud = loadHud({ bridgePush = true, gaugeShape = 'hexagon' })
    harness.assertEqual(configPayload(hud).gaugeShape, 'hexagon', 'Config.hud.gaugeShape reaches the page')

    hud.commands.ui()
    hud.callbacks['kora_hud:finishLayout']({ confirmed = true, settings = { gauges = { shape = 'triangle', extra = 1 } } },
        function() end)
    local reloaded = loadHud({ bridgePush = true, kvp = hud.kvp })
    local settings = configPayload(reloaded).layout.settings
    harness.assertEqual(settings.gauges.shape, 'triangle', 'a chosen shape survives a reconnect')
    harness.assertEqual(settings.gauges.extra, nil, 'unknown gauge settings are dropped')

    reloaded.commands.ui()
    reloaded.callbacks['kora_hud:finishLayout']({ confirmed = true, settings = { gauges = { shape = 'star' } } },
        function() end)
    harness.assertEqual(json.decode(reloaded.kvp['kora_hud:layout']).gauges, nil, 'an unknown shape is not stored')

    harness.assertEqual(configPayload(loadHud({ bridgePush = true, gaugeShape = 'nonsense' })).gaugeShape, 'circle',
        'an invalid configured default falls back to circle')
    harness.assertEqual(configPayload(loadHud({ bridgePush = true })).gaugeShape, 'circle', 'circle when unset')
end)

harness.test('a saved element whose owner is not running is kept on save', function()
    local hud = loadHud({ bridgePush = true, invoker = 'kora_inventory' })
    hud.exported.registerUiElement({ id = 'inventory', rect = { x = 0.3, y = 0.2, w = 0.3, h = 0.6 },
        settings = { { key = 'playerSide', type = 'select', options = { 'left', 'right' }, default = 'left' } } })
    hud.commands.ui()
    hud.callbacks['kora_hud:finishLayout']({ confirmed = true, offsets = { inventory = { x = -0.2, y = 0 } },
        settings = { inventory = { playerSide = 'right' } } }, function() end)

    -- Next session: kora_inventory has not started yet when the player saves.
    local later = loadHud({ bridgePush = true, kvp = hud.kvp })
    later.commands.ui()
    later.callbacks['kora_hud:finishLayout']({ confirmed = true, offsets = { gauges = { x = 0.1, y = 0 } } }, function() end)
    local blob = json.decode(later.kvp['kora_hud:layout'])
    harness.assertEqual(blob.inventory.x, -0.2, 'the offline element keeps its position')
    harness.assertEqual(blob.inventory.settings.playerSide, 'right', 'and its settings')
end)

harness.test('/uireset wipes the layout and resets every owner', function()
    local hud = loadHud({ bridgePush = true, invoker = 'kora_chat' })
    hud.exported.registerUiElement(CHAT_DEF)
    hud.commands.ui()
    hud.callbacks['kora_hud:finishLayout']({ confirmed = true, offsets = { chatInput = { x = 0.3, y = 0.3 } } }, function() end)
    hud.commands.uireset()
    harness.assertEqual(hud.kvp['kora_hud:layout'], nil, 'the KVP is deleted')
    local apply = lastApply(hud, 'chatInput')
    harness.assertEqual(apply.args[4], 'reset', 'owners are told it was a reset')
    harness.assertEqual(apply.args[3].x, 0, 'and get the default layout')
end)

harness.test('a stopped owner leaves the registry', function()
    local hud = loadHud({ bridgePush = true, invoker = 'kora_chat' })
    hud.exported.registerUiElement(CHAT_DEF)
    harness.assertTrue(HudUi.get('chatInput') ~= nil, 'registered')
    hud.fire('onClientResourceStop', 'kora_chat')
    harness.assertEqual(HudUi.get('chatInput'), nil, 'dropped when its owner stops')
end)

harness.test('an oversized layout is refused rather than stored', function()
    local hud = loadHud({ bridgePush = true })
    hud.commands.ui()
    hud.callbacks['kora_hud:finishLayout']({ confirmed = true, offsets = { gauges = { x = 0.1, y = 0 } } }, function() end)
    local before = hud.kvp['kora_hud:layout']
    -- The mock json encoder returns short tokens, so emulate an oversized
    -- encode for this one write.
    local encode = json.encode
    json.encode = function() return string.rep('x', 20000) end
    hud.commands.ui()
    hud.callbacks['kora_hud:finishLayout']({ confirmed = true, offsets = { gauges = { x = 0.2, y = 0 } } }, function() end)
    json.encode = encode
    harness.assertEqual(hud.kvp['kora_hud:layout'], before, 'the previous layout is kept')
    harness.assertTrue(#hud.notices > 0, 'and the player is told')
end)

harness.report('nui')
