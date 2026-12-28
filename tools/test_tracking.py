"""Simulates DoesItDie's DoT tracking (extracted from the addon) through scripted fights, with game APIs stubbed.

    pip install lupa
    python tools/test_tracking.py

Covers cast outcomes (dodge/parry/miss vs. auto-attacks), recasts, first-tick waiting and combo point counting.
Each scenario prints what the marker would count, and PASS/FAIL against the expectation.
"""
import os
import sys

import locale  # noqa: E402
locale.setlocale(locale.LC_CTYPE, "C")  # as in WoW: Lua's %d and %s follow the C library's locale
from lupa.lua51 import LuaRuntime  # WoW runs Lua 5.1

# An optional argument tests another copy of DoesItDie.lua (e.g. an older version, to see a test fail).
SRC = sys.argv[1] if len(sys.argv) > 1 else os.path.join(
    os.path.dirname(os.path.abspath(__file__)), "..", "DoesItDie", "DoesItDie.lua")
src = open(SRC, encoding="utf-8").read()
# The files before DoesItDie.lua in the .toc (Locale.lua and the languages) put ns.locale on the namespace the
# chunks below use.
TOC = [line.strip() for line in open(os.path.join(os.path.dirname(SRC), "DoesItDie.toc"), encoding="utf-8")]
LOCALE_PRELUDE = "local ns = {}\n" + "".join(
    ";(function(...)\n" + open(os.path.join(os.path.dirname(SRC), name), encoding="utf-8").read()
    + "\nend)(\"DoesItDie\", ns)\n"
    for name in TOC[:TOC.index("DoesItDie.lua")] if name.endswith(".lua"))


def chunk(start_marker, end_marker):
    start = src.index(start_marker)
    return src[start:src.index(end_marker, start)]


HARNESS = LOCALE_PRELUDE + """
now = 100
log = {}
db = { ticks = {}, immune = {}, waitFirstTick = "off", estimateDuringCast = true }
local dotsByTarget = {}
-- A stand-in for the client's secret values (issue #26: hit amounts in combat).
SECRET = setmetatable({}, { __tostring = function() return "<secret>" end })
local function isSecret(v) return v == SECRET end
local function trace(msg) table.insert(log, string.format("%.2f %s", now, msg)) end
function GetTime() return now end
-- The target and the mobs behind visible nameplates (unit -> mob key).
local targetKey, plates = "mob", {}
local function unitKey(unit) if unit == "target" then return targetKey end return plates[unit] end
local petTargetSecret = false
function UnitExists(unit)
    if unit == "pettarget" and petTargetSecret then return true end
    return unitKey(unit) ~= nil
end
-- A unit's name is its mob key, unless given one (two mobs with the same name).
local names = {}
function UnitName(unit) return names[unit] or unitKey(unit) end
-- Whether the player can attack a unit (nil: the client can't say).
local attackable = {}
function UnitCanAttack(_, unit) return attackable[unit] end
local deadUnits = {}
function UnitIsDeadOrGhost(unit) return deadUnits[unit] end
-- Blizzard's native Mouseover Cast setting, its key binding and whether that key is held.
local mouseoverCast = { enabled = false, key = "NONE", held = false }
function GetCVarBool(name) if name == "enableMouseoverCast" then return mouseoverCast.enabled end end
function GetModifiedClick(action) if action == "MOUSEOVERCAST" then return mouseoverCast.key end end
function IsModifiedClick(action) if action == "MOUSEOVERCAST" then return mouseoverCast.held end end
-- Combo points: the API's reading (nil while secret), and Blizzard's display (ComboFrame, set by api.comboDisplay).
local comboReading
-- The player's class (UnitClass's second return): stacking DoTs only stack for their own class.
local playerClass = "DRUID"
function UnitClass() return playerClass, playerClass end
-- The talent tree, as Classic's API gives it: Rend and Tear's rank (nil: no talent API at all), and other talents'
-- ranks by name (api.talents).
local talentRank
local otherTalents = {}
local TREE = { "Ferocity", "Rend and Tear", "Soul Siphon", "Fire Power", "Shadow and Flame", "Improved Kidney Shot", "Lacerating Strikes" }
function GetNumTalentTabs() if talentRank then return 1 end end
function GetNumTalents(tab) return #TREE end
function GetTalentInfo(tab, index)
    local name = TREE[index]
    if name == "Rend and Tear" then return name, "", 1, 1, talentRank, 5 end
    return name, "", 1, 1, otherTalents[name] or 0, 5
end
function GetComboPoints() return comboReading end
local castCount = 0
local SPELLS = {
    [1] = { "Corruption", "Corrupts the target, causing 40 Shadow damage over 12 sec." },
    [2] = { "Rake", "Rake the target for 19 damage and an additional 39 damage over 9 sec.  Awards 1 combo point." },
    [3] = { "Claw", "Claw the enemy, causing 27 additional damage.  Awards 1 combo point." },
    [4] = { "Rip", "Finishing move that causes damage over time. 1 point : 42 damage over 12 sec. 2 points: 71 damage over 12 sec. 5 points: 138 damage over 12 sec." },
    [5] = { "Rend", "Wounds the target causing them to bleed for 45 damage over 9 sec." },
    [6] = { "Bane of Agony", "Afflicts the target with agony, causing 72 Shadow damage over 24 sec.  This damage is dealt slowly at first, and builds up as the Bane reaches its full duration." },
    [7] = { "Serpent Sting", "Stings the target, causing 10 Nature damage over 15 sec.  Only one Sting per Hunter can be active on any one target." },
    -- Cast-time DoTs (Estimate during casting).
    [8] = { "Immolate", "Burns the enemy for 11 Fire damage and then an additional 20 Fire damage over 15 sec." },
    [9] = { "Shadow Bolt", "Sends a shadowy bolt at the enemy, causing 13 Shadow damage." },
    -- A German client (Classic Era deDE wording): names and descriptions both German.
    [10] = { "Krallenhieb", "Attackiert das Ziel mit Krallen, fügt 19 Punkt(e) Schaden sowie 39 Punkt(e) zusätzlichen Schaden im Verlauf von 9 Sek. zu. Gewährt 1 Combopunkt." },
    [11] = { "Zerfetzen", "Finishing-Move, der Schaden im Lauf der Zeit verursacht. Der Schaden erhöht sich pro Combopunkt sowie durch Eure Angriffskraft:\\n   1 Punkt: 42 Schaden im Verlauf von 12 Sek.\\n   2 Punkte: 66 Schaden im Verlauf von 12 Sek.\\n   5 Punkte: 138 Schaden im Verlauf von 12 Sek." },
    [12] = { "Fluch der Pein", "Verflucht das Ziel mit Pein und fügt 24 Sek. lang 72 Punkt(e) Schattenschaden zu. Zuerst wird der Schaden langsam zugefügt und nimmt dann zu, bis der Fluch seine Gesamtdauer erreicht hat." },
    [13] = { "Feuerregen", "Lässt einen feurigen Regen niedergehen, der 8 Sek. lang Feinde im Wirkungsbereich mit 168 Punkt(en) Feuerschaden verbrennt." },
    [14] = { "Immolation Trap", "Place a Fire trap that will burn the first enemy to approach for 690 Fire damage over 15 sec. Trap will exist for 1 min. Only one Fire trap can be active at a time." },
    [16] = { "Shadow Word: Pain", "A word of darkness that causes 40 Shadow damage over 12 sec." },
    [17] = { "Flame Shock", "Instantly sears the target with fire, causing 20 Fire damage immediately and 28 Fire damage over 12 sec." },
    [18] = { "Immolation", "Brûle l’ennemi et lui inflige 22 points de dégâts de feu, puis 32 points supplémentaires de dégâts de feu en 15 sec." },
    [19] = { "Feuerbrand", "Verbrennt den Gegner und fügt ihm 11 Feuerschaden sowie im Verlauf von 15 Sek. insgesamt 20 zusätzlichen Feuerschaden zu." },
    [20] = { "Lacerate", "Lacerates the enemy target, making them bleed for 20 damage over 15 sec plus 10% weapon damage per existing application of Lacerate on the target. This effect stacks up to 5 times on the same target." },
    [21] = { "Lacerate", "Wounds the target causing them to bleed for 406 damage over 21 sec." },
    -- Over 999 (Forever's tooltips include spell power): v0.9.4 read these as 2, 200 and 50.
    [22] = { "Bane of Agony", "Afflicts the target with agony, causing 1,002 Shadow damage over 24 sec.  This damage is dealt slowly at first, and builds up as the Bane reaches its full duration." },
    [23] = { "Rip", "Finishing move that causes damage over time. 1 point : 420 damage over 12 sec. 5 points: 1,200 damage over 12 sec." },
    [24] = { "Immolate", "Burns the enemy for 1,050 Fire damage and then an additional 400 Fire damage over 15 sec." },
    [25] = { "Scorpid Poison", "Stings an enemy for 10 Nature damage over 10 sec. Effect can stack up to 5 times." },
    [14270] = { "Mongoose Bite", "Counterattack the enemy for melee weapon damage plus 37. Can only be performed after you dodge." },
    [14271] = { "Mungobiss", "Counterattack the enemy for melee weapon damage plus 37. Can only be performed after you dodge." },
    [1310536] = { "Lacerating Strikes", "Wounds the target causing them to bleed for 7 damage over 21 sec." },
    -- Channels (Forever's tooltips).
    [26] = { "Drain Life", "Transfers 51 health every 1 second from the target to the caster. Lasts 5 sec." },
    [27] = { "Mind Flay", "Assault the target's mind with Shadow energy, causing 390 Shadow damage over 3 sec and slowing their movement speed by 50%." },
    [28] = { "Arcane Missiles", "Launches Arcane Missiles at the enemy, causing 209 Arcane damage each second for 5 sec." },
    [29] = { "Drain Soul", "Drains the soul of the target, causing 420 Shadow damage over 15 sec." },
    -- Forever's Wrack since a hotfix (foreverchanges.pro, 2026-12-02): the duration comes first.
    [43] = { "Wrack", "Tears the target apart from within for 6 sec, inflicting 60 Shadow damage every 1 sec. While channeling, your Siphon Life, Corruption, and Bane of Agony effects on the target deal their periodic damage 100% faster." },
    -- Wrack on other clients (Forever's tooltips from Wowhead, spell 1316697): by its real ID (German), and by name
    -- alone under other IDs. Corruption on a German client.
    [1316697] = { "Zermürben", "Zerreißt das Ziel 6 Sek. lang innerlich, was alle 1 Sek. 60 Schattenschaden verursacht. Während der Kanalisierung fügen Eure Zauber 'Lebensentzug', 'Verderbnis' und 'Omen der Pein' ihren regelmäßigen Schaden 100% schneller zu." },
    [60] = { "Verderbnis", "Verderbt das Ziel und verursacht 12 Sek. lang 40 Punkt(e) Schattenschaden." },
    [61] = { "Судороги", "Терзает цель изнутри, нанося 60 ед. урона от темной магии раз в 1 сек. в течение 6 сек. Во время поддержания ваши эффекты \\"Вытягивание жизни\\", \\"Порча\\" и \\"Бич агонии\\", действующие на цель, наносят периодический урон на 100% быстрее." },
    [62] = { "Calvaire", "Déchire la cible de l’intérieur pendant 6 sec, ce qui lui inflige 60 points de dégâts d’ombre toutes les 1 s. Lorsque vous canalisez ce sort, la vitesse des dégâts périodiques des effets de vos sorts Siphon de vie, Corruption et Plaie d’agonie sur la cible augmente de 100\\194\\160%." },
    [63] = { "Arruinar", "Desgarra al objetivo por dentro durante 6 s, lo que inflige 60 p. de daño de las Sombras cada 1 s. Mientras canalizas, los efectos de Succionar vida, Corrupción y Terror de agonía sobre el objetivo infligen un 100% más rápido su daño periódico." },
    [64] = { "Destruição", "Dilacera o alvo de dentro para fora por 6 s, causando 60 de dano de Sombra a cada 1 s. Durante a canalização, aumenta em 100% a frequência com que seus efeitos de Sifão de Vida, Corrupção e Ruína da Agonia no alvo causam dano periódico." },
    [65] = { "괴멸", "6초 동안 대상을 내부로부터 찢어 1초마다 60의 암흑 피해를 입힙니다. 정신을 집중하는 동안 대상에게 걸린 자신의 생명력 착취, 부패, 고통의 파멸 효과가 주기적인 피해를 입히는 속도가 100%만큼 증가합니다." },
    [66] = { "折磨", "从内部撕裂目标，在6秒内每1秒造成 60点暗影伤害。引导期间，你施加在目标身上的生命虹吸、腐蚀术和痛苦灾祸造成周期性伤害的频率提高100%。" },
    [67] = { "折磨", "從內部撕裂目標，在6秒內每1秒造成 1,200點暗影傷害。引導期間，你施加在目標身上的生命虹吸、腐蝕術和痛苦災禍造成週期性傷害的頻率提高100％。" },
    -- A Wrack the patterns can't read (only 2 numbers): not tracked.
    [68] = { "Zermürben", "Zerreißt das Ziel innerlich." },
    [69] = { "Zermürben", "Zerreißt das Ziel 6 Sek. lang innerlich, was alle 1 Sek. 60 Schattenschaden verursacht." },
    [31] = { "Nature's Grasp", "The next 1 melee attacks that strike the caster will afflict the attacker with Entangling Roots (Rank 2). Castable while shapeshifted. Lasts 45 sec." },
    [32] = { "Nature's Grasp", "The next 1 melee attacks that strike the caster will afflict the attacker with Entangling Roots (Rank 9). Lasts 45 sec." },
    [1062] = { "Entangling Roots", "Roots the target in place and causes 45 Nature damage over 15 sec. Damage caused may interrupt the effect. You may only have 1 target Rooted at a time." },
    [30] = { "Entangling Roots", "Roots the target in place and causes 90 Nature damage over 18 sec. Damage caused may interrupt the effect. You may only have 1 target Rooted at a time." },
    [33] = { "Garrote", "Garrote the enemy, causing 240 damage over 18 sec, increased by your Attack Power. Must be stealthed and behind the target. Awards 1 combo points." },
    [34] = { "Rupture", "Finishing move that causes damage over time, increased by your Attack Power. Lasts longer per combo point:\\n1 point : 40 damage over 8 secs\\n5 points: 160 damage over 16 secs" },
    [35] = { "Hemorrhage", "An instant strike that deals 145% weapon damage (210% if a Dagger is equipped) and causes the target to take 40% increased Rupture and Garrote damage from the Rogue. Lasts 15 sec. Awards 1 Combo Points." },
    [44] = { "Hemorrhage", "Ein sofortiger Stoß, der 145% Waffenschaden (oder bei Ausrüstung mit einem Dolch 210% Waffenschaden) verursacht und dafür sorgt, dass das Ziel durch den Schurken 40% mehr Schaden durch 'Blutung' und 'Erdrosseln' erleidet. Hält 15 Sek. lang an. Gewährt 1 Combopunkt." },
    -- Forever's Curse of the Elements (rank 3) and a Curse that replaces it.
    [36] = { "Curse of the Elements", "Curses the target for 5 min, reducing Magic resistances by 60 and increasing Magic damage taken by 8%. Only one Curse per Warlock can be active on any one target." },
    -- Its rank 1 (4%, worded "increases") and rank 4 (10%), as foreverchanges.pro/spellbook/warlock lists them.
    [38] = { "Curse of the Elements", "Curses the target for 5 min, reducing Magic resistances by 30 and increases Magic damage taken by 4%. Only one Curse per Warlock can be active on any one target." },
    [39] = { "Curse of the Elements", "Curses the target for 5 min, reducing Magic resistances by 75 and increasing Magic damage taken by 10%. Only one Curse per Warlock can be active on any one target." },
    -- Rank 2 by Forever's ID, with a tooltip the English patterns can't read (as on a client in another language).
    [1311676] = { "Curse of the Elements", "Verflucht das Ziel 5 Min. lang und erhöht den erlittenen Magieschaden um 6%." },
    [40] = { "Curse of Recklessness", "Curses the target with recklessness, reducing the target's armor by 505 for 2 min. Cursed enemies will not flee and will ignore Fear and Horror effects. Only one Curse per Warlock can be active on any one target." },
    [41] = { "Curse of Tongues", "Forces the target to speak in Demonic, increasing the casting time of all spells by 60%. Only one Curse per Warlock can be active on any one target. Lasts 30 sec." },
    [42] = { "Curse of Exhaustion", "Reduces the target's movement speed by 30% for 12 sec. Only one Curse per Warlock can be active on any one target." },
    [37] = { "Curse of Weakness", "Physical damage caused by the target is reduced by 37 for 2 min. Only one Curse per Warlock can be active on any one target." },
    -- Talents and talent abilities (TALENT in DoesItDie.lua): Forever's tooltips (foreverchanges.pro).
    [45] = { "Conflagrate", "Ignites a target that is already afflicted by your Immolate spell, dealing 172 to 216 Fire damage and consuming your Immolate effect." },
    [46] = { "Shadowburn", "Instantly blasts the target for 251 to 281 Shadow damage. If the target dies within 8 sec of Shadowburn, and yields experience or honor, the caster gains a Soul Shard." },
    [47] = { "Arcane Power", "For the next 15 sec, your spells deal 30% more damage while costing 30% more mana to cast." },
    [48] = { "Death Wish", "When activated, increases your Physical damage done by 20% and makes you immune to Fear effects, but increases all damage you take by 5%. Lasts 30 sec." },
    [49] = { "Amplify Curse", "Increases the effect of your next Curse of Weakness or Bane of Agony by 50%, or your next Curse of Exhaustion by 20%. Lasts 30 sec." },
    [50] = { "Kidney Shot", "Finishing move that stuns the target. Lasts longer per combo point:\\n1 point : 2 seconds\\n2 points: 3 seconds\\n3 points: 4 seconds\\n4 points: 5 seconds\\n5 points: 6 seconds" },
    [51] = { "Fireball", "Hurls a fiery ball that causes 425 to 541 Fire damage and an additional 60 Fire damage over 8 sec." },
    [52] = { "Pyroblast", "Hurls an immense fiery boulder that causes 520 to 646 Fire damage and an additional 44 Fire damage over 12 sec." },
    [15] = { "Explosive Trap", "Place a Fire trap that explodes when an enemy approaches, causing 201 to 257 Fire damage and 330 additional Fire damage over 20 sec to all within 10 yards. Trap will exist for 1 min. Only one Fire trap can be active at a time." },
}
local function spellNameAndDescription(id) return SPELLS[id][1], SPELLS[id][2] end
-- The player's channel as UnitChannelInfo reports it (nil: not channeling; "secret": unreadable).
local channelInfo
function UnitChannelInfo(unit)
    if unit ~= "player" or not channelInfo then return end
    if channelInfo == "secret" then return "x", "", 0, SECRET, SECRET, false, false, SECRET end
    return "x", "", 0, channelInfo.startAt * 1000, channelInfo.endAt * 1000, false, false, channelInfo.spellID
end
""" + chunk("local UPDATE_INTERVAL", "-- User options") + chunk(
    "local function schoolFromWords", "---------------------------------------------------------------------------\n-- Settings") + chunk(
    "local function onPetCast", "local petCastFrame") + """
local api = {}
function api.reset(waitMode, estimateDuringCast)
    for k in pairs(dotsByTarget) do dotsByTarget[k] = nil end
    if ampsByTarget then for k in pairs(ampsByTarget) do ampsByTarget[k] = nil end end
    for k in pairs(db.ticks) do db.ticks[k] = nil end
    for k in pairs(db.immune) do db.immune[k] = nil end
    if takeCombatTally then takeCombatTally() end
    db.tickWeights, db.overThousandChecked, db.crits, db.countCrits = nil, nil, nil, nil
    db.waitFirstTick = waitMode or "off"
    lastBuilder, lastDotCast, lastAmpCast, lastOutcome, armedTrap, comboCheck, builderAtSend = nil, nil, nil, nil, nil, nil, nil
    lastPetCast = nil
    trapPreview = nil
    for k in pairs(sentTargets) do sentTargets[k] = nil end
    db.estimateDuringCast = estimateDuringCast ~= false
    if dropCastInProgress then dropCastInProgress("reset") end
    resetComboCount()
    targetKey, plates, names, attackable, deadUnits, comboReading = "mob", {}, {}, {}, {}, nil
    petTargetSecret = false
    mouseoverCast.enabled, mouseoverCast.key, mouseoverCast.held = false, "NONE", false
    ComboFrame = nil
    playerClass = "DRUID"
    talentRank, TALENT.known, TALENT.readAt, db.rendAndTearScaled, db.talentScaled = nil, {}, -math.huge, nil, nil
    otherTalents, TALENT.buffs, TALENT.armed, TALENT.source = {}, {}, nil, nil
    TALENT.how, TALENT.details, knownSpells = {}, {}, {}
    C_Traits, C_ClassTalents, C_Spell = nil, nil, nil
    channelInfo = nil
    channel.pending, channel.recent, channel.dot = nil, nil, nil
    log = {}
end
function api.learn(spellID, perTick) db.ticks[spellID] = perTick end
-- Rend and Tear's rank. Sizes learned before (api.learn) are taken as unbuffed unless `migrate`: then they're the
-- old learned sizes that hold the bonus (TALENT.rescaleLearned).
function api.talent(rank, migrate)
    talentRank, TALENT.readAt = rank, -math.huge
    if not migrate then db.rendAndTearScaled = setmetatable({}, { __index = function() return { sure = true } end }) end
end
-- Other talents' ranks: name, rank, ... (the talent tree becomes readable). `migrate` as for api.talent.
function api.talents(...)
    local args = {...}
    for i = 1, #args, 2 do otherTalents[args[i]] = args[i + 1] end
    talentRank = talentRank or 0
    TALENT.readAt = -math.huge
    db.talentScaled = setmetatable({}, { __index = function() return true end })
end
-- Forever's trait tree (C_Traits, as its talent window reads it): name -> rank; nil takes it away. Node 1 holds
-- Rend and Tear by spell ID (overrideName empty), node 2 a two-choice node with Soul Siphon active, the rest by name.
function api.traits(ranks)
    C_SpecializationInfo = nil
    if not ranks then C_Traits, C_ClassTalents, C_Spell = nil, nil, nil; return end
    C_Spell = { GetSpellName = function(id) if id == 1223246 then return "Rend and Tear" end end }
    C_ClassTalents = { GetActiveConfigID = function() return 7 end }
    local nodes = {
        [1] = { entryIDs = { 11 }, activeRank = ranks["Rend and Tear"] or 0, currentRank = ranks.current or 0 },
        [2] = { entryIDs = { 21, 22 }, activeRank = ranks["Soul Siphon"] or 0,
            activeEntry = (ranks["Soul Siphon"] or 0) > 0 and { entryID = 22, rank = ranks["Soul Siphon"] } or nil },
        [3] = { entryIDs = { 31 }, activeRank = ranks["Fire Power"] or 0 },
    }
    local definitions = { [11] = { spellID = 1223246, overrideName = "" }, [21] = { overrideName = "Nightfall" },
        [22] = { overrideName = "Soul Siphon" }, [31] = { overrideName = "Fire Power" } }
    C_Traits = {
        GetConfigInfo = function(id) if id == 7 then return { treeIDs = { 70 } } end end,
        GetTreeNodes = function() return { 1, 2, 3 } end,
        GetNodeInfo = function(_, nodeID) return nodes[nodeID] end,
        GetEntryInfo = function(_, entryID) return { definitionID = entryID } end,
        GetDefinitionInfo = function(id) return definitions[id] end,
    }
    talentRank = nil -- the old API reads nothing, as on Forever
    TALENT.readAt = -math.huge
    db.talentScaled = setmetatable({}, { __index = function() return true end })
    db.rendAndTearScaled = setmetatable({}, { __index = function() return { sure = true } end })
end
-- A spell rescaled by an earlier build with the rank 1 guess (db.rendAndTearScaled[spellID] = true).
-- IsPlayerSpell's answer for a spell (nil: the function says nothing).
knownSpells = {}
function IsPlayerSpell(id) return knownSpells[id] end
function api.knowsSpell(id, known) knownSpells[id] = known end
function api.talentStatus() local out = {}; local p = print; print = function(l) out[#out + 1] = l end
    TALENT.status(); print = p; return table.concat(out, "\\n") end
function api.ratGuessed(spellID) db.rendAndTearScaled = { [spellID] = true } end
-- A spell rescaled while a rank 0 read was taken as sure (2026-12-08 build).
function api.ratSureOne(spellID) db.rendAndTearScaled = { [spellID] = { factor = 1, sure = true } } end
-- A second config, the spec group's combat config (id 8), where every talent reads 0, as in game on 2026-12-08.
function api.emptyCombatConfig()
    C_SpecializationInfo = { GetActiveSpecGroup = function() return 2 end,
        GetCombatConfigIDForSpecGroup = function(group) return 8 end }
    local info = C_Traits.GetConfigInfo
    local node = C_Traits.GetNodeInfo
    C_Traits.GetConfigInfo = function(id) if id == 8 then return { treeIDs = { 70 } } end return info(id) end
    C_Traits.GetNodeInfo = function(configID, nodeID)
        local n = node(configID, nodeID)
        if configID == 8 and n then return { entryIDs = n.entryIDs, activeRank = 0 } end
        return n
    end
    TALENT.readAt = -math.huge
end
function api.migrateTalents() db.talentScaled = {} end
-- What an execute hit of `name` (English) in `school` gets on the target now.
function api.hitFactor(name, school)
    local f, names = TALENT.hitFactor(unitKey("target"), name, school)
    return string.format("%.3f %s", f, names)
end
function api.biteFactor()
    local f, found = TALENT.bleedingFactor(unitKey("target"))
    return string.format("%.2f %s", f, tostring(found))
end
-- The one-time forgetting of sizes learned before the over-999 fix (forgetPreFixLearning): on, as after ADDON_LOADED.
function api.overThousandCheck() db.overThousandChecked = {} end
function api.learned(spellID) return db.ticks[spellID] end
-- Pressing the button (UNIT_SPELLCAST_SENT, which names the cast's target) and the server confirming it
-- (UNIT_SPELLCAST_SUCCEEDED).
function api.send(spellID, guid, targetName)
    if not guid then castCount = castCount + 1; guid = "cast-" .. castCount end
    onCastSent(spellID, guid, targetName); return guid
end
function api.succeed(spellID, guid)
    if onCastSucceeded then onCastSucceeded(guid, spellID) end
    return onPlayerCast(spellID, guid)
end
function api.cast(spellID) return api.succeed(spellID, api.send(spellID)) end
-- Channels: UNIT_SPELLCAST_CHANNEL_START with UnitChannelInfo reporting `length` seconds from now (nil: unreadable),
-- CHANNEL_UPDATE with the end moved to `endIn` seconds from now (pushback), CHANNEL_STOP (the channel is over).
function api.channelStart(spellID, length)
    channelInfo = length and { startAt = now, endAt = now + length, spellID = spellID } or "secret"
    return channel.onStart(spellID)
end
function api.channelUpdate(endIn) channelInfo.endAt = now + endIn; return channel.onUpdate() end
function api.channelStop() channelInfo = nil; return channel.onStop() end
-- The stop of an earlier channel arriving after the next one started (UnitChannelInfo shows the new one).
function api.lateChannelStop() return channel.onStop() end
-- A cast with a cast time, event by event as the addon's handler runs them (SENT comes before START). The
-- handlers are looked up by name, so without the feature these do nothing (and the checks fail instead of erroring).
function api.start(spellID, guid, targetName)
    api.send(spellID, guid, targetName)
    if onCastStart then onCastStart(guid, spellID) end
end
function api.name(unit, name) names[unit] = name end
function api.ended(event, spellID, guid) if onCastEnded then onCastEnded(event, guid, spellID) end end
function api.targetChanged() if dropCastInProgress then dropCastInProgress("target changed") end end
function api.target(key) targetKey = key; resetComboCount() end
function api.plate(unit, key) plates[unit] = key end
-- UNIT_AURA on the target: some aura changed (which one is unreadable).
function api.aura() startTrapPreview() end
-- Hits and avoids on the target, or on another unit (e.g. a nameplate).
function api.hit(amount, school, flag, unit) return onUnitCombat(unit or "target", "WOUND", flag or "", amount, school or 1) end
function api.avoid(action, school, unit) onUnitCombat(unit or "target", action, "", 0, school or 1) end
-- A hit whose amount the client hides (issue #26).
function api.hiddenHit(school, unit) return onUnitCombat(unit or "target", "WOUND", "", SECRET, school or 1) end
-- A hidden hit with its flag: "CRITICAL", "" or "secret" (an unreadable flag).
function api.hiddenHitFlag(school, flag)
    return onUnitCombat("target", "WOUND", flag == "secret" and SECRET or flag, SECRET, school or 1)
end
-- Count crits (the countCrits option), and this spell's crit record (db.crits).
function api.countCrits(on) db.countCrits = on end
function api.critsSeen(name, ticks, crits) db.crits = db.crits or {}; db.crits[name] = { ticks = ticks, crits = crits } end
function api.critsOf(name) local c = db.crits and db.crits[name]; return c and (c.crits .. "/" .. c.ticks) end
-- The damage meter after combat (local addition): pairs of spellID, total; "secret" for a hidden total.
function api.meter(...)
    local args, spells = {...}, {}
    for i = 1, #args, 2 do
        spells[#spells + 1] = { spellID = args[i], totalAmount = args[i + 1] == "secret" and SECRET or args[i + 1] }
    end
    return learnFromMeter(spells)
end
function api.weight(key) return db.tickWeights and db.tickWeights[key] end
function api.advance(seconds) now = now + seconds; housekeep(now) end
function api.time() return now end
function api.marker() local damage, count = targetRemainingDamage(); return damage .. " dmg from " .. count .. " DoT(s)" end
function api.markerOn(key) local total = 0; for _, e in ipairs(dotBreakdown(key)) do total = total + e.damage end; return math.floor(total + 0.5) .. " dmg" end
function api.counted() return countedPoints end
-- Any UNIT_COMBAT event (ABSORB, ...).
function api.raw(unit, action, amount, school) return onUnitCombat(unit, action, "", amount, school) end
function api.canAttack(unit, value) attackable[unit] = value end
function api.mouseoverCast(enabled, key, held)
    mouseoverCast.enabled, mouseoverCast.key, mouseoverCast.held = enabled, key or "NONE", held == true
end
function api.dead(unit, value) deadUnits[unit] = value end
function api.playerClass(class) playerClass = class end
-- The combat-end swap (PLAYER_REGEN_ENABLED): this combat's tally, the next one starting empty.
function api.endCombat() return takeCombatTally() end
function api.meterFor(counted, ...)
    local args, spells = {...}, {}
    for i = 1, #args, 2 do spells[#spells + 1] = { spellID = args[i], totalAmount = args[i + 1] } end
    return learnFromMeter(spells, counted)
end
-- What ns.forgetLearnedTick does to the store (the settings section isn't loaded here).
function api.forget(key) db.ticks[key] = nil; dropSnapshots(key) end
function api.comboAPI(points) comboReading = points end
-- Blizzard's combo point display showing `lit` of 5 points (nil: hidden).
function api.comboDisplay(lit)
    ComboFrame = { IsShown = function() return lit ~= nil end }
    for i = 1, 5 do
        _G["ComboPoint" .. i] = { IsShown = function() return true end,
            Highlight = { GetAlpha = function() return (lit and i <= lit) and 1 or 0 end } }
    end
end
function api.readCombo() local points = readComboPoints(); return points end
function api.currentCombo() local points, source = ns.currentComboPoints(); return tostring(points) .. " " .. source end
function api.setUnitPower(fn) UnitPower = fn end
function api.addClientNames(map) return ns.locale.addClientNames(NAME_TABLES, function(id) return map[id] end) end
function api.secretDead(unit, secret)
    local real = UnitIsDeadOrGhost
    if secret then
        UnitIsDeadOrGhost = function(u) if u == unit then return SECRET end return real(u) end
    end
end
function api.sentTarget(name) return sentTargetKey(name) end
function api.cacheCombo(points) lastComboPoints, lastComboAt = points, now end
function api.comboForCast() local points, source = comboPointsForCast(); return tostring(points) .. " " .. source end
function api.provisional()
    for _, entry in ipairs(dotBreakdown("mob")) do if entry.provisional then return true end end
    return false
end
function api.log() return table.concat(log, "\\n") end
-- A pet cast (UNIT_SPELLCAST_SUCCEEDED for "pet") on the mob behind "pettarget"; nil key: none readable.
function api.petTarget(key) plates.pettarget = key; petTargetSecret = false end
function api.petTargetUnreadable() plates.pettarget = nil; petTargetSecret = true end
function api.petCast(id, name, desc)
    if not name then local ok, n, d = pcall(spellNameAndDescription, id); name, desc = (ok and n or nil), (ok and d or nil) end
    onPetCast(id, true, name, desc)
end
function api.petStacks()
    local dots = dotsByTarget["mob"]
    local dot = dots and dots["Scorpid Poison"]
    return dot and (dot.stacks or 1) or 0
end
return api
"""

