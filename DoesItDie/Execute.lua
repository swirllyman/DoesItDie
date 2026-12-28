-- DoesItDie execute kill icon: the player's execute ability (Execute, Hammer of Wrath, Shadow Word: Death,
-- Shadowburn) or finisher (Ferocious Bite, Eviscerate) shown by the target frame when its hit would kill the target.
--
-- Target health is secret, so this uses the kill icon's trick (Display.lua): a very long invisible StatusBar
-- with max = the target's health and value = the ability's estimated hit, inside a small clipping frame. The
-- ability's icon rides the end of the fill and only shows when the fill reaches the end: hit >= health.
--
-- The hit is estimated low on purpose (a missing icon costs a GCD; a false one gets you killed):
--  * the tooltip's low end ("474 to 522" -> 474), which leaves out spell/attack power, times
--  * a ratio learned from the damage meter after each combat: that spell's total over the casts that landed in
--    it, compared with the tooltip's average. Crits are taken out cast by cast: the hit's CRITICAL flag stays
--    readable in combat when its amount is hidden (UNIT_COMBAT), so a cast counts at its crit size or its normal
--    one, read from the hit nearest its cast event (critOfCastAt). A fight with a cast whose hit wasn't clear (none
--    seen, or a white swing in the same instant with the other flag) isn't learned from: a guess either way is off
--    by the whole crit. Taking crits out with the crit chance made each fight's reading swing with its luck (log
--    2026-12-18: six Bites without a crit read 0.80-0.89x, so the icon came later fight after fight).
--    Misses stay in for Execute and spells, which only lowers the ratio. A finisher that misses keeps its combo
--    points on Forever, so one still holding them a moment later is left out (onCastSucceeded): the icon can't
--    foresee a miss, and counting them pulled the ratio down (log 2026-12-18: a dodged Bite read as 0.41x).
--    With nothing learned yet the tooltip counts as LEARN_PRIOR_WEIGHT casts, so one fight can't move it far.
--  * Execute adds its "each extra point of rage" damage when rage is readable (UnitPower); if not, the base.
--    Ferocious Bite the same with energy. Forever hides both in combat, so this is usually the base, and the
--    learned ratio (below) is learned the same way: it takes in the extra rage/energy you usually spend.
--  * Finishers take the row of their per-point table for the current combo points (ns.currentComboPoints: read,
--    else DoesItDie.lua's count; unknown = 1 point). Extra points from crits (Primal Fury, Seal Fate) aren't
--    counted, so it errs low. A combat isn't learned from for a finisher when any of its casts there had
--    counted points, not read ones: an undercount would learn a ratio that's too high.
--  * Talents and our debuffs that raise the hit right now (ns.tracking.hitFactor): Rend and Tear for Ferocious
--    Bite while one of our bleeds is on the target, Improved Kidney Shot's stun for Eviscerate, Death Wish for
--    Execute, Shadow and Flame for Shadowburn. The learned ratio leaves them out
--    (each cast's expected hit includes the factor it had when sent).
-- C_Spell.IsSpellUsable, when readable, hides it while the ability can't be cast (Execute and Hammer of Wrath
-- above 20%, not enough rage). Unverified in-game.

local ADDON_NAME, ns = ...

local T = ns.locale.T
local BAR_LENGTH = 10000 -- the icon slides in over size / BAR_LENGTH of health short of lethal (0.3% at 32px)
local UPDATE_INTERVAL = 0.1
local LEARN_RATIO_MIN, LEARN_RATIO_MAX = 0.5, 3 -- a meter total outside this vs the tooltip: something got mixed in
local LEARN_WEIGHT_CAP = 10 -- older fights count as at most this many casts, so gear changes catch up
local LEARN_PRIOR_WEIGHT = 3 -- with nothing learned yet, the tooltip (1) counts as this many casts: one fight's luck
                             -- (a low roll, spare energy) can't move the estimate far
local METER_TRIES, METER_RETRY_SECONDS = 20, 0.5
local SPELL_CRIT_MULTIPLIER, MELEE_CRIT_MULTIPLIER = 1.5, 2
local OUTCOME_DELAY = 0.4 -- after a cast: its own hit has come in, and a finisher's combo points have gone if it
                          -- landed (under the 0.5 s METER_RETRY_SECONDS, so it's in before a fight's learning)
local OUTCOME_LOOKBACK = 0.25 -- a cast's hit can come in just before its cast event (as DoesItDie.lua's)
local CRIT_SEPARATION = 0.1 -- a hit with the other flag this much closer or less than the nearest: unclear
-- Learned ratios are forgotten once when this goes up (PLAYER_LOGIN): ones learned before crits were read cast by
-- cast are off by their fights' luck.
local LEARN_VERSION = 2
local RAGE, ENERGY = 1, 3 -- Enum.PowerType
local POWER_NAMES = { [RAGE] = "rage", [ENERGY] = "energy" }

