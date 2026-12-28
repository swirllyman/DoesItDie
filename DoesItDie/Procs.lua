-- Procs and poisons (issue #49; Marker tab, "Procs and poisons", off by default): DoTs that no cast of yours
-- announces, drawn from their real aura by the game itself.
--
-- Forever hides enemy auras from addon code in combat, but Blizzard's AuraContainer (CustomAuraContainerTemplate)
-- can still show one: a slot (AddAuraSlot, "HARMFUL|PLAYER", filtered by the debuff's spell IDs) is a button the
-- game shows only while that debuff of yours is on the unit, and fills its bindings itself: a duration bar that
-- drains with the real time left and an application (stack) bar. Our code never reads the aura and can't read the
-- slot back (verified with the /did native probe, 2026-11-23, druid: every value secret, hooks refused, regions
-- unmeasurable, the button forbidden in combat). So each slot is drawn as a strip on the health bar:
--   * it starts where DoesItDie's own marker ends (a plain StatusBar's fill: max = max health, value = the total
--     of the DoTs the addon tracks, party DoTs included). Pinning a strip to the end of another slot's strip
--     doesn't work (it never showed in the probe), so a second spec starts after the first one's whole size.
--   * it ends at start + the DoT's whole damage (another plain StatusBar's fill), so with the duration bar inside
--     it, the visible part is damage x the time left (x stacks / 5 for stacking ones). It's drawn in the marker's
--     look, as one more per-DoT segment (fill texture, color mode, opacity, outline; plate* on nameplates), and
--     made again when those settings change.
--   * a kill icon sits on the strip's end, inside a clip frame that starts where the green health ends: it shows
--     only once the strip ends past the green, i.e. when DoTs + this proc kill. The portrait's kill icon and the
--     marker's number can't include procs (Lua can't read them).
-- Sizes come from the spell's tooltip (English patterns only; other clients log once and draw nothing). Spells:
-- Deadly Poison (rogue, stacks), Explosive Trap and Flamestrike's burn (area DoTs the tracking ignores), and
-- Devouring Plague copies spread by Devouring Contagion (stepping aside where the tracking has its own Plague).
-- Debuff IDs are Classic's; unverified on Forever except where noted. `/did procs test` adds a spec for one of your
-- own DoTs (drawn after the marker, so counted twice) to see the strips without these spells.
local ADDON_NAME, ns = ...
local T = ns.locale.T

local MAX_STACKS = 5
local FEED_SECONDS = 0.1
local LAYER_SECONDS = 1
local WHITE = "Interface\\Buttons\\WHITE8X8"
local TEXTURE_DIR = "Interface\\AddOns\\" .. ADDON_NAME .. "\\Textures\\"
local FALLBACK_ICON = "Interface\\TargetingFrame\\UI-RaidTargetingIcon_8"

-- castIDs: the spells you cast (or coat with), lowest rank first, whose tooltip gives the size. ids: the debuffs.
local SPECS = {
    { key = "deadlyPoison", class = "ROGUE", school = 8, stacked = true,
        ids = { 2818, 2819, 11353, 11354, 25349 }, castIDs = { 2823, 2824, 11355, 11356, 25351 } },
    { key = "explosiveTrap", class = "HUNTER", school = 4,
        ids = { 13812, 14314, 14315 }, castIDs = { 13813, 14316, 14317 } },
    { key = "flamestrike", class = "MAGE", school = 4,
        ids = { 2120, 2121, 8422, 8423, 10215, 10216 }, castIDs = { 2120, 2121, 8422, 8423, 10215, 10216 } },
    -- Undead priests and every priest with the racial override or the talent; the tracking draws your own casts.
    { key = "devouringPlague", class = "PRIEST", school = 32, stepAside = true,
        ids = { 2944, 19276, 19277, 19278, 19279, 19280 }, castIDs = { 2944, 19276, 19277, 19278, 19279, 19280 } },
}
-- /did procs test: one of your own DoTs, drawn as if it were a proc.
local TEST_SPECS = {
    DRUID = { key = "test", school = 64, ids = { 8921, 8924, 8925, 8926, 8927, 8928, 8929, 9833, 9834, 9835 } },
    WARLOCK = { key = "test", school = 32, ids = { 172, 6222, 6223, 7648, 11671, 11672, 25311 } },
    PRIEST = { key = "test", school = 32, ids = { 589, 594, 970, 992, 2767, 10892, 10893, 10894 } },
    HUNTER = { key = "test", school = 8, ids = { 1978, 13549, 13550, 13551, 13552, 13553, 13554, 13555, 25295 } },
    WARRIOR = { key = "test", school = 1, ids = { 772, 6546, 6547, 6548, 11572, 11573, 11574 } },
    MAGE = { key = "test", school = 4, ids = { 133, 143, 145, 3140, 8400, 8401, 8402, 10148, 10149, 10150, 10151, 25306 } },
    SHAMAN = { key = "test", school = 4, ids = { 8050, 8052, 8053, 10447, 10448, 29228 } },
    ROGUE = { key = "test", school = 1, ids = { 1943, 8639, 8640, 11273, 11274, 11275 } },
    PALADIN = { key = "test", school = 2, ids = { 20116, 20922, 20923, 20924 } }, -- Consecration
}
for _, spec in pairs(TEST_SPECS) do spec.castIDs, spec.test = spec.ids, true end

local procs = {}
ns.procs = procs
local active = {} -- the specs drawn right now (your class, a known rank), in drawing order
local testing = false
local hosts = {} -- [health bar] = host; host: { kind, bar, parent, container, offset, slots, unit, enabled }
local signature -- of `active`: hosts are made again when it changes
local frame = CreateFrame("Frame")

local function isSecret(v)
    if type(issecretvalue) ~= "function" then return false end
    local ok, r = pcall(issecretvalue, v)
    return ok and r or false
end

local function readable(fn, ...)
    if type(fn) ~= "function" then return nil end
    local ok, v = pcall(fn, ...)
    if ok and not isSecret(v) then return v end
end

local function trace(msg)
    if ns.trace then ns.trace("PROCS " .. msg) end
end

local function errText(err)
    if isSecret(err) or type(err) ~= "string" then return "restricted" end
    return (err:gsub("^.-:%d+: ", ""):sub(1, 90))
end

local newFrame = ns.newAnchoredFrame

local function markOwn(frame)
    if not frame then return end
    ns.ownFrames = ns.ownFrames or setmetatable({}, { __mode = "k" })
    ns.ownFrames[frame] = true
end

local function plainBar(parent)
    local bar = newFrame("StatusBar", parent)
    bar:SetStatusBarTexture(WHITE)
    bar:SetStatusBarColor(0, 0, 0, 0)
    bar:SetMinMaxValues(0, 1)
    bar:SetValue(0)
    markOwn(bar)
    return bar
end

local function known(id)
    if type(IsPlayerSpell) == "function" then return readable(IsPlayerSpell, id) == true end
    return readable(IsSpellKnown, id) == true
end

---------------------------------------------------------------------------
-- Sizes
---------------------------------------------------------------------------

-- The DoT part of a tooltip: the last "<n> ... damage over <s> sec" ("for 24 Nature damage over 12 sec", "330
-- additional Fire damage over 20 sec", "an additional 332 Fire damage over 8 sec"). English only.
function procs.parseDotPart(text)
    if type(text) ~= "string" or isSecret(text) then return nil end
    local damage
    for number in text:gmatch("(%d[%d,]*)[%a%s]-damage over %d+ sec") do
        damage = tonumber((number:gsub(",", "")))
    end
    return damage
end

-- The rank whose tooltip sizes the spec: the one you last cast (or coated with), else your highest known.
local function rankOf(spec)
    local last = ns.db and ns.db.procRanks and ns.db.procRanks[spec.key]
    if last then
        for _, id in ipairs(spec.castIDs) do if id == last then return id end end
    end
    for i = #spec.castIDs, 1, -1 do
        if known(spec.castIDs[i]) then return spec.castIDs[i] end
    end
end

local unreadLogged = {}
local function sizeOf(spec)
    local id = rankOf(spec)
    if not id then return nil end
    local text = readable(C_Spell and C_Spell.GetSpellDescription, id)
    local damage = procs.parseDotPart(text)
    if not damage and text and text ~= "" and not unreadLogged[id] then
        unreadLogged[id] = true
        trace(string.format("%s: tooltip of %d not read: \"%s\"", spec.key, id, text:sub(1, 120)))
    end
    return damage, id
end

---------------------------------------------------------------------------
-- Hosts and slots
---------------------------------------------------------------------------

-- The marker's look, per host: the target frame's settings, or the nameplates' (plate*). Each strip is drawn like
-- one of the marker's per-DoT segments: full height, the same fill texture, color mode, opacity and outline.
local LOOK_KEYS = {
    target = { fill = "fillTexture", color = "fillColor", opacity = "fillOpacity", mode = "dotColors",
        outline = "outlineStyle", dash = "dashLength", thickness = "outlineThickness", outlineColor = "outlineColor",
        outlineOpacity = "outlineOpacity", icon = "skullIcon" },
    plate = { fill = "plateFillTexture", color = "plateFillColor", opacity = "plateFillOpacity", mode = "plateDotColors",
        outline = "plateOutlineStyle", dash = "plateDashLength", thickness = "plateOutlineThickness",
        outlineColor = "plateOutlineColor", outlineOpacity = "plateOutlineOpacity", icon = "plateIcon" },
}

local function lookOf(kind)
    local keys, db, look = LOOK_KEYS[kind], ns.db or {}, {}
    for name, key in pairs(keys) do look[name] = db[key] end
    return look
end

-- A string that changes whenever a setting the strips are drawn with does: the hosts are made again then.
local function lookSignature()
    local parts = {}
    for _, kind in ipairs({ "target", "plate" }) do
        local look = lookOf(kind)
        for _, name in ipairs({ "fill", "color", "opacity", "mode", "outline", "dash", "thickness", "outlineColor",
            "outlineOpacity", "icon" }) do
            parts[#parts + 1] = tostring(look[name])
        end
    end
    parts[#parts + 1] = tostring(ns.db and ns.db.partyDotColor)
    return table.concat(parts, ";")
end

local function iconPath(look)
    for _, icon in ipairs(ns.lists and ns.lists.icons or {}) do
        if icon.id == look.icon then return icon.path end
    end
    return FALLBACK_ICON
end

local function fillRGBA(spec, look)
    local alpha = (tonumber(look.opacity) or 100) / 100
    if look.mode == "single" and ns.colorOf then
        local r, g, b = ns.colorOf(look.color)
        return r, g, b, alpha
    end
    if ns.dotColor then
        local name = spec.name or readable(C_Spell and C_Spell.GetSpellName, spec.castIDs[1]) or spec.key
        local ok, c = pcall(ns.dotColor, { name = name, school = spec.school }, look.mode)
        if ok and c then return c[1], c[2], c[3], alpha end
    end
    return 1, 1, 1, alpha
end

local function styleFill(texture, spec, look)
    -- As the marker's segments: the style's texture, flat when it has none (or fades in).
    local style = ns.findById and ns.lists and ns.findById(ns.lists.fills, look.fill)
    local path = (style and style.path and not style.gradient) and style.path or WHITE
    local tiled = style and style.tiled or false
    texture:SetTexture(path, tiled and "REPEAT" or nil, tiled and "REPEAT" or nil)
    texture:SetHorizTile(tiled)
    texture:SetVertTile(tiled)
    texture:SetVertexColor(fillRGBA(spec, look))
end

-- An outline around the strip, from the strip's start to the drained fill's end.
local function addOutline(parent, button, fillEnd, look)
    if look.outline == "none" then return end
    local thickness = tonumber(look.thickness) or 1
    local r, g, b = 1, 1, 1
    if ns.colorOf then r, g, b = ns.colorOf(look.outlineColor) end
    local a = (tonumber(look.outlineOpacity) or 100) / 100
    local function edge(horizontal)
        local t = parent:CreateTexture(nil, "OVERLAY")
        if look.outline == "dashed" then
            t:SetTexture(TEXTURE_DIR .. (horizontal and "DashH" or "DashV") .. tostring(look.dash or 4), "REPEAT", "REPEAT")
            t:SetHorizTile(horizontal)
            t:SetVertTile(not horizontal)
        else
            t:SetTexture(WHITE)
        end
        t:SetVertexColor(r, g, b, a)
        if horizontal then t:SetHeight(thickness) else t:SetWidth(thickness) end
        return t
    end
    local top, bottom, left, right = edge(true), edge(true), edge(false), edge(false)
    top:SetPoint("TOPLEFT", button, "TOPLEFT")
    top:SetPoint("TOPRIGHT", fillEnd, "TOPRIGHT")
    bottom:SetPoint("BOTTOMLEFT", button, "BOTTOMLEFT")
    bottom:SetPoint("BOTTOMRIGHT", fillEnd, "BOTTOMRIGHT")
    left:SetPoint("TOPLEFT", button, "TOPLEFT")
    left:SetPoint("BOTTOMLEFT", button, "BOTTOMLEFT")
    right:SetPoint("TOPRIGHT", fillEnd, "TOPRIGHT")
    right:SetPoint("BOTTOMRIGHT", fillEnd, "BOTTOMRIGHT")
end

local function initSlot(host, slot, button)
    local look = lookOf(host.kind)
    button:ClearAllPoints()
    button:SetPoint("TOPLEFT", slot.start:GetStatusBarTexture(), "TOPRIGHT")
    button:SetPoint("BOTTOMRIGHT", slot.scale:GetStatusBarTexture(), "BOTTOMRIGHT")
    local clip = newFrame("Frame", button)
    clip:SetClipsChildren(true)
    clip:SetAllPoints(host.bar)
    -- The game drains this bar with the time left; its own fill is invisible, our textures follow its end.
    local timer = newFrame("StatusBar", clip)
    timer:SetStatusBarTexture(WHITE)
    timer:SetStatusBarColor(0, 0, 0, 0)
    timer:SetMinMaxValues(0, 1)
    timer:SetValue(0)
    if slot.spec.stacked then
        -- An invisible bar filling with the stacks; the timer is as wide as that fill.
        local stacks = newFrame("StatusBar", clip)
        stacks:SetStatusBarTexture(WHITE)
        stacks:SetStatusBarColor(0, 0, 0, 0)
        stacks:SetMinMaxValues(0, MAX_STACKS)
        stacks:SetValue(0)
        stacks:SetAllPoints(button)
        timer:SetPoint("TOPLEFT", button, "TOPLEFT")
        timer:SetPoint("BOTTOMRIGHT", stacks:GetStatusBarTexture(), "BOTTOMRIGHT")
        button:SetApplicationBar(stacks, { minApplications = 0, maxApplications = MAX_STACKS })
    else
        timer:SetAllPoints(button)
    end
    button:SetDurationBar(timer, { direction = Enum.StatusBarTimerDirection.RemainingTime })
    local fillEnd = timer:GetStatusBarTexture()
    local fill = clip:CreateTexture(nil, "ARTWORK")
    fill:SetPoint("TOPLEFT", button, "TOPLEFT")
    fill:SetPoint("BOTTOMRIGHT", fillEnd, "BOTTOMRIGHT")
    styleFill(fill, slot.spec, look)
    addOutline(clip, button, fillEnd, look)
    -- The kill icon: on the strip's end, inside a clip from where the green ends to just past the bar.
    local size = host.iconSize
    local killClip = CreateFrame("Frame", nil, button)
    killClip:SetClipsChildren(true)
    killClip:SetPoint("TOPLEFT", host.bar:GetStatusBarTexture(), "TOPRIGHT", 0, size)
    killClip:SetPoint("BOTTOMRIGHT", host.bar, "BOTTOMRIGHT", size, -size)
    local icon = killClip:CreateTexture(nil, "OVERLAY")
    icon:SetTexture(iconPath(look))
    icon:SetSize(size, size)
    icon:SetPoint("CENTER", fillEnd, "RIGHT")
    slot.ready = true
end

local function makeHost(kind, bar, parent, strata, level)
    local host = { kind = kind, bar = bar, parent = parent, slots = {} }
    local barHeight = readable(bar.GetHeight, bar)
    host.iconSize = math.max(10, math.min(20, (type(barHeight) == "number" and barHeight or 12) + 4))
    local ok, err = pcall(function()
        local container = CreateFrame("AuraContainer", nil, parent, "CustomAuraContainerTemplate")
        host.container = container
        markOwn(container)
        container:SetSize(1, 1)
        -- Where it sits doesn't matter (the slots are placed on the bar themselves), and it can't be anchored to a
        -- bar with a forbidden layout aspect (see ns.newAnchoredFrame): then its parent does.
        if not pcall(container.SetPoint, container, "BOTTOMLEFT", bar, "TOPLEFT", 0, 4) then
            container:SetPoint("BOTTOMLEFT", parent, "TOPLEFT", 0, 4)
        end
        -- Before the slots: their frames are made as its children and keep its strata and level.
        container:SetFrameStrata(strata)
        container:SetFrameLevel(level)
    end)
    if not ok then
        trace(kind .. " container failed: " .. errText(err))
        return nil
    end
    host.offset = plainBar(parent)
    host.offset:SetAllPoints(bar)
    local start = host.offset
    local made = {}
    for i, spec in ipairs(active) do
        local slot = { spec = spec, start = start }
        slot.scale = plainBar(parent)
        slot.scale:SetPoint("TOPLEFT", start:GetStatusBarTexture(), "TOPRIGHT")
        slot.scale:SetPoint("BOTTOMLEFT", start:GetStatusBarTexture(), "BOTTOMRIGHT")
        slot.scale:SetWidth(100)
        local ids = {}
        for _, id in ipairs(spec.ids) do ids[id] = true end
        local added, addErr = pcall(host.container.AddAuraSlot, host.container, "DoesItDieProc" .. i, "HARMFUL|PLAYER", {
            candidateFilters = { includeSpellIDs = ids },
            initializeFrame = function(button)
                local initOk, initErr = pcall(initSlot, host, slot, button)
                if not initOk then slot.error = errText(initErr) end
            end,
        })
        if added and slot.ready then
            host.slots[#host.slots + 1] = slot
            -- The next spec starts after this one's whole size (where this strip ends can't be anchored to).
            local after = plainBar(parent)
            after:SetPoint("TOPLEFT", start:GetStatusBarTexture(), "TOPRIGHT")
            after:SetPoint("BOTTOMLEFT", start:GetStatusBarTexture(), "BOTTOMRIGHT")
            after:SetWidth(100)
            slot.after, start = after, after
            made[#made + 1] = spec.key .. " ok"
        else
            made[#made + 1] = spec.key .. " failed: " .. (added and tostring(slot.error) or errText(addErr))
        end
    end
    trace(string.format("%s set up on %s: %s", kind, tostring(readable(bar.GetDebugName, bar) or "?"),
        table.concat(made, ", ")))
    return host
end

local function setEnabled(host, unit)
    if unit then
        if host.unit ~= unit then pcall(host.container.SetUnit, host.container, unit) end
        if not host.enabled then
            pcall(host.container.SetEnabled, host.container, true)
            pcall(host.container.Show, host.container)
        end
        host.unit, host.enabled = unit, true
    elseif host.enabled then
        pcall(host.container.SetEnabled, host.container, false)
        pcall(host.container.Hide, host.container)
        host.unit, host.enabled = nil, false
    end
end

local function dropAll()
    for _, host in pairs(hosts) do
        if host then
            setEnabled(host, nil)
            pcall(host.offset.Hide, host.offset)
            for _, slot in ipairs(host.slots) do
                pcall(slot.scale.Hide, slot.scale)
                pcall(slot.after.Hide, slot.after)
            end
        end
    end
    wipe(hosts)
end

local function apiReady()
    if C_AddOns and type(C_AddOns.LoadAddOn) == "function" then
        if readable(C_AddOns.IsAddOnLoaded, "Blizzard_AuraContainer") ~= true then
            pcall(C_AddOns.LoadAddOn, "Blizzard_AuraContainer")
        end
    end
    if C_XMLUtil and type(C_XMLUtil.GetTemplateInfo) == "function" then
        local ok, info = pcall(C_XMLUtil.GetTemplateInfo, "CustomAuraContainerTemplate")
        if ok and info == nil then return false end
    end
    return Enum ~= nil and Enum.StatusBarTimerDirection ~= nil
end

-- Which specs to draw: the option on, the API there, your class and a known rank. The size is read afterwards
-- (refreshSizes); until it's readable the spec draws as 0.
local apiMissingLogged = false
local function chooseSpecs()
    wipe(active)
    local db = ns.db
    if not db or not db.nativeProcs then return end
    if not apiReady() then
        if not apiMissingLogged then
            apiMissingLogged = true
            trace("Blizzard's aura container isn't there: nothing drawn")
        end
        return
    end
    local _, class = UnitClass("player")
    for _, spec in ipairs(SPECS) do
        if spec.class == class and rankOf(spec) then active[#active + 1] = spec end
    end
    if testing and TEST_SPECS[class] then active[#active + 1] = TEST_SPECS[class] end
end

---------------------------------------------------------------------------
-- Where the hosts go, and feeding them
---------------------------------------------------------------------------

local function targetLayer()
    local strata, level = ns.display and ns.display.layer and ns.display.layer()
    if type(strata) ~= "string" then strata, level = "MEDIUM", 1000 end
    return strata, (level or 1000) + 20
end

local function attachTarget()
    local bar = ns.display and ns.display.healthBar and ns.display.healthBar()
    local host = bar and hosts[bar]
    for key, other in pairs(hosts) do
        if other and other.kind == "target" and other ~= host then setEnabled(other, nil) end
    end
    if not bar or not UnitExists("target") then
        if host then setEnabled(host, nil) end
        return
    end
    if host == nil then
        local strata, level = targetLayer()
        host = makeHost("target", bar, (ns.frameRoot and ns.frameRoot(bar, "target")) or TargetFrame or UIParent,
            strata, level) or false
        hosts[bar] = host
    end
    if host then setEnabled(host, "target") end
end

local function attachPlate(token)
    local plate = C_NamePlate and C_NamePlate.GetNamePlateForUnit(token)
    if not plate or not ns.plateHealthBar then return end
    if readable(UnitCanAttack, "player", token) == false then return end
    local bar, parent = ns.plateHealthBar(plate, token)
    if not bar then return end
    local host = hosts[bar]
    if host == nil then
        local strata = readable(bar.GetFrameStrata, bar)
        local level = readable(bar.GetFrameLevel, bar)
        host = makeHost("plate", bar, parent or plate, type(strata) == "string" and strata or "MEDIUM",
            (type(level) == "number" and level or 1) + 10) or false
        hosts[bar] = host
    end
    if host then
        -- A recycled plate frame may still follow the mob it showed before.
        for _, other in pairs(hosts) do
            if other and other ~= host and other.kind == "plate" and other.unit == token then setEnabled(other, nil) end
        end
        setEnabled(host, token)
    end
end

local function detachPlate(token)
    for _, host in pairs(hosts) do
        if host and host.kind == "plate" and host.unit == token then setEnabled(host, nil) end
    end
end

local function attachAll()
    attachTarget()
    for i = 1, 40 do
        local token = "nameplate" .. i
        if UnitExists(token) then attachPlate(token) end
    end
end

local function rebuild()
    dropAll()
    chooseSpecs()
    local keys = {}
    for _, spec in ipairs(active) do keys[#keys + 1] = spec.key end
    signature = table.concat(keys, ",")
    if #active > 0 then
        trace("drawing " .. signature)
        attachAll()
    end
end

local function feed(host)
    local unit = host.unit
    local ok, list, total = pcall(ns.dotBreakdownForUnit, unit)
    if not ok then return end
    local maxHealth = UnitHealthMax(unit) -- secret on enemies: only StatusBars use it
    local width = readable(host.bar.GetWidth, host.bar)
    local hasName = {}
    for _, entry in ipairs(list or {}) do
        if entry.name and not entry.remote then hasName[entry.name] = true end
    end
    pcall(host.offset.SetMinMaxValues, host.offset, 0, maxHealth)
    pcall(host.offset.SetValue, host.offset, total or 0)
    for _, slot in ipairs(host.slots) do
        local spec = slot.spec
        local size = spec.size or 0
        if spec.stepAside and spec.name and hasName[spec.name] then size = 0 end
        -- The stack bar scales the strip by stacks / 5: the scale is five applications long.
        local scaled = spec.stacked and size * MAX_STACKS or size
        for _, bar in ipairs({ slot.scale, slot.after }) do
            pcall(bar.SetMinMaxValues, bar, 0, maxHealth)
            if type(width) == "number" and width > 0 then pcall(bar.SetWidth, bar, width) end
        end
        pcall(slot.scale.SetValue, slot.scale, scaled)
        pcall(slot.after.SetValue, slot.after, scaled)
    end
end

-- Sizes from the tooltips (they change with ranks and gear-free spell text), asked once a second.
local function refreshSizes()
    for _, spec in ipairs(active) do
        local size, id = sizeOf(spec)
        if size ~= spec.size then
            spec.size = size
            trace(string.format("%s: %s damage per application (from %s)", spec.key, tostring(size), tostring(id)))
        end
        if spec.stepAside then spec.name = readable(C_Spell and C_Spell.GetSpellName, spec.castIDs[1]) end
    end
end

local feedElapsed, layerElapsed, lastEnabled, lastLook = 0, LAYER_SECONDS, nil, nil
frame:SetScript("OnUpdate", function(_, elapsed)
    local db = ns.db
    if not db then return end
    local enabled = db.nativeProcs == true
    if enabled ~= lastEnabled then
        lastEnabled = enabled
        rebuild()
    end
    if #active == 0 then return end
    layerElapsed = layerElapsed + elapsed
    if layerElapsed >= LAYER_SECONDS then
        layerElapsed = 0
        local look = lookSignature()
        if look ~= lastLook then
            if lastLook then rebuild() end
            lastLook = look
        end
        refreshSizes()
        -- The target frame host follows the marker's layer, and steps aside under the world map as it does.
        local bar = ns.display and ns.display.healthBar and ns.display.healthBar()
        local host = bar and hosts[bar]
        if host and host.enabled then
            local strata, level = targetLayer()
            pcall(host.container.SetFrameStrata, host.container, strata)
            pcall(host.container.SetFrameLevel, host.container, level)
            local covered = ns.display.coveredByWorldMap and ns.display.coveredByWorldMap()
            pcall(host.container.SetAlpha, host.container, covered and 0 or 1)
        end
    end
    feedElapsed = feedElapsed + elapsed
    if feedElapsed < FEED_SECONDS then return end
    feedElapsed = 0
    for _, host in pairs(hosts) do
        if host and host.enabled then
            local ok, err = pcall(feed, host)
            if not ok and not host.feedLogged then
                host.feedLogged = true
                trace(host.kind .. " feed failed: " .. errText(err))
            end
        end
    end
end)

frame:SetScript("OnEvent", function(_, event, ...)
    if event == "UNIT_SPELLCAST_SUCCEEDED" then
        local unit, _, spellID = ...
        if unit ~= "player" or isSecret(spellID) then return end
        -- The rank you cast (or coated with) sizes its spec from now on. Poisons are item spells, not known
        -- ones: their spec only starts with your first coating.
        local changed = false
        for _, spec in ipairs(SPECS) do
            for _, id in ipairs(spec.castIDs) do
                if id == spellID and ns.db then
                    ns.db.procRanks = ns.db.procRanks or {}
                    if ns.db.procRanks[spec.key] ~= spellID then changed = true end
                    ns.db.procRanks[spec.key] = spellID
                end
            end
        end
        if changed and lastEnabled then
            local before = signature
            chooseSpecs()
            local keys = {}
            for _, spec in ipairs(active) do keys[#keys + 1] = spec.key end
            if table.concat(keys, ",") ~= before then rebuild() end
        end
        return
    end
    if #active == 0 then
        if event == "SPELLS_CHANGED" and lastEnabled then rebuild() end
        return
    end
    if event == "PLAYER_TARGET_CHANGED" then
        attachTarget()
    elseif event == "NAME_PLATE_UNIT_ADDED" then
        local token = ...
        if type(token) == "string" and not isSecret(token) then attachPlate(token) end
        attachTarget() -- the target frame's bar can come up late
    elseif event == "NAME_PLATE_UNIT_REMOVED" then
        local token = ...
        if type(token) == "string" and not isSecret(token) then detachPlate(token) end
    elseif event == "SPELLS_CHANGED" then
        local before = signature
        chooseSpecs()
        local keys = {}
        for _, spec in ipairs(active) do keys[#keys + 1] = spec.key end
        if table.concat(keys, ",") ~= before then rebuild() end
    end
end)
frame:RegisterEvent("PLAYER_TARGET_CHANGED")
frame:RegisterEvent("NAME_PLATE_UNIT_ADDED")
frame:RegisterEvent("NAME_PLATE_UNIT_REMOVED")
frame:RegisterEvent("SPELLS_CHANGED")
frame:RegisterUnitEvent("UNIT_SPELLCAST_SUCCEEDED", "player")

-- /did procs [test]
function procs.command(arg)
    local db = ns.db
    arg = strlower(strtrim(arg or ""))
    if arg == "test" then
        testing = not testing
        if testing then db.nativeProcs = true end
        rebuild()
        local _, class = UnitClass("player")
        if testing and TEST_SPECS[class] then
            ns.print(T("Procs test ON: one of your own DoTs is drawn from its aura after the marker (so it's counted twice). /did procs test again turns it off."))
        elseif testing then
            ns.print(T("Procs test: no test DoT for your class."))
        else
            ns.print(T("Procs test OFF."))
        end
    else
        local names = {}
        for _, spec in ipairs(active) do
            names[#names + 1] = string.format("%s (%s)", spec.key, spec.size and tostring(spec.size) or "?")
        end
        ns.print(string.format(T("Procs and poisons: %s. Drawing: %s."), db.nativeProcs and T("on") or T("off"),
            #names > 0 and table.concat(names, ", ") or T("nothing for your class and spells")))
    end
end