LUA = LuaRuntime(unpack_returned_tuples=True)
sim = LUA.execute(HARNESS)
failures = 0


def check(label, actual, expected):
    global failures
    ok = str(actual) == str(expected)
    failures += not ok
    print(f"{'PASS' if ok else 'FAIL'}  {label:<64} {actual}" + ("" if ok else f"   (expected {expected})"))


# Corruption: 4 ticks of 10, learned so it shows straight away.
sim.reset(); sim.learn(1, 10); sim.cast(1)
check("Corruption lands: shown immediately", sim.marker(), "40 dmg from 1 DoT(s)")
sim.advance(3); sim.hit(10, 32)
check("  after first tick", sim.marker(), "30 dmg from 1 DoT(s)")

sim.reset(); sim.learn(1, 10); sim.cast(1); sim.advance(0.1); sim.avoid("RESIST", 32)
check("Corruption resisted: dropped", sim.marker(), "0 dmg from 0 DoT(s)")
check("  log says dropped", "right after Corruption; dropped" in sim.log(), True)
sim.advance(2.9); sim.hit(10, 32)
check("  a same-school hit at tick time doesn't bring it back", sim.marker(), "0 dmg from 0 DoT(s)")

sim.reset(); sim.learn(2, 13); sim.cast(2); sim.advance(0.05); sim.hit(19, 1); sim.advance(0.25); sim.avoid("DODGE")
check("Rake hit, then an auto-attack dodged: still shown", sim.marker(), "39 dmg from 1 DoT(s)")
check("  Rake's combo point still counted", sim.counted(), 1)

sim.reset(); sim.learn(2, 13); sim.cast(2); sim.advance(0.05); sim.avoid("PARRY")
check("Rake parried: dropped", sim.marker(), "0 dmg from 0 DoT(s)")
check("  combo point taken back", sim.counted(), 0)

sim.reset(); sim.learn(1, 10); sim.avoid("MISS", 32); sim.advance(0.1); sim.cast(1)
check("Miss arrives just BEFORE the cast event: dropped", sim.marker(), "0 dmg from 0 DoT(s)")

# Player feedback (CurseForge): a bleed on a mob immune to bleeds still showed its full size. Rake's direct part
# hits and only the bleed is IMMUNE; the hit used to settle the cast, so the IMMUNE after it was ignored.
sim.reset(); sim.learn(2, 13); sim.cast(2); sim.advance(0.05); sim.hit(19, 1); sim.advance(0.05); sim.avoid("IMMUNE")
check("Rake hit, then its bleed IMMUNE: dropped", sim.marker(), "0 dmg from 0 DoT(s)")
check("  log says why", "IMMUNE after Rake's direct hit" in sim.log(), True)
check("  combo point still counted (the direct part landed)", sim.counted(), 1)
sim.advance(1.0); sim.hit(13, 1); sim.advance(3.0); sim.hit(13, 1)
check("  white hits at tick times don't bring it back", sim.marker(), "0 dmg from 0 DoT(s)")

sim.reset(); sim.learn(2, 13); sim.avoid("IMMUNE"); sim.advance(0.02); sim.hit(19, 1); sim.advance(0.05); sim.cast(2)
check("Same, both results just BEFORE the cast event: dropped", sim.marker(), "0 dmg from 0 DoT(s)")
check("  combo point still counted", sim.counted(), 1)

sim.reset(); sim.learn(2, 13); sim.cast(2); sim.advance(0.05); sim.hit(19, 1); sim.advance(1.0); sim.avoid("IMMUNE")
check("Rake hit, an IMMUNE a second later (something else): still shown", sim.marker(), "39 dmg from 1 DoT(s)")

sim.reset(); sim.learn(2, 13); sim.cast(2); sim.advance(0.05); sim.hit(19, 1); sim.advance(0.05)
sim.avoid("DODGE"); sim.advance(0.05); sim.avoid("IMMUNE")
check("Rake hit, an auto-attack dodged, then the bleed IMMUNE: dropped", sim.marker(), "0 dmg from 0 DoT(s)")

sim.reset(); sim.learn(8, 4); sim.cast(8); sim.advance(0.05); sim.hit(11, 4); sim.advance(0.05); sim.avoid("IMMUNE", 1)
check("Immolate hit, then a Physical IMMUNE (the pet's): waits for its first tick", sim.marker(), "0 dmg from 0 DoT(s)")
sim.advance(2.9); sim.hit(4, 4)
check("  its first tick shows it", sim.marker(), "16 dmg from 1 DoT(s)")

sim.reset(); sim.learn(8, 4); sim.cast(8); sim.advance(0.05); sim.hit(11, 4); sim.advance(0.05); sim.avoid("IMMUNE", 4)
check("Immolate hit, then a Fire IMMUNE: dropped", sim.marker(), "0 dmg from 0 DoT(s)")

# Replay of log 123506.4: first Corruption of the session (nothing learned). At its first tick a Shadow Bolt
# (26) and the real tick (10) land in the same instant, bolt first. Previously 26 was learned as the tick size.
sim.reset(); sim.cast(1); sim.advance(3.0); sim.hit(26, 32); sim.hit(10, 32)
check("Replay: Shadow Bolt + tick in the same instant: the 10 is the tick", sim.marker(), "30 dmg from 1 DoT(s)")
check("  log shows the swap", "SWAP Corruption tick: 26 was another hit, 10 is the tick" in sim.log(), True)
sim.reset(); sim.learn(1, 10); sim.cast(1); sim.advance(3.0); sim.hit(10, 32); sim.hit(26, 32)
check("  tick first, bolt second: no swap", sim.marker(), "30 dmg from 1 DoT(s)")

# Replay of the rest of that log: Corruption had learned 29 (from Shadow Bolts), so every real tick of 10-11
# was rejected and each cast was dropped as "never ticked". Two on-rhythm ticks now relearn it.
sim.reset(); sim.learn(1, 29); sim.cast(1)
sim.advance(3.0); sim.hit(11, 32)
check("Replay: learned 29, first real tick (11) still rejected", sim.marker(), "116 dmg from 1 DoT(s)")
sim.advance(3.0); sim.hit(10, 32)
check("  second on-rhythm tick (10): relearned, not dropped", sim.marker(), "21 dmg from 1 DoT(s)")
check("  and the saved tick size is fixed", sim.learned(1), 10.5)
sim.advance(3.0); sim.hit(11, 32)
check("  next tick matches normally", sim.marker(), "11 dmg from 1 DoT(s)")