-- Per class: the English name and Classic Era spell IDs, highest rank first (Shadow Word: Death is Forever's
-- own; its IDs are unknown, so it's found by name). school: the GetSpellCritChance school index; power: the extra
-- rage/energy its tooltip converts into damage, with its usual cost; finisher: damage per combo point.
local EXECUTES = {
    WARRIOR = { name = "Execute", ids = { 20662, 20661, 20660, 20658, 5308 }, melee = true, power = RAGE, cost = 15 },
    DRUID = { name = "Ferocious Bite", ids = { 31018, 22829, 22828, 22827, 22568 }, melee = true, finisher = true,
        power = ENERGY, cost = 25, rendAndTear = true },
    ROGUE = { name = "Eviscerate", ids = { 31016, 11300, 11299, 8624, 8623, 6762, 6761, 6760, 2098 }, melee = true,
        finisher = true },
    PALADIN = { name = "Hammer of Wrath", ids = { 24239, 24274, 24275 }, school = 2, mask = 2, projectile = true },
    PRIEST = { name = "Shadow Word: Death", ids = {}, school = 6, mask = 32 },
    WARLOCK = { name = "Shadowburn", ids = { 18871, 18870, 18869, 18868, 18867, 17877 }, school = 6, mask = 32 },
}

local db -- set on first use (ns.db is filled on ADDON_LOADED)

local function isSecret(v)
    if type(issecretvalue) ~= "function" then return false end
    local ok, r = pcall(issecretvalue, v)
    return ok and r or false
end

-- A plain value from fn(...), or nil if it errors, is secret or isn't of type `kind`.
local function readable(kind, fn, ...)
    if type(fn) ~= "function" then return nil end
    local ok, v = pcall(fn, ...)
    if ok and not isSecret(v) and type(v) == kind then return v end
end

---------------------------------------------------------------------------
-- The ability and its estimate
---------------------------------------------------------------------------

local ability -- { spellID, name, icon, info = EXECUTES entry } or nil (class has none, or not learned yet)

local function knows(spellID)
    if type(IsPlayerSpell) == "function" then return readable("boolean", IsPlayerSpell, spellID) == true end
    return readable("boolean", IsSpellKnown, spellID) == true
end

-- Every rank the player knows, by ID list, by name and from the spellbook, then the one whose tooltip hits hardest
-- at full combo points. Forever renumbers some ranks (its Ferocious Bite rank 3 is level 48, not Classic's 44), so
-- "highest known ID in the list" can land on rank 1 (log 2026-11-23: watched 22568 with rank 3 learned).
local parseHit -- below

local function spellbookIDs(names)
    local found = {}
    local SB = C_SpellBook
    local bank = Enum and Enum.SpellBookSpellBank and Enum.SpellBookSpellBank.Player or "spell"
    local future = Enum and Enum.SpellBookItemType and Enum.SpellBookItemType.FutureSpell
    for index = 1, 1000 do
        local id, name
        if SB and SB.GetSpellBookItemInfo then
            local info = readable("table", SB.GetSpellBookItemInfo, index, bank)
            if not info then break end
            if not isSecret(info.itemType) and info.itemType ~= "FUTURESPELL" and (not future or info.itemType ~= future)
                and (isSecret(info.isOffSpec) or info.isOffSpec ~= true) then
                id = not isSecret(info.spellID) and info.spellID or (not isSecret(info.actionID) and info.actionID or nil)
                name = not isSecret(info.name) and type(info.name) == "string" and info.name or nil
            end
        elseif GetSpellBookItemInfo then
            local ok, kind, spellID = pcall(GetSpellBookItemInfo, index, "spell")
            if not ok or (not isSecret(kind) and not kind) then break end
            if not isSecret(kind) and kind == "SPELL" then id = spellID end
        else
            break
        end
        if type(id) == "number" and not isSecret(id) then
            name = name or readable("string", C_Spell and C_Spell.GetSpellName, id)
            if name and names[name] then found[#found + 1] = id end
        end
    end
    return found
end

local function findAbility()
    local _, class = UnitClass("player")
    local info = EXECUTES[class]
    if not info then return nil, nil, "class " .. tostring(class) .. " has none" end
    local names = { [info.name] = true }
    for _, id in ipairs(info.ids) do
        local name = readable("string", C_Spell and C_Spell.GetSpellName, id)
        if name then names[name] = true end
    end
    local candidates, seen = {}, {}
    local function add(id)
        if type(id) == "number" and not isSecret(id) and not seen[id] then
            seen[id] = true
            candidates[#candidates + 1] = id
        end
    end
    for _, id in ipairs(info.ids) do if knows(id) then add(id) end end
    for name in pairs(names) do
        local spell = C_Spell and C_Spell.GetSpellInfo and readable("table", C_Spell.GetSpellInfo, name)
        local id = spell and spell.spellID
        if type(id) == "number" and not isSecret(id) and (knows(id) or not info.ids[1]) then add(id) end
    end
    local ok, fromBook = pcall(spellbookIDs, names)
    if ok then for _, id in ipairs(fromBook) do add(id) end end
    local best, bestHit, parts = nil, -1, {}
    for _, id in ipairs(candidates) do
        local low = parseHit(readable("string", C_Spell and C_Spell.GetSpellDescription, id), 5)
        parts[#parts + 1] = id .. "=" .. tostring(low)
        if (low or 0) > bestHit then best, bestHit = id, low or 0 end
    end
    if not best then return nil, nil, "none of " .. info.name .. "'s ranks known" end
    return best, info, table.concat(parts, " ")
end

local ABILITY_RETRY_SECONDS = 3
local lastAbilityTry, lastAbilityWhy = -math.huge, nil

local function updateAbility()
    lastAbilityTry = GetTime()
    local id, info, why = findAbility()
    if not id then
        ability = nil
        if why ~= lastAbilityWhy then
            lastAbilityWhy = why
            ns.trace("EXEC no ability watched: " .. tostring(why))
        end
        return
    end
    if id == (ability and ability.spellID) then return end
    lastAbilityWhy = nil
    ability = { spellID = id, info = info,
        name = readable("string", C_Spell and C_Spell.GetSpellName, id) or info.name,
        icon = readable("number", C_Spell and C_Spell.GetSpellTexture, id)
            or readable("string", C_Spell and C_Spell.GetSpellTexture, id) or "Interface\\Icons\\INV_Sword_48" }
    ns.trace(string.format("EXEC watching %s (%d); ranks known, low end at 5 points: %s", ability.name, id, why))
end

-- Strip thousands separators ("1,020", "1.020", "1 020", "1\194\160020") while leaving decimals ("2.0") intact.
local function plainNumbers(desc)
    for _ = 1, 2 do
        desc = desc:gsub("(%d),(%d%d%d)%f[^%d]", "%1%2")
        desc = desc:gsub("(%d)%.(%d%d%d)%f[^%d]", "%1%2")
        desc = desc:gsub("(%d)\194\160(%d%d%d)%f[^%d]", "%1%2")
        desc = desc:gsub("(%d) (%d%d%d)%f[^%d]", "%1%2")
    end
    return desc
end

-- A tooltip's hit: low end, high end, damage per extra rage/energy point (Execute, Ferocious Bite). Finishers
-- ("1 point : 122-162 damage" ... "5 points: 490-530 damage") take the row for `points` (clamped to the table;
-- nil = 1). English first; in other languages the first number (percentages left out) is the low end and a
-- number right after it the high end.
function parseHit(desc, points)
    if type(desc) ~= "string" or isSecret(desc) then return nil end
    desc = plainNumbers(desc)
    local perPower = desc:match("each extra point of %a+ into (%d+%.?%d*)")
    local rows, highest = {}, 0
    for n, rowLow, rowHigh in desc:gmatch("(%d+)[^%d\n]-:%s*(%d+)%s*%-%s*(%d+)") do
        n = tonumber(n)
        rows[n] = { tonumber(rowLow), tonumber(rowHigh) }
        highest = math.max(highest, n)
    end
    if highest > 0 then
        local row = rows[math.max(1, math.min(points or 1, highest))] or rows[1] or rows[highest]
        return row[1], row[2], tonumber(perPower) or 0
    end
    local low, high = desc:match("(%d+) to (%d+)")
    if not low then low = desc:match("(%d+) damage") end
    if not low then
        local plain = desc:gsub("%d+%s*%%", "")
        low, high = plain:match("(%d+)[^%d]-(%d+)")
        local between = low and plain:match(low .. "([^%d]-)" .. high)
        if not between or #between > 8 then
            low, high = plain:match("(%d+)"), nil
        end
    end
    low = tonumber(low)
    if not low then return nil end
    return low, tonumber(high) or low, tonumber(perPower) or 0
end

local function hitOf(spellID, points)
    return parseHit(readable("string", C_Spell and C_Spell.GetSpellDescription, spellID), points)
end

-- Rage/energy beyond the ability's cost, or nil when it can't be read.
local function extraPower(spellID, info)
    if not info.power then return 0 end
    local power = readable("number", UnitPower, "player", info.power)
    if not power then return nil end
    local cost = info.cost or 0
    local costs = C_Spell and readable("table", C_Spell.GetSpellPowerCost, spellID)
    for _, c in ipairs(costs or {}) do
        if not isSecret(c.type) and c.type == info.power and not isSecret(c.cost) and type(c.cost) == "number" then
            cost = c.cost
        end
    end
    return math.max(0, power - cost)
end

-- A finisher's combo points now: the number and whether it was read (not counted or assumed).
local function comboPoints()
    local points, source = ns.currentComboPoints()
    if not points then return 1, false end
    return points, source == "read"
end

local function learnedRatio(spellID)
    local saved = db.execRatios and db.execRatios[spellID]
    return saved and saved.ratio or 1
end

-- What raises this hit on the target now (DoesItDie.lua's TALENT and amplifiers; see the top of this file), and
-- their names for the log. Learned ratios leave it out (onCastSucceeded), so it's applied here. `mask`: the
-- spell's school as UNIT_COMBAT gives it (melee ones are Physical).
local function talentBonus(info)
    if not (ns.tracking and ns.tracking.hitFactor) then return 1, "" end
    return ns.tracking.hitFactor("target", info.name, info.mask or 1)
end

-- Ratios learned before the talent was counted averaged Bites with and without it: divided by the whole bonus
-- once, when the rank is first known (errs low until the meter teaches it again). Every rank's ID, since Forever
-- renumbers some and the ability may have been found by name.
local function rescaleOldRatios()
    if not ability or not ability.info.rendAndTear or not (ns.tracking and ns.tracking.rendAndTearRank) then return end
    db.rendAndTearScaled = db.rendAndTearScaled or {}
    local rank = ns.tracking.rendAndTearRank()
    if rank == nil or not ns.tracking.rendAndTearMigrate then return end
    -- Once, by the whole bonus; again by guess / real when a guessed rank is read for real (TALENT.migrateRAT).
    local by, entry = ns.tracking.rendAndTearMigrate(db.rendAndTearScaled.execute)
    if not by then return end
    db.rendAndTearScaled.execute = entry
    if by == 1 or not db.execRatios then return end
    local ids = { [ability.spellID] = true }
    for _, id in ipairs(ability.info.ids) do ids[id] = true end
    for id in pairs(ids) do
        local saved = db.execRatios[id]
        if saved and saved.ratio then
            ns.trace(string.format("EXEC Rend and Tear: learned ratio %d %.3f -> %.3f", id, saved.ratio,
                saved.ratio * by))
            saved.ratio = math.floor(saved.ratio * by * 1000 + 0.5) / 1000
        end
    end
end

-- The hit to compare with the target's health, and how it was made (for the log), or nil.
local function estimate()
    if not ability then return nil end
    local info, points = ability.info, nil
    if info.finisher then
        points = comboPoints()
        if points <= 0 then -- read as none: nothing to finish with
            return nil, string.format(T("%s: no combo points, so no icon."), ability.name)
        end
    end
    local low, _, perPower = hitOf(ability.spellID, points)
    if not low then
        local desc = C_Spell and C_Spell.GetSpellDescription and select(2, pcall(C_Spell.GetSpellDescription, ability.spellID))
        if C_Spell and C_Spell.RequestLoadSpellData then pcall(C_Spell.RequestLoadSpellData, ability.spellID) end
        local shown = desc == nil and "nil" or isSecret(desc) and "secret" or string.format("%q", tostring(desc):sub(1, 160))
        return nil, string.format(T("%s: its tooltip has no damage number this addon can read."), ability.name)
            .. string.format(" (%d: %s)", ability.spellID, shown)
    end
    local extra = perPower > 0 and extraPower(ability.spellID, info) or 0
    rescaleOldRatios()
    local ratio = learnedRatio(ability.spellID)
    local bonus, bonusNames = talentBonus(info)
    local hit = (low + perPower * (extra or 0)) * ratio * bonus
    return hit, string.format("%s: %s%d%s x %.2f learned%s = %d", ability.name,
        points and string.format("%d point(s) ", points) or "", low,
        perPower > 0 and string.format(" + %d %s x %g", extra or 0, POWER_NAMES[info.power] or "power", perPower)
        or "", ratio, bonus ~= 1 and string.format(" x %.2f %s", bonus, bonusNames) or "", hit)
end

---------------------------------------------------------------------------
-- Learning from the damage meter
---------------------------------------------------------------------------

-- This combat: spellID -> { casts, expected (the tooltip's average hit, summed per cast), unclear }
local tally = {}
-- castGUID -> { extra (rage/energy beyond the cost, false if unreadable), points, pointsRead } when the cast was
-- sent: both are spent by the time it succeeds.
local atSend = {}

local function onCastSent(castGUID, spellID)
    if not ability or isSecret(spellID) or spellID ~= ability.spellID then return end
    if not castGUID or isSecret(castGUID) then return end
    local sent = { extra = extraPower(spellID, ability.info) or false, bonus = (talentBonus(ability.info)) }
    if ability.info.finisher then sent.points, sent.pointsRead = comboPoints() end
    atSend[castGUID] = sent
end

-- Combo points straight from the game, or nil when neither API is readable. No cache and no count: a stale number
-- would call a finisher that landed a miss. GetComboPoints wins over UnitPower, which can still show the previous
-- target's points on Forever.
local function apiComboPoints()
    local a = readable("number", GetComboPoints, "player", "target")
    if a ~= nil then return a end
    local power = Enum and Enum.PowerType and Enum.PowerType.ComboPoints
    return power and readable("number", UnitPower, "player", power) or nil
end

-- Recent hits on the target in the ability's school: { at, crit } (crit nil when the flag was secret). A glancing
-- blow is a white swing, never the ability, so it's left out.
local recentHits = {}

local function onTargetHit(action, flag, school)
    if not ability or isSecret(action) or action ~= "WOUND" then return end
    if isSecret(school) or school ~= (ability.info.mask or 1) then return end
    local crit
    if not isSecret(flag) then
        if flag == "GLANCING" then return end
        crit = flag == "CRITICAL"
    end
    local now = GetTime()
    recentHits[#recentHits + 1] = { at = now, crit = crit }
    while recentHits[1] and now - recentHits[1].at > 1 do table.remove(recentHits, 1) end
end

-- Whether the cast that succeeded at `at` crit, from the hit nearest to it (a cast's own hit comes in with its cast
-- event or just before; white swings land about once a second, so one is often somewhere in the window): true or
-- false, or nil when no hit came in, the nearest one's flag was secret, or a hit with the other flag came in about
-- as close (a white swing in the same instant). Also the hits seen, for the log ("+0.00 crit, +0.31").
local function critOfCastAt(at)
    local nearest, window, parts = nil, {}, {}
    for _, h in ipairs(recentHits) do
        local offset = h.at - at
        if offset >= -OUTCOME_LOOKBACK and offset <= OUTCOME_DELAY then
            window[#window + 1] = h
            parts[#parts + 1] = string.format("%+.2f%s", offset, h.crit == nil and " ?" or h.crit and " crit" or "")
            if not nearest or math.abs(offset) < math.abs(nearest.at - at) then nearest = h end
        end
    end
    local seen = #parts > 0 and table.concat(parts, ", ") or "none"
    if not nearest or nearest.crit == nil then return nil, seen end
    local distance = math.abs(nearest.at - at)
    for _, h in ipairs(window) do
        if h ~= nearest and h.crit ~= nearest.crit and math.abs(h.at - at) - distance < CRIT_SEPARATION then
            return nil, seen
        end
    end
    return nearest.crit, seen
end

local function onCastSucceeded(castGUID, spellID)
    if not ability or isSecret(spellID) or spellID ~= ability.spellID then return end
    local sent = castGUID and not isSecret(castGUID) and atSend[castGUID]
    if sent then atSend[castGUID] = nil end
    local finisher = ability.info.finisher
    local low, high, perPower = hitOf(spellID, sent and sent.points)
    if not low then return end
    local t = tally[spellID] or { casts = 0, expected = 0 }
    tally[spellID] = t
    t.casts = t.casts + 1
    local extra = sent and sent.extra
    -- Rage/energy unreadable at the send (Forever hides it in combat): count none, as estimate() does, rather than
    -- skip the fight, or nothing is ever learned (log 2026-12-18: every fight skipped with "energy wasn't readable",
    -- so Bite stayed at its tooltip's low end). The ratio then takes in the extra rage/energy usually spent, so the
    -- estimate can run a little high for a cast at exactly the cost.
    if finisher and not (sent and sent.pointsRead and sent.points and sent.points > 0) then
        t.unclear = "combo points weren't readable at a cast (counted ones can be too few)"
    end
    -- The talents' bonus at the cast goes into the expected hit, so the ratio learned is the unbuffed one.
    local bonus = sent and sent.bonus or (talentBonus(ability.info))
    local castExpected = ((low + high) / 2 + perPower * (extra or 0)) * bonus
    t.expected = t.expected + castExpected
    -- A moment later (t is this fight's entry, wherever the tally has gone by then):
    --  * A finisher that misses (or is dodged or parried) keeps its combo points: one still holding them is taken
    --    back out. At 1 point a landed one can look the same (Ruthlessness gives one back), so that stays counted
    --    (errs low); unreadable points or a new target (its points read 0) do too.
    --  * Otherwise its hit says whether it crit (critOfCastAt), and learn() counts it at that size. When that's
    --    unclear the fight isn't learned from (a guess either way can be off by the whole crit).
    local at, name, info = GetTime(), ability.name, ability.info
    local had = finisher and sent and sent.pointsRead and sent.points and sent.points > 1 and sent.points
    local multiplier = info.melee and MELEE_CRIT_MULTIPLIER or SPELL_CRIT_MULTIPLIER
    C_Timer.After(OUTCOME_DELAY, function()
        if had then
            local now = apiComboPoints()
            if now and now >= had then
                t.casts = t.casts - 1
                t.expected = t.expected - castExpected
                t.missed = (t.missed or 0) + 1
                ns.trace(string.format("EXEC %s missed (still %d combo points): left out of learning", name, now))
                return
            end
        end
        local crit, seen = critOfCastAt(at)
        if crit == nil then
            if info.projectile and seen == "none" then
                ns.trace(string.format("EXEC %s: projectile still in flight (hits none), falling back to crit chance",
                    name))
                return
            end
            t.critUnclear = (t.critUnclear or 0) + 1
            t.unclear = t.unclear or "a cast's crit couldn't be told from the hits around it"
            ns.trace(string.format("EXEC %s: crit or not unclear (hits %s), this fight won't be learned from", name,
                seen))
            return
        end
        t.knownBase = (t.knownBase or 0) + castExpected
        t.knownWithCrits = (t.knownWithCrits or 0) + castExpected * (crit and multiplier or 1)
        if crit then t.crits = (t.crits or 0) + 1 else t.normals = (t.normals or 0) + 1 end
        ns.trace(string.format("EXEC %s %s (hits %s)", name, crit and "crit" or "hit, no crit", seen))
    end)
end

-- How much crits add to an average hit: 1 + chance x (multiplier - 1). Read out of combat (after it).
local function critFactor(info)
    local chance
    if info.melee then
        chance = readable("number", GetCritChance)
    else
        chance = readable("number", GetSpellCritChance, info.school)
    end
    local multiplier = info.melee and MELEE_CRIT_MULTIPLIER or SPELL_CRIT_MULTIPLIER
    return 1 + math.max(0, math.min(100, chance or 0)) / 100 * (multiplier - 1), chance
end

-- spells: the damage meter's rows for the combat that just ended ({ spellID, totalAmount }); counted: that combat's
-- tally. Returns how many ratios were learned.
local function learn(spells, counted)
    db.execRatios = db.execRatios or {}
    local totals = {}
    for _, sp in ipairs(spells or {}) do
        if not isSecret(sp.spellID) and not isSecret(sp.totalAmount) and type(sp.totalAmount) == "number" then
            totals[sp.spellID] = sp.totalAmount
        end
    end
    local learned = 0
    for spellID, t in pairs(counted) do
        local name = readable("string", C_Spell and C_Spell.GetSpellName, spellID) or tostring(spellID)
        local total = totals[spellID]
        if t.unclear then
            ns.trace(string.format("EXEC LEARN %s skipped: %s", name, t.unclear))
        elseif t.casts <= 0 then
            ns.trace(string.format("EXEC LEARN %s skipped: every cast missed", name))
        elseif not total or total <= 0 then
            ns.trace(string.format("EXEC LEARN %s skipped: no damage meter total (%d cast(s), all missed?)", name,
                t.casts))
        else
            -- Casts whose hit was seen at their own size, the rest at the average with crits.
            local factor, chance = critFactor(ability and ability.info or {})
            local knownBase = t.knownBase or 0
            local denom = (t.knownWithCrits or 0) + math.max(0, t.expected - knownBase) * factor
            local ratio = denom > 0 and (total / denom) or 0
            if ratio < LEARN_RATIO_MIN or ratio > LEARN_RATIO_MAX then
                ns.trace(string.format("EXEC LEARN %s skipped: meter %d over %d cast(s) is %.2fx the tooltip", name,
                    total, t.casts, ratio))
            else
                local old = db.execRatios[spellID]
                local base, weight = 1, LEARN_PRIOR_WEIGHT
                if old then base, weight = old.ratio or 1, math.min(old.weight or 0, LEARN_WEIGHT_CAP) end
                local blended = (base * weight + ratio * t.casts) / (weight + t.casts)
                db.execRatios[spellID] = { ratio = math.floor(blended * 1000 + 0.5) / 1000, weight = weight + t.casts }
                learned = learned + 1
                ns.trace(string.format("EXEC LEARN %s: meter %d over %d cast(s)%s, %d crit, %d not, %d unclear "
                    .. "(at %s%%, x%.2f) = %.2fx the tooltip, saved %.3f", name, total, t.casts,
                    t.missed and string.format(" (%d missed, left out)", t.missed) or "", t.crits or 0,
                    t.normals or 0, t.critUnclear or 0, chance and string.format("%.1f", chance) or "?", factor,
                    ratio, db.execRatios[spellID].ratio))
            end
        end
    end
    return learned
end

local function learnAfterCombat(counted, triesLeft)
    if InCombatLockdown() then
        ns.trace("EXEC LEARN skipped: a new fight started before the damage meter could be read")
        return
    end
    local spells, why = ns.readDamageMeter()
    if not spells and why == "wait" and triesLeft > 0 then
        C_Timer.After(METER_RETRY_SECONDS, function() learnAfterCombat(counted, triesLeft - 1) end)
        return
    end
    if not spells then
        ns.trace("EXEC LEARN skipped: damage meter " .. (why == "wait" and "still empty or hidden" or tostring(why)))
        return
    end
    learn(spells, counted)
end

---------------------------------------------------------------------------
-- The icon
---------------------------------------------------------------------------

local window = CreateFrame("Frame", "DoesItDieExecute", UIParent)
window:SetClipsChildren(true)
window:SetFrameStrata("HIGH")
window:Hide()

local bar = CreateFrame("StatusBar", nil, window)
bar:SetPoint("RIGHT", window, "RIGHT")
bar:SetStatusBarTexture("Interface\\Buttons\\WHITE8X8")
bar:SetStatusBarColor(0, 0, 0, 0)

local icon = bar:CreateTexture(nil, "OVERLAY")
icon:SetPoint("RIGHT", bar:GetStatusBarTexture(), "RIGHT")

local pulse = icon:CreateAnimationGroup()
pulse:SetLooping("BOUNCE")
do
    local fade = pulse:CreateAnimation("Alpha")
    fade:SetFromAlpha(1)
    fade:SetToAlpha(0.5)
    fade:SetDuration(0.6)
    fade:SetSmoothing("IN_OUT")
end

local testUntil -- /did exec shows it for a few seconds
local lastAnchor, lastSize, lastX, lastY, lastIcon

local function place(anchor)
    local size = db.execSize
    if anchor == lastAnchor and size == lastSize and db.execOffsetX == lastX and db.execOffsetY == lastY
        and ability.icon == lastIcon then
        return
    end
    lastAnchor, lastSize, lastX, lastY, lastIcon = anchor, size, db.execOffsetX, db.execOffsetY, ability.icon
    window:SetSize(size, size)
    bar:SetSize(BAR_LENGTH, size)
    icon:SetSize(size, size)
    icon:SetTexture(ability.icon)
    window:ClearAllPoints()
    window:SetPoint("BOTTOM", anchor, "TOP", db.execOffsetX, db.execOffsetY)
    pulse:Play()
end

local function targetDead()
    local dead = readable("boolean", UnitIsDead, "target")
    return dead == true
end

-- false only when the game plainly says it can't be cast now (Execute above 20%, no rage, no combo points); unknown counts as usable.
local function usable()
    if not (C_Spell and C_Spell.IsSpellUsable) then return true end
    return readable("boolean", C_Spell.IsSpellUsable, ability.spellID) ~= false
end

local lastTraced
local function update()
    -- The spellbook can still be loading at login: keep looking while nothing's watched.
    if not ability and GetTime() - lastAbilityTry >= ABILITY_RETRY_SECONDS then updateAbility() end
    local anchor, visibilityFrame, preview = ns.display.killIconAnchor()
    if not (db.execShow and ability and anchor) then return window:Hide() end
    place(anchor)
    -- Options window preview, and /did exec: always shown, to place and size it.
    if preview or (testUntil and GetTime() < testUntil) then
        bar:SetMinMaxValues(0, 1)
        bar:SetValue(1)
        return window:Show()
    end
    if not UnitExists("target") or targetDead() or readable("boolean", UnitCanAttack, "player", "target") == false then
        return window:Hide()
    end
    if visibilityFrame and readable("boolean", visibilityFrame.IsVisible, visibilityFrame) == false then
        return window:Hide()
    end
    local hit, how = estimate()
    if not hit or not usable() then return window:Hide() end
    if how ~= lastTraced then
        lastTraced = how
        ns.trace("EXEC estimate " .. how)
    end
    local ok = pcall(function()
        bar:SetMinMaxValues(0, UnitHealth("target"))
        bar:SetValue(hit)
    end)
    window:SetShown(ok)
end

---------------------------------------------------------------------------
-- The icon on enemy nameplates
---------------------------------------------------------------------------

-- Per plate host (Blizzard's plate, or EllesmereUI's pooled frame): the same clipped window, long bar and icon,
-- beside the plate's health bar (right by default; execPlatePosition and offsets; Nameplates.lua's findHealthBar), with max = that mob's health. Finishers only
-- on the target's plate (found by frame, which works in dungeons where UnitIsUnit is secret): combo points are the
-- target's. Execute's 20% rule can't be checked for other mobs; health <= the hit is far below 20% on most mobs.
local PLATE_LEVEL_ABOVE, FALLBACK_LEVEL = 22, 200
local plateIcons = {} -- host -> { window, bar, icon, healthBar, size, texture }
local shownHosts = {}

local function plateIconFor(host, healthBar, pooled, matchStrata)
    local p = plateIcons[host]
    if not p then
        p = { window = ns.newAnchoredFrame("Frame", host) }
        p.window:SetClipsChildren(true)
        p.bar = ns.newAnchoredFrame("StatusBar", p.window)
        p.bar:SetPoint("RIGHT", p.window, "RIGHT")
        p.bar:SetStatusBarTexture("Interface\\Buttons\\WHITE8X8")
        p.bar:SetStatusBarColor(0, 0, 0, 0)
        p.icon = p.bar:CreateTexture(nil, "OVERLAY")
        p.icon:SetPoint("RIGHT", p.bar:GetStatusBarTexture(), "RIGHT")
        if pooled then host:HookScript("OnHide", function() p.window:Hide() end) end
        plateIcons[host] = p
    end
    if p.healthBar ~= healthBar then
        p.healthBar, p.size = healthBar, nil
        if matchStrata then
            local strata = readable("string", healthBar.GetFrameStrata, healthBar)
            if strata then
                p.window:SetFrameStrata(strata)
                p.bar:SetFrameStrata(strata)
            end
        end
        local level = readable("number", healthBar.GetFrameLevel, healthBar) or FALLBACK_LEVEL
        p.window:SetFrameLevel(level + PLATE_LEVEL_ABOVE)
        p.bar:SetFrameLevel(level + PLATE_LEVEL_ABOVE + 1)
    end
    local size, position = db.execPlateSize, db.execPlatePosition
    local x, y = db.execPlateOffsetX or 0, db.execPlateOffsetY or 0
    local layout = size .. ":" .. tostring(position) .. ":" .. x .. ":" .. y
    if p.size ~= layout or p.texture ~= ability.icon then
        p.size, p.texture = layout, ability.icon
        p.window:SetSize(size, size)
        p.bar:SetSize(BAR_LENGTH, size)
        p.icon:SetSize(size, size)
        p.icon:SetTexture(ability.icon)
        -- Same choices as the nameplate kill icon (Nameplates tab); some nameplate addons (Plater) draw over the
        -- right side, hence the position and offsets.
        local function placeBeside(region)
            p.window:ClearAllPoints()
            if position == "left" then
                p.window:SetPoint("RIGHT", region, "LEFT", -4 + x, y)
            elseif position == "above" then
                p.window:SetPoint("BOTTOM", region, "TOP", x, 4 + y)
            else
                p.window:SetPoint("LEFT", region, "RIGHT", 4 + x, y)
            end
        end
        -- A bar the game won't let us anchor to (see attachWidgets in Nameplates.lua): beside the plate instead.
        if not pcall(placeBeside, healthBar) then placeBeside(host) end
    end
    return p
end

-- health: the mob's (secret) health, or 1 with hit 1 to show it outright (preview, /did exec).
local function drawPlateIcon(host, healthBar, pooled, matchStrata, health, hit)
    local p = plateIconFor(host, healthBar, pooled, matchStrata)
    local ok = pcall(function()
        p.bar:SetMinMaxValues(0, health)
        p.bar:SetValue(hit)
    end)
    p.window:SetShown(ok)
    shownHosts[host] = ok or nil
end

local function updatePlate(unit, plate, targetPlate, testing)
    if readable("boolean", UnitIsDead, unit) == true then return end
    if readable("boolean", UnitCanAttack, "player", unit) == false then return end
    local isTarget = not isSecret(plate) and not isSecret(targetPlate) and targetPlate ~= nil and plate == targetPlate
    if ability.info.finisher and not isTarget then return end
    local healthBar, host, _, addonBar = ns.plateHealthBar(plate, unit)
    if not healthBar then return end
    if testing then return drawPlateIcon(host, healthBar, host ~= plate, addonBar, 1, 1) end
    local hit = estimate()
    if not hit or (isTarget and not usable()) then return end
    drawPlateIcon(host, healthBar, host ~= plate, addonBar, UnitHealth(unit), hit)
end

local spareHosts = {} -- the table shownHosts swaps with each pass (no new table per pass, issue #78)
local function updatePlates()
    local previousHosts = shownHosts
    shownHosts = wipe(spareHosts)
    spareHosts = previousHosts -- now, so an error below (updatePlates runs under pcall) can't leave both the same table
    if db.execShow and db.execPlates and ability and ns.plateHealthBar then
        local preview = ns.platePreview and ns.platePreview()
        if preview then drawPlateIcon(preview.plate, preview.healthBar, false, false, 1, 1) end
        if C_NamePlate and C_NamePlate.GetNamePlateForUnit and db.nameplateMode ~= "off" then
            local testing = testUntil and GetTime() < testUntil
            local okTarget, targetPlate = pcall(C_NamePlate.GetNamePlateForUnit, "target")
            if not okTarget or isSecret(targetPlate) or type(targetPlate) ~= "table" then targetPlate = nil end
            for unit in pairs(ns.visiblePlates or {}) do
                if readable("boolean", UnitExists, unit) == true then
                    local ok, plate = pcall(C_NamePlate.GetNamePlateForUnit, unit)
                    if not ok or isSecret(plate) or type(plate) ~= "table" then plate = nil end
                    local forbidden = plate and (readable("boolean", plate.IsForbidden, plate) == true)
                    if plate and not forbidden then updatePlate(unit, plate, targetPlate, testing) end
                end
            end
        end
    end
    for host in pairs(previousHosts) do
        if not shownHosts[host] then plateIcons[host].window:Hide() end
    end
end

-- While the loops sleep (DoesItDie.lua's idle), nothing updates the plate icons: hide them rather than leave them
-- frozen, since their windows sit on recycled plate frames and could come back on another mob's plate.
local function hidePlateIcons()
    for host in pairs(shownHosts) do plateIcons[host].window:Hide() end
    wipe(shownHosts)
end

local events = CreateFrame("Frame")
events:RegisterEvent("PLAYER_LOGIN")
events:RegisterEvent("SPELLS_CHANGED")
events:RegisterEvent("PLAYER_ENTERING_WORLD")
events:RegisterEvent("PLAYER_REGEN_ENABLED")
events:RegisterUnitEvent("UNIT_SPELLCAST_SENT", "player")
events:RegisterUnitEvent("UNIT_SPELLCAST_SUCCEEDED", "player")
events:RegisterUnitEvent("UNIT_COMBAT", "target")
events:SetScript("OnEvent", function(self, event, ...)
    db = ns.db
    if not db then return end
    if event == "UNIT_COMBAT" then
        local _, action, flag, _, school = ...
        onTargetHit(action, flag, school)
    elseif event == "PLAYER_LOGIN" or event == "SPELLS_CHANGED" or event == "PLAYER_ENTERING_WORLD" then
        if (db.execLearnVersion or 1) < LEARN_VERSION then
            if db.execRatios and next(db.execRatios) then
                ns.trace("EXEC learned ratios forgotten once: crits are now read cast by cast")
            end
            db.execRatios, db.execLearnVersion = {}, LEARN_VERSION
        end
        updateAbility()
    elseif event == "UNIT_SPELLCAST_SENT" then
        local _, _, castGUID, spellID = ...
        onCastSent(castGUID, spellID)
    elseif event == "UNIT_SPELLCAST_SUCCEEDED" then
        local _, castGUID, spellID = ...
        onCastSucceeded(castGUID, spellID)
    elseif event == "PLAYER_REGEN_ENABLED" then
        local counted = tally
        tally, atSend = {}, {}
        if next(counted) == nil then return end
        C_Timer.After(METER_RETRY_SECONDS, function() learnAfterCombat(counted, METER_TRIES) end)
    end
end)

local sinceUpdate = 0
-- Its own frame, so the update can stop while there's nothing to show (DoesItDie.lua's idle) and the events go on.
local driver = CreateFrame("Frame")
ns.addDriver(driver)
driver:SetScript("OnHide", hidePlateIcons)
driver:SetScript("OnUpdate", function(self, elapsed)
    sinceUpdate = sinceUpdate + elapsed
    if sinceUpdate < UPDATE_INTERVAL then return end
    sinceUpdate = 0
    db = ns.db
    if not db then return end
    local ok, err = pcall(update)
    if ok then ok, err = pcall(updatePlates) end
    if not ok then
        window:Hide()
        local safeErr = (not isSecret(err) and (type(err) == "string" or type(err) == "number")) and err or "restricted"
        if safeErr ~= lastTraced then
            lastTraced = safeErr
            ns.trace("EXEC error: " .. tostring(safeErr))
        end
    end
end)

-- /did exec: what's watched and estimated, and the icon shown for 5 seconds to check where it is.
function ns.executeCommand()
    db = ns.db
    updateAbility()
    if not ability then
        ns.print(T("No execute ability found (Execute, Hammer of Wrath, Shadow Word: Death, Shadowburn, Ferocious Bite or Eviscerate)."))
        return
    end
    local hit, how = estimate()
    ns.print(how or T("No estimate."))
    if not db.execShow then ns.print(T("The execute icon is switched off (options, Execute tab).")) end
    testUntil = GetTime() + 5
    ns.trace("EXEC test: " .. tostring(how))
end

function ns.forgetExecuteLearning()
    if ns.db and ns.db.execRatios then wipe(ns.db.execRatios) end
end

-- For tests.
ns.execute = { plateIcons = plateIcons, parseHit = parseHit, learn = learn, estimate = estimate, updateAbility = updateAbility,
    takeTally = function() local t = tally; tally = {}; return t end }