sim.reset(); sim.learn(1, 10); sim.cast(1)
sim.advance(1.0); sim.hit(26, 32); sim.advance(1.0); sim.hit(27, 32)
check("Two off-rhythm Shadow Bolts don't trigger a relearn", sim.learned(1), 10)

# Replay of log 166015.8: Bane of Agony, 72 over 24s, back-loaded ticks 3,3,3,3,6,6,6,6,9,9,9,9 every 2s.
# Previously it learned 3, estimated half the damage, rejected the 6s, relearned, and dropped the 9s.
sim.reset(); sim.cast(6)
check("Replay: Bane of Agony estimate at cast is the full 72", sim.marker(), "72 dmg from 1 DoT(s)")
remaining = []
for amount in (3, 3, 3, 3, 6, 6, 6, 6, 9, 9, 9, 9):
    sim.advance(2.0); sim.hit(amount, 32)
    remaining.append(sim.marker().split()[0])
check("  remaining after each tick follows the ramp", remaining,
      ["69", "66", "63", "60", "54", "48", "42", "36", "27", "18", "9", "0"])
log = sim.log()
check("  all 12 ticks matched", log.count("TICK Bane of Agony"), 12)
check("  no relearn or unmatched hits", ("RELEARN" in log) or ("not matched" in log), False)
check("  learned the average tick (6)", float(sim.learned(6)), 6.0)
sim.advance(3.0); sim.cast(6)
check("  next cast starts from the learned average: 72", sim.marker(), "72 dmg from 1 DoT(s)")

# The same ramp on a German client: "Fluch der Pein" must get Agony's 2s ticks and shape from the name tables.
sim.reset(); sim.cast(12)
check("German: Fluch der Pein estimate at cast is the full 72", sim.marker(), "72 dmg from 1 DoT(s)")
for amount in (3, 3, 3, 3, 6, 6, 6, 6, 9, 9, 9, 9):
    sim.advance(2.0); sim.hit(amount, 32)
log = sim.log()
check("  all 12 ticks matched", log.count("TICK Fluch der Pein"), 12)
check("  no relearn or unmatched hits", ("RELEARN" in log) or ("not matched" in log), False)

# German builders count combo points ("Gewährt 1 Combopunkt"), and the German finisher reads its point table.
sim.reset(); sim.cast(10); sim.advance(0.05); sim.hit(19, 1)
sim.advance(1); sim.cast(10); sim.advance(0.05); sim.hit(19, 1)
check("German: two Krallenhieb, 2 combo points", sim.counted(), 2)
sim.advance(1); sim.cast(11)
check("  Zerfetzen uses the counted 2 points: 66 over 12s, every 2s",
      "2 combo points (counted): 66 dmg over 12s, school 1, tick every 2s" in sim.log(), True)

sim.reset(); sim.cast(13)
check("German: Feuerregen (Rain of Fire) is ignored", sim.marker(), "0 dmg from 0 DoT(s)")

# Replay of the in-game miss (log 99223.7): 2-point Rip missed, white hits of 20-22 kept landing near tick
# times. Previously a white hit at +2.6s "proved" the Rip and brought it back.
sim.reset(); sim.learn("4x2", 15.2)
sim.cast(3); sim.advance(0.05); sim.hit(20, 1); sim.advance(1); sim.cast(3); sim.advance(0.05); sim.hit(20, 1)
sim.advance(1); sim.cast(4); sim.avoid("MISS")
for t, amount in ((0.8, 20), (1.8, 20), (1.0, 21), (0.9, 22), (1.8, 20)):
    sim.advance(t); sim.hit(amount, 1)
check("Replay: missed Rip stays gone through white hits", sim.marker(), "0 dmg from 0 DoT(s)")

# Replay of log 1709052.4 (2026-11-09): a 2-point Rip with readable combo points got a MISS right after it, a
# white swing: the points were spent, so the Rip landed and comes back.
sim.reset(); sim.learn("4x2", 21.9); sim.comboAPI(2)
sim.cast(4); sim.comboAPI(0); sim.advance(0.05); sim.avoid("MISS", 1)
check("Rip + white miss: dropped at first", sim.marker(), "0 dmg from 0 DoT(s)")
sim.advance(0.5)
check("  points spent: Rip restored", sim.marker(), "131 dmg from 1 DoT(s)")
check("  log says restored", "spent: it landed, restored" in sim.log(), True)
sim.advance(1.45); sim.hiddenHit(1)
check("  and its first tick matches", "TICK Rip" in sim.log(), True)
# The Rip itself missed: its points are kept.
sim.reset(); sim.learn("4x2", 21.9); sim.comboAPI(2)
sim.cast(4); sim.advance(0.05); sim.avoid("MISS", 1); sim.advance(0.5)
check("Rip missed, points kept: stays dropped", sim.marker(), "0 dmg from 0 DoT(s)")
check("  log says it missed", "(had 2), it missed" in sim.log(), True)
# Points spent but the player tabbed away: the reading is for the new target, so it stays dropped.
sim.reset(); sim.learn("4x2", 21.9); sim.comboAPI(2)
sim.cast(4); sim.comboAPI(0); sim.advance(0.05); sim.avoid("MISS", 1); sim.target("other"); sim.advance(0.5)
check("Rip + miss, then tab: stays dropped", sim.markerOn("mob"), "0 dmg")
# The miss before the cast event (look-back), points spent: restored too.
sim.reset(); sim.learn("4x2", 21.9); sim.comboAPI(2)
guid = sim.send(4); sim.comboAPI(0); sim.avoid("MISS", 1); sim.advance(0.05); sim.succeed(4, guid); sim.advance(0.5)
check("Miss before Rip's cast event, points spent: restored", sim.marker(), "131 dmg from 1 DoT(s)")

# Replay of log 912822.1 (2026-11-22): Rake with 4 readable combo points, a white swing's PARRY just before the
# cast event. The points went to 5, so the Rake landed (it ticked) and comes back.
sim.reset(); sim.comboAPI(4)
guid = sim.send(2); sim.avoid("PARRY", 1); sim.comboAPI(5); sim.advance(0.05); sim.succeed(2, guid)
check("Rake + white parry before the cast event: dropped at first", sim.marker(), "0 dmg from 0 DoT(s)")
sim.advance(0.5)
check("  points gained: Rake restored", sim.marker(), "39 dmg from 1 DoT(s)")
check("  log says gained", "(had 4), gained: it landed, restored" in sim.log(), True)
check("  its point counted again", sim.counted(), 1)
sim.advance(2.45); sim.hiddenHit(1)
check("  and its first tick matches", "TICK Rake" in sim.log(), True)
# A dodge right after the cast event, points gained: restored too.
sim.reset(); sim.comboAPI(2)
sim.cast(2); sim.comboAPI(3); sim.advance(0.05); sim.avoid("DODGE", 1); sim.advance(0.5)
check("Rake + white dodge after it, points gained: restored", sim.marker(), "39 dmg from 1 DoT(s)")
# The Rake itself was dodged: no point, stays dropped.
sim.reset(); sim.comboAPI(2)
sim.cast(2); sim.advance(0.05); sim.avoid("DODGE", 1); sim.advance(0.5)
check("Rake dodged, points unchanged: stays dropped", sim.marker(), "0 dmg from 0 DoT(s)")
check("  log says it missed", "(had 2), it missed" in sim.log(), True)
# Already at 5 points (log 912905.2): the points can't say, so it stays dropped (errs low).
sim.reset(); sim.comboAPI(5)
sim.cast(2); sim.advance(0.05); sim.avoid("DODGE", 1); sim.advance(0.5)
check("Rake + dodge at 5 points: stays dropped", sim.marker(), "0 dmg from 0 DoT(s)")
check("  log says it can't tell", "already 5 points, can't tell" in sim.log(), True)
# Points unreadable (secret): stays dropped, as before.
sim.reset()
sim.cast(2); sim.advance(0.05); sim.avoid("DODGE", 1); sim.advance(0.5)
check("Rake + dodge, points unreadable: stays dropped", sim.marker(), "0 dmg from 0 DoT(s)")

# Replay of a landed 3-point Rip (log 99200.3): ticks 21,21,20,20 every ~2s, with white hits of the SAME size
# in between. All four ticks must be matched and no white hit.
sim.reset()
for _ in range(3):
    sim.cast(3); sim.advance(0.05); sim.hit(20, 1); sim.advance(1)
start = 0.0
sim.cast(4)
events = [(0.9, 21), (1.3, 20), (1.9, 21), (2.5, 21), (3.5, 20), (3.9, 21), (4.3, 22), (5.5, 22), (6.0, 20),
          (6.8, 46), (8.0, 20)]
for at, amount in events:
    sim.advance(at - start); start = at; sim.hit(amount, 1)
lines = sim.log().split("\n")
cast_at = float(next(line for line in lines if "CAST Rip" in line).split()[0])
ticks = [round(float(line.split()[0]) - cast_at, 1) for line in lines if "TICK Rip" in line]
check("Replay: landed 3-point Rip matches exactly its 4 ticks", len(ticks), 4)
check("  and they're the right ones (seconds after the cast)", ticks, [1.9, 3.9, 6.0, 8.0])

# Rend (3 ticks of 15 every 3s) with white hits of ~20 and white crits of ~40 in between.
sim.reset(); sim.learn(5, 15); sim.cast(5)
sim.advance(2.95); sim.hit(20, 1)
check("Rend: white hit (20) at tick time isn't a tick (learned 15)", sim.marker(), "45 dmg from 1 DoT(s)")
sim.advance(0.05); sim.hit(15, 1)
check("  the real tick (15) is", sim.marker(), "30 dmg from 1 DoT(s)")
sim.advance(0.15); sim.hit(15, 1)
check("  a second 15 right after the tick isn't another tick", sim.marker(), "30 dmg from 1 DoT(s)")
sim.advance(0.85); sim.hit(15, 1)
check("  a 15 off the 3s rhythm (+1s) isn't a tick", sim.marker(), "30 dmg from 1 DoT(s)")
sim.advance(1.95); sim.hit(41, 1, "CRITICAL")
check("  white crit (41) at tick time isn't a tick crit", sim.marker(), "30 dmg from 1 DoT(s)")
sim.advance(0.05); sim.hit(30, 1, "CRITICAL")
check("  tick crit (30 = 2x15) is", sim.marker(), "15 dmg from 1 DoT(s)")
check("  and doesn't raise the expected tick size", "expecting 15.0 for this tick" in sim.log().split("\n")[-1], True)

sim.reset(); sim.learn(1, 10); sim.avoid("MISS"); sim.advance(1.0); sim.cast(1)
check("Old miss (1s before cast): ignored, shown", sim.marker(), "40 dmg from 1 DoT(s)")

sim.reset(); sim.learn(1, 10); sim.cast(1); sim.advance(3); sim.hit(10, 32); sim.advance(1)
sim.cast(1); sim.advance(0.1); sim.avoid("RESIST", 32)
check("Corruption ticking, recast resisted: earlier one kept", sim.marker(), "30 dmg from 1 DoT(s)")

sim.reset(); sim.cast(3); sim.advance(0.05); sim.hit(27, 1); sim.advance(1); sim.cast(3); sim.advance(0.05); sim.avoid("DODGE")
sim.advance(1); sim.cast(3); sim.advance(0.05); sim.hit(27, 1)
check("Claw hit, Claw dodged, Claw hit: 2 combo points", sim.counted(), 2)
sim.advance(1); sim.cast(4)
check("  Rip uses the counted 2 points", "2 combo points (counted)" in sim.log(), True)

sim.reset("unsure"); sim.cast(1)
check("'When unsure', never seen tick: waits", sim.marker(), "0 dmg from 0 DoT(s)")
sim.advance(3); sim.hit(10, 32)
check("  first tick: shown with the real tick size", sim.marker(), "30 dmg from 1 DoT(s)")

# Replay of log 253548.7: Serpent Sting (10 over 15s, first cast of the session) with the arrow's travel time:
# the first tick came 3.7s after the cast, not 3s, with Arcane Shot and auto shots around it. Previously the
# late tick went unmatched and the sting was dropped as "never ticked" at +6.5s.
sim.reset(); sim.cast(7)
sim.advance(2.2); sim.hit(28, 64); sim.hit(15, 1)
sim.advance(1.5); sim.hit(4, 8)
check("Replay: Serpent Sting's first tick 3.7s after the cast is matched", "TICK Serpent Sting 4" in sim.log(), True)
sim.advance(0.5); sim.hit(13, 1); sim.advance(2.1); sim.hit(14, 1)
check("  not dropped as never ticked", "DROP" in sim.log(), False)
remaining = []
for amount in (3, 3, 3, 4):  # at 6.7, 9.7, 12.7, 15.7s
    sim.advance(3.0 if remaining else 0.4)
    sim.hit(amount, 8)
    remaining.append(sim.marker().split()[0])
check("  the other four ticks keep the landing's rhythm", sim.log().count("TICK Serpent Sting"), 5)
check("  and count down to zero", remaining[-1], "0")
sim.advance(1.0)
check("  expires after the fifth tick", "EXPIRE Serpent Sting" in sim.log(), True)

sim.reset(); sim.learn(7, 3); sim.cast(7); sim.advance(3.7)
check("Serpent Sting in flight: no tick lost before the first one lands", sim.marker(), "15 dmg from 1 DoT(s)")
sim.advance(3.5); sim.advance(3.0)
check("  never ticks at all: still dropped", "DROP Serpent Sting" in sim.log(), True)

# Issue #62: Serpent Sting on a Harvest Watcher (NPC 114) never lands and no IMMUNE comes. After two such drops on
# that creature type, the next sting waits for its first tick there; another creature type still shows at once.
watcher = "Creature-0-11338-0-6909624-114-30A18C758A"
def sting_never_ticks(guid):
    sim.target(guid); sim.cast(7); sim.advance(3.7); sim.advance(3.5); sim.advance(3.0)
sim.reset(); sim.learn(7, 3)
sting_never_ticks(watcher)
check("Immune mob, first drop: counted", "IMMUNE 114:Serpent Sting: 1 of 2" in sim.log(), True)
sting_never_ticks("Creature-0-11338-0-6909624-114-30A18C7FFF")
check("  second drop on another Harvest Watcher: counted", "IMMUNE 114:Serpent Sting: 2 of 2" in sim.log(), True)
sim.target("Creature-0-11338-0-6909624-114-30A18C8000"); sim.cast(7)
check("  third Harvest Watcher: nothing shown", sim.marker(), "0 dmg from 0 DoT(s)")
check("  logged as waiting", "IMMUNE? Serpent Sting" in sim.log(), True)
sim.advance(3.7); sim.hit(3, 8)
check("  it ticks after all: shown", sim.marker(), "12 dmg from 1 DoT(s)")
check("  and forgotten", "IMMUNE forgotten: 114:Serpent Sting" in sim.log(), True)
sim.advance(15); sim.target("Creature-0-11338-0-6909624-114-30A18C8001"); sim.cast(7)
check("  next Harvest Watcher: shown at once again", sim.marker(), "15 dmg from 1 DoT(s)")
sim.reset(); sim.learn(7, 3)
sting_never_ticks(watcher); sting_never_ticks(watcher)
sim.target("Creature-0-11338-0-6909624-115-30A18C9000"); sim.cast(7)
check("  another creature type: shown at once", sim.marker(), "15 dmg from 1 DoT(s)")
sim.reset(); sim.learn(7, 3)
sting_never_ticks("mob"); sting_never_ticks("mob")
check("  a mob without a creature GUID (plate key, secret): nothing remembered", "IMMUNE " in sim.log(), False)

sim.reset(); sim.learn(1, 10); sim.cast(1); sim.advance(3.8); sim.hit(10, 32)
check("Corruption (no travel): a tick 0.8s late still doesn't count", "TICK Corruption" in sim.log(), False)

# Focus casts (issue #12): UNIT_SPELLCAST_SENT names the cast's target, so a /cast [@focus] macro's DoT goes on
# the focus when that name is the focus's and not the target's.
sim.reset(); sim.target("A"); sim.plate("focus", "B"); sim.succeed(6, sim.send(6, None, "B"))
check("[@focus] Agony: on the focus", sim.markerOn("B"), "72 dmg")
check("  not on the target", sim.marker(), "0 dmg from 0 DoT(s)")
sim.reset(); sim.target("A"); sim.plate("focus", "B"); sim.succeed(6, sim.send(6, None, "A"))
check("Agony cast at the target, with a focus: on the target", sim.marker(), "72 dmg from 1 DoT(s)")
sim.reset(); sim.target("A"); sim.plate("focus", "B"); sim.name("target", "Boar"); sim.name("focus", "Boar")
sim.succeed(6, sim.send(6, None, "Boar"))
check("Same-named target and focus: on the target, as before", sim.marker(), "72 dmg from 1 DoT(s)")
sim.reset(); sim.target("A"); sim.name("focus", "B"); sim.succeed(6, sim.send(6, None, "B"))
check("Focus whose GUID is secret: skipped, not put on the target", sim.marker(), "0 dmg from 0 DoT(s)")
sim.reset(); sim.learn(8, 4); sim.target("A"); sim.plate("focus", "B"); sim.start(8, "cast-1", "B")
check("[@focus] Immolate while casting: estimated on the focus", sim.markerOn("B"), "20 dmg")
check("  not on the target", sim.marker(), "0 dmg from 0 DoT(s)")
sim.succeed(8, "cast-1")
check("  lands on the focus", sim.markerOn("B"), "20 dmg")

# Player feedback: tab-dotting. An instant DoT's cast event comes a round trip after the button press; a player
# who tabs straight away has a new target by then.
sim.reset(); sim.target("A"); guid = sim.send(6); sim.target("B"); sim.succeed(6, guid)
check("Agony sent on A, tabbed to B before the cast event: on A", sim.markerOn("A"), "72 dmg")
check("  and not on B", sim.marker(), "0 dmg from 0 DoT(s)")
check("  log names the mob", "on A, the target when sent" in sim.log(), True)

# Player feedback: "it forgets previous targets" when chain pulling. Ticks on a mob that's neither the target
# nor on a visible nameplate never reach the addon; that isn't proof the DoT didn't land.
sim.reset(); sim.learn(1, 10); sim.target("A"); sim.cast(1); sim.advance(0.5); sim.target("B"); sim.advance(9)
check("Corruption on A, tabbed away, A's ticks unseen: still tracked", sim.markerOn("A"), "10 dmg")
check("  not dropped as never ticked", "DROP" in sim.log(), False)
sim.target("A")
check("  back on A: shown", sim.marker(), "10 dmg from 1 DoT(s)")
sim.advance(3)
check("  and expires on time", sim.markerOn("A"), "0 dmg")

sim.reset(); sim.learn(1, 10); sim.target("A"); sim.cast(1); sim.target("B"); sim.plate("nameplate1", "A"); sim.advance(7)
check("Same, but A's nameplate is up and no tick came: dropped", "DROP Corruption" in sim.log(), True)

sim.reset(); sim.learn(1, 10); sim.target("A"); sim.cast(1); sim.target("B"); sim.plate("nameplate1", "A")
sim.advance(3); sim.hit(10, 32, "", "nameplate1")
check("Ticks on A's nameplate still count after tabbing away", sim.markerOn("A"), "30 dmg")

# Player feedback: Agony sometimes not recognized. The pet's (or a groupmate's) melee avoids right after the cast
# were taken as the spell's outcome.
sim.reset(); sim.learn(6, 6); sim.cast(6); sim.advance(0.1); sim.avoid("DODGE")
check("Agony, pet's melee dodged right after: ignored", sim.marker(), "72 dmg from 1 DoT(s)")
sim.advance(0.1); sim.avoid("RESIST", 32)
check("  the spell's own resist right after still drops it", sim.marker(), "0 dmg from 0 DoT(s)")

sim.reset(); sim.learn(6, 6); sim.cast(6); sim.advance(0.05); sim.hit(30, 1); sim.advance(0.1); sim.avoid("RESIST", 32)
check("Agony, pet's melee hit, then the spell's resist: dropped", sim.marker(), "0 dmg from 0 DoT(s)")

sim.reset(); sim.learn(6, 6); sim.cast(6); sim.advance(0.1); sim.avoid("MISS", 1)
check("Agony, a Physical miss right after: waits for its first tick", sim.marker(), "0 dmg from 0 DoT(s)")
sim.advance(1.9)
check("  first tick shows it (and flashes)", sim.hit(3, 32), "mob")
check("  with the ramp's remaining damage", sim.marker(), "69 dmg from 1 DoT(s)")

sim.reset(); sim.learn(6, 6); sim.cast(6); sim.advance(0.1); sim.avoid("MISS", 1); sim.advance(5)
check("  it never ticks: dropped", "DROP Bane of Agony" in sim.log(), True)

sim.reset(); sim.learn(6, 6); sim.plate("nameplate2", "other"); sim.cast(6); sim.advance(0.1)
sim.avoid("RESIST", 32, "nameplate2")
check("A resist on another mob doesn't touch the target's Agony", sim.marker(), "72 dmg from 1 DoT(s)")

sim.reset(); sim.learn(5, 15); sim.cast(5); sim.advance(0.05); sim.avoid("PARRY")
check("Rend (Physical) parried: still dropped straight away", sim.marker(), "0 dmg from 0 DoT(s)")

# Estimate during casting: Immolate (cast time; 20 Fire over 15s = 5 ticks of 4, learned) shows from the start
# of its cast, and the cast's own result takes over.
sim.reset(); sim.learn(8, 4); sim.start(8, "cast-1")
check("Casting Immolate: shown while casting", sim.marker(), "20 dmg from 1 DoT(s)")
check("  as a provisional entry", sim.provisional(), True)
sim.advance(2.5)
check("  still the full estimate late in the cast", sim.marker(), "20 dmg from 1 DoT(s)")
sim.succeed(8, "cast-1")
check("  cast lands: replaced, not added", sim.marker(), "20 dmg from 1 DoT(s)")
check("  by the landed DoT (no provisional entry left)", sim.provisional(), False)
sim.ended("UNIT_SPELLCAST_STOP", 8, "cast-1"); sim.advance(1.0)
check("  STOP after the success doesn't remove it", sim.marker(), "20 dmg from 1 DoT(s)")
sim.advance(2.0); sim.hit(4, 4)
check("  first tick counts as usual", sim.marker(), "16 dmg from 1 DoT(s)")

sim.reset(); sim.learn(8, 4); sim.start(8, "cast-1"); sim.advance(1.0)
sim.ended("UNIT_SPELLCAST_STOP", 8, "cast-1"); sim.succeed(8, "cast-1")
check("Casting Immolate, STOP just before SUCCEEDED: one DoT", sim.marker(), "20 dmg from 1 DoT(s)")
sim.advance(1.0)
check("  still there after the STOP grace", sim.marker(), "20 dmg from 1 DoT(s)")

sim.reset(); sim.learn(8, 4); sim.start(8, "cast-1"); sim.advance(1.0)
sim.ended("UNIT_SPELLCAST_INTERRUPTED", 8, "cast-1")
check("Casting Immolate, interrupted: gone", sim.marker(), "0 dmg from 0 DoT(s)")
sim.advance(3.0); sim.hit(4, 4)
check("  and a Fire hit later doesn't bring it back", sim.marker(), "0 dmg from 0 DoT(s)")

sim.reset(); sim.learn(8, 4); sim.start(8, "cast-1"); sim.advance(1.0)
sim.ended("UNIT_SPELLCAST_FAILED", 8, "cast-1")
check("Casting Immolate, failed: gone", sim.marker(), "0 dmg from 0 DoT(s)")

sim.reset(); sim.learn(8, 4); sim.start(8, "cast-1"); sim.advance(0.5)
sim.ended("UNIT_SPELLCAST_FAILED", 8, "cast-2")
check("Casting Immolate, another press of it fails: still shown", sim.marker(), "20 dmg from 1 DoT(s)")
sim.ended("UNIT_SPELLCAST_STOP", 8, "cast-1")
check("  STOP without a success: kept briefly", sim.marker(), "20 dmg from 1 DoT(s)")
sim.advance(0.6)
check("  then gone", sim.marker(), "0 dmg from 0 DoT(s)")

sim.reset(); sim.learn(8, 4); sim.start(8, "cast-1"); sim.advance(0.5); sim.targetChanged()
check("Casting Immolate, target changed: gone", sim.marker(), "0 dmg from 0 DoT(s)")

# Refreshing an Immolate that is ticking: the cast stands in for it, and an interrupted refresh leaves the old
# one exactly as it was, including a tick that landed during the cast.
sim.reset(); sim.learn(8, 4); sim.start(8, "cast-1"); sim.succeed(8, "cast-1")
sim.advance(3.0); sim.hit(4, 4); sim.advance(1.0)
check("Immolate ticking", sim.marker(), "16 dmg from 1 DoT(s)")
sim.start(8, "cast-2")
check("  refresh being cast: replaces it, not added", sim.marker(), "20 dmg from 1 DoT(s)")
sim.advance(2.0); sim.hit(4, 4)
check("  old one's tick during the cast", "TICK Immolate 4" in sim.log().split("\n")[-1], True)
sim.ended("UNIT_SPELLCAST_INTERRUPTED", 8, "cast-2")
check("  refresh interrupted: the old one is back, with its tick", sim.marker(), "12 dmg from 1 DoT(s)")
sim.start(8, "cast-3"); sim.advance(1.5); sim.succeed(8, "cast-3")
check("  refresh cast again and landed: one fresh DoT", sim.marker(), "20 dmg from 1 DoT(s)")

sim.reset(); sim.learn(8, 4); sim.cast(1); sim.start(8, "cast-1")
check("Corruption up, casting Immolate: both count", sim.marker(), "60 dmg from 2 DoT(s)")

sim.reset(); sim.start(9, "cast-1")
check("Casting Shadow Bolt (no DoT): nothing shown", sim.marker(), "0 dmg from 0 DoT(s)")
sim.reset("always"); sim.learn(8, 4); sim.start(8, "cast-1")
check("'Always' wait for first tick: not shown while casting either", sim.marker(), "0 dmg from 0 DoT(s)")


# Option off: the same casts give exactly what they give without the cast events at all.
def play(with_cast_events, estimate):
    sim.reset("off", estimate); sim.learn(8, 4)
    seen = []
    for guid, interrupt in (("cast-1", False), ("cast-2", True), ("cast-3", False)):
        if with_cast_events:
            sim.start(8, guid)
        seen.append(sim.marker())
        sim.advance(1.5)
        if with_cast_events and interrupt:
            sim.ended("UNIT_SPELLCAST_INTERRUPTED", 8, guid)
        elif with_cast_events:
            sim.succeed(8, guid); sim.ended("UNIT_SPELLCAST_STOP", 8, guid)
        elif not interrupt:
            sim.cast(8)
        seen.append(sim.marker())
        sim.advance(1.5); sim.hit(4, 4)
        seen.append(sim.marker())
    return seen, [line.split(" ", 1)[1] for line in sim.log().split("\n") if line]


check("Option off: casts with START/STOP events same as without", play(True, False), play(False, False))
check("  (and on, they differ)", play(True, True) != play(False, True), True)

# Player feedback: Immolation Trap wasn't tracked. Placing it only arms it; the DoT starts on whichever mob takes
# its first tick (138 = 690 / 5 ticks every 3s), which comes one interval after the trap springs.
sim.reset(); sim.cast(14)
check("Immolation Trap placed: nothing shown yet", sim.marker(), "0 dmg from 0 DoT(s)")
sim.advance(8)
check("  first tick on the target: shown (and flashes)", sim.hit(140, 4), "mob")
check("  with 4 ticks left at the observed size", sim.marker(), "560 dmg from 1 DoT(s)")
for amount in (138, 139, 140, 138):
    sim.advance(3); sim.hit(amount, 4)
check("  the other 4 ticks matched", sim.log().count("TICK Immolation Trap"), 4)
check("  and it counts down to zero", sim.marker().split()[0], "0")
sim.advance(3); sim.hit(139, 4)
check("  a used trap doesn't spring again", sim.log().count("sprung"), 1)

sim.reset(); sim.plate("nameplate1", "B"); sim.cast(14); sim.advance(10); sim.hit(138, 4, "", "nameplate1")
check("Trap sprung on another mob (seen on its nameplate): on that mob", sim.markerOn("B"), "552 dmg")
check("  not on the target", sim.marker(), "0 dmg from 0 DoT(s)")

sim.reset(); sim.cast(14); sim.advance(1); sim.hit(138, 4)
check("A Fire hit sooner than one tick after placing isn't the trap", sim.marker(), "0 dmg from 0 DoT(s)")
sim.reset(); sim.cast(14); sim.advance(5); sim.hit(900, 4); sim.hit(20, 4); sim.hit(138, 1)
check("Fire hits far off the trap's size, or other schools, aren't it", sim.marker(), "0 dmg from 0 DoT(s)")
sim.reset(); sim.cast(14); sim.advance(62); sim.hit(138, 4)
check("A trap sprung at the end of its minute still counts", sim.marker(), "552 dmg from 1 DoT(s)")
sim.reset(); sim.cast(14); sim.advance(70); sim.hit(138, 4)
check("  but not a hit after that", sim.marker(), "0 dmg from 0 DoT(s)")
sim.reset(); sim.cast(14); sim.advance(2); sim.cast(15); sim.advance(5); sim.hit(138, 4)
check("Explosive Trap placed after it replaces the armed trap", sim.marker(), "0 dmg from 0 DoT(s)")
sim.reset(); sim.learn(14, 200); sim.cast(14); sim.advance(5); sim.hit(138, 4)
check("With a learned size, a hit far off it isn't the trap", sim.marker(), "0 dmg from 0 DoT(s)")
sim.advance(1); sim.hit(205, 4)
check("  one close to it is", sim.marker(), "820 dmg from 1 DoT(s)")

# Player feedback (hunter, carrion bird): a phantom Immolation Trap marker (690 here) came and went on the mob being
# fought, before and after Serpent Sting, minutes after the trap was placed. Any aura change on the target (the pet's
# Demoralizing Screech debuff every 10s, Serpent Sting, Hunter's Mark) started the trap's aura preview, and a trap
# that never sprang stayed armed past its minute.
sim.reset(); sim.cast(14); sim.advance(5); sim.aura()
check("Trap placed, an aura on the target 5s later: previewed as the trap firing", sim.marker(), "690 dmg from 1 DoT(s)")
sim.reset(); sim.cast(14); sim.advance(211); sim.aura()
check("  211s later (the trap only exists for 1 min): not the trap", sim.marker(), "0 dmg from 0 DoT(s)")
sim.reset(); sim.cast(14); sim.advance(10); sim.aura(); sim.advance(5)
check("A preview with no first tick on its schedule is dropped", sim.marker(), "0 dmg from 0 DoT(s)")
sim.advance(5); sim.aura()
check("  the next aura on that same mob (the screech again): no new preview", sim.marker(), "0 dmg from 0 DoT(s)")
sim.target("other"); sim.aura()
check("  an aura on another mob still previews", sim.marker(), "690 dmg from 1 DoT(s)")
sim.reset(); sim.cast(14); sim.advance(10); sim.aura(); sim.advance(5); sim.advance(5); sim.hit(138, 4)
check("  the trap's own first tick on the first mob still starts it", sim.marker(), "552 dmg from 1 DoT(s)")
sim.reset(); sim.cast(14); sim.advance(10); sim.aura(); sim.advance(5); sim.cast(14); sim.advance(5); sim.aura()
check("  a new trap may preview on that mob again", sim.marker(), "690 dmg from 1 DoT(s)")

# PR #14 (Ironship). Two DoTs of one school ticking for the same amount in the same instant: two hits from one
# token, not a copy. Previously the second was dropped as a duplicate and its DoT as "never ticked".
def ticks(name):
    return sim.log().count("TICK " + name)


sim.reset(); sim.learn(1, 10); sim.learn(16, 10); sim.cast(1); sim.cast(16)
for _ in range(2):
    sim.advance(3); sim.hit(10, 32); sim.hit(10, 32)
check("Corruption + SW:Pain ticking 10 at once: both ticks counted", (ticks("Corruption"), ticks("Shadow Word: Pain")),
      (2, 2))
sim.advance(3.5)
check("  neither dropped", "DROP" in sim.log(), False)
sim.reset(); sim.learn(1, 10); sim.learn(16, 10); sim.plate("nameplate1", "mob"); sim.cast(1); sim.cast(16)
sim.advance(3)
sim.hit(10, 32); sim.hit(10, 32, "", "nameplate1"); sim.hit(10, 32); sim.hit(10, 32, "", "nameplate1")
check("  each also seen on its nameplate (interleaved): one tick each", (ticks("Corruption"),
      ticks("Shadow Word: Pain")), (1, 1))
sim.reset(); sim.learn(1, 10); sim.plate("nameplate1", "mob"); sim.cast(1)
sim.advance(3); sim.hit(10, 32); sim.hit(10, 32, "", "nameplate1")
check("One DoT's tick seen on target and nameplate: counted once", sim.marker(), "30 dmg from 1 DoT(s)")

# A fully absorbed tick (ABSORB, 0) still proves the DoT is on; previously it was dropped as never ticked.
sim.reset(); sim.learn(1, 10); sim.cast(1)
for _ in range(3):
    sim.advance(3); sim.raw("target", "ABSORB", 0, 32)
check("Corruption's ticks absorbed by a shield: still tracked", sim.marker(), "10 dmg from 1 DoT(s)")
check("  the 0s don't teach a tick size", sim.learned(1), 10)
sim.reset(); sim.learn(1, 10); sim.learn(16, 10); sim.cast(1); sim.cast(16)
sim.advance(3); sim.raw("target", "ABSORB", 0, 32)
check("  an absorbed tick two DoTs could own: ignored", (ticks("Corruption"), ticks("Shadow Word: Pain")), (0, 0))

# Same-slot swap judged by the size learned before the cast, not the tooltip's (which leaves out attack power).
sim.reset(); sim.learn(2, 26); sim.cast(2); sim.advance(0.05); sim.hit(19, 1)
sim.advance(2.95); sim.hit(20, 1); sim.advance(0.1); sim.hit(26, 1)
check("Rake (learned 26, tooltip 13): a white 20 just before its 26 tick: swapped", "SWAP Rake" in sim.log(), True)
check("  learned size stays 26", sim.learned(2), 26)

# Combo points: a cached reading belongs to the target it was built on.
sim.reset(); sim.target("A"); sim.cacheCombo(5); sim.advance(1); sim.target("B")
check("5 points cached on A, finisher on B: points unknown (errs low)", sim.comboForCast(), "nil unknown")
# Blizzard's combo point display: only when the API has no number, never raising a readable one.
sim.reset(); sim.comboAPI(None); sim.comboDisplay(3)
check("API secret, display shows 3: 3", sim.readCombo(), 3)
sim.reset(); sim.comboAPI(2); sim.comboDisplay(5)
check("API reads 2, display shows 5: the API's 2", sim.readCombo(), 2)
sim.reset(); sim.comboAPI(None)
check("API secret, no display: unknown", sim.readCombo(), None)

# Soft targets: a friendly hard target never takes a cast; a cast named for the soft enemy goes on it.
sim.reset(); sim.target("friend"); sim.canAttack("target", False); sim.plate("softenemy", "B")
sim.succeed(1, sim.send(1, None, "B"))
check("Friendly target, DoT cast at soft enemy B: on B", (sim.markerOn("B"), sim.markerOn("friend")),
      ("40 dmg", "0 dmg"))
sim.reset(); sim.target("A"); sim.canAttack("target", True); sim.plate("softenemy", "B")
sim.succeed(1, sim.send(1, None, "B"))
check("Enemy target A, DoT cast at soft enemy B (mouseover): on B", (sim.markerOn("B"), sim.markerOn("A")),
      ("40 dmg", "0 dmg"))
sim.reset(); sim.target("A"); sim.canAttack("target", True); sim.plate("softenemy", "B")
sim.succeed(1, sim.send(1, None, "A"))
check("  cast at A itself: on A", (sim.markerOn("A"), sim.markerOn("B")), ("40 dmg", "0 dmg"))
# CurseForge comment (2026-11-07): /cast [@mouseover] without soft targeting. The mob under the mouse is only the
# "mouseover" unit, not the soft enemy.
sim.reset(); sim.target("A"); sim.canAttack("target", True); sim.plate("mouseover", "B")
sim.succeed(1, sim.send(1, None, "B"))
check("[@mouseover] Corruption on B, target A, no soft target: on B", (sim.markerOn("B"), sim.markerOn("A")),
      ("40 dmg", "0 dmg"))
sim.reset(); sim.target(None); sim.plate("mouseover", "B")
sim.succeed(1, sim.send(1, None, "B"))
check("  same with no target at all: on B", sim.markerOn("B"), "40 dmg")
# CurseForge comment (2026-11-08): Blizzard's native Mouseover Cast, no macro. In a pack the mob under the mouse
# has the target's name, so only the setting tells.
sim.reset(); sim.target("A"); sim.canAttack("target", True); sim.plate("mouseover", "B"); sim.canAttack("mouseover", True)
sim.name("target", "Wolf"); sim.name("mouseover", "Wolf"); sim.mouseoverCast(True, "NONE")
sim.succeed(1, sim.send(1, None, "Wolf"))
check("Native mouseover cast on same-named B, target A: on B", (sim.markerOn("B"), sim.markerOn("A")),
      ("40 dmg", "0 dmg"))
sim.reset(); sim.target("A"); sim.canAttack("target", True); sim.plate("mouseover", "B"); sim.canAttack("mouseover", True)
sim.name("target", "Wolf"); sim.name("mouseover", "Wolf"); sim.mouseoverCast(False)
sim.succeed(1, sim.send(1, None, "Wolf"))
check("  setting off: on the target A", (sim.markerOn("A"), sim.markerOn("B")), ("40 dmg", "0 dmg"))
sim.reset(); sim.target("A"); sim.canAttack("target", True); sim.plate("mouseover", "B"); sim.canAttack("mouseover", True)
sim.name("target", "Wolf"); sim.name("mouseover", "Wolf"); sim.mouseoverCast(True, "SHIFT", False)
sim.succeed(1, sim.send(1, None, "Wolf"))
check("  its key not held: on the target A", (sim.markerOn("A"), sim.markerOn("B")), ("40 dmg", "0 dmg"))
sim.reset(); sim.target("A"); sim.canAttack("target", True); sim.plate("mouseover", "B"); sim.canAttack("mouseover", True)
sim.mouseoverCast(True, "SHIFT", True)
sim.succeed(1, sim.send(1, None, None))
check("  key held, cast names no one: on B", (sim.markerOn("B"), sim.markerOn("A")), ("40 dmg", "0 dmg"))
sim.reset(); sim.target("A"); sim.canAttack("target", True); sim.plate("mouseover", "B"); sim.canAttack("mouseover", True)
sim.mouseoverCast(True, "NONE")
sim.succeed(1, sim.send(1, None, "A"))
check("  cast names the target, not the mouseover: on A", (sim.markerOn("A"), sim.markerOn("B")), ("40 dmg", "0 dmg"))

# Issue #26: Forever hides UNIT_COMBAT amounts in combat, while action and school stay readable. Hits are then
# matched to DoTs on school and timing alone, and teach no tick size.
sim.reset(); sim.cast(16)
check("Hidden amounts: SW:Pain (description 10/tick) shown on cast", sim.marker(), "40 dmg from 1 DoT(s)")
sim.advance(3); sim.hiddenHit(32)
check("  hidden hit on its rhythm: counted as a tick", sim.marker(), "30 dmg from 1 DoT(s)")
check("  logged as a hidden tick", "TICK Shadow Word: Pain (amount hidden)" in sim.log(), True)
for _ in range(2):
    sim.advance(3); sim.hiddenHit(32)
check("  three ticks later: still there, one tick left", sim.marker(), "10 dmg from 1 DoT(s)")
check("  never dropped as 'never ticked'", "DROP" in sim.log(), False)
check("  no size learned from hidden hits", sim.learned(16), None)

sim.reset(); sim.cast(16)
sim.advance(3); sim.advance(3.5)
check("Hidden amounts, no hits at all (resisted): still dropped", sim.marker(), "0 dmg from 0 DoT(s)")

sim.reset(); sim.cast(16)
sim.advance(1.5); sim.hiddenHit(32); sim.advance(3); sim.hiddenHit(32); sim.advance(2)
check("Hidden hits off the DoT's rhythm: not ticks, dropped", sim.marker(), "0 dmg from 0 DoT(s)")

sim.reset(); sim.cast(16)
sim.advance(3); sim.hiddenHit(1); sim.advance(3.5)
check("Hidden Physical hit at a Shadow DoT's tick time: not its tick", sim.marker(), "0 dmg from 0 DoT(s)")

sim.reset(); sim.learn(1, 10); sim.cast(1); sim.advance(1); sim.cast(16)
sim.advance(2); sim.hiddenHit(32); sim.advance(1); sim.hiddenHit(32)
check("Hidden: Corruption and SW:Pain a second apart each take their own tick",
      (ticks("Corruption"), ticks("Shadow Word: Pain")), (1, 1))

sim.reset(); sim.learn(1, 10); sim.plate("nameplate1", "mob"); sim.cast(1); sim.cast(16)
sim.advance(3)
sim.hiddenHit(32); sim.hiddenHit(32, "nameplate1"); sim.hiddenHit(32); sim.hiddenHit(32, "nameplate1")
check("Hidden: two Shadow DoTs ticking at once, each hit also on the plate: one tick each",
      (ticks("Corruption"), ticks("Shadow Word: Pain")), (1, 1))

sim.reset(); sim.learn(16, 12); sim.cast(16); sim.advance(3); sim.hit(12, 32); sim.advance(3); sim.hiddenHit(32)
check("Readable tick then a hidden one: learned size kept, both count", (sim.learned(16), ticks("Shadow Word")),
      (12, 2))
check("  estimate uses the learned size", sim.marker(), "24 dmg from 1 DoT(s)")

# CurseForge comment (2026-11-07): Rend's marker ran out a tick before Rend. With hidden amounts, white hits just
# ahead of each tick were taken for it and re-anchored the bleed earlier and earlier; the real ticks then fell
# outside the window. A bleed's hidden hits now count on the cast's schedule without moving it.
sim.reset(); sim.learn(2, 13); sim.cast(2)
sim.advance(2.6); sim.hiddenHit(1); sim.advance(0.4); sim.hiddenHit(1)   # white at 2.6, tick 1 at 3.0
sim.advance(2.4); sim.hiddenHit(1); sim.advance(0.6); sim.hiddenHit(1)   # white at 5.4, tick 2 at 6.0
sim.advance(2.2); sim.hiddenHit(1)                                      # white at 8.2
sim.advance(0.3)
check("Hidden: white hits just before Rake's ticks: last tick still shown at 8.5s", sim.marker(),
      "13 dmg from 1 DoT(s)")
sim.advance(0.4)
check("  and at 8.9s, just before it lands (it used to be gone by now)", sim.marker(), "13 dmg from 1 DoT(s)")
sim.advance(0.1); sim.hiddenHit(1)                                      # tick 3 at 9.0
check("  three ticks counted, one per slot", ticks("Rake"), 3)
sim.advance(0.5)
check("  gone after the last tick", sim.marker(), "0 dmg from 0 DoT(s)")
sim.reset(); sim.learn(2, 13); sim.cast(2); sim.advance(3); sim.hiddenHit(1); sim.advance(0.2); sim.hiddenHit(1)
check("Hidden: a white hit right after Rake's tick: not a second tick", ticks("Rake"), 1)


# Local addition: real tick sizes from the damage meter after combat, while hit amounts are hidden in combat.
def hidden_ticks(n, every, school):
    for _ in range(n):
        sim.advance(every); sim.hiddenHit(school)

sim.reset(); sim.cast(16); hidden_ticks(4, 3, 32)
check("Meter: SW:Pain 4 hidden ticks, meter total 48: learns 12", (sim.meter(16, 48), sim.learned(16)), (1, 12))
check("  logged", "LEARN Shadow Word: Pain: meter 48 over 4 tick(s)" in sim.log(), True)
check("  next cast estimates from it", (sim.cast(16), sim.marker())[1], "48 dmg from 1 DoT(s)")

sim.reset(); sim.cast(6); hidden_ticks(12, 2, 32)
check("Meter: Agony 12 ticks (shape 0.5/1/1.5), total 65: average tick 5.4", (sim.meter(6, 65), sim.learned(6)), (1, 5.4))
sim.reset(); sim.cast(6); hidden_ticks(10, 2, 32)
check("Meter: Agony mob dies after 10 ticks (factors 9), total 54: 6", (sim.meter(6, 54), sim.learned(6)), (1, 6))

sim.reset(); sim.cast(8); hidden_ticks(5, 3, 4)
check("Meter: Immolate 11 upfront + 20 over 5 ticks, total 37: tick 4.8", (sim.meter(8, 37), sim.learned(8)), (1, 4.8))

sim.reset(); sim.cast(16); hidden_ticks(4, 3, 32)
check("Meter: total 10x the description: not learned", (sim.meter(16, 400), sim.learned(16)), (0, None))
sim.reset(); sim.cast(16); hidden_ticks(1, 3, 32)
check("Meter: only one tick counted: not learned", (sim.meter(16, 12), sim.learned(16)), (0, None))
sim.reset(); sim.cast(16); hidden_ticks(4, 3, 32)
check("Meter: secret total: not learned", (sim.meter(16, "secret"), sim.learned(16)), (0, None))
sim.reset(); sim.cast(16); hidden_ticks(4, 3, 32)
check("Meter: spell missing from the meter: not learned", (sim.meter(999, 50), sim.learned(16)), (0, None))
check("  and the tally starts over", (sim.meter(16, 48), sim.learned(16)), (0, None))

sim.reset(); sim.cast(16); hidden_ticks(4, 3, 32); sim.meter(16, 48)
sim.cast(16); hidden_ticks(4, 3, 32)
check("Meter: second fight 14/tick blends with 12 (4 ticks each): 13", (sim.meter(16, 56), sim.learned(16), sim.weight(16)), (1, 13, 8))

sim.reset(); sim.cast(16)
for _ in range(4):
    sim.advance(3); sim.hit(10, 32)
check("Meter: readable ticks learn as before, meter doesn't override", (sim.meter(16, 80), sim.learned(16)), (0, 10))

# Upstream bug fixes (Ironship / DoesItDiePlus).
# The upfront hit in every English wording, in German, and none guessed for other languages.
sim.reset(); sim.cast(2); hidden_ticks(3, 3, 1)
check("Meter: Rake 19 upfront ('and an additional') + 39 over 3 ticks, total 72: 16.1 (was 24)",
      (sim.meter(2, 72), sim.learned(2)), (1, 16.1))
sim.reset(); sim.cast(17); hidden_ticks(4, 3, 4)
check("Meter: Flame Shock 20 'immediately' + 28 over 4 ticks, total 56: 8.2 (was 14)",
      (sim.meter(17, 56), sim.learned(17)), (1, 8.2))
sim.reset(); sim.cast(19); hidden_ticks(5, 3, 4)
check("Meter: German Immolate 11 upfront ('sowie') + 20, total 37: 4.8 (was 7.4)",
      (sim.meter(19, 37), sim.learned(19)), (1, 4.8))
sim.reset(); sim.cast(18); hidden_ticks(5, 3, 4)
check("Meter: French Immolate, upfront hit unknown: not learned", (sim.meter(18, 60), sim.learned(18)), (0, None))
check("  logged", "can't be told apart" in sim.log(), True)
# The meter counts every mob, the tally only what DoesItDie saw.
sim.reset(); sim.target("A"); sim.cast(16); sim.target("B"); sim.cast(16); hidden_ticks(4, 3, 32)
check("Meter: SW:Pain on A (never seen ticking) and B: not learned", (sim.meter(16, 96), sim.learned(16)), (0, None))
check("  logged", "never showed a tick" in sim.log(), True)
sim.reset(); sim.cast(16); hidden_ticks(4, 3, 32); sim.target(None); sim.cast(16)
check("Meter: a second cast with no known target: not learned", (sim.meter(16, 96), sim.learned(16)), (0, None))
sim.reset(); sim.cast(16); hidden_ticks(2, 3, 32); sim.endCombat(); hidden_ticks(2, 3, 32)
check("Meter: ticks of a DoT cast in the previous combat: not learned", (sim.meter(16, 48), sim.learned(16)), (0, None))
sim.reset(); sim.cast(16); hidden_ticks(4, 3, 32); fight_a = sim.endCombat()
sim.cast(16); hidden_ticks(4, 3, 32)
check("Meter: a new pull right after: fight B's tally alone against fight B's meter (12)",
      (sim.meter(16, 48), sim.learned(16)), (1, 12))
sim.reset(); sim.cast(16)
for _ in range(2):
    sim.advance(3); sim.hit(11, 32)
hidden_ticks(2, 3, 32)
check("Meter: readable and hidden ticks in one combat: the readable size stands",
      (sim.meter(16, 46), sim.learned(16)), (0, 11))

# Crits (CurseForge request: an option to count them). The meter's total has crits in it; they're taken out so the
# learned size is a normal tick's, and "Count crits" adds them back as the spell's crit rate.
sim.reset(); sim.cast(16)
for flag in ["", "CRITICAL", "", ""]:
    sim.advance(3); sim.hiddenHitFlag(32, flag)
check("Crits: SW:Pain 3 normal + 1 crit (1.5x), meter 54: learns 12, not 13.5", (sim.meter(16, 54), sim.learned(16)), (1, 12))
check("  logged", "1 crit(s) out" in sim.log(), True)
check("  the crit counted for the spell", sim.critsOf("Shadow Word: Pain"), "1/4")
sim.reset(); sim.cast(16)
for flag in ["", "", "", ""]:
    sim.advance(3); sim.hiddenHitFlag(32, flag)
check("Crits: no crits, meter 48: 12 as before", (sim.meter(16, 48), sim.learned(16)), (1, 12))
sim.reset(); sim.critsSeen("Shadow Word: Pain", 40, 20); sim.cast(16)
for _ in range(4):
    sim.advance(3); sim.hiddenHitFlag(32, "secret")
check("Crits: flags unreadable: the spell's usual rate (20 in 50 with the prior) is taken out, meter 57.6: 12",
      (sim.meter(16, 57.6), sim.learned(16)), (1, 12))
check("  unreadable flags aren't counted", sim.critsOf("Shadow Word: Pain"), "20/40")
sim.reset(); sim.learn(16, 12); sim.critsSeen("Shadow Word: Pain", 90, 30); sim.cast(16)
check("Count crits off (default): 4 x 12", sim.marker(), "48 dmg from 1 DoT(s)")
sim.countCrits(True)
check("Count crits on: 30 crits in 100 (with the prior), x1.15: 55", sim.marker(), "55 dmg from 1 DoT(s)")
sim.reset(); sim.learn(2, 13); sim.countCrits(True); sim.cast(2)
check("Count crits on, Rake, nothing seen and no crit chance readable: as before", sim.marker(), "39 dmg from 1 DoT(s)")
sim.reset(); sim.learn(2, 13); sim.critsSeen("Rake", 10, 5); sim.countCrits(True); sim.cast(2)
check("Count crits on, Rake (physical, 2x): 5 crits in 20, x1.25: 49", sim.marker(), "49 dmg from 1 DoT(s)")

# Lacerate stacks (in-game log 2026-11-13): a new stack keeps the running tick rhythm and refreshes the duration.
# Each recast used to restart the tick schedule, so no tick matched and Lacerate was dropped as "never ticked".
def at(t):  # advance to `t` seconds after the scenario's start
    sim.advance(base + t - sim.time())

sim.reset(); base = sim.time(); sim.learn(20, 4); sim.cast(20)
at(1.5); sim.cast(20); at(3.05); sim.hiddenHit(1); at(4.5); sim.cast(20)
check("Lacerate x3 (stacked at 1.5 and 4.5): 5 ticks left on the beat x 4 x 3", sim.marker(), "60 dmg from 1 DoT(s)")
check("  the log names the stack", "stack 3" in sim.log(), True)
for t in (6.05, 9.05, 12.05, 15.05, 18.05):
    at(t); sim.hiddenHit(1)
check("  every tick matched (1 before the third stack, 5 after)", ticks("Lacerate"), 6)
check("  none dropped as never ticked", "DROP" in sim.log(), False)
at(18.5)
check("  gone after the refreshed duration", sim.marker(), "0 dmg from 0 DoT(s)")
check("  meter 85 over factors 2 + 5x3 = 17: learns 5 per application", (sim.meter(20, 85), sim.learned(20)), (1, 5))

sim.reset(); base = sim.time(); sim.learn(20, 4); sim.cast(20)
for t in (1, 2):
    at(t); sim.cast(20)
at(3.05); sim.hiddenHit(1)
for t in (3.5, 4.5, 5.5):
    at(t); sim.cast(20)
check("Lacerate cast 6 times: capped at 5 stacks (5 ticks x 4 x 5)", sim.marker(), "100 dmg from 1 DoT(s)")

sim.reset(); base = sim.time(); sim.learn(20, 4); sim.cast(20); at(3.05); sim.hiddenHit(1); at(3.5); sim.cast(20); at(3.55); sim.avoid("DODGE")
check("Lacerate stack dodged: the 1-stack one stays (4 ticks x 4)", sim.marker(), "16 dmg from 1 DoT(s)")
for t in (6.05, 9.05, 12.05, 15.05):
    at(t); sim.hiddenHit(1)
check("  the dodged cast doesn't stop the meter learning (25 over 5 ticks)", (sim.meter(20, 25), sim.learned(20)),
      (1, 5))

sim.reset(); base = sim.time(); sim.learn(20, 4); sim.cast(20); at(3); sim.hit(4, 1); at(4); sim.cast(20); at(6); sim.hit(8, 1)
check("Readable ticks: 4 at 1 stack, 8 at 2 stacks: both match, still 4 per application",
      (ticks("Lacerate"), sim.learned(20)), (2, 4))

# Replay of the 2026-11-13 log at 92550.3 (times relative to it): four Lacerates 1.5s apart, every Physical hit
# (white hits and the bleed alike, amounts hidden). The bleed stayed on the first cast's beat (.3/.5 after it).
sim.reset(); base = sim.time(); sim.learn(20, 4)
events = [(0, "cast"), (0, 1), (0.2, 1), (1.5, "cast"), (1.5, 1), (2.2, 1), (3.0, "cast"), (3.0, 1), (3.2, 1),
          (4.5, "cast"), (4.5, 1), (5.6, 1), (6.2, 1), (7.2, 1), (9.2, 1), (12.2, 1), (15.2, 1), (18.3, 1), (19.5, 1)]
for t, what in events:
    at(t)
    if what == "cast":
        sim.cast(20)
    else:
        sim.hiddenHit(what)
check("Replay 92550.3: Lacerate x4 ticks through to its refreshed end", ticks("Lacerate"), 5)
check("  not dropped as never ticked", "DROP" in sim.log(), False)

# Forever's hunters have a Lacerate too (406 over 21 sec, no stacks): a recast refreshes it, as any other DoT.
sim.reset(); sim.playerClass("HUNTER"); sim.learn(21, 10); sim.cast(21); sim.advance(1.5); sim.cast(21)
check("Hunter's Lacerate recast: refreshed, not stacked (7 ticks x 10)", sim.marker(), "70 dmg from 1 DoT(s)")
check("  the log names no stack", "stack 2" in sim.log(), False)

# A DoT keeps the size it was applied with until its own first tick; Forget reaches it.
sim.reset(); sim.learn(16, 15); sim.target("A"); sim.cast(16); sim.target("B"); sim.cast(16)
sim.advance(3); sim.hit(18, 32)
check("Learned 15, B's tick of 18 moves the store: A's untouched DoT keeps 15 a tick",
      (sim.learned(16), sim.markerOn("A")), (18, "60 dmg"))
sim.forget(16)
check("  after Forget, A follows the store again (the description's 10)", sim.markerOn("A"), "40 dmg")

# A corpse as the hard target: the cast goes to the soft enemy, also when both have the same name.
sim.reset(); sim.target("corpse"); sim.canAttack("target", True); sim.dead("target", True)
sim.plate("softenemy", "B"); sim.name("target", "Wolf"); sim.name("softenemy", "Wolf")
sim.succeed(1, sim.send(1, None, "Wolf"))
check("Dead hard target and a same-named soft enemy: the DoT goes on the soft enemy",
      (sim.markerOn("B"), sim.markerOn("corpse")), ("40 dmg", "0 dmg"))

# Upstream bug fixes (Ironship / DoesItDiePlus, round 2).
# 1. An avoided cast dealt no upfront hit: learnFromMeter must not subtract its upfront hit from the meter total.
sim.reset(); sim.cast(8); hidden_ticks(5, 3, 4)
sim.advance(1); sim.cast(8); sim.avoid("RESIST", 4)
check("Meter: Immolate cast 1 ticks (37), cast 2 resisted: avoids subtracting cast 2's upfront hit (4.8, was 3.5)",
      (sim.meter(8, 37), sim.learned(8)), (1, 4.8))

# 2. A landed Rip recast dropped by a simultaneous white-swing miss is still restored when the old Rip expired during
# the 0.5s combo-point check window.
sim.reset(); sim.learn("4x2", 21.9); sim.comboAPI(2); sim.cast(4)  # 2-point Rip (131 over 12s, every 2s)
for _ in range(5):
    sim.advance(2.0); sim.hiddenHit(1)     # keep the first Rip alive up to 10s
sim.advance(2.2)                           # 12.2s: past 12s, expires at 12.45s (inside the 0.5s check window)
sim.comboAPI(2); sim.cast(4); sim.comboAPI(0); sim.advance(0.05); sim.avoid("MISS", 1)
sim.advance(0.55)                          # old Rip expires at 12.45s; check runs at 12.75s -> must restore new Rip
check("Rip recast + white miss while old Rip expires during 0.5s check: restored", sim.marker(), "131 dmg from 1 DoT(s)")

# 3. Lacerate stacked right after an early tick (within TICK_MATCH_WINDOW): schedule must not roll back and double-count.
sim.reset(); base = sim.time(); sim.learn(20, 4); sim.cast(20)
at(3.0); sim.hiddenHit(1)                  # tick 1
at(5.85); sim.hiddenHit(1)                 # tick 2 lands 0.15s early (slot 6.0 already consumed)
at(5.95); sim.cast(20)                     # stack 2 cast before nominal 6.0
at(6.10); sim.hiddenHit(1)                 # white hit right after 6.0 must NOT double-count slot 6.0
check("Lacerate stacked right after early tick: white hit doesn't double-count the tick", ticks("Lacerate"), 2)
check("  next tick is 9.0, 5 ticks left at 2 stacks (40 dmg, not 48)", sim.marker(), "40 dmg from 1 DoT(s)")

# Sizes learned while "1,002" read as 2 (up to v0.9.4) are forgotten once, at the first cast whose tooltip reads 1000+.
sim.reset(); sim.overThousandCheck(); sim.learn(22, 7.5); sim.learn(6, 3); sim.cast(22)
check("Over 999: Agony's old learned size is forgotten at its first cast", sim.learned(22), None)
check("  and other spells keep theirs", sim.learned(6), 3)
sim.learn(22, 85); sim.cast(22)
check("  only once: a size learned since stays", sim.learned(22), 85)
sim.reset(); sim.overThousandCheck(); sim.learn("23x1", 30); sim.learn("23x5", 4); sim.learn(23, 1); sim.learn(2, 13)
sim.comboAPI(1); sim.cast(23)
check("Over 999: a finisher at 1 point (420) keeps its sizes", (sim.learned("23x1"), sim.learned("23x5")), (30, 4))
sim.comboAPI(5); sim.cast(23)
check("  at 5 points (1,200) every point count's size is forgotten", (sim.learned("23x1"), sim.learned("23x5"), sim.learned(23)), (None, None, None))
check("  and other spells keep theirs", sim.learned(2), 13)
sim.reset(); sim.overThousandCheck(); sim.learn(24, 20); sim.cast(24)
check("Over 999: an upfront hit over 999 (Immolate, 400 DoT) forgets too", sim.learned(24), None)
sim.reset(); sim.learn(22, 7.5); sim.cast(22)
check("Over 999: nothing forgotten without the check table (no ADDON_LOADED yet)", sim.learned(22), 7.5)

# 4. Pet DoTs (Scorpid Poison): applications stack on the mob the pet is on, capped, and a refresh at the cap adds none.
sim.reset(); sim.petTarget("mob"); sim.petCast(25)
check("Scorpid Poison: one stack, 5 ticks of 2", sim.petStacks(), 1)
check("  marker counts it", sim.marker(), "10 dmg from 1 DoT(s)")
sim.petCast(25); sim.petCast(25)
check("  two more applications: 3 stacks", sim.petStacks(), 3)
sim.petCast(25); sim.petCast(25)
check("  capped at 5", sim.petStacks(), 5)
sim.petCast(25)
check("  a refresh at the cap adds no stack", sim.petStacks(), 5)
# The pet has a target but its key is unreadable (secret GUID, no plate): the cast is dropped, not put on another mob.
sim.reset(); sim.petTargetUnreadable(); sim.petCast(25)
check("Scorpid Poison with an unreadable pet target: dropped", sim.marker(), "0 dmg from 0 DoT(s)")
# A dodged, parried or missed application adds no stack (issue #79): stackOnto carries ticksSeen over, so missed
# ticks could never drop it, and it stayed until the poison expired.
sim.reset(); sim.petTarget("mob"); sim.petCast(25); sim.advance(2); sim.hiddenHit(8); sim.advance(1)
sim.petCast(25)
check("Scorpid Poison: a ticked poison takes a second stack", sim.petStacks(), 2)
sim.advance(0.1); sim.avoid("DODGE", 1)
check("  dodged right after the cast: back to 1 stack", sim.petStacks(), 1)
sim.petCast(25); sim.advance(0.05); sim.avoid("MISS", 8)
check("  missed: still 1 stack", sim.petStacks(), 1)
sim.advance(0.1); sim.avoid("PARRY", 1); sim.petCast(25)
check("  parried just before the cast event: still 1 stack", sim.petStacks(), 1)
sim.advance(1); sim.petCast(25); sim.advance(0.5); sim.avoid("DODGE", 1)
check("  a dodge after the outcome window is the pet's swing: 2 stacks", sim.petStacks(), 2)
sim.reset(); sim.petTarget("mob"); sim.petCast(25); sim.advance(0.1); sim.avoid("DODGE", 1)
check("  a dodged first application: dropped", sim.marker(), "0 dmg from 0 DoT(s)")

# Channels: the cast's DoT takes the channel's real start and end (UnitChannelInfo), pushback moves the end, a stop
# ends it.
def channel_fight(start_first, length=5.0):
    sim.reset(); sim.learn(26, 51)
    if start_first:
        sim.send(26); sim.channelStart(26, length); sim.succeed(26, "cast-x")
    else:
        sim.cast(26); sim.channelStart(26, length)

for start_first in (False, True):
    order = "CHANNEL_START first" if start_first else "cast event first"
    channel_fight(start_first)
    check(f"Drain Life ({order}): 5 ticks of 51", sim.marker(), "255 dmg from 1 DoT(s)")
    check("  log says it follows the channel", "CHANNEL Drain Life started: 5.00s, 5 ticks every 1.00s" in sim.log(), True)
    sim.advance(1.0); sim.hit(51, 32)
    check("  after its first tick", sim.marker(), "204 dmg from 1 DoT(s)")

channel_fight(False)
sim.advance(1.0); sim.hit(51, 32); sim.advance(0.5)
sim.channelUpdate(2.1)  # pushback: ends at 3.6s instead of 5s
check("Drain Life pushed back to 3.6s: ticks at 2s and 3s left", sim.marker(), "102 dmg from 1 DoT(s)")
check("  log says so", "CHANNEL Drain Life pushed back: ends 1.40s earlier, 2 tick(s) left" in sim.log(), True)
sim.advance(0.5); sim.hit(51, 32)
check("  a tick after the pushback keeps the shortened end", sim.marker(), "51 dmg from 1 DoT(s)")
sim.advance(1.0); sim.hit(51, 32)
check("  last tick", sim.marker(), "0 dmg from 1 DoT(s)")
sim.advance(0.6); sim.channelStop()
check("  the stop at its (new) end changes nothing", "stopped" in sim.log(), False)
sim.advance(1.0)
check("  then it's gone", sim.marker(), "0 dmg from 0 DoT(s)")

channel_fight(False)
sim.advance(1.0); sim.hit(51, 32); sim.advance(1.0); sim.hit(51, 32); sim.advance(0.5); sim.channelStop()
check("Drain Life stopped at 2.5s (moved): nothing more", sim.marker(), "0 dmg from 1 DoT(s)")
check("  log says so", "CHANNEL Drain Life stopped 2.50s early, 0 tick(s) still landing" in sim.log(), True)
sim.advance(0.5); sim.hit(51, 32)
check("  a Shadow hit at the old tick time isn't taken for a tick", "TICK Drain Life" in sim.log().split("stopped")[-1], False)

channel_fight(False, length=4.0)  # haste: 5 ticks in 4s
check("Drain Life hasted to 4s: still 5 ticks", sim.marker(), "255 dmg from 1 DoT(s)")
sim.advance(0.8); sim.hit(51, 32); sim.advance(0.8); sim.hit(51, 32)
check("  ticks every 0.8s match", (sim.log().count("TICK Drain Life"), sim.marker()), (2, "153 dmg from 1 DoT(s)"))

channel_fight(False)
sim.advance(1.0); sim.hiddenHit(32); sim.advance(1.0); sim.hiddenHit(32)
check("Drain Life with hidden amounts: ticks still counted", sim.marker(), "153 dmg from 1 DoT(s)")

# Mind Flay recast before it ends (clipping): the old channel's stop must not end the new one, in either order.
sim.reset(); sim.learn(27, 130); sim.cast(27); sim.channelStart(27, 3.0)
sim.advance(1.0); sim.hit(130, 32); sim.advance(0.5)
sim.channelStop(); sim.send(27); sim.channelStart(27, 3.0); sim.succeed(27, "cast-y")
check("Mind Flay clipped and recast (stop, start, cast): the new one's 390", sim.marker(), "390 dmg from 1 DoT(s)")
sim.reset(); sim.learn(27, 130); sim.cast(27); sim.channelStart(27, 3.0)
sim.advance(1.5); sim.cast(27); sim.channelStart(27, 3.0); sim.lateChannelStop()
check("  old channel's stop arriving after the new start: ignored", sim.marker(), "390 dmg from 1 DoT(s)")

# A different channel started before the previous one's stop arrived (issue #80): Drain Life right after Drain Soul.
sim.reset(); sim.learn(29, 84); sim.learn(26, 51); sim.cast(29); sim.channelStart(29, 15.0)
sim.advance(3.0); sim.hit(84, 32); sim.advance(0.5)
sim.cast(26); sim.channelStart(26, 5.0); sim.lateChannelStop()
check("Drain Soul replaced by Drain Life, its stop late: only Drain Life's 255 left", sim.marker(), "255 dmg from 2 DoT(s)")
check("  log says so", "CHANNEL Drain Soul replaced by Drain Life" in sim.log(), True)
sim.reset(); sim.learn(29, 84); sim.learn(26, 51); sim.cast(29); sim.channelStart(29, 15.0)
sim.advance(3.0); sim.hit(84, 32); sim.advance(0.5)
sim.send(26); sim.channelStart(26, 5.0); sim.succeed(26, "cast-z"); sim.lateChannelStop()
check("  same with CHANNEL_START before the cast event", sim.marker(), "255 dmg from 2 DoT(s)")

# Wrack (issue #80): its new tooltip reads as a 6s channel, and it speeds up Corruption, Siphon Life and Bane of Agony
# on its mob, so the damage meter has more of their ticks than were counted: no meter learning in that combat.
sim.reset(); sim.cast(43); sim.channelStart(43, 6.0)
check("Wrack: 6 ticks of 60", sim.marker(), "360 dmg from 1 DoT(s)")
sim.reset(); sim.cast(1); hidden_ticks(2, 3, 32); sim.advance(0.5); sim.cast(43); sim.channelStart(43, 6.0)
check("Wrack on Corruption's mob: Corruption not learned from the meter", (sim.meter(1, 20), sim.learned(1)), (0, None))
check("  log says why", "WRACK speeds up Corruption on mob" in sim.log(), True)
sim.reset(); sim.cast(1); hidden_ticks(2, 3, 32); sim.advance(0.5); sim.target("other"); sim.cast(43)
sim.channelStart(43, 6.0); sim.target("mob")
check("  Wrack on another mob: Corruption still learns", (sim.meter(1, 20), sim.learned(1)), (1, 10))
sim.reset(); sim.cast(43); sim.channelStart(43, 6.0); sim.advance(1.0); sim.cast(1)
check("  Corruption cast while Wrack is on its mob: marked too", "WRACK speeds up Corruption on mob" in sim.log(), True)
sim.reset(); sim.cast(1); hidden_ticks(4, 3, 32)
check("  no Wrack: Corruption learns as before", (sim.meter(1, 40), sim.learned(1)), (1, 10))

# Wrack on other clients (German player, CurseForge 2026-12-13: doubled tick sizes again): only the English tooltip
# was read and only the English name known, so Wrack made no DoT and nothing kept Corruption from learning.
sim.reset(); sim.cast(1316697); sim.channelStart(1316697, 6.0)
check("German Wrack (by ID): 6 ticks of 60", sim.marker(), "360 dmg from 1 DoT(s)")
sim.reset(); sim.cast(60); hidden_ticks(2, 3, 32); sim.advance(0.5); sim.cast(1316697); sim.channelStart(1316697, 6.0)
check("  on German Corruption's mob: Corruption not learned", (sim.meter(60, 20), sim.learned(60)), (0, None))
check("  log says why", "WRACK speeds up Verderbnis on mob" in sim.log(), True)
sim.reset(); sim.cast(1316697); sim.channelStart(1316697, 6.0); sim.advance(1.0); sim.cast(60)
check("  Corruption cast while German Wrack is on its mob: marked too", "WRACK speeds up Verderbnis on mob" in sim.log(), True)
sim.reset(); sim.cast(60); hidden_ticks(4, 3, 32)
check("  no Wrack: German Corruption learns", (sim.meter(60, 40), sim.learned(60)), (1, 10))
for wid, lang in ((69, "German"), (61, "Russian"), (62, "French (no-break space before %)"), (63, "Spanish"), (64, "Portuguese"),
                  (65, "Korean"), (66, "Chinese")):
    sim.reset(); sim.cast(wid)
    check(f"{lang} Wrack (by name): 6 ticks of 60", sim.marker(), "360 dmg from 1 DoT(s)")
    sim.reset(); sim.cast(1); hidden_ticks(2, 3, 32); sim.advance(0.5); sim.cast(wid)
    check(f"  on Corruption's mob: not learned", (sim.meter(1, 20), sim.learned(1)), (0, None))
sim.reset(); sim.cast(67)
check("Traditional Chinese Wrack, 1,200 a tick and a full-width %", sim.marker(), "7200 dmg from 1 DoT(s)")
sim.reset(); sim.cast(68)
check("Wrack tooltip without its numbers: not tracked", sim.marker(), "0 dmg from 0 DoT(s)")

# Arcane Missiles: each missile lands ~0.4s after its tick; the end moves with them.
sim.reset(); sim.learn(28, 209); sim.cast(28); sim.channelStart(28, 5.0)
check("Arcane Missiles: 5 missiles", sim.marker(), "1045 dmg from 1 DoT(s)")
sim.advance(1.4); sim.hit(209, 64); sim.advance(1.0); sim.hit(209, 64)
check("  two missiles landed late: matched", sim.log().count("TICK Arcane Missiles"), 2)
sim.advance(0.7); sim.channelStop()  # stopped at 3.1s: the third missile left at 3.0s and is still in flight
check("  stopped at 3.1s: the missile in flight still counts", sim.marker(), "209 dmg from 1 DoT(s)")
sim.advance(0.3); sim.hit(209, 64)
check("  it lands", sim.marker(), "0 dmg from 1 DoT(s)")

# UnitChannelInfo unreadable: the tooltip's timing is kept, and a stop still ends it.
sim.reset(); sim.learn(29, 84); sim.cast(29); sim.channelStart(29, None)
check("Drain Soul, channel timing unreadable: the tooltip's 5 ticks", sim.marker(), "420 dmg from 1 DoT(s)")
sim.advance(3.0); sim.hit(84, 32); sim.advance(1.0); sim.channelStop()
check("  stopped at 4s: nothing more", sim.marker(), "0 dmg from 1 DoT(s)")
# Entangling Roots: the root and the DoT are one aura, and damage (or a new roots) ends both. Auras can't be
# read, so the marker stays until a tick we could have seen doesn't arrive. Its own tick keeps it; other DoTs
# are left alone; a mob that wasn't on screen isn't cleared for the ticks we missed while looking away.
sim.reset(); sim.cast(1); sim.cast(30)
check("Roots shown alongside another DoT", sim.marker(), "130 dmg from 2 DoT(s)")
sim.advance(1); sim.hiddenHit(1)
check("  a hit that isn't a roots tick leaves it up", sim.marker(), "130 dmg from 2 DoT(s)")
sim.advance(2); sim.hiddenHit(32); sim.hiddenHit(8)
check("  both ticks land: Corruption 30, Roots 75", sim.marker(), "105 dmg from 2 DoT(s)")
sim.advance(3.5)
check("  the next roots tick never comes: roots cleared, Corruption kept", sim.marker(), "20 dmg from 1 DoT(s)")
check("  logged as the root breaking", "BREAK Entangling Roots" in sim.log(), True)
sim.reset(); sim.cast(30); sim.advance(3.5)
check("Roots that never ticks: cleared at the first missed tick", sim.marker(), "0 dmg from 0 DoT(s)")
sim.reset(); sim.target("A"); sim.cast(30); sim.plate("nameplate1", "A")
sim.advance(1); sim.target("B"); sim.cast(30)
check("Roots on a second mob: both still shown", (sim.markerOn("A"), sim.markerOn("B")), ("90 dmg", "90 dmg"))
sim.advance(2.5)
check("  the first mob's tick doesn't arrive, so its roots clear; the new one stays",
      (sim.markerOn("A"), sim.markerOn("B")), ("0 dmg", "90 dmg"))
sim.reset(); sim.cast(30); sim.target("other"); sim.advance(10)
check("Roots on a mob we can't see: kept through the ticks we missed", sim.markerOn("mob"), "45 dmg")
sim.target("mob"); sim.advance(0.2)
check("  coming back doesn't clear it", sim.markerOn("mob"), "45 dmg")

# Player feedback (druid, 2026-12-01): roots from Nature's Grasp never showed. The buff casts them on the next mob
# that strikes you in melee, with no cast event: armed on casting it, triggered by the melee hit on the player, shown
# on the target at once, confirmed by the Nature tick one interval later (45 over 15s: 5 ticks of 9).
def melee_on_player(action="WOUND", school=1): return sim.raw("player", action, 0, school)
sim.reset(); sim.cast(31)
check("Nature's Grasp cast: nothing shown yet", sim.marker(), "0 dmg from 0 DoT(s)")
check("  armed with rank 2's roots", "GRASP Nature's Grasp (id 31) armed: roots id 1062, 45 dmg over 15s" in sim.log(), True)
sim.advance(4); sim.hiddenHit(8)
check("  a Nature hit (Wrath) before any melee hit doesn't spring it", sim.marker(), "0 dmg from 0 DoT(s)")
sim.advance(2)
check("  a melee hit on you: roots shown on the target (and flashes)", melee_on_player(), "mob")
check("  the whole 45", sim.marker(), "45 dmg from 1 DoT(s)")
sim.advance(3); sim.hiddenHit(8)
check("  first tick one interval later confirms it", sim.marker(), "36 dmg from 1 DoT(s)")
for _ in range(3):
    sim.advance(3); sim.hiddenHit(8)
check("  later ticks match", sim.marker(), "9 dmg from 1 DoT(s)")
sim.advance(3.5)
check("  a tick that doesn't come breaks it like cast roots", sim.marker(), "0 dmg from 0 DoT(s)")
sim.advance(5); melee_on_player()
check("  one charge: the next melee hit doesn't root again", sim.marker(), "0 dmg from 0 DoT(s)")

sim.reset(); sim.plate("nameplate1", "B"); sim.cast(31); sim.advance(2); melee_on_player()
sim.advance(3); sim.hiddenHit(8, "nameplate1")
check("Grasp roots ticking on another mob: started there", sim.markerOn("B"), "36 dmg")
sim.advance(1)
check("  the target's preview is gone", sim.marker(), "0 dmg from 0 DoT(s)")

sim.reset(); sim.cast(31); sim.advance(2); melee_on_player("DODGE"); melee_on_player("WOUND", 4)
check("Grasp: a dodge or a spell hit on you doesn't trigger it", sim.marker(), "0 dmg from 0 DoT(s)")
melee_on_player("BLOCK")
check("  a blocked swing still struck you", sim.marker(), "45 dmg from 1 DoT(s)")
sim.advance(4)
check("  no tick (immune mob): dropped", (sim.marker(), "GRASP roots: no first tick seen" in sim.log()), ("0 dmg from 0 DoT(s)", True))

sim.reset(); sim.cast(31); sim.advance(50); melee_on_player()
check("Grasp after its 45s: nothing", sim.marker(), "0 dmg from 0 DoT(s)")
sim.reset(); sim.cast(32)
check("Grasp naming a rank with no readable roots tooltip: not tracked, logged", "no Entangling Roots tooltip read for rank 9" in sim.log(), True)
sim.reset(); sim.learn(1062, 12); sim.cast(31); sim.advance(2); melee_on_player()
check("Grasp roots use the size learned from cast roots of that rank", sim.marker(), "60 dmg from 1 DoT(s)")

# 5. Damage-amplifying debuffs (Rogue Hemorrhage: +40% to Garrote and Rupture for 15s).
sim.reset(); sim.playerClass("ROGUE"); sim.learn(33, 40); sim.cast(33)
check("Garrote without Hemorrhage: 6 ticks x 40 = 240", sim.marker(), "240 dmg from 1 DoT(s)")
sim.cast(35)  # 15s covers ticks at 3,6,9,12,15; tick 6 at 18s is unbuffed -> 5*40*1.40 + 40 = 320
check("Hemorrhage applied right after Garrote: 5 ticks x 1.40 + 1 unbuffed = 320", sim.marker(), "320 dmg from 1 DoT(s)")
check("  logged", "AMP Hemorrhage" in sim.log(), True)

# Applied mid-Garrote after tick 1: covers all 5 remaining ticks (expires at 18.5s >= 18s).
sim.reset(); base = sim.time(); sim.playerClass("ROGUE"); sim.learn(33, 40); sim.cast(33)
at(3.0); sim.hiddenHit(1)
check("Garrote after tick 1 (no Hemo): 5 ticks x 40 = 200", sim.marker(), "200 dmg from 1 DoT(s)")
at(3.5); sim.cast(35)  # 5*40*1.40 = 280
check("Hemorrhage applied mid-Garrote: marker widens immediately to 280", sim.marker(), "280 dmg from 1 DoT(s)")

# Dodged Hemorrhage is dropped; dodged recast keeps the earlier Hemorrhage.
sim.reset(); base = sim.time(); sim.playerClass("ROGUE"); sim.learn(33, 40); sim.cast(33)
at(3.0); sim.hiddenHit(1)
at(3.5); sim.cast(35); at(3.55); sim.avoid("DODGE", 1)
check("Hemorrhage dodged: dropped, Garrote stays 200", sim.marker(), "200 dmg from 1 DoT(s)")
at(4.0); sim.cast(35); at(4.05); sim.hiddenHit(1)  # Hemorrhage lands
at(5.0); sim.cast(35); at(5.05); sim.avoid("PARRY", 1)  # recast parried
check("Hemorrhage recast parried: keeps earlier Hemorrhage (280)", sim.marker(), "280 dmg from 1 DoT(s)")

# Hemorrhage expires before the final tick: only ticks inside its window get +40%.
sim.reset(); base = sim.time(); sim.playerClass("ROGUE"); sim.learn(33, 40); sim.cast(33); sim.cast(35)
for t in (3.0, 6.0, 9.0, 12.0, 15.0):
    at(t); sim.hiddenHit(1)
at(15.5)  # Hemorrhage expired at 15.0; tick 6 at 18.0 is unbuffed
check("After Hemorrhage expires: final Garrote tick is unbuffed (40)", sim.marker(), "40 dmg from 1 DoT(s)")

# Rupture (5cp, 8 ticks of 20 every 2s = 160) + Hemorrhage at t=0 (15s covers ticks 1..7 at 2..14s; tick 8 at 16s unbuffed).
sim.reset(); sim.playerClass("ROGUE"); sim.learn("34x5", 20); sim.comboAPI(5); sim.cast(34); sim.cast(35)
check("Rupture 5cp + Hemorrhage: 7 ticks x 1.40 + 1 unbuffed = 216", sim.marker(), "216 dmg from 1 DoT(s)")

sim.reset(); sim.playerClass("ROGUE"); sim.learn(33, 40); sim.cast(33); sim.cast(44)
check("Unread Hemorrhage tooltip: default bonus, 5 ticks x 1.40 + 1 unbuffed = 320", sim.marker(), "320 dmg from 1 DoT(s)")

# Per-mob isolation and class check.
sim.reset(); sim.playerClass("ROGUE"); sim.learn(33, 40)
sim.target("A"); sim.cast(33); sim.cast(35)
sim.target("B"); sim.cast(33)
check("Hemorrhage on mob A does not buff Garrote on mob B", (sim.markerOn("A"), sim.markerOn("B")), ("320 dmg", "240 dmg"))

# Mixed combat learning: 1 unbuffed tick (1.0) + 3 Hemorrhage ticks (3 * 1.40) = 5.2 factors; 208 / 5.2 = 40 baseline.
sim.reset(); base = sim.time(); sim.playerClass("ROGUE"); sim.cast(33)
at(3.0); sim.hiddenHit(1)  # unbuffed tick 1 (factor 1.0)
at(3.5); sim.cast(35)      # Hemorrhage applied (expires 18.5)
for t in (6.0, 9.0, 12.0):
    at(t); sim.hiddenHit(1)  # 3 buffed ticks (factor 1.40 each)
check("Meter: mixed unbuffed + Hemorrhage Garrote ticks learn unbuffed baseline (40)",
      (sim.meter(33, 208), sim.learned(33)), (1, 40))

# Readable ticks under Hemorrhage divide out the 1.40x so learned baseline stays unbuffed.
sim.reset(); base = sim.time(); sim.playerClass("ROGUE"); sim.learn(33, 40); sim.cast(33); sim.cast(35)
at(3.0); sim.hit(56, 1)
check("Readable Garrote tick under Hemorrhage (56) learns unbuffed baseline (40)", sim.learned(33), 40)

# 5b. Rend and Tear (Forever druid talent: +3% per rank to melee abilities on bleeding targets, 15% at 5/5). A druid's
# bleeds always tick on a bleeding mob, so their ticks get it; learned sizes stay unbuffed. Rake: 3 ticks of 13.
sim.reset(); sim.learn(2, 13); sim.cast(2)
check("Rend and Tear: no talent API, Rake 3 x 13 = 39", sim.marker(), "39 dmg from 1 DoT(s)")
sim.reset(); sim.talent(0); sim.learn(2, 13); sim.cast(2)
check("  rank 0: 39", sim.marker(), "39 dmg from 1 DoT(s)")
sim.reset(); sim.talent(5); sim.learn(2, 13); sim.cast(2)
check("  rank 5: 3 x 13 x 1.15 = 45", sim.marker(), "45 dmg from 1 DoT(s)")
check("  logged", "TALENT Rend and Tear rank 5 (talent tree): +15%" in sim.log(), True)
sim.reset(); sim.talent(2); sim.learn(2, 13); sim.cast(2)
check("  rank 2: 3 x 13 x 1.06 = 41", sim.marker(), "41 dmg from 1 DoT(s)")
sim.reset(); sim.talent(5); sim.learn("4x5", 23); sim.comboAPI(5); sim.cast(4)
check("  Rip 5 points: 6 x 23 x 1.15 = 159", sim.marker(), "159 dmg from 1 DoT(s)")
sim.reset(); sim.talent(5); sim.learn(1062, 9); sim.cast(1062)
check("  not on Nature DoTs (Entangling Roots 5 x 9)", sim.marker(), "45 dmg from 1 DoT(s)")
sim.reset(); sim.talent(5); sim.playerClass("ROGUE"); sim.learn(33, 40); sim.cast(33)
check("  not for other classes (a rogue's Garrote 6 x 40)", sim.marker(), "240 dmg from 1 DoT(s)")

# Learning divides it out: a readable tick of 15 at 5/5 is a 13 tick; so is the meter's total (Rake's upfront hit
# counted with the bonus too: 19 x 1.15 + 3 x 13 x 1.15 = 66.7).
sim.reset(); base = sim.time(); sim.talent(5); sim.learn(2, 13); sim.cast(2)
at(3.0); sim.hit(15, 1)
check("Rend and Tear: readable Rake tick 15 at 5/5 learns 13", round(sim.learned(2), 1), 13)
sim.reset(); base = sim.time(); sim.talent(5); sim.cast(2)
for t in (3.0, 6.0, 9.0):
    at(t); sim.hiddenHit(1)
check("  meter: Rake 66.7 with 3 hidden ticks learns 13", (sim.meter(2, 66.7), round(sim.learned(2), 1)), (1, 13))

# Sizes learned before this version held the bonus: divided by today's factor once, per spell, at its first cast.
sim.reset(); sim.learn(2, 15); sim.talent(5, True); sim.cast(2)
check("Rend and Tear: an old learned size (15) is rescaled to 13 once", round(sim.learned(2), 2), 13.04)
check("  logged", "learned size 2 15.0 -> 13.0" in sim.log(), True)
sim.cast(2)
check("  not again at the next cast", round(sim.learned(2), 2), 13.04)
sim.reset(); sim.learn("4x5", 26); sim.learn("4x3", 23); sim.talent(5, True); sim.comboAPI(5); sim.cast(4)
check("  every combo point key of the spell", (round(sim.learned("4x5"), 1), round(sim.learned("4x3"), 1)), (22.6, 20.0))
sim.reset(); sim.learn(2, 15); sim.talent(0, True); sim.cast(2)
check("  rank 0: left alone", sim.learned(2), 15)
sim.reset(); sim.learn(2, 15); sim.cast(2)
check("  rank unread: left alone (until it's read)", sim.learned(2), 15)

# Ferocious Bite gets it while one of our bleeds is on the target (Execute.lua).
sim.reset(); base = sim.time(); sim.talent(5)
check("Bite bonus: no bleed on the target", sim.biteFactor(), "1.00 false")
sim.cast(1)
check("  a Shadow DoT isn't a bleed", sim.biteFactor(), "1.00 false")
sim.cast(2)
check("  Rake on the target: 1.15", sim.biteFactor(), "1.15 true")
sim.target("other")
check("  not on another mob", sim.biteFactor(), "1.00 false")
sim.target("mob"); at(9.5)
check("  Rake expired: none", sim.biteFactor(), "1.00 false")

def traits(ranks):
    sim.traits(LUA.table_from(ranks))


# Forever's talents are traits (its talent window reads C_Traits); in game the old API read nothing and Rend and
# Tear fell back to rank 1 (log 2026-12-07). Read from the trait tree: by spell ID, by name, a choice node's entry.
sim.reset(); traits({"Rend and Tear": 5}); sim.learn(2, 13); sim.cast(2)
check("Trait tree: Rend and Tear 5/5 by spell ID, Rake 3 x 13 x 1.15 = 45", sim.marker(), "45 dmg from 1 DoT(s)")
check("  logged", ("TALENT tree: trait config 7, 3 nodes, 4 entries" in sim.log(),
    "TALENT Rend and Tear rank 5 (trait tree): +15%" in sim.log()), (True, True))
# A size divided by the rank 1 guess (1.03) before the tree could be read: corrected to the real rank's bonus once.
sim.reset(); traits({"Rend and Tear": 5}); sim.ratGuessed(2); sim.learn(2, 14.56); sim.cast(2)
check("  a size divided by the rank 1 guess is corrected once: 14.56 x 1.03 / 1.15", round(sim.learned(2), 2), 13.04)
sim.cast(2)
check("  and only once", round(sim.learned(2), 2), 13.04)
# In game (2026-12-07 evening) the tree read Rend and Tear as 0 although the talent was taken: other rank fields
# count too (the highest wins), and a known spell is at least rank 1.
sim.reset(); traits({"Rend and Tear": 0, "current": 4}); sim.learn(2, 13); sim.cast(2)
check("  activeRank 0 but currentRank 4: Rake 3 x 13 x 1.12 = 44", sim.marker(), "44 dmg from 1 DoT(s)")
sim.reset(); traits({"Rend and Tear": 0}); sim.knowsSpell(1223246, True); sim.learn(2, 13); sim.cast(2)
check("  the tree says 0 but the spell is known: rank 1 (40)", sim.marker(), "40 dmg from 1 DoT(s)")
# In game (2026-12-08) one session read Rend and Tear 0 from config 10494469 and, after a /reload, 5 from 759569:
# both configs are read and the highest rank wins.
sim.reset(); traits({"Rend and Tear": 5}); sim.emptyCombatConfig(); sim.learn(2, 13); sim.cast(2)
check("  the combat config says 0, the active config 5: Rake 45", sim.marker(), "45 dmg from 1 DoT(s)")
check("  both configs logged", ("trait config 8, 3 nodes, 4 entries (combat config, spec group 2); trait config 7"
    in sim.log()), True)
# That session's rank 0 was saved as sure (factor 1): sizes learned then hold the bonus, corrected by a real rank.
sim.reset(); traits({"Rend and Tear": 5}); sim.ratSureOne(2); sim.learn(2, 14.95); sim.cast(2)
check("  a size saved under a rank 0 read is divided by 1.15 once a real rank is read", float(round(sim.learned(2), 2)), 13.0)
sim.cast(2)
check("  and only once", float(round(sim.learned(2), 2)), 13.0)
sim.reset(); traits({"Rend and Tear": 5})
status = sim.talentStatus()
check("  /did talents prints the source and the node", ("tree: trait config 7" in status,
    "Rend and Tear: rank 5 (trait tree), +15%; config 7 node 1 entry 11: activeRank 5" in status), (True, True))
sim.reset(); traits({"Rend and Tear": 0}); sim.learn(2, 13); sim.cast(2)
check("  rank 0 there: 39", sim.marker(), "39 dmg from 1 DoT(s)")
sim.reset(); sim.playerClass("WARLOCK"); traits({"Soul Siphon": 3}); sim.learn(1, 25); sim.cast(1)
sim.cast(26); sim.channelStart(26, 5)
check("  Soul Siphon 3/3 as a choice node's active entry: 100 + 255 x 1.12 = 386", sim.marker(), "386 dmg from 2 DoT(s)")
sim.reset(); sim.playerClass("MAGE"); traits({"Fire Power": 2}); sim.cast(51)
check("  Fire Power 2/3 by name: 60 x 1.02 = 61", sim.marker(), "61 dmg from 1 DoT(s)")

# 5c. Talents whose bonus comes and goes (TALENT in DoesItDie.lua).
def show(label, expected):
    check(label, sim.marker(), expected)

# Soul Siphon (warlock, 3 ranks): Drain Life, Drain Soul and Wrack +4% per rank for each of our Corruption, Siphon Life
# and Bane of Agony on the target. Drain Life: 5 ticks of 51 = 255.
sim.reset(); sim.playerClass("WARLOCK"); sim.talents("Soul Siphon", 3); sim.cast(26); sim.channelStart(26, 5)
show("Soul Siphon 3/3: Drain Life alone 255", "255 dmg from 1 DoT(s)")
sim.reset(); sim.playerClass("WARLOCK"); sim.talents("Soul Siphon", 3); sim.learn(1, 25); sim.cast(1)
sim.cast(26); sim.channelStart(26, 5)
show("  with our Corruption: 100 + 255 x 1.12 = 386", "386 dmg from 2 DoT(s)")
check("  logged", "TALENT Soul Siphon rank 3 (talent tree): +12% per effect" in sim.log(), True)
sim.reset(); sim.playerClass("WARLOCK"); sim.talents("Soul Siphon", 1); sim.learn(1, 25); sim.learn(6, 6)
sim.cast(1); sim.cast(6); sim.cast(26); sim.channelStart(26, 5)
show("  1/3 with Corruption and Agony: 100 + 72 + 255 x 1.08 = 447", "447 dmg from 3 DoT(s)")
sim.reset(); sim.playerClass("WARLOCK"); sim.talents("Soul Siphon", 3); sim.learn(1, 25); sim.cast(1)
sim.cast(26); sim.channelStart(26, 5); at_base = sim.time(); sim.advance(1.0); sim.hit(57, 32)
check("  a readable tick of 57 there learns 51 (57 / 1.12)", round(sim.learned(26), 1), 50.9)
sim.reset(); sim.playerClass("MAGE"); sim.talents("Soul Siphon", 3); sim.learn(1, 25); sim.cast(1)
sim.cast(26); sim.channelStart(26, 5)
show("  not for other classes: 100 + 255", "355 dmg from 2 DoT(s)")
# Sizes learned before held some of the bonus (it varied with the DoTs up): forgotten once, at the first cast.
sim.reset(); sim.playerClass("WARLOCK"); sim.learn(26, 60); sim.talents("Soul Siphon", 3); sim.migrateTalents()
sim.cast(26); sim.channelStart(26, 5)
check("  an old learned Drain Life size is forgotten once", sim.learned(26), None)
check("  logged", "TALENT Soul Siphon: learned size 26 60.0 forgotten" in sim.log(), True)
sim.learn(26, 52); sim.cast(26)
check("  and not again", sim.learned(26), 52)

# Fire Power (mage, 3 ranks): Fire spells +1% per rank per Fire effect of ours on the target (up to 4).
# Fireball's DoT: 60 over 8 sec; Pyroblast's: 44 over 12 sec.
sim.reset(); sim.playerClass("MAGE"); sim.talents("Fire Power", 3); sim.cast(51)
show("Fire Power 3/3: Fireball's DoT counts itself, 60 x 1.03 = 62", "62 dmg from 1 DoT(s)")
sim.cast(52)
show("  with Pyroblast's: (60 + 44) x 1.06 = 110", "110 dmg from 2 DoT(s)")
sim.reset(); sim.playerClass("MAGE"); sim.talents("Fire Power", 0); sim.cast(51); sim.cast(52)
show("  rank 0: 104", "104 dmg from 2 DoT(s)")

# Shadow and Flame (warlock, 5 ranks): Conflagrate gives Shadow +4% per rank for 20 s, Shadowburn Fire.
sim.reset(); sim.playerClass("WARLOCK"); sim.talents("Shadow and Flame", 5); sim.learn(1, 25); sim.learn(8, 20)
sim.cast(1); sim.cast(8)
show("Shadow and Flame 5/5: Corruption 100 + Immolate 100", "200 dmg from 2 DoT(s)")
sim.cast(45)
show("  after Conflagrate: Corruption x1.20 = 120, Immolate 100", "220 dmg from 2 DoT(s)")
check("  logged", "BUFF Shadow and Flame (Conflagrate): x1.20 to school 32 for 20s" in sim.log(), True)
sim.cast(46)
show("  and Shadowburn: Immolate x1.20 too", "240 dmg from 2 DoT(s)")
check("  Shadowburn's own execute hit gets the Shadow part", sim.hitFactor("Shadowburn", 32), "1.200 Shadow and Flame")
sim.cast(36)
check("  but not our Curse of the Elements (Shadowburn's estimate stays low)", sim.hitFactor("Shadowburn", 32), "1.200 Shadow and Flame")
sim.reset(); sim.playerClass("WARLOCK"); sim.talents("Shadow and Flame", 5); sim.learn(1, 25); sim.cast(45)
sim.advance(12.0); sim.cast(1)
show("  ending 20 s after: Corruption's ticks at +15 and +18 get it, +21 and +24 don't (110)", "110 dmg from 1 DoT(s)")
sim.reset(); sim.playerClass("WARLOCK"); sim.talents("Shadow and Flame", 0); sim.learn(1, 25); sim.cast(1); sim.cast(45)
show("  rank 0: nothing", "100 dmg from 1 DoT(s)")

# Arcane Power (mage): spells +30% for 15 s.
sim.reset(); sim.playerClass("MAGE"); sim.cast(51); sim.cast(47)
show("Arcane Power: Fireball's DoT 60 x 1.30 = 78", "78 dmg from 1 DoT(s)")
check("  logged with the tooltip's numbers", "BUFF Arcane Power: x1.30 to spells for 15s" in sim.log(), True)
sim.reset(); sim.playerClass("WARLOCK"); sim.cast(51); sim.cast(47)
show("  only a mage's", "60 dmg from 1 DoT(s)")

# Death Wish (warrior): Physical +20% for 30 s, Rend's ticks and the Execute icon.
sim.reset(); base = sim.time(); sim.playerClass("WARRIOR"); sim.learn(5, 15); sim.cast(5); sim.cast(48)
show("Death Wish: Rend 3 x 15 x 1.20 = 54", "54 dmg from 1 DoT(s)")
check("  Execute's hit", sim.hitFactor("Execute", 1), "1.200 Death Wish")
check("  not a Shadow hit", sim.hitFactor("Shadowburn", 32), "1.000 ")
at(3.0); sim.hit(18, 1)
check("  a readable Rend tick of 18 learns 15", round(sim.learned(5), 1), 15)

# Amplify Curse (warlock): the next Bane of Agony deals 50% more; Curse of Weakness uses it up too.
sim.reset(); sim.playerClass("WARLOCK"); sim.cast(49); sim.cast(6)
show("Amplify Curse: Bane of Agony 72 x 1.50 = 108", "108 dmg from 1 DoT(s)")
sim.cast(6)
show("  used up: the recast is 72", "72 dmg from 1 DoT(s)")
sim.reset(); sim.playerClass("WARLOCK"); sim.cast(49); sim.cast(37); sim.cast(6)
show("  Curse of Weakness first takes it", "72 dmg from 1 DoT(s)")
sim.reset(); sim.playerClass("WARLOCK"); sim.cast(49); sim.advance(31.0); sim.cast(6)
show("  ran out after 30 s", "72 dmg from 1 DoT(s)")
sim.reset(); sim.playerClass("WARLOCK"); sim.cast(49); sim.cast(6)
check("  a Bane of Agony with it isn't a bleed for Bite", sim.biteFactor(), "1.00 false")

# Improved Kidney Shot (rogue, 2 ranks): +5% per rank from our attacks while our Kidney Shot stun lasts (2-6 s).
sim.reset(); sim.playerClass("ROGUE"); sim.talents("Improved Kidney Shot", 2); sim.learn(33, 40); sim.cast(33)
sim.comboAPI(5); sim.cast(50)
show("Improved Kidney Shot 2/2, 5 points (6 s): Garrote ticks at +3 and +6 x1.10 = 248", "248 dmg from 1 DoT(s)")
check("  logged", "AMP Kidney Shot (id 50): x1.10 for 6s" in sim.log(), True)
check("  Eviscerate's hit", sim.hitFactor("Eviscerate", 1), "1.100 Kidney Shot")
sim.reset(); sim.playerClass("ROGUE"); sim.talents("Improved Kidney Shot", 2); sim.learn(33, 40); sim.cast(33)
sim.comboAPI(1); sim.cast(50)
show("  1 point (2 s): no tick in it, 240", "240 dmg from 1 DoT(s)")
sim.reset(); sim.playerClass("ROGUE"); sim.talents("Improved Kidney Shot", 0); sim.learn(33, 40); sim.cast(33)
sim.comboAPI(5); sim.cast(50)
show("  rank 0: no bonus", "240 dmg from 1 DoT(s)")
check("  and no amplifier", "AMP Kidney Shot" in sim.log(), False)

# 6. Curse of the Elements (Forever: +8% Magic damage taken for 5 min) amplifies every non-Physical DoT.
# Corruption: 4 ticks of 25 every 3s = 100; Immolate: 5 ticks of 20 = 100.
sim.reset(); sim.playerClass("WARLOCK"); sim.learn(1, 25); sim.learn(8, 20); sim.cast(1)
check("Corruption without Curse of the Elements: 100", sim.marker(), "100 dmg from 1 DoT(s)")
sim.cast(36)
check("Curse of the Elements: Corruption 4 ticks x 25 x 1.08 = 108", sim.marker(), "108 dmg from 1 DoT(s)")
check("  logged with the 5 min read from the tooltip", "AMP Curse of the Elements (id 36): x1.08 for 300s" in sim.log(), True)
sim.cast(8)
check("  Fire too (Immolate 5 x 20 x 1.08 = 108): 216 in all", sim.marker(), "216 dmg from 2 DoT(s)")

# The bonus comes from the cast rank's tooltip: rank 1 is 4%, rank 4 is 10%.
sim.reset(); sim.playerClass("WARLOCK"); sim.learn(1, 25); sim.cast(1); sim.cast(38)
check("Curse of the Elements rank 1: 4% (104)", sim.marker(), "104 dmg from 1 DoT(s)")
sim.reset(); sim.playerClass("WARLOCK"); sim.learn(1, 25); sim.cast(1); sim.cast(39)
check("Curse of the Elements rank 4: 10% (110)", sim.marker(), "110 dmg from 1 DoT(s)")

sim.reset(); sim.playerClass("WARLOCK"); sim.learn(1, 25); sim.cast(1); sim.cast(1311676)
check("Unread tooltip: the bonus comes from the rank's ID (rank 2: 6%, 106)", sim.marker(), "106 dmg from 1 DoT(s)")

# Channels too: Drain Life (5 ticks of 50) on a cursed mob.
sim.reset(); sim.playerClass("WARLOCK"); sim.learn(26, 50); sim.cast(36); sim.cast(26); sim.channelStart(26, 5.0)
check("Drain Life on a cursed mob: 5 x 50 x 1.08 = 270", sim.marker(), "270 dmg from 1 DoT(s)")

# A Physical DoT isn't amplified (Rend: 3 ticks of 15).
sim.reset(); sim.playerClass("WARLOCK"); sim.learn(5, 15); sim.cast(5); sim.cast(36)
check("Curse of the Elements leaves a Physical DoT alone (45)", sim.marker(), "45 dmg from 1 DoT(s)")

# Another Curse replaces it (one Curse per warlock per target); a resisted one keeps it.
sim.reset(); base = sim.time(); sim.playerClass("WARLOCK"); sim.learn(1, 25); sim.cast(1); sim.cast(36)
at(1.0); sim.cast(37); at(1.05); sim.avoid("RESIST", 32)
check("Curse of Weakness resisted: Curse of the Elements stays (108)", sim.marker(), "108 dmg from 1 DoT(s)")
at(2.0); sim.cast(37)
check("Curse of Weakness lands: Curse of the Elements is gone (100)", sim.marker(), "100 dmg from 1 DoT(s)")

for curse, label in ((40, "Recklessness"), (41, "Tongues"), (42, "Exhaustion")):
    sim.reset(); sim.playerClass("WARLOCK"); sim.learn(1, 25); sim.cast(1); sim.cast(36); sim.cast(curse)
    check(f"Curse of {label} replaces Curse of the Elements too (100)", sim.marker(), "100 dmg from 1 DoT(s)")

# The Curses are Shadow spells: a pet's or party member's dodged or parried swing around the cast, or an Imp's
# resisted Firebolt, isn't their outcome.
sim.reset(); base = sim.time(); sim.playerClass("WARLOCK"); sim.learn(1, 25); sim.cast(1)
at(0.5); sim.cast(36); at(0.6); sim.avoid("DODGE", 1)
check("A swing dodged right after Curse of the Elements: kept (108)", sim.marker(), "108 dmg from 1 DoT(s)")
at(2.0); sim.avoid("PARRY", 1); at(2.1); sim.cast(37); at(2.2); sim.avoid("DODGE", 1)
check("Parry before and dodge after Curse of Weakness: it still replaces (100)", sim.marker(), "100 dmg from 1 DoT(s)")
sim.reset(); base = sim.time(); sim.playerClass("WARLOCK"); sim.learn(1, 25); sim.cast(1)
at(0.5); sim.cast(36); at(0.6); sim.avoid("RESIST", 4)
check("An Imp's Firebolt resisted (Fire) right after the Curse: kept (108)", sim.marker(), "108 dmg from 1 DoT(s)")
# A hit on the mob (a Corruption tick) doesn't say a Curse landed: its own RESIST after it still counts.
sim.reset(); base = sim.time(); sim.playerClass("WARLOCK"); sim.learn(1, 25); sim.cast(1); sim.cast(36)
at(0.5); sim.cast(37); at(0.55); sim.hiddenHit(32); at(0.6); sim.avoid("RESIST", 32)
check("A hit, then Curse of Weakness's own RESIST: Curse of the Elements stays (108)", sim.marker(), "108 dmg from 1 DoT(s)")

# A resisted Curse of the Elements is dropped.
sim.reset(); base = sim.time(); sim.playerClass("WARLOCK"); sim.learn(1, 25); sim.cast(1)
at(0.5); sim.cast(36); at(0.55); sim.avoid("RESIST", 32)
check("Curse of the Elements resisted: dropped (100)", sim.marker(), "100 dmg from 1 DoT(s)")

# Only the warlock's own Curse of the Elements counts (class check), and only on that mob.
sim.reset(); sim.playerClass("MAGE"); sim.learn(1, 25); sim.cast(1); sim.cast(36)
check("Not a warlock: no bonus (100)", sim.marker(), "100 dmg from 1 DoT(s)")
sim.reset(); sim.playerClass("WARLOCK"); sim.learn(1, 25)
sim.target("A"); sim.cast(1); sim.cast(36)
sim.target("B"); sim.cast(1)
check("Curse of the Elements on mob A does not buff Corruption on mob B", (sim.markerOn("A"), sim.markerOn("B")), ("108 dmg", "100 dmg"))

# The meter learns the uncursed baseline: 4 cursed ticks of 27 = 108 -> 25.
sim.reset(); base = sim.time(); sim.playerClass("WARLOCK"); sim.cast(1); sim.cast(36)
for t in (3.0, 6.0, 9.0, 12.0):
    at(t); sim.hiddenHit(32)
check("Meter: cursed Corruption ticks learn the uncursed baseline (25)", (sim.meter(1, 108), sim.learned(1)), (1, 25))

# The upfront hit is cursed too: Immolate (11 upfront + 20 over 5 ticks) under the Curse, meter 40 = 37 x 1.08.
sim.reset(); sim.playerClass("WARLOCK"); sim.cast(36); sim.cast(8); hidden_ticks(5, 3, 4)
check("Meter: cursed Immolate, upfront hit included, learns the uncursed tick (4.8)", (sim.meter(8, 40), sim.learned(8)), (1, 4.8))

# A readable tick under the Curse divides the bonus out: 27 / 1.08 = 25.
sim.reset(); base = sim.time(); sim.playerClass("WARLOCK"); sim.learn(1, 25); sim.cast(1); sim.cast(36)
at(3.0); sim.hit(27, 32)
check("Readable Corruption tick under the Curse (27) learns the uncursed size (25)", sim.learned(1), 25)

# PR #77 review (knockatnight): the Curse lasts 5 min, so a mob we've left kept it in memory all that time. If it
# evaded meanwhile (and lost the Curse), the bonus still widened the marker when we came back. Now a mob with none
# of our DoTs that isn't watched (target, focus, a nameplate) for 30s lets its amplifiers go.
sim.reset(); base = sim.time(); sim.playerClass("WARLOCK"); sim.learn(1, 25); sim.cast(1); sim.cast(36)
at(1.0); sim.target("other")
at(12.0); at(12.5)  # Corruption ran out at 12s
at(40.0)
check("Cursed mob left behind, 27.5s after its last DoT: Curse kept", "FORGET" in sim.log(), False)
at(43.0)
check("  30s on: let go", "FORGET Curse of the Elements: no DoTs on its mob and not seen for 30s" in sim.log(), True)
sim.target("mob"); sim.cast(1)
check("  back on that mob: Corruption without the bonus (100)", sim.marker(), "100 dmg from 1 DoT(s)")
# The mob may still be cursed in game, so its ticks may hold the bonus: nothing is learned there until the Curse
# would have run out (code review: a cursed tick of 27 was learned as 27 instead of 25).
at(46.0); sim.hit(27, 32)
check("  a readable tick of 27 there isn't learned (stays 25)", sim.learned(1), 25)
sim.cast(36)
check("  nor taken into this Corruption's own size: recursed, 3 x 25 x 1.08 (81, not 87)", sim.marker(),
      "81 dmg from 1 DoT(s)")
at(49.0); sim.hit(27, 32)
check("  under the Curse known again, 27 is learned as 25", sim.learned(1), 25)
sim.reset(); base = sim.time(); sim.playerClass("WARLOCK"); sim.learn(1, 20); sim.cast(1); sim.cast(36)
at(1.0); sim.target("other"); at(12.0); at(12.5); at(43.0); sim.target("mob"); sim.endCombat(); sim.cast(1)
for t in (46.0, 49.0, 52.0, 55.0):
    at(t); sim.hiddenHit(32)
check("  nor the meter's total for hidden ticks there (4 cursed ticks of 21.6)", (sim.meter(1, 86.4), sim.learned(1)),
      (0, 20))
check("  logged", "LEARN Corruption skipped: a damage bonus let go early may still be on its mob" in sim.log(), True)

sim.reset(); base = sim.time(); sim.playerClass("WARLOCK"); sim.learn(1, 25); sim.cast(36)
at(60.0)
check("Cursed mob still targeted, no DoTs for a minute: Curse kept", "FORGET" in sim.log(), False)
sim.cast(1)
check("  Corruption then gets the bonus (108)", sim.marker(), "108 dmg from 1 DoT(s)")

# Out of sight for 39s, but Bane of Agony (recast through the mouseover at 20s) still on it.
sim.reset(); base = sim.time(); sim.playerClass("WARLOCK"); sim.learn(6, 3); sim.cast(6); sim.cast(36)
at(1.0); sim.target("other"); at(20.0)
sim.plate("mouseover", "mob"); g = sim.send(6, None, "mob"); sim.succeed(6, g); sim.plate("mouseover", None)
at(40.0)
check("Cursed mob out of sight but our Bane of Agony still on it: Curse kept", "FORGET" in sim.log(), False)

# Only a forgotten bonus stops learning, and only for the DoTs it covers.
sim.reset(); base = sim.time(); sim.playerClass("WARLOCK"); sim.learn(1, 25); sim.cast(37)
at(1.0); sim.target("other"); at(31.5); sim.target("mob"); sim.cast(1); at(34.5); sim.hit(26, 32)
check("A forgotten Curse of Weakness (no bonus) doesn't stop learning: 26", ("FORGET" in sim.log(), sim.learned(1)),
      (True, 26))
sim.reset(); base = sim.time(); sim.playerClass("WARLOCK"); sim.learn(5, 15); sim.cast(36)
at(1.0); sim.target("other"); at(31.5); sim.target("mob"); sim.cast(5); at(34.5); sim.hit(16, 1)
check("A forgotten Curse of the Elements doesn't stop learning a Physical DoT (Rend): 16",
      ("FORGET" in sim.log(), sim.learned(5)), (True, 16))

# 5. Mongoose Bite + Lacerating Strikes (hunter talent): the Bite leaves the bleed, refreshed not stacked; a dodged
# Bite leaves nothing, and without the talent the Bite leaves nothing.
sim.reset(); sim.playerClass("HUNTER"); sim.talents("Lacerating Strikes", 1); sim.cast(14270)
check("Lacerating Strikes: the Bite leaves its bleed", sim.marker(), "7 dmg from 1 DoT(s)")
sim.cast(14270)
check("  a second Bite refreshes it (no stack)", sim.marker(), "7 dmg from 1 DoT(s)")
sim.reset(); sim.playerClass("HUNTER"); sim.talents("Lacerating Strikes", 1); sim.cast(14270); sim.advance(0.05); sim.avoid("DODGE", 1)
check("Lacerating Strikes: a dodged Bite leaves nothing", sim.marker(), "0 dmg from 0 DoT(s)")
sim.reset(); sim.playerClass("HUNTER"); sim.cast(14270)
check("  without the talent the Bite leaves nothing", sim.marker(), "0 dmg from 0 DoT(s)")
sim.reset(); sim.playerClass("HUNTER"); sim.talents("Lacerating Strikes", 1); sim.learn(1310536, 10); sim.cast(14270)
check("  a learned tick size is used (7 ticks x 10)", sim.marker(), "70 dmg from 1 DoT(s)")
# Its tooltip is only a base ("7 damage over 21 sec"): the meter teaches a size far above it (the 40% of the Bite hit).
sim.reset(); sim.playerClass("HUNTER"); sim.talents("Lacerating Strikes", 1); sim.cast(14270)
sim.advance(3.05); sim.hiddenHit(1)
sim.advance(3.0); sim.hiddenHit(1)
counted = sim.endCombat()
check("Lacerating Strikes: meter learns a size far from the base", sim.meterFor(counted, 1310536, 40), 1)
check("  per tick learned (40 over 2)", sim.learned(1310536), 20)
sim.cast(14270)
check("  the next Bite sizes from the learned tick (7 x 20)", sim.marker(), "140 dmg from 1 DoT(s)")
# Short kills land one tick only: for a base-only tooltip that one tick of the meter's own row is enough.
sim.reset(); sim.playerClass("HUNTER"); sim.talents("Lacerating Strikes", 1); sim.cast(14270)
sim.advance(3.05); sim.hiddenHit(1)
counted = sim.endCombat()
check("Lacerating Strikes: one tick is enough to learn a base-only bleed", sim.meterFor(counted, 1310536, 9), 1)
check("  per tick learned (9 over 1)", sim.learned(1310536), 9)
# Localized Mongoose Bite via L.SPELL_IDS[1495] triggers Lacerating Strikes.
sim.reset(); sim.playerClass("HUNTER"); sim.talents("Lacerating Strikes", 1)
sim.addClientNames(LUA.table_from({1495: "Mungobiss"}))
sim.cast(14271)
check("Lacerating Strikes: localized Mongoose Bite triggers bleed", sim.marker(), "7 dmg from 1 DoT(s)")
# Cast with no known target marks 1310536 untracked so meter learning skips that combat.
sim.reset(); sim.playerClass("HUNTER"); sim.talents("Lacerating Strikes", 1)
sim.cast(14270); sim.advance(3.05); sim.hiddenHit(1)
sim.target(None); sim.cast(14270); sim.target("mob")
counted = sim.endCombat()
check("Lacerating Strikes: cast without target marks combat untracked", sim.meterFor(counted, 1310536, 40), 0)
check("  log explains untracked target", "no known target" in sim.log(), True)
# Bleed-immune creature memory: 2 drops on a creature GUID make the 3rd cast wait for a first tick.
sim.reset(); sim.playerClass("HUNTER"); sim.talents("Lacerating Strikes", 1)
sim.target("Creature-0-1-2-3-7777-00001")
sim.cast(14270); sim.advance(3.6); sim.advance(3.0)
sim.cast(14270); sim.advance(3.6); sim.advance(3.0)
sim.cast(14270)
check("Lacerating Strikes: 2 drops mark creature immune (3rd waits)",
      "IMMUNE? Lacerating Strikes" in sim.log(), True)
# GetComboPoints = 0 beats stale UnitPower = 5 (both readComboPoints and currentComboPoints).
sim.reset()
LUA.execute("realDeadOrGhost = UnitIsDeadOrGhost")
sim.setUnitPower(LUA.eval("function(_, k) if k == 4 then return 5 end end"))
sim.cacheCombo(5)
sim.comboAPI(0)
check("readComboPoints: GetComboPoints 0 beats stale UnitPower 5", sim.readCombo(), 0)
check("currentComboPoints: GetComboPoints 0 beats stale UnitPower 5 and cache", sim.currentCombo(), "0 read")
sim.setUnitPower(None)
# Native mouseover cast with secret UnitIsDeadOrGhost("mouseover") must not error.
sim.reset(); sim.mouseoverCast(True, "NONE", False)
sim.canAttack("mouseover", True); sim.plate("mouseover", "mo-mob"); sim.name("mouseover", "Wolf")
sim.secretDead("mouseover", True)
check("sentTargetKey: secret mouseover dead flag does not error", sim.sentTarget("Wolf"), "mo-mob")
LUA.execute("UnitIsDeadOrGhost = realDeadOrGhost")

print(f"\n{'all passed' if not failures else str(failures) + ' FAILED'}")
if failures:
    print("\nlog of last scenario:\n" + sim.log())
    sys.exit(1)
