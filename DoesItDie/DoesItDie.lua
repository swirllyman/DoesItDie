-- DoesItDie
-- Tracks your DoTs on the target and shows the damage they still have to deal as a marker on its health
-- bar (if the health ends inside the marker, the DoTs will kill it), plus a kill icon on the portrait (skull, X,
-- checkmark or sunglasses) when they're lethal. Look and animation are configurable in the options panel (/did).
--
-- In WoW: Forever, target health, player stats and auras are secret in combat, so addon code can
-- never compare "health vs DoT damage" itself. What stays readable:
--   * our own casts (UNIT_SPELLCAST_SUCCEEDED) and spell descriptions -> which DoT, base damage, duration
--   * UNIT_COMBAT damage amounts on units -> actual tick sizes (already include resists/reductions)
-- StatusBars accept secret values, so the "damage >= health" comparison is done by the widget, not
-- by Lua: see the skull notes in Display.lua.

local ADDON_NAME, ns = ... -- ns is shared with Options.lua

local UPDATE_INTERVAL = 0.1
local DEFAULT_TICK_INTERVAL = 3
-- Seconds either side of an expected tick time. Observed on Forever: the first tick lands within ~0.1s of one
-- interval after the cast, and later ticks within ~0.1s of the first tick's rhythm. Tight windows keep melee
-- auto-attacks (same Physical school as bleeds, similar size, ~1s rhythm) from passing as ticks.
local TICK_MATCH_WINDOW = 0.45
local TICK_MATCH_WINDOW_ANCHORED = 0.25
local MISSED_TICKS_BEFORE_DROP = 2  -- a DoT that never ticks was resisted/immune
-- Immune mobs (issue #62): Forever doesn't always report IMMUNE (Serpent Sting on a Harvest Watcher showed for ~8s,
-- then "never ticked"). After this many such drops of one spell on one creature type (the NPC ID in its GUID, so
-- open world only), that spell waits for its first tick on that type: nothing shows unless it lands. A tick
-- forgets it again. Two, so a mob that died before the first tick doesn't mark its type.
local IMMUNE_DROPS = 2
-- Projectile DoTs start when the projectile lands, not on the cast event: Serpent Sting's first tick came
-- 3.6-3.9s after the cast instead of 3s (log 253548.7, 12 casts). Their first tick may be this much later.
local PROJECTILE_TRAVEL = 1.5
local PROJECTILE_DOTS = {
    ["Serpent Sting"] = true, ["Fireball"] = true, ["Pyroblast"] = true, ["Frostfire Bolt"] = true,
    ["Arcane Missiles"] = true, -- a channel: each missile lands a little after its tick (see anchorTick, distanceToExpectedTick)
}
-- Once a DoT's tick size is known, same-school hits further off than this are someone else's (the Imp's
-- Firebolt next to Immolate, white hits next to Rip). Ticks within one cast barely vary (15,15,15,16);
-- the minimum slack of 1 covers rounding (3 vs 4).
local TICK_AMOUNT_TOLERANCE = 0.25
-- Check for the first tick against a size learned on an earlier cast (gear/AP may have changed a little).
local FIRST_TICK_AMOUNT_TOLERANCE = 0.3
-- A crit tick is 1.5-2x a normal one; anything else flagged as a crit (white-hit crits) isn't this DoT.
local CRIT_MIN_RATIO, CRIT_MAX_RATIO = 1.3, 2.3
local DB_VERSION = 5                -- bump to discard learned tick sizes and intervals (db.ticks, db.intervals)
                                    -- from older, buggier versions; db.immune and db.crits are kept

-- Tick intervals that differ from the 3s default and aren't stated in the description.
local KNOWN_TICK_INTERVALS = {
    ["Insect Swarm"] = 2,
    ["Curse of Agony"] = 2,
    ["Bane of Agony"] = 2, -- Forever's name for Curse of Agony
    ["Fireball"] = 2,
    ["Holy Fire"] = 2,
    ["Rip"] = 2,
    ["Rupture"] = 2,
    ["Scorpid Poison"] = 2,
    ["Mind Flay"] = 1, -- channels (Classic's rhythm, unverified on Forever); Drain Soul ticks on the 3s default
}

-- DoTs whose ticks aren't even: each tick is the average tick times its factor (factors average 1, so the
-- tooltip total still holds). Agony is back-loaded; seen in-game on Forever (log 166015.8, 72 over 24s):
-- ticks 3,3,3,3 then 6,6,... then 9s. Everything else ticks evenly.
local TICK_SHAPES = {}
do
    local agony = { 0.5, 0.5, 0.5, 0.5, 1, 1, 1, 1, 1.5, 1.5, 1.5, 1.5 }
    TICK_SHAPES["Bane of Agony"] = agony -- Forever's name
    TICK_SHAPES["Curse of Agony"] = agony
end

-- Descriptions that don't name their school (Siphon Life's and Drain Life's, and in Chinese also Corruption's, Fireball's and
-- Pyroblast's periodic part).
local SCHOOL_BY_NAME = {
    ["Siphon Life"] = 32, ["Drain Life"] = 32, ["Corruption"] = 32, ["Fireball"] = 4, ["Pyroblast"] = 4,
}

-- Read like DoTs but aren't one on the current target: ground/area effects, channels that aren't damage (Drain
-- Mana, Health Funnel) or whose tick rhythm is unknown (Starshards), traps, and delayed damage (Wyvern Sting only
-- starts after the sleep). Single-target damage channels (Drain Life, Drain Soul, Mind Flay, Arcane Missiles) are
-- tracked: see channel.begin.
local IGNORED_SPELLS = {
    ["Rain of Fire"] = true, ["Hellfire"] = true, ["Blizzard"] = true, ["Flamestrike"] = true,
    ["Consecration"] = true, ["Hurricane"] = true, ["Volley"] = true,
    ["Drain Mana"] = true, ["Health Funnel"] = true, ["Starshards"] = true,
    ["Explosive Trap"] = true, ["Wyvern Sting"] = true,
}

-- Traps that put a DoT on the first enemy to walk in. Placing one only arms it (the trap, not the player, casts
-- the DoT when it springs, so no cast event says when or on whom); the DoT starts on the mob that takes the
-- first plausible unmatched tick of its school while it's armed. See springTrap.
local TRAP_DOTS = { ["Immolation Trap"] = true }

-- Casts that leave a different DoT when they land (the DoT is never cast itself). Mongoose Bite and the Survival
-- talent Lacerating Strikes ("Your Mongoose Bite also causes the target to Bleed for damage over 21 sec equal to
-- 40% of the damage done by Mongoose Bite") leave Lacerating Strikes (1310536, Physical, 21 s, 3 s ticks); each
-- Bite refreshes it. Its tooltip ("7 damage over 21 sec", 1 per tick) is the base, not the 40%; the real size is
-- learned from the meter after fights (it has a row of its own). English cast name only.
local TRIGGERED_DOTS = {
    ["Mongoose Bite"] = { dot = 1310536, talent = "Lacerating Strikes" },
}

-- Those bleeds' tooltips are only a base, far below the real size (the 40% of the Bite hit): their meter totals
-- must not be rejected as "far from the description" (learnFromMeter).
local BASE_ONLY_DESCRIPTIONS = {}
for _, trigger in pairs(TRIGGERED_DOTS) do BASE_ONLY_DESCRIPTIONS[trigger.dot] = true end

-- DoTs that stack on one mob, with their stack cap: each cast adds an application. Seen in-game on Forever
-- (Lacerate, log 93290.7 and 92550.3, 2026-11-13): a new stack keeps the running tick rhythm (hits stayed on the
-- first cast's 3s beat through four recasts) and refreshes the duration. Re-anchoring on each recast lost every
-- tick and dropped Lacerate as "never ticked". Each tick is assumed to be one application's tick times the stacks
-- (as in TBC; unverified on Forever); learned sizes are per application (see stackOnto, tickShape).
-- Forever's hunters have a Lacerate too (one bleed over 21 sec, no stacks), hence the class: theirs refreshes.
local STACKING_DOTS = { ["Lacerate"] = { cap = 5, class = "DRUID" }, ["Scorpid Poison"] = { cap = 5 } }

-- The root and its damage are one aura (Entangling Roots: "Damage caused may interrupt the effect"). When the
-- root breaks, the remaining ticks never land. Auras on the target error when read, and the break is a chance
-- from the hit's size and the mob's health, both secret in combat, so neither can be checked. A tick that just
-- passed its window while the mob was on screen is the break (housekeep). Its own ticks don't remove it, and a
-- small hit that fails to break it leaves it up, because the next tick still arrives. A new cast ends the old
-- one ("You may only have 1 target Rooted at a time") the same way: the old mob's next tick doesn't come.
local BREAKABLE_ROOTS = { ["Entangling Roots"] = true }

-- Nature's Grasp: "The next 1 melee attacks that strike the caster will afflict the attacker with Entangling Roots
-- (Rank N)". The buff casts the roots, not the player, so no cast event says when or on whom (player feedback
-- 2026-12-01: those roots never showed). It's armed like a trap (armedTrap, .grasp): the moment is the next melee
-- hit on the player (UNIT_COMBAT "player", Physical WOUND/ABSORB/BLOCK), which shows the roots on the target at
-- once (trapPreview); the DoT is then confirmed on the mob that takes a Nature tick one interval later. Only then:
-- a druid's Wrath and Moonfire are Nature too, so an unmatched Nature hit alone can't spring it as it does a trap.
-- Sized from the named rank's Entangling Roots tooltip: the player's own rank (Classic IDs, so learned sizes are
-- shared with cast roots), else the roots the buff casts (Classic IDs), else the highest known rank by name.
-- Unverified on Forever: that its roots deal the cast spell's damage, and their first tick one interval after.
local GRASP = {
    spells = { ["Nature's Grasp"] = true },
    roots = "Entangling Roots",
    rankIDs = { 339, 1062, 5195, 5196, 9852, 9853 },           -- Entangling Roots by rank
    procIDs = { 19975, 19974, 19973, 19972, 19971, 19970 },     -- the roots Nature's Grasp casts, by rank
    window = 0.75, -- around trigger + one interval: the melee event and the root land in the same instant or so
}

-- Debuffs the player puts on a mob that increase the damage of some of their DoTs on it. Bonus and duration are read
-- from the spell's description when possible (falling back to the defaults below for non-English clients). `affects`
-- is a name-keyed table in NAME_TABLES too, so localized spell names match through Locale.lua; `magic` covers every
-- DoT that isn't Physical instead. Debuffs sharing a `slot` replace each other on a mob (default: their own name).
-- `school`: the amplifier is a spell of that school (the Curses are Shadow, 32), so a melee avoid or an avoid in another
-- known school around its cast isn't its outcome, and no hit says it landed (it deals no damage); see ampOwnsAvoid.
local HEMORRHAGE_AFFECTS = { ["Garrote"] = true, ["Rupture"] = true }
local DAMAGE_AMPLIFIERS = {
    ["Hemorrhage"] = { bonus = 0.40, duration = 15, affects = HEMORRHAGE_AFFECTS, class = "ROGUE" },
    -- Forever's Curse of the Elements: "Curses the target for 5 min, reducing Magic resistances by 60 and increasing
    -- Magic damage taken by 8%" (rank 3; Classic's only raised Fire and Frost). Forever has no Curse of Shadows.
    -- By rank, for tooltips the English patterns can't read (foreverchanges.pro; rank 3's ID is the one seen in game);
    -- an ID not listed gets the lowest rank's 4%, erring low like the rest of the estimate.
    ["Curse of the Elements"] = { bonus = 0.04, duration = 300, magic = true, slot = "Curse", class = "WARLOCK",
        school = 32, bonusByID = { [440892] = 0.04, [1311676] = 0.06, [1311677] = 0.08, [1311680] = 0.10 } },
    -- "Only one Curse per Warlock can be active on any one target": the other Curses take the slot without a bonus,
    -- so casting one ends Curse of the Elements there, and a resisted one keeps it (as a dodged Hemorrhage recast).
    ["Curse of Weakness"] = { bonus = 0, duration = 120, slot = "Curse", class = "WARLOCK", school = 32 },
    ["Curse of Recklessness"] = { bonus = 0, duration = 120, slot = "Curse", class = "WARLOCK", school = 32 },
    ["Curse of Tongues"] = { bonus = 0, duration = 30, slot = "Curse", class = "WARLOCK", school = 32 },
    ["Curse of Exhaustion"] = { bonus = 0, duration = 12, slot = "Curse", class = "WARLOCK", school = 32 },
    -- Improved Kidney Shot (Forever rogue talent, Assassination, 2 ranks): "Enemies Stunned by your Kidney Shot ability
    -- take 5% (10%) increased damage from your poisons and attacks" (wowforevertalents.com, 2026-12-06). The bonus is
    -- the talent's (`talent`, TALENT.bonusOf; no amplifier at rank 0), the duration the stun's for the points spent
    -- ("1 point : 2 seconds ... 5 points: 6 seconds", `perPoint`). Eviscerate is listed for the execute icon
    -- (ns.tracking.hitFactor). A stun-immune mob that doesn't report IMMUNE keeps it for those seconds (errs high).
    ["Kidney Shot"] = { bonus = 0, duration = 2, affects = { ["Garrote"] = true, ["Rupture"] = true,
        ["Eviscerate"] = true }, class = "ROGUE", talent = "Improved Kidney Shot", perPoint = true },
}

-- Talents that change how hard our DoTs tick (and execute hits land), beyond what learned sizes already hold. A
-- talent that adds the same bonus to every tick (Improved Corruption, Shadow Mastery, Serrated Blades...) needs
-- nothing: the sizes learned from ticks and the damage meter include it. These are the ones that come and go during
-- a fight, so learned sizes would average them and the estimate would be off whenever they're up or down. Each
-- bonus goes through tickMultiplier like an amplifier, so learned sizes stay the unbuffed tick. Texts from
-- wowforevertalents.com (2026-12-06). Ranks are read from the talent tree by English name (TALENT.rank); other
-- languages only find a talent with a `spellID` (its client name), so elsewhere they count as rank 0 (errs low).
-- Kinds:
--  * bleeding: Rend and Tear, "Increases damage done by your melee abilities on Bleeding targets by 3%" per rank
--    (it was 2% at launch). The Nov 11, 2026 hotfix made it "work on Pounce Bleed", so bleed ticks get it too. A
--    druid's Physical DoTs are all bleeds, ticking on a mob that bleeds from them, so each keeps its cast's factor
--    (dot.talentFactor). Ferocious Bite gets it while one of our bleeds runs on the target (TALENT.bleedingFactor).
--  * count: per effect of ours on the mob when the tick lands, up to `cap` effects. Soul Siphon: "Increases the
--    damage done or health drained by your Drain Life, Drain Soul, and Wrack spells by 4% per your Corruption,
--    Siphon Life, or Bane of Agony effect on the target, up to 12%" (8%/24%, 12%/36%). Fire Power: "Increases the
--    damage done by your Fire spells by 1% per your Fire effects on the target, up to a maximum increase of 4%.
--    Effects which mix multiple schools of magic do not qualify" (2%/8%, 3%/12%); our own Fire DoTs are counted
--    (the DoT itself too), Ignite and Living Bomb aren't seen (errs low).
--  * buff: a buff on the player for `duration` seconds after hitting with a trigger. Shadow and Flame: "Hitting an
--    enemy with Conflagrate increases all Shadow damage you deal by 4% for 20 sec, and hitting an enemy with
--    Shadowburn increases all Fire damage you deal by 4% for 20 sec" (4% per rank, 20% at 5/5).
-- Talent abilities (TALENT.casts), from their own tooltips: Arcane Power ("For the next 15 sec, your spells deal 30%
-- more damage"), Death Wish ("increases your Physical damage done by 20% ... Lasts 30 sec"), Amplify Curse
-- ("Increases the effect of your next Curse of Weakness or Bane of Agony by 50% ... Lasts 30 sec": `nextCast`, its
-- factor kept by the next Bane of Agony). Improved Kidney Shot is an amplifier (DAMAGE_AMPLIFIERS' Kidney Shot).
-- Unverified in-game: the talent lookups, and that these bonuses apply when a tick lands (as Forever's modern client
-- does for damage-done modifiers), not when the DoT was cast. A trigger or ability that misses still starts its buff.
local TALENT = {
    list = {
        { name = "Rend and Tear", class = "DRUID", spellID = 1223246, perRank = 0.03, ranks = 5, kind = "bleeding" },
        { name = "Soul Siphon", class = "WARLOCK", perRank = 0.04, ranks = 3, kind = "count", cap = 3,
            counts = { ["Corruption"] = true, ["Siphon Life"] = true, ["Bane of Agony"] = true },
            affects = { ["Drain Life"] = true, ["Drain Soul"] = true, ["Wrack"] = true } },
        { name = "Fire Power", class = "MAGE", perRank = 0.01, ranks = 3, kind = "count", cap = 4, school = 4 },
        { name = "Shadow and Flame", class = "WARLOCK", perRank = 0.04, ranks = 5, kind = "buff", duration = 20,
            triggers = { ["Conflagrate"] = 32, ["Shadowburn"] = 4 } },
        { name = "Improved Kidney Shot", class = "ROGUE", perRank = 0.05, ranks = 2, kind = "amplifier" },
        { name = "Lacerating Strikes", class = "HUNTER", perRank = 0, ranks = 1, kind = "trigger" },
    },
    -- `school`: the buff raises that school's damage (exact mask); `spells`: every school but Physical.
    casts = {
        ["Arcane Power"] = { class = "MAGE", bonus = 0.30, duration = 15, spells = true },
        ["Death Wish"] = { class = "WARRIOR", bonus = 0.20, duration = 30, school = 1 },
        ["Amplify Curse"] = { class = "WARLOCK", bonus = 0.50, duration = 30, nextCast = {
            ["Bane of Agony"] = true, ["Curse of Weakness"] = true, ["Curse of Exhaustion"] = true },
            boosts = { ["Bane of Agony"] = true } },
    },
    buffs = {},     -- source name -> { name, factor, school, spells, startAt, expiresAt }: buffs running now
    known = {},     -- talent name -> rank last read
    how = {},       -- talent name -> how that rank was found
    details = {},   -- talent name -> the trait node it was read from (for /did talents)
    readAt = -math.huge,
}
-- Wrack (Forever warlock talent, a channel; issue #80): "While channeling, your Siphon Life, Corruption, and Bane of
-- Agony effects on the target deal their periodic damage 100% faster". Seen in-game (zDju): each of their ticks
-- landing during the channel schedules the next one half an interval later, the ones already scheduled stay put and
-- the duration doesn't change, so they tick more often. Those extra ticks aren't counted (they match no DoT), so the
-- marker runs a little low during Wrack, but the damage meter has them: a combat where Wrack was channeled on their
-- mob doesn't teach them a size (meterSkipReason), or they'd learn high and call kills early.
-- Wrack is known by its spell ID (Forever's, from Wowhead: 1316697) or by name: `names` is a name-keyed table, so it
-- also answers to every language's name and the client's own name for the ID (Locale.lua's SPELL_IDS). Only the
-- English tooltip is read by parseDot; WRACK.read reads it in any language (after parseDot below).
local WRACK = { ids = { [1316697] = true }, names = { ["Wrack"] = true } }
-- "Curse of Agony" too: the client's name for spell 980 (Forever's Bane of Agony) is added under that key.
local WRACK_SPEEDS = { ["Siphon Life"] = true, ["Corruption"] = true, ["Bane of Agony"] = true,
    ["Curse of Agony"] = true }
-- An amplifier on a mob with none of our DoTs that hasn't been watched this long is let go early (see housekeep).
local AMP_UNSEEN_SECONDS = 30

-- Death Mark (Forever rogue): for 6 sec it stores a share of the damage the rogue deals to the mob, then bursts for
-- what it stored, up to a cap. Tooltip: "1 point: 12% stored, 238 damage cap ... 5 points: ...". Garrote and
-- Rupture store double. Spell IDs and the tooltip reading come from the DeathMarkLine addon (h2q4). The burst is one
-- more entry in the mob's breakdown (DEATH_MARK.entry), so the marker, kill icon, nameplates, focus and API all
-- count it (it isn't sent to the party: ownDots leaves it out). Hit amounts are secret in combat, so the stored damage the addon can know is its own DoTs' ticks
-- inside the window: the default "dots" mode counts only those (errs low, like the rest of the estimate); "cap"
-- assumes the full cap (Advanced > Death Mark burst, `deathMark`). Everything lives in this one table: the file is
-- close to Lua's 200 top-level locals.
local DEATH_MARK = {
    duration = 6,
    ids = { [1316709] = true, [1325756] = true, [1325757] = true, [1325758] = true }, -- ranks 1-4
    names = { ["Death Mark"] = true },
    doubled = { ["Garrote"] = true, ["Rupture"] = true }, -- bleeds Death Mark stores at double
    burstGrace = 0.1, -- kept this long past the burst, so the marker doesn't dip before the burst damage lands
    modes = {
        { id = "dots", label = "Count stored DoT damage (safe)" },
        { id = "cap",  label = "Assume it reaches its cap" },
        { id = "off",  label = "Off" },
    },
    marks = {}, -- targetKey -> { name, spellID, castAt, expiresAt, points, pct, cap, past = { [dot] = stored } }
}

-- The name-keyed tables also answer to the names of every registered language, and on ADDON_LOADED to the names
-- this client reports for them (Locale.lua).
local NAME_TABLES = { KNOWN_TICK_INTERVALS, TICK_SHAPES, SCHOOL_BY_NAME, IGNORED_SPELLS, PROJECTILE_DOTS, TRAP_DOTS,
    TRIGGERED_DOTS,
    STACKING_DOTS, BREAKABLE_ROOTS, GRASP.spells, DAMAGE_AMPLIFIERS, HEMORRHAGE_AFFECTS, WRACK.names, WRACK_SPEEDS,
    DEATH_MARK.names, DEATH_MARK.doubled,
    DAMAGE_AMPLIFIERS["Kidney Shot"].affects, TALENT.list[2].counts, TALENT.list[2].affects, TALENT.list[4].triggers,
    TALENT.casts, TALENT.casts["Amplify Curse"].nextCast, TALENT.casts["Amplify Curse"].boosts }
ns.locale.addNames(NAME_TABLES)

local SCHOOL_MASKS = {
    Physical = 1, Holy = 2, Fire = 4, Nature = 8, Frost = 16, Shadow = 32, Arcane = 64,
    Frostfire = 4 + 16, -- Forever's Frostfire Bolt: combined schools report as the OR of their masks
}

-- User options (edited in the options panel, saved in DoesItDieDB).
local DEFAULTS = {
    -- Skull
    showSkull = true,
    skullIcon = "cross",
    skullSize = 64,
    skullPulse = true,
    skullOffsetX = 0,
    skullOffsetY = 0,
    -- Execute kill icon (Execute.lua): the execute ability's icon above the kill icon when its hit would kill
    execShow = true,
    execSize = 32,
    execOffsetX = 0,
    execOffsetY = 4,
    execPlates = true,  -- the same icon on enemy nameplates (right of the bar; the kill icon's default is left)
    execPlateSize = 18,
    execPlatePosition = "right",
    execPlateOffsetX = 0,
    execPlateOffsetY = 0,
    -- Damage marker
    showMarkers = true,
    fillTexture = "stripes",
    fillColor = "red",
    fillOpacity = 100,
    dotColors = "each",
    segmentDividers = true,
    outlineStyle = "dashed",
    dashLength = 4,
    outlineThickness = 1,
    outlineColor = "red",
    outlineOpacity = 85,
    -- Animation
    smoothMotion = true,
    flashOnApply = true,
    pulseOutline = true,
    -- Effects
    showSpark = true,
    showGlow = true,
    glowSize = 7,
    showShine = true,
    shineInterval = 3,
    scrollStripes = true,
    -- Damage text
    showLabel = false,
    labelPosition = "center",
    labelSize = 10,
    labelColor = "white",
    -- Misc
    debug = false,
    -- Custom frames (Frames.lua): another addon's target health bar / kill icon spot, as frame paths. Empty =
    -- a known replacement target frame (EllesmereUI's) if there is one, else Blizzard's.
    customHealthBar = "",
    customIconAnchor = "",
    -- Which end the target marker fills from: auto follows the health bar's own reverse fill (EllesmereUI's
    -- target frame can drain to the right; CurseForge request, 2026-12-01).
    targetFillDirection = "auto",
    -- Focus frame (Focus.lua): the marker on it too, on a custom bar or the one found, in its own look (Focus tab)
    focusMode = "markerIcon",
    customFocusHealthBar = "",
    customPlateHealthBar = "", -- (Nameplates.lua) keys from Blizzard's nameplate to a plate addon's bar
    focusIcon = "skull",
    focusIconSize = 18,
    focusIconPosition = "left", -- the portrait is on the right of Blizzard's focus frame
    focusFillDirection = "auto",
    focusIconOffsetX = 0,
    focusIconOffsetY = 0,
    focusDotColors = "school",
    focusFillTexture = "stripes",
    focusFillColor = "white",
    focusFillOpacity = 40,
    focusOutlineStyle = "dashed",
    focusDashLength = 4,
    focusOutlineThickness = 1,
    focusOutlineColor = "gold",
    focusOutlineOpacity = 75,
    -- Accuracy
    waitFirstTick = "off",
    estimateDuringCast = true,
    countCrits = false,  -- the estimate's average with crits instead of without (see CRIT); off: no kill called early
    deathMark = "dots",  -- Death Mark's burst (see DEATH_MARK): "dots", "cap" or "off"
    uiLanguage = "auto", -- the options window's language (Locale.lua): "auto" or a language tag
    -- Nameplates (Nameplates.lua): their own look, since enemy plates are red. Defaults read well on red.
    nameplateMode = "markerIcon",
    nameplateIconSize = 18,
    nameplateIconPosition = "left", -- the level badge sits right of the bar on Forever's plates
    -- Which end the marker fills from: auto follows the health bar's own reverse fill (nameplate addons whose
    -- health drains to the right; CurseForge request, 2026-11-07).
    plateFillDirection = "auto",
    plateIconOffsetX = 0,
    plateIconOffsetY = 15,          -- clear of the level number, which draws over the icon
    plateIcon = "skull",
    plateDotColors = "school",
    plateFillTexture = "stripes",
    plateFillColor = "white",
    plateFillOpacity = 40,
    plateOutlineStyle = "dashed",
    plateDashLength = 4,
    plateOutlineThickness = 1,
    plateOutlineColor = "gold",
    plateOutlineOpacity = 75,
    -- Party DoTs (Party.lua): share DoT estimates with party members who also have it on (open world only)
    partyDots = false,
    partyDotColor = "green",
    -- Procs and poisons (Procs.lua): drawn from their auras by Blizzard's aura container (experimental)
    nativeProcs = false,
}

-- "Wait for first tick": whether a DoT counts toward the marker before its first tick has landed.
-- "unsure" = only when the starting estimate is shaky (finisher with unknown combo points, or no tick size
-- learned yet for that spell).
local WAIT_MODES = {
    { id = "off",    label = "Never (estimate straight away)" },
    { id = "unsure", label = "When unsure" },
    { id = "always", label = "Always (real ticks only)" },
}

local MAX_TRACE_LINES = 500

local db
local dotsByTarget = {}     -- targetKey -> { [spellName] = dot }
local warnedSecretGuid = false

---------------------------------------------------------------------------
-- Helpers
---------------------------------------------------------------------------

local T = ns.locale.T -- the addon's text in the window language (Locale.lua)

local function print(msg)
    DEFAULT_CHAT_FRAME:AddMessage("|cffff6666DoesItDie|r " .. msg)
end

-- Always recorded to SavedVariables (db.log) for diagnosing accuracy; echoed to chat with /did debug.
local function trace(msg)
    if not db then return end
    table.insert(db.log, string.format("%.1f %s", GetTime(), msg))
    if #db.log > MAX_TRACE_LINES then table.remove(db.log, 1) end
    if db.debug then print("|cff888888" .. msg .. "|r") end
end

local function isSecret(v)
    if type(issecretvalue) ~= "function" then return false end
    local ok, r = pcall(issecretvalue, v)
    return ok and r or false
end

-- The nameplate token ("nameplate3") of the mob behind `unit`, or nil (no plate, plates off, or unreadable).
-- Reported for Forever's instances (PR #8, Staypuft; unverified here): creature GUIDs are secret there, but a
-- mob keeps its nameplate token from NAME_PLATE_UNIT_ADDED to NAME_PLATE_UNIT_REMOVED, and
-- C_NamePlate.GetNamePlateForUnit("target") still finds the target's plate. So the token stands in for the GUID
-- while the plate is up; the nameplate events drop its DoTs before the token goes to another mob.
local function plateTokenFor(unit)
    if type(unit) == "string" and unit:match("^nameplate%d+$") then return unit end
    if not (C_NamePlate and C_NamePlate.GetNamePlateForUnit) then return nil end
    local ok, plate = pcall(C_NamePlate.GetNamePlateForUnit, unit)
    if not ok or not plate or isSecret(plate) or type(plate) ~= "table" then return nil end
    local token = plate.namePlateUnitToken or (plate.UnitFrame and plate.UnitFrame.unit)
    if type(token) ~= "string" or isSecret(token) or not token:match("^nameplate%d+$") then return nil end
    return token
end

-- Stable key for the mob behind a unit token, or nil if the unit can't be tracked: its GUID when readable (open
-- world); "plate:nameplateN" when the GUID is secret (instances) and the mob has a nameplate; "target" as the last
-- resort (secret GUID, no plate: only the current target is tracked, and target changes drop its DoTs).
-- The same hit arrives for target, nameplateN and focus, and their GUIDs may not all be readable, so a hidden GUID
-- only affects that one unit token.
local function unitKey(unit)
    local ok, guid = pcall(UnitGUID, unit)
    if ok and not isSecret(guid) then return guid end
    local token = plateTokenFor(unit)
    if token then
        if warnedSecretGuid ~= "plate" then
            warnedSecretGuid = "plate"
            trace("Mob GUIDs are secret here (instance?); tracking each mob by its nameplate instead")
        end
        return "plate:" .. token
    end
    if unit ~= "target" then return nil end
    if warnedSecretGuid ~= "target" then
        warnedSecretGuid = "target"
        trace("Target GUID is secret and it has no nameplate; tracking DoTs on the current target only"
            .. " (turn on enemy nameplates to track several mobs)")
    end
    return "target"
end

local function spellNameAndDescription(spellID)
    local name, desc
    if C_Spell and C_Spell.GetSpellName then
        name = C_Spell.GetSpellName(spellID)
    else
        name = GetSpellInfo(spellID)
    end
    local descFn = (C_Spell and C_Spell.GetSpellDescription) or GetSpellDescription
    if descFn then desc = descFn(spellID) end
    return name, desc
end

local function schoolFromWords(words)
    local school = SCHOOL_MASKS.Physical
    for word in words:gmatch("%a+") do
        if SCHOOL_MASKS[word] then school = SCHOOL_MASKS[word] end
    end
    return school
end

-- English thousands separators: "1,002 Shadow damage" -> "1002 Shadow damage". Without this the patterns below start
-- after the comma and read 2 (rank 6 Shadow Word: Pain, Bane of Agony). Only a comma between a digit and exactly
-- three digits counts, applied twice for "1,234,567". Other languages get the description untouched: their files
-- read their own separators ("1.132", "1 132").
local function plainNumbers(desc)
    for _ = 1, 2 do desc = desc:gsub("(%d),(%d%d%d)%f[^%d]", "%1%2") end
    return desc
end

-- Finishers (Rip, Rupture) list their DoT per combo point:
--   "1 point : 243 damage over 12 sec. 2 points: 396 damage over 12 sec. ..."   (Rip; note the stray space)
--   "1 point: 25 damage over 8 secs\n ... 5 points: 87 damage over 16 secs"      (Rupture)
-- Returns total, school, duration for the given points (clamped to the listed range), or nil if the
-- finisher has no per-point DoT (e.g. Eviscerate).
local function parseFinisher(desc, comboPoints)
    local byPoints, highest = {}, 0
    for pointsText, amount, secs in desc:gmatch("(%d+) points?%s*:%s*(%d+) damage over (%d+%.?%d*) sec") do
        local points = tonumber(pointsText)
        byPoints[points] = { total = tonumber(amount), duration = tonumber(secs) }
        highest = math.max(highest, points)
    end
    if highest == 0 then return nil end
    local entry = byPoints[math.max(1, math.min(comboPoints, highest))] or byPoints[highest]
    return entry.total, SCHOOL_MASKS.Physical, entry.duration
end

-- Returns total damage, school mask, duration and (if the description states it) tick interval.
--   "... 10 Nature damage over 15 sec."  Takes the last such clause, so Immolate's
--       "11 Fire damage and then an additional 20 Fire damage over 15 sec" yields the periodic part.
--   "Transfers 15 health from the target to the caster every 3 sec. Lasts 30 sec."  (Siphon Life)
--   "... for 6 sec, inflicting 60 Shadow damage every 1 sec."  (Wrack, a channel)
-- comboPoints is only used for finishers. (Rake/Garrote merely award a combo point, so finishers are
-- recognised by "Finishing move", not "combo point".)
local function parseDot(desc, comboPoints)
    if type(desc) ~= "string" or isSecret(desc) then return nil end
    local original = desc
    desc = plainNumbers(desc)
    if desc:find("Finishing move") then return parseFinisher(desc, comboPoints or 5) end
    -- Weapon enchants (rogue poisons) describe a proc DoT but aren't cast on the target. Match the enchant
    -- wording only: Lacerate's tooltip also mentions "weapon damage".
    if desc:find("[Cc]oats a weapon") then return nil end
    -- Heals over time: Forever's Renew reads "Heals the target of 830 damage over 15 sec".
    if desc:find("^Heals") then return nil end

    local total, school, duration
    for amount, words, secs in desc:gmatch("(%d+)%s*([%a ]-)%s*damage over (%d+%.?%d*) sec") do
        total, school, duration = tonumber(amount), schoolFromWords(words), tonumber(secs)
    end
    if total and duration > 0 then return total, school, duration end

    -- Arcane Missiles: "causing 209 Arcane damage each second for 5 sec".
    local each, eachWords, eachLasts = desc:match("(%d+)%s*([%a ]-)%s*damage each second for (%d+%.?%d*) sec")
    if each and tonumber(eachLasts) > 0 then
        eachLasts = tonumber(eachLasts)
        return tonumber(each) * math.floor(eachLasts + 0.5), schoolFromWords(eachWords), eachLasts, 1
    end
    local amount, words, every = desc:match("(%d+)%s*([%a ]-)%s*damage every (%d+%.?%d*) sec")
    if not amount then
        amount, every = desc:match("(%d+) health.-every (%d+%.?%d*) sec")
        words = ""
    end
    -- Wrack (Forever, since a hotfix) names its duration first: "for 6 sec, inflicting 60 Shadow damage every 1 sec".
    local lasts = desc:match("[Ll]asts (%d+%.?%d*) sec") or desc:match("for (%d+%.?%d*) sec,? inflicting")
    if amount and every and lasts then
        every, lasts = tonumber(every), tonumber(lasts)
        if every > 0 and lasts > 0 then
            return tonumber(amount) * math.floor(lasts / every + 0.5), schoolFromWords(words), lasts, every
        end
    end
    -- Not English DoT wording: try the registered languages (Locale.lua).
    return ns.locale.parseDot(original, comboPoints or 5)
end

function WRACK.is(spellID, name)
    if spellID and not isSecret(spellID) and WRACK.ids[spellID] then return true end
    return type(name) == "string" and not isSecret(name) and WRACK.names[name] == true
end

-- Wrack's tooltip in any language, when parseDot can't read it (issue #80; German client, CurseForge 2026-12-13):
-- every language names the same three numbers, in different orders, plus the 100% speed-up:
--   "for 6 sec, inflicting 60 Shadow damage every 1 sec" (English), "6 Sek. lang ... alle 1 Sek. 60 Schattenschaden"
--   (German), "60 ед. урона ... раз в 1 сек. в течение 6 сек." (Russian), "在6秒内每1秒造成 60点暗影伤害" (Chinese).
-- Percentages are left out; of the first three numbers left, the smallest is the interval, the largest the damage
-- per tick and the other the duration. Wrack is Shadow. Same returns as parseDot.
function WRACK.read(desc)
    if type(desc) ~= "string" or isSecret(desc) then return nil end
    -- Digit groups ("1,200", "1.200", "1 200", no-break spaces) are joined first.
    for _, sep in ipairs({ ",", "%.", " ", "\194\160", "\226\128\175" }) do
        desc = desc:gsub("(%d)" .. sep .. "(%d%d%d)%f[^%d]", "%1%2")
    end
    local numbers = {}
    for number, after in desc:gmatch("(%d+)([^%d]?[^%d]?[^%d]?[^%d]?)") do
        -- "100%", "100 %", "100\194\160%" and the full-width "100％" are the speed-up, not a number we want.
        local rest = after:gsub("^ ", ""):gsub("^\194\160", ""):gsub("^\226\128\175", "")
        if not (rest:find("^%%") or rest:find("^\239\188\133")) then table.insert(numbers, tonumber(number)) end
        if #numbers == 3 then break end
    end
    if #numbers < 3 then return nil end
    table.sort(numbers)
    local every, lasts, perTick = numbers[1], numbers[2], numbers[3]
    if every <= 0 or lasts < every then return nil end
    return perTick * math.floor(lasts / every + 0.5), SCHOOL_MASKS.Shadow, lasts, every
end

-- The upfront hit of a spell that also leaves a DoT: the damage named before the DoT's own clause, averaged for a
-- range. English: "11 Fire damage and then an additional 20 Fire damage over 15 sec" (Immolate), "19 damage and an
-- additional 39 damage over 9 sec" (Rake), "20 Fire damage immediately and 28 Fire damage over 12 sec" (Flame
-- Shock). German, before "sowie": "fügt ihm 11 Feuerschaden sowie ...", "9 bis 11 Punkt(e) Arkanschaden sowie ...".
-- 0 when there is none. nil for other languages: an upfront hit can't be told apart there, and the damage meter
-- would teach it to the DoT (learnFromMeter skips such a spell).
local function upfrontIn(head, rangeWord, damageWord)
    local lo, hi = head:match("(%d+) " .. rangeWord .. " (%d+)")
    if lo then return (tonumber(lo) + tonumber(hi)) / 2 end
    return tonumber(head:match("(%d+)[^%d]-" .. damageWord)) or 0
end

local function parseDirectPart(desc)
    if type(desc) ~= "string" or isSecret(desc) then return nil end
    if desc:find("damage") or desc:find("health") then
        desc = plainNumbers(desc)
        -- The DoT's clause is the last "<n> ... damage over <n> sec" (not Wrack's "damage over time effects");
        -- what comes before it is the upfront part.
        local clauseAt
        for at in desc:gmatch("()%d+[%a ]-damage over %d") do clauseAt = at end
        if not clauseAt then return 0 end
        return upfrontIn(desc:sub(1, clauseAt - 1), "to", "damage")
    end
    if desc:find("chaden") then
        local head = desc:match("^(.-)%f[%a]sowie%f[%A]")
        if not head then return 0 end
        return upfrontIn(head, "bis", "[Ss]chaden")
    end
    return nil
end

local function parseAmplifier(desc, spec, spellID)
    local bonus, duration = spec.bonus, spec.duration
    if spec.bonusByID and spellID and not isSecret(spellID) and spec.bonusByID[spellID] then
        bonus = spec.bonusByID[spellID]
    end
    if type(desc) == "string" and not isSecret(desc) then
        -- "take 15% increased Rupture damage" (Hemorrhage), "Magic damage taken by 8%" (Curse of the Elements)
        local pct = tonumber(desc:match("(%d+)%%%s+increased")) or tonumber(desc:match("damage taken by (%d+)%%"))
        if pct and pct > 0 and pct <= 100 and spec.bonus > 0 then bonus = pct / 100 end
        local secs = tonumber(desc:match("[Ll]asts (%d+%.?%d*) sec"))
        local mins = tonumber(desc:match("for (%d+%.?%d*) min"))
        if not secs and mins then secs = mins * 60 end
        if secs and secs > 0 then duration = secs end
    end
    return 1 + bonus, duration
end

---------------------------------------------------------------------------
-- DoT tracking
---------------------------------------------------------------------------

-- Best known average damage per tick: observed average of non-crit ticks, else learned from earlier casts,
-- else the description. Crits are one-offs, so they never raise the expectation for later ticks. For shaped
-- DoTs (TICK_SHAPES) ticks are stored divided by their factor, so this is the average tick, not the latest.
-- Before its own first tick a DoT keeps the size it was applied with (learnedAtApply): the store is shared by
-- every mob, so another mob's tick (a different debuff set) must not move this one's marker. A DoT applied with
-- nothing learned still picks up a size learned since; Reset, Forget and a relearn drop the snapshot
-- (dropSnapshots).
local function expectedTick(dot)
    if dot.normalTicks > 0 then return dot.tickSum / dot.normalTicks end
    return dot.learnedAtApply or (dot.tickKey and db.ticks[dot.tickKey]) or (dot.total / dot.totalTicks)
end

-- Which tick of the DoT (1 = first) lands around `when`.
local function tickNumberAt(dot, when)
    return math.max(1, math.floor((when - dot.appliedAt) / dot.interval + 0.5))
end

-- The factor for tick `number` (1 for evenly ticking DoTs). Shapes are stretched to the DoT's tick count. A
-- stacking DoT's ticks are also times its stacks, so sizes are learned and tallied per application.
local function tickShape(dot, number)
    local stacks = dot.stacks or 1
    local shape = dot.shape
    if not shape then return stacks end
    local i = math.ceil(math.min(math.max(number, 1), dot.totalTicks) / dot.totalTicks * #shape)
    return shape[math.max(1, math.min(i, #shape))] * stacks
end

-- Active damage-amplifying debuffs per mob: targetKey -> { [slot] = { name, factor, affects, magic, appliedAt, expiresAt } }.
local ampsByTarget = {}
local lastAmpCast    -- { key, slot, amp, previous, at, landedAt }: amplifier cast whose outcome isn't known yet

local function ampCovers(amp, dot)
    if amp.magic then return type(dot.school) == "number" and dot.school ~= SCHOOL_MASKS.Physical end
    return amp.affects ~= nil and amp.affects[dot.name] == true
end

local function ampFactor(dot, when)
    local amps = dot.targetKey and dot.name and ampsByTarget[dot.targetKey]
    if not amps then return 1 end
    local factor = 1
    for _, amp in pairs(amps) do
        if not amp.forgotten and when <= amp.expiresAt and ampCovers(amp, dot) then
            factor = factor * amp.factor
        end
    end
    return factor
end

-- Whether a bonus we let go early (amp.forgotten, see housekeep) may still be on this DoT's mob: the estimate leaves
-- it out (errs low), but a tick there may hold it, so nothing is learned from that mob until it would have expired.
local function ampDoubtful(dot)
    local amps = dot.targetKey and dot.name and ampsByTarget[dot.targetKey]
    if not amps then return false end
    for _, amp in pairs(amps) do
        if amp.forgotten and amp.factor ~= 1 and ampCovers(amp, dot) then return true end
    end
    return false
end

-- The talents in TALENT.list (see there): ranks, and the bonuses they give.
function TALENT.call(fn, ...)
    if type(fn) ~= "function" then return nil end
    local ok, a, b, c, d, e = pcall(fn, ...)
    if not ok then return nil end
    return a, b, c, d, e
end

function TALENT.def(name)
    for _, def in ipairs(TALENT.list) do
        if def.name == name then return def end
    end
end

-- The ranks of the player's class's talents in TALENT.list: talent -> rank, how it was found. One walk of the talent
-- tree by name (English, or the client's name for a talent with a `spellID`). Not found in a readable tree: 0. With
-- no readable tree, a `spellID` known to IsPlayerSpell counts as rank 1 (errs low); otherwise unknown (absent).
function TALENT.readRanks(class)
    local wanted, wantedByID, found, how = {}, {}, {}, {}
    for _, def in ipairs(TALENT.list) do
        if def.class == class then
            wanted[def.name] = def
            if def.spellID then wantedByID[def.spellID] = def end
            local localName = def.spellID and C_Spell and TALENT.call(C_Spell.GetSpellName, def.spellID)
            if type(localName) == "string" and not isSecret(localName) then wanted[localName] = def end
        end
    end
    -- Forever's talent window is the trait system (Blizzard_PlayerSpells/Camelot reads C_Traits through the spec
    -- group's combat config); the old talent API is the fallback. In game (2026-12-07, druid) the old one read
    -- nothing, so Rend and Tear fell back to IsPlayerSpell's rank 1.
    local source = TALENT.readTraits(wanted, wantedByID, found, how)
        or TALENT.readTalentAPI(wanted, wantedByID, found, how)
    source = source or "unreadable (no trait config, no talent API)"
    if source ~= TALENT.source then
        TALENT.source = source
        trace("TALENT tree: " .. source)
    end
    for _, def in pairs(wanted) do
        local known = def.spellID and TALENT.call(IsPlayerSpell, def.spellID)
        if found[def.name] == 0 and known == true then
            -- The tree says 0 but the talent's spell is known: a rank field we don't read; rank 1 at least.
            found[def.name], how[def.name] = 1, "tree says 0 but the spell is known, rank unread"
        elseif found[def.name] == nil then
            if known == true then
                found[def.name], how[def.name] = 1, "spell known, rank unread"
            elseif known == false then
                found[def.name], how[def.name] = 0, "spell not known"
            elseif not source:find("^unreadable") then
                found[def.name], how[def.name] = 0, "not in the talent tree"
            end
        end
    end
    return found, how
end

-- One talent found in a tree: the highest rank seen for it wins (a talent can sit in more than one node).
function TALENT.found(def, rank, source, found, how)
    if def and type(rank) == "number" and not isSecret(rank) and rank >= (found[def.name] or 0) then
        found[def.name], how[def.name] = rank, source
    end
end

-- The trait tree of the active spec group: every node's entries, by the definition's spell (ID or name). A node's
-- rank goes to its active entry, or to its only entry. Returns how it was read (for the log), or nil.
-- Both configs are walked, the spec group's combat config (as Forever's talent window reads it) and C_ClassTalents'
-- active config (retail's way), and the highest rank of each talent wins: in game (2026-12-08, druid) one session
-- read config 10494469 with Rend and Tear at 0 and the next, after a /reload, config 759569 with it at 5.
function TALENT.readTraits(wanted, wantedByID, found, how)
    if not (C_Traits and C_Traits.GetConfigInfo) then return nil end
    local configs, seen = {}, {}
    local function add(configID, label)
        if type(configID) == "number" and not isSecret(configID) and not seen[configID] then
            seen[configID] = true
            configs[#configs + 1] = { id = configID, label = label }
        end
    end
    if C_SpecializationInfo and C_SpecializationInfo.GetCombatConfigIDForSpecGroup then
        local group = TALENT.call(C_SpecializationInfo.GetActiveSpecGroup)
        group = (type(group) == "number" and not isSecret(group)) and group or nil
        add(TALENT.call(C_SpecializationInfo.GetCombatConfigIDForSpecGroup, group or 1),
            "combat config, spec group " .. tostring(group or "1 (unread)"))
    end
    if C_ClassTalents and C_ClassTalents.GetActiveConfigID then
        add(TALENT.call(C_ClassTalents.GetActiveConfigID), "active config")
    end
    local sources = {}
    for _, config in ipairs(configs) do
        local ok, result = pcall(TALENT.readConfig, config.id, wanted, wantedByID, found, how)
        if ok and result then sources[#sources + 1] = result .. " (" .. config.label .. ")" end
    end
    if #sources == 0 then return nil end
    return table.concat(sources, "; ")
end

-- One trait config's nodes (see readTraits). Returns how it was read, or nil.
function TALENT.readConfig(configID, wanted, wantedByID, found, how)
    local config = TALENT.call(C_Traits.GetConfigInfo, configID)
    if type(config) ~= "table" or type(config.treeIDs) ~= "table" then return nil end
    local nodes, entries = 0, 0
    for _, treeID in ipairs(config.treeIDs) do
        for _, nodeID in ipairs(TALENT.call(C_Traits.GetTreeNodes, treeID) or {}) do
            local node = TALENT.call(C_Traits.GetNodeInfo, configID, nodeID)
            if type(node) == "table" and type(node.entryIDs) == "table" then
                nodes = nodes + 1
                for _, entryID in ipairs(node.entryIDs) do
                    local entry = TALENT.call(C_Traits.GetEntryInfo, configID, entryID)
                    local definition = type(entry) == "table" and entry.definitionID
                        and TALENT.call(C_Traits.GetDefinitionInfo, entry.definitionID)
                    if type(definition) == "table" then
                        entries = entries + 1
                        local spellID = definition.spellID
                        local name = definition.overrideName
                        if (type(name) ~= "string" or name == "") and spellID and C_Spell then
                            name = TALENT.call(C_Spell.GetSpellName, spellID)
                        end
                        local def = (spellID and wantedByID[spellID]) or (type(name) == "string" and wanted[name])
                        if def then
                            -- The node's rank: its active entry's, else (one entry only) the highest of the
                            -- node's rank fields (Forever fills all three: activeRank, currentRank, ranksPurchased).
                            local rank = 0
                            local active = node.activeEntry
                            if type(active) == "table" and active.entryID == entryID then
                                rank = active.rank or 0
                            end
                            if #node.entryIDs == 1 then
                                for _, field in ipairs({ "activeRank", "currentRank", "ranksPurchased" }) do
                                    local v = node[field]
                                    if type(v) == "number" and v > rank then rank = v end
                                end
                            end
                            if rank >= (found[def.name] or 0) then
                                TALENT.details[def.name] = string.format("config %d node %s entry %s: activeRank "
                                    .. "%s, currentRank %s, ranksPurchased %s, activeEntry %s, %d entries", configID,
                                    tostring(nodeID), tostring(entryID), tostring(node.activeRank),
                                    tostring(node.currentRank), tostring(node.ranksPurchased),
                                    type(active) == "table" and (tostring(active.entryID) .. " rank "
                                        .. tostring(active.rank)) or "none", #node.entryIDs)
                            end
                            TALENT.found(def, rank, "trait tree", found, how)
                        end
                    end
                end
            end
        end
    end
    if nodes == 0 then return nil end
    return string.format("trait config %d, %d nodes, %d entries", configID, nodes, entries)
end

-- The old talent API: GetTalentInfo(tab, index) (Classic's; name and rank first and fifth), else
-- C_SpecializationInfo.GetTalentInfo{ specializationIndex, talentIndex } (a table). Returns how, or nil.
function TALENT.readTalentAPI(wanted, wantedByID, found, how)
    local tabs = TALENT.call(GetNumTalentTabs)
    if type(tabs) ~= "number" or isSecret(tabs) then return nil end
    local modern = C_SpecializationInfo and C_SpecializationInfo.GetTalentInfo
    if type(GetTalentInfo) ~= "function" and type(modern) ~= "function" then return nil end
    local read = 0
    for tab = 1, tabs do
        local count = TALENT.call(GetNumTalents, tab)
        for index = 1, (type(count) == "number" and not isSecret(count)) and count or 0 do
            local name, rank, spellID
            if type(GetTalentInfo) == "function" then
                local _
                name, _, _, _, rank = TALENT.call(GetTalentInfo, tab, index)
            else
                local info = TALENT.call(modern, { specializationIndex = tab, talentIndex = index })
                if type(info) == "table" then name, rank, spellID = info.name, info.rank, info.spellID end
            end
            if type(name) == "string" and not isSecret(name) then
                read = read + 1
                TALENT.found((spellID and wantedByID[spellID]) or wanted[name], rank, "talent tree", found, how)
            end
        end
    end
    if read == 0 then return nil end
    return string.format("talent API, %d talents", read)
end

-- /did talents: reads the tree now and prints (and logs) the source and every talent of the class in TALENT.list.
function TALENT.status()
    local class = select(2, UnitClass("player"))
    TALENT.readAt, TALENT.source, TALENT.known, TALENT.details = -math.huge, nil, {}, {}
    local lines = {}
    for _, def in ipairs(TALENT.list) do
        if def.class == class then
            local rank = TALENT.rank(def)
            lines[#lines + 1] = string.format("%s: rank %d (%s), +%g%%%s", def.name, rank,
                TALENT.how[def.name] or "not read", math.min(rank, def.ranks) * def.perRank * 100,
                TALENT.details[def.name] and ("; " .. TALENT.details[def.name]) or "")
        end
    end
    table.insert(lines, 1, "tree: " .. tostring(TALENT.source))
    if #lines == 1 then lines[2] = "no talents of this class are counted" end
    for _, line in ipairs(lines) do
        print("DoesItDie talents: " .. line)
        trace("TALENT " .. line)
    end
end

-- A talent's rank: 0 for another class's or one that couldn't be read. Reread at most every 5 s; the last read is
-- kept, and a change is logged.
function TALENT.rank(def)
    local class = select(2, UnitClass("player"))
    if not def or def.class ~= class then return 0 end
    local now = GetTime()
    if now - TALENT.readAt >= 5 then
        TALENT.readAt = now
        local found, how = TALENT.readRanks(class)
        for name, rank in pairs(found) do
            if rank ~= TALENT.known[name] then
                local d = TALENT.def(name)
                trace(string.format("TALENT %s rank %d (%s): +%g%%%s", name, rank, how[name],
                    math.min(rank, d.ranks) * d.perRank * 100, d.kind == "count" and " per effect" or ""))
                TALENT.known[name] = rank
                TALENT.how[name] = how[name]
            end
        end
    end
    return TALENT.known[def.name] or 0
end

-- The bonus (0.15 for +15%) of a talent by name, at its current rank.
function TALENT.bonusOf(name)
    local def = TALENT.def(name)
    return def and math.max(0, math.min(TALENT.rank(def), def.ranks)) * def.perRank or 0
end

-- Rend and Tear: the factor a druid's bleed is cast with (nil for other DoTs and classes).
function TALENT.castFactor(name, school)
    if school ~= SCHOOL_MASKS.Physical or select(2, UnitClass("player")) ~= "DRUID" then return nil end
    return 1 + TALENT.bonusOf("Rend and Tear")
end

-- Whether one of our DoTs counts as running on its mob at `when`: not avoided, not a doubtful one that never ticked
-- (it may have missed), cast by then and not yet expired.
function TALENT.running(dot, when)
    if dot.avoided or (dot.doubtful and dot.ticksSeen == 0) then return false end
    return dot.appliedAt <= when + 0.01 and when <= dot.expiresAt
end

-- Rend and Tear for a melee hit (Ferocious Bite) on the mob keyed `key`: the bonus while one of our bleeds runs
-- there, else 1; and whether one does.
function TALENT.bleedingFactor(key)
    local dots = key and dotsByTarget[key]
    if not dots then return 1, false end
    local now = GetTime()
    for _, dot in pairs(dots) do
        if dot.talentFactor and dot.school == SCHOOL_MASKS.Physical and TALENT.running(dot, now) then
            return 1 + TALENT.bonusOf("Rend and Tear"), true
        end
    end
    return 1, false
end

-- Whether a count talent raises this DoT, and whether a DoT counts toward it.
function TALENT.countAffects(def, name, school)
    if def.affects then return def.affects[name] == true end
    return school == def.school
end
function TALENT.countCounts(def, dot)
    if def.counts then return def.counts[dot.name] == true end
    return dot.school == def.school
end

-- Whether a buff (TALENT.buffs) raises a DoT of this school.
function TALENT.buffCovers(buff, school)
    if buff.spells then return type(school) == "number" and school ~= SCHOOL_MASKS.Physical end
    return school == buff.school
end

-- The factor of the talents that come and go (count talents and buffs) on a hit of `name`/`school` on the mob
-- keyed `key` at `when`. `self`, a DoT of ours, is counted by the count talents like any other.
function TALENT.factorFor(key, name, school, when)
    local factor = 1
    local class = select(2, UnitClass("player"))
    for _, def in ipairs(TALENT.list) do
        if def.kind == "count" and def.class == class and TALENT.countAffects(def, name, school) then
            local bonus = TALENT.bonusOf(def.name)
            if bonus > 0 then
                local n = 0
                for _, other in pairs(key and dotsByTarget[key] or {}) do
                    if TALENT.countCounts(def, other) and TALENT.running(other, when) then n = n + 1 end
                end
                factor = factor * (1 + bonus * math.min(n, def.cap))
            end
        end
    end
    for _, buff in pairs(TALENT.buffs) do
        if buff.startAt <= when and when <= buff.expiresAt and TALENT.buffCovers(buff, school) then
            factor = factor * buff.factor
        end
    end
    return factor
end

-- The same for a DoT's tick at `when`.
function TALENT.dotFactor(dot, when)
    return TALENT.factorFor(dot.targetKey, dot.name, dot.school, when)
end

-- Whether a DoT's remaining ticks can differ in size because of these talents (remainingDamage then goes tick by
-- tick): a count talent of ours covers it, or a buff is running.
function TALENT.varies(dot)
    local now = GetTime()
    for _, buff in pairs(TALENT.buffs) do
        if buff.expiresAt >= now then return true end
    end
    local class = select(2, UnitClass("player"))
    for _, def in ipairs(TALENT.list) do
        if def.kind == "count" and def.class == class and TALENT.countAffects(def, dot.name, dot.school)
            and TALENT.bonusOf(def.name) > 0 then
            return true
        end
    end
    return false
end

-- An execute hit's factor on the mob keyed `key` (ns.tracking.hitFactor).
function TALENT.hitFactor(key, name, school)
    local now = GetTime()
    local factor, names = 1, {}
    local probe = { targetKey = key, name = name, school = school }
    local amps = key and ampsByTarget[key]
    for _, amp in pairs(amps or {}) do
        if not amp.forgotten and not amp.magic and now <= amp.expiresAt and amp.factor ~= 1 and ampCovers(amp, probe) then
            factor = factor * amp.factor
            names[#names + 1] = amp.name
        end
    end
    if name == "Ferocious Bite" then
        local rat, bleeding = TALENT.bleedingFactor(key)
        if bleeding and rat ~= 1 then
            factor = factor * rat
            names[#names + 1] = "Rend and Tear"
        end
    end
    for _, buff in pairs(TALENT.buffs) do
        if buff.startAt <= now and now <= buff.expiresAt and TALENT.buffCovers(buff, school) then
            factor = factor * buff.factor
            names[#names + 1] = buff.name
        end
    end
    return factor, table.concat(names, ", ")
end

-- A cast that starts a buff or arms a next-cast bonus: a talent ability (TALENT.casts; its tooltip's numbers when
-- read) or a talent's trigger (Shadow and Flame). Logged as BUFF.
function TALENT.onCast(name, desc, now)
    local class = select(2, UnitClass("player"))
    -- An armed Amplify Curse goes to the next of its curses, whether that one deals damage (Bane of Agony takes it
    -- in TALENT.factorForCast, right after this) or not (Curse of Weakness, Curse of Exhaustion).
    local armed = TALENT.armed
    TALENT.boost = nil
    if armed and armed.spec.nextCast[name] then
        TALENT.armed = nil
        if now <= armed.expiresAt then
            TALENT.boost = { name = name, factor = armed.factor, source = armed.name }
            trace(string.format("BUFF %s used by %s", armed.name, name))
        end
    end
    local spec = TALENT.casts[name]
    if spec and spec.class == class then
        local bonus, duration = spec.bonus, spec.duration
        if type(desc) == "string" and not isSecret(desc) then
            local pct = tonumber(desc:match("deal (%d+)%% more damage")) or tonumber(desc:match("damage done by (%d+)%%"))
                or tonumber(desc:match("next [%a ]-by (%d+)%%"))
            if pct and pct > 0 and pct <= 100 then bonus = pct / 100 end
            local secs = tonumber(desc:match("[Ll]asts (%d+) sec")) or tonumber(desc:match("next (%d+) sec"))
            if secs and secs > 0 then duration = secs end
        end
        if spec.nextCast then
            TALENT.armed = { name = name, factor = 1 + bonus, expiresAt = now + duration, spec = spec }
            trace(string.format("BUFF %s: next %s x%.2f, for %gs", name, "Bane of Agony", 1 + bonus, duration))
        else
            TALENT.buffs[name] = { name = name, factor = 1 + bonus, school = spec.school, spells = spec.spells,
                startAt = now, expiresAt = now + duration }
            trace(string.format("BUFF %s: x%.2f to %s for %gs", name, 1 + bonus,
                spec.spells and "spells" or ("school " .. tostring(spec.school)), duration))
        end
        return
    end
    for _, def in ipairs(TALENT.list) do
        local school = def.kind == "buff" and def.class == class and def.triggers[name]
        if school then
            local bonus = TALENT.bonusOf(def.name)
            if bonus > 0 then
                TALENT.buffs[def.name .. ":" .. school] = { name = def.name, factor = 1 + bonus, school = school,
                    startAt = now, expiresAt = now + def.duration }
                trace(string.format("BUFF %s (%s): x%.2f to school %d for %gs", def.name, name, 1 + bonus, school,
                    def.duration))
            end
        end
    end
end

-- The factor a DoT cast now keeps for good (dot.talentFactor): Rend and Tear on a druid's bleed, and an armed
-- Amplify Curse, which the next of its curses uses up (only Bane of Agony deals damage).
function TALENT.factorForCast(name, school, now)
    local factor = TALENT.castFactor(name, school)
    local boost = TALENT.boost
    TALENT.boost = nil
    if boost and boost.name == name and TALENT.casts[boost.source].boosts[name] then
        factor = (factor or 1) * boost.factor
        trace(string.format("BUFF %s on %s: x%.2f", boost.source, name, boost.factor))
    end
    return factor
end

-- A finisher's duration for the points spent, from its tooltip's table ("1 point : 2 seconds", "5 points: 6
-- seconds"); unknown points take the first row (the shortest, errs low). Nil if the tooltip has no such table.
function TALENT.durationForPoints(desc, points)
    if type(desc) ~= "string" or isSecret(desc) then return nil end
    local first
    for p, secs in desc:gmatch("(%d+) points?%s*:%s*(%d+) sec") do
        p, secs = tonumber(p), tonumber(secs)
        first = first or secs
        if points and p == points then return secs end
    end
    return first
end

-- Drops buffs that ran out (from housekeep).
function TALENT.expire(now)
    for key, buff in pairs(TALENT.buffs) do
        if buff.expiresAt < now - 60 then TALENT.buffs[key] = nil end
    end
    if TALENT.armed and TALENT.armed.expiresAt < now then TALENT.armed = nil end
end

-- Sizes learned before a talent was counted already hold its bonus. Rend and Tear (constant on every bleed tick):
-- the first time a bleed is cast with a known rank, its spell's learned sizes (every combo point key) are divided by
-- today's factor, once (db.rendAndTearScaled). A count talent (Soul Siphon, Fire Power) gave each tick a different
-- bonus, so the spell's learned sizes are forgotten once instead (db.talentScaled), the first time it's cast with
-- the talent known and learned; it falls back to its tooltip (errs low) until it learns again.
-- A guessed rank (IsPlayerSpell's rank 1, the talent tree unread) is corrected once the tree is read: what was
-- divided by the guess is multiplied back by guess / real (the bonus was the real one all along). Each spell's entry
-- is { factor, sure }; `true`, from before entries kept their factor, was always the rank 1 guess (the old talent
-- API never read Forever's traits, log 2026-12-07).
function TALENT.migrateRAT(entry, factor)
    local how = TALENT.how["Rend and Tear"]
    -- A rank 0 read isn't sure either: in game (2026-12-08) one session read 0 from the wrong config with the talent
    -- taken, and sizes learned then still hold the bonus. A sure read of a real rank corrects them later.
    local sure = not (how and how:find("rank unread")) and factor > 1
    if type(entry) == "table" and entry.factor == 1 then entry = { factor = 1, sure = false } end
    if entry == true then entry = { factor = 1 + TALENT.def("Rend and Tear").perRank, sure = false } end
    if entry == nil then return 1 / factor, { factor = factor, sure = sure } end
    if not entry.sure and sure and entry.factor ~= factor then
        return entry.factor / factor, { factor = factor, sure = true }
    end
    return nil
end

function TALENT.rescaleLearned(spellID, factor)
    db.rendAndTearScaled = db.rendAndTearScaled or {}
    if TALENT.known["Rend and Tear"] == nil then return end
    local by, entry = TALENT.migrateRAT(db.rendAndTearScaled[spellID], factor)
    if not by then return end
    db.rendAndTearScaled[spellID] = entry
    if by == 1 then return end
    TALENT.eachLearnedKey(spellID, function(key, size)
        db.ticks[key] = size * by
        trace(string.format("TALENT Rend and Tear: learned size %s %.1f -> %.1f (the bonus is applied on top now)",
            tostring(key), size, size * by))
    end)
end

function TALENT.forgetMixedLearning(spellID, name, school)
    local class = select(2, UnitClass("player"))
    for _, def in ipairs(TALENT.list) do
        if def.kind == "count" and def.class == class and TALENT.countAffects(def, name, school)
            and TALENT.rank(def) > 0 then
            db.talentScaled = db.talentScaled or {}
            local done = def.name .. ":" .. tostring(spellID)
            if not db.talentScaled[done] then
                db.talentScaled[done] = true
                TALENT.eachLearnedKey(spellID, function(key, size)
                    db.ticks[key] = nil
                    if db.tickWeights then db.tickWeights[key] = nil end
                    trace(string.format("TALENT %s: learned size %s %.1f forgotten (it held the talent's bonus; "
                        .. "learned again without it)", def.name, tostring(key), size))
                end)
            end
        end
    end
end

function TALENT.eachLearnedKey(spellID, fn)
    local prefix = tostring(spellID) .. "x"
    local keys = {}
    for key, size in pairs(db.ticks) do
        if key == spellID or (type(key) == "string" and key:sub(1, #prefix) == prefix) then keys[key] = size end
    end
    for key, size in pairs(keys) do fn(key, size) end
end

local function tickMultiplier(dot, number, when)
    return tickShape(dot, number) * ampFactor(dot, when) * (dot.talentFactor or 1) * TALENT.dotFactor(dot, when)
end

-- A waiting DoT doesn't count toward the marker until its first tick lands (see WAIT_MODES).
-- A doubtful DoT (an avoid right after the cast that may not have been its own) always waits.
local function isWaiting(dot)
    if dot.ticksSeen > 0 then return false end
    if dot.doubtful or db.waitFirstTick == "always" then return true end
    return db.waitFirstTick == "unsure" and dot.unsure
end

---------------------------------------------------------------------------
-- Death Mark (see DEATH_MARK)
---------------------------------------------------------------------------

function DEATH_MARK.is(spellID, name)
    if not isSecret(spellID) and DEATH_MARK.ids[spellID] then return true end
    return type(name) == "string" and not isSecret(name) and DEATH_MARK.names[name] == true
end

-- The tooltip's "<points> point(s): <pct>% stored, <cap> damage cap" lines, read language-independently as five
-- number triples (points 1-5, a percentage, a rising cap), as DeathMarkLine does. Returns caps, pcts or nil.
function DEATH_MARK.parse(desc)
    if type(desc) ~= "string" or isSecret(desc) then return nil end
    local text = desc:gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|r", ""):gsub("|T.-|t", " "):gsub("|n", " ")
    text = text:gsub("\194\160", " "):gsub("\226\128\175", " ")
    local before
    repeat -- thousands separators: "1,234" / "1.234" / "1 234"
        before = text
        text = text:gsub("(%d)[,%.' ](%d%d%d)%f[%D]", "%1%2")
    until text == before
    local nums = {}
    for d in text:gmatch("%d+") do nums[#nums + 1] = tonumber(d) end
    for s = 1, #nums - 14 do
        local ok, caps, pcts = true, {}, {}
        for k = 1, 5 do
            local i = s + 3 * (k - 1)
            if nums[i] ~= k or nums[i + 1] <= 0 or nums[i + 1] > 100 or nums[i + 2] <= nums[i + 1]
                or (k > 1 and nums[i + 2] <= caps[k - 1]) then
                ok = false
                break
            end
            pcts[k], caps[k] = nums[i + 1], nums[i + 2]
        end
        if ok then return caps, pcts end
    end
    return nil
end

-- What `dot` deals inside the Death Mark window, split into ticks already due (past) and ticks still to come
-- (future), on the DoT's own tick schedule. Ticks already due only count once the DoT has proven itself with a
-- tick; ticks to come only when it counts toward the marker. Doubled for the bleeds Death Mark stores twice.
function DEATH_MARK.windowDamage(dot, mark, now)
    if dot.channel or not dot.interval or dot.interval <= 0 then return 0, 0 end
    local average = expectedTick(dot)
    local past, future = 0, 0
    local countPast, countFuture = dot.ticksSeen > 0, not isWaiting(dot)
    local span = math.ceil(DEATH_MARK.duration / dot.interval) + 2
    local lastTickAt = dot.expiresAt + dot.interval / 2 -- as remainingDamage rounds
    for k = -span, span do
        local at = dot.nextTickAt + k * dot.interval
        if at > dot.appliedAt and at <= lastTickAt and at >= mark.castAt and at <= mark.expiresAt then
            local amount = average * tickMultiplier(dot, tickNumberAt(dot, at), at)
            if at <= now then
                if countPast then past = past + amount end
            elseif countFuture then
                future = future + amount
            end
        end
    end
    local factor = DEATH_MARK.doubled[dot.name] and 2 or 1
    return past * factor, future * factor
end

-- The Death Mark burst on the mob as a breakdown entry, or nil when there's none (or it's turned off).
function DEATH_MARK.entry(key, now)
    local mark = key and DEATH_MARK.marks[key]
    if not mark then return nil end
    if now > mark.expiresAt + DEATH_MARK.burstGrace then
        DEATH_MARK.marks[key] = nil
        return nil
    end
    local mode = db.deathMark
    if mode == "off" then return nil end
    local burst
    if mode == "cap" then
        burst = mark.cap
    else
        local future = 0
        for _, dot in pairs(dotsByTarget[key] or {}) do
            local p, f = DEATH_MARK.windowDamage(dot, mark, now)
            -- Ticks already due are kept per DoT object, so they still count after the DoT expires or is recast.
            if p > 0 or mark.past[dot] then mark.past[dot] = p end
            future = future + f
        end
        local stored = future
        for _, p in pairs(mark.past) do stored = stored + p end
        burst = math.min(mark.cap, stored * mark.pct / 100)
    end
    if burst < 1 then return nil end
    return { name = mark.name, spellID = mark.spellID, school = SCHOOL_MASKS.Physical, appliedAt = mark.castAt,
        expiresAt = mark.expiresAt, damage = burst }
end

-- Crits. By default the estimate leaves them out (no kill called early): ticks are expected at their normal size,
-- and the damage meter's totals have the crits taken out before they become a tick size (learnFromMeter). With
-- "Count crits" on (countCrits, player request), each DoT's remaining damage is its average with crits instead:
-- times 1 + crit rate x (multiplier - 1). The rate is what was seen for that spell (db.crits[name]: ticks, crits,
-- from UNIT_COMBAT's CRITICAL flag, which stays readable when amounts are hidden), pulled toward the character
-- sheet's crit chance until CRIT.priorTicks ticks are seen. Multipliers as in Execute.lua (spells 1.5x, physical
-- 2x); unverified for DoT ticks on Forever.
local CRIT = { spellMultiplier = 1.5, physicalMultiplier = 2, priorTicks = 10, keepTicks = 200, sheet = {},
    sheetReadAt = {} }

-- The character sheet's crit chance (0-1) for a school: melee for Physical, else the school's spell crit. Readable
-- out of combat, so the last readable value is kept for combat. Reread at most every 5 s.
function CRIT.sheetChance(school)
    local index = 0 -- melee
    if school ~= 1 then
        index = 2 -- Holy, when the mask names nothing else
        for i = 1, 6 do
            if school % (2 ^ (i + 1)) >= 2 ^ i then index = i + 1; break end
        end
    end
    local now = GetTime()
    if not CRIT.sheetReadAt[index] or now - CRIT.sheetReadAt[index] > 5 then
        CRIT.sheetReadAt[index] = now
        local ok, chance
        if index == 0 then
            ok, chance = pcall(GetCritChance)
        else
            ok, chance = pcall(GetSpellCritChance, index)
        end
        if ok and not isSecret(chance) and type(chance) == "number" then
            CRIT.sheet[index] = math.max(0, math.min(100, chance)) / 100
        end
    end
    return CRIT.sheet[index] or 0
end

function CRIT.multiplier(school)
    return school == 1 and CRIT.physicalMultiplier or CRIT.spellMultiplier
end

-- How often this spell's ticks crit (0-1): seen ticks, starting from the sheet's chance.
function CRIT.rate(name, school)
    local seen = db.crits and name and db.crits[name]
    local ticks, crits = seen and seen.ticks or 0, seen and seen.crits or 0
    local prior = CRIT.priorTicks
    return (crits + prior * CRIT.sheetChance(school)) / (ticks + prior)
end

-- A tick of `dot` landed; isCrit nil = its flag wasn't readable (not counted).
function CRIT.note(dot, isCrit)
    if isCrit == nil or not dot.name then return end
    db.crits = db.crits or {}
    local seen = db.crits[dot.name]
    if not seen then
        seen = { ticks = 0, crits = 0 }
        db.crits[dot.name] = seen
    end
    seen.ticks = seen.ticks + 1
    if isCrit then seen.crits = seen.crits + 1 end
    if seen.ticks > CRIT.keepTicks then -- old fights fade, so gear changes catch up
        seen.ticks, seen.crits = seen.ticks / 2, seen.crits / 2
    end
end

-- What the remaining damage is multiplied by: 1 unless "Count crits" is on.
function CRIT.factor(dot)
    if not db.countCrits then return 1 end
    return 1 + CRIT.rate(dot.name, dot.school) * (CRIT.multiplier(dot.school) - 1)
end
ns.crit = CRIT

-- Real tick sizes from Blizzard's damage meter. Forever hides UNIT_COMBAT amounts in combat (issue #26), so ticks
-- are matched on school and timing and teach no size. After combat the damage meter's per-spell totals are
-- readable, so each DoT's total over the ticks counted this combat is its real average tick (Agony's ticks are
-- weighted by their shape factors). A spell's upfront hit (Immolate) is in the same total: it's split off in the
-- description's proportion. combatTally: learned-size key -> what this combat counted (its casts' DoTs too);
-- combatUntracked: spells cast at no known mob; combatReadable: keys a readable tick taught this combat. The meter
-- counts every mob, the tally only what was seen, so learnFromMeter only learns when the two can match.
local combatTally, combatUntracked, combatReadable = {}, {}, {}

-- This combat's tally, and a fresh one for the next (a new pull right after must not mix into it).
local function takeCombatTally()
    local counted = { keys = combatTally, untracked = combatUntracked, readable = combatReadable }
    combatTally, combatUntracked, combatReadable = {}, {}, {}
    return counted
end

local function tallyFor(dot)
    if not dot.tickKey then return nil end
    local t = combatTally[dot.tickKey]
    if not t then
        t = { spellID = dot.spellID, name = dot.name, school = dot.school, factors = 0, ticks = 0,
            critFactors = 0, unknownFactors = 0, crits = 0, descTick = dot.total / dot.totalTicks, dots = {} }
        combatTally[dot.tickKey] = t
    end
    return t
end

-- direct nil: the description's upfront hit can't be told apart (another client language).
-- Kept per cast (dot.directPart) so an avoided cast's upfront hit isn't subtracted in learnFromMeter.
local function tallyCast(dot, direct)
    local t = tallyFor(dot)
    if not t then return end
    t.dots[#t.dots + 1] = dot
    if direct == nil then
        t.unclear = true
    else
        dot.directPart = direct
    end
    if ampDoubtful(dot) then t.ampDoubt = true end
end

-- isCrit nil: the tick's crit flag wasn't readable (learnFromMeter then expects the spell's usual crit rate).
local function tallyHiddenTick(dot, factor, isCrit)
    local t = tallyFor(dot)
    if t and ampDoubtful(dot) then t.ampDoubt = true end
    if t then
        t.factors = t.factors + factor
        t.ticks = t.ticks + 1
        if isCrit then
            t.critFactors = t.critFactors + factor
            t.crits = t.crits + 1
        elseif isCrit == nil then
            t.unknownFactors = t.unknownFactors + factor
        end
    end
end

-- Wrack on a mob (WRACK): the DoTs it speeds up there tick more often than counted, so this combat's meter total
-- for them can't be split into ticks. Called for the Wrack cast (marks every such DoT already on the mob) and for
-- each such DoT cast while Wrack is still on its mob.
local function wrackDoubt(dot, key, now)
    local dots = dotsByTarget[key]
    if not dots then return end
    local function mark(sped)
        local t = tallyFor(sped)
        if t and not t.wrackDoubt then
            t.wrackDoubt = true
            trace(string.format("WRACK speeds up %s on %s: not learned from the meter this combat", tostring(sped.name),
                tostring(key)))
        end
    end
    if WRACK.is(dot.spellID, dot.name) then
        for name, other in pairs(dots) do
            if WRACK_SPEEDS[name] and other.expiresAt > now then mark(other) end
        end
    elseif WRACK_SPEEDS[dot.name] then
        for name, other in pairs(dots) do
            if WRACK.is(other.spellID, name) and other.expiresAt > now and not other.avoided then mark(dot) end
        end
    end
end

-- Combo points, for finishers. By UNIT_SPELLCAST_SUCCEEDED they're already spent, so they're read when the
-- cast is sent. They were unreadable in combat on the Forever beta, so the addon also counts them itself:
-- builders say "Awards N combo point(s)" in their tooltips; a dodge/parry/miss right after takes them back;
-- a finisher or a target change resets the count. If neither source knows, finishers assume the lowest
-- entry, so the estimate errs low (no false skull) and nothing is learned from that cast.
local COMBO_CAP = 5
local COMBO_CACHE_SECONDS = 3
local comboAtSend, lastComboPoints, lastComboAt = nil, nil, 0
local countedPoints = 0

-- Cast outcomes. UNIT_COMBAT reports a dodge/parry/miss/resist/immune on the target, but not which attack it
-- belongs to. A cast's own result arrives almost at once (same frame in the logs), so the first outcome on the
-- target right after a cast decides: a hit means it landed, an avoid means it didn't. A melee auto-attack
-- avoided in that instant is rare; it makes the addon drop a DoT that landed, which errs low (never a false
-- kill). Results can also arrive just before the cast event, hence the short look-back.
local OUTCOME_WINDOW = 0.4
local OUTCOME_LOOKBACK = 0.25
local AVOIDED_ACTIONS = {
    MISS = true, DODGE = true, PARRY = true, EVADE = true, IMMUNE = true, DEFLECT = true, RESIST = true, REFLECT = true,
}
-- Spells can't be dodged or parried: next to a spell DoT, these were someone's melee (usually the pet's).
local MELEE_ONLY_AVOIDS = { DODGE = true, PARRY = true, DEFLECT = true }

-- Whether an avoid on the mob can be an amplifier's own outcome. Hemorrhage (no `school`) takes any; a spell can't be
-- dodged, parried or deflected (a pet's or party member's swing), and an avoid in another known school is someone
-- else's (an Imp's resisted Firebolt). An unreadable school is taken as its own.
local function ampOwnsAvoid(spellSchool, action, school)
    if not spellSchool then return true end
    if MELEE_ONLY_AVOIDS[action] then return false end
    if type(school) == "number" and not isSecret(school) and school ~= spellSchool then return false end
    return true
end
local lastBuilder    -- { key, points, at }: builder whose outcome isn't known yet
-- A DoT with a direct part (Rake, Immolate) gets two results: the direct part can hit while the DoT itself is
-- IMMUNE (a bleed on a mob immune to bleeds). So a cast whose direct part hit stays pending (landedAt) for the
-- rest of its window, and only an IMMUNE can still remove its DoT.
local lastDotCast    -- { key, name, dot, previous, at, landedAt, comboRead, builderRead, awarded }: DoT cast
                     -- whose outcome isn't known yet
-- The pet's poison works like a melee attack (it can be dodged, parried or missed), so any avoid on its mob right after
-- its cast is taken as its own. The pet's white swings miss too, so a poison that landed is sometimes dropped (errs
-- low). Kept apart from lastDotCast so a player cast in the same instant keeps its own outcome.
local lastPetCast    -- { key, name, dot, previous, at, pet = true }
-- A finisher or builder DoT dropped for an avoid, until the combo points say whose avoid it was (removeAvoidedDot).
local COMBO_CHECK_DELAY = 0.5
local comboCheck  -- { cast, dot, replaced, action, school, at }
local builderAtSend -- combo points read when a builder (Rake) was sent, or nil
local lastOutcome    -- { key, avoided, action, school, at, immune }: most recent outcome on a mob; a hit keeps
                     -- an IMMUNE just before it in .immune
local armedTrap      -- { spellID, name, total, school, duration, interval, placedAt, expiresAt, noPreview }: see
                     -- TRAP_DOTS; Nature's Grasp's also has grasp = true, charges, triggeredAt (see GRASP)
-- The trap's DoT as shown from the aura event, one tick interval before its first damage tick (see
-- startTrapPreview). Kept out of dotsByTarget, so ticks can't match it until the first one confirms it.
local trapPreview    -- { key, dot }
-- The mob each cast was aimed at, by cast GUID, taken when the cast is sent. An instant DoT's
-- UNIT_SPELLCAST_SUCCEEDED comes a server round trip later, and a player who tabs to the next mob straight
-- away has changed target by then: the DoT used to be put on the new target.
local sentTargets = {} -- castGUID -> { key, at }
local SENT_TARGET_SECONDS = 10

local function describeReading(ok, value)
    if not ok then return "error" end
    if value == nil then return "nil" end
    if isSecret(value) then return "secret" end
    return tostring(value)
end

-- The combo points the game's own display shows (ComboFrame, a lit ComboPointN.Highlight per point), for when the
-- number itself is secret: the display stays readable in combat. 0 when the frame is hidden, nil if unreadable.
-- From PR #14 (Ironship). Unverified in-game here.
local function displayedComboPoints()
    local frame = _G and _G.ComboFrame
    if type(frame) ~= "table" or type(frame.IsShown) ~= "function" then return nil end
    local ok, shown = pcall(frame.IsShown, frame)
    if not ok or isSecret(shown) then return nil end
    if not shown then return 0 end
    local count = 0
    for index = 1, 12 do
        local point = _G["ComboPoint" .. index]
        local highlight = type(point) == "table" and point.Highlight
        if type(highlight) ~= "table" or type(highlight.GetAlpha) ~= "function" then break end
        local okV, visible = pcall(point.IsShown, point)
        local okA, alpha = pcall(highlight.GetAlpha, highlight)
        if not okV or not okA or isSecret(visible) or isSecret(alpha) then return nil end
        if type(alpha) ~= "number" then return nil end
        if visible and alpha > 0.5 then count = count + 1 end
    end
    return count
end

-- Returns the best plain reading (or nil), a description of what each API returned for the log, and whether the
-- number came from a game API (GetComboPoints / UnitPower) rather than the UI display fallback.
local function readComboPoints()
    local best, parts, fromApi = nil, {}, false
    local function consider(label, ok, points)
        table.insert(parts, label .. "=" .. describeReading(ok, points))
        -- GetComboPoints wins over UnitPower, which can still show the previous target's points on Forever.
        if best == nil and ok and type(points) == "number" and not isSecret(points) then best = points end
    end
    if GetComboPoints then consider("GetComboPoints", pcall(GetComboPoints, "player", "target")) end
    if UnitPower and Enum and Enum.PowerType and Enum.PowerType.ComboPoints then
        consider("UnitPower", pcall(UnitPower, "player", Enum.PowerType.ComboPoints))
    end
    -- Only when neither API gave a number (secret in combat): the display is read by appearance, so it must
    -- never raise a readable count (too many points would mean a too-high estimate, a false kill icon).
    if best == nil then
        consider("display", true, displayedComboPoints())
    else
        fromApi = true
        table.insert(parts, "display=not needed")
    end
    return best, table.concat(parts, " "), fromApi
end

local function rememberComboPoints()
    local points = readComboPoints()
    if points and points > 0 then lastComboPoints, lastComboAt = points, GetTime() end
    return points
end

local function isFinisherDescription(desc)
    return type(desc) == "string" and not isSecret(desc)
        and (desc:find("Finishing move") ~= nil or ns.locale.isFinisher(desc))
end

-- The mob a cast is going to. UNIT_SPELLCAST_SENT only names it, so a cast whose name matches the focus but not
-- the target (a /cast [@focus] macro) goes on the focus (toughnuts99's patch, issue #12), and one whose name
-- matches the soft enemy (a mouseover or soft-target cast) goes on that. A same-named target wins, as before. A
-- focus or soft enemy whose GUID is secret can't be tracked, so that cast is skipped (false), not put on the target.
-- A friendly hard target never takes a cast: with one selected, the soft enemy is the cast's default mob (PR #14).
-- Blizzard's own Mouseover Cast (Options > Combat, no macro): with it on and its key held (or none set), a cast
-- goes on the mob under the mouse whatever the target is, so names can't tell: in a pack every mob shares the
-- target's name (CurseForge comment, 2026-11-08). True only when the client says so plainly.
local function nativeMouseoverCast()
    local getCVar = (C_CVar and C_CVar.GetCVarBool) or GetCVarBool
    if not getCVar then return false end
    local ok, enabled = pcall(getCVar, "enableMouseoverCast")
    if not ok or isSecret(enabled) or not enabled then return false end
    if GetModifiedClick then
        local okKey, key = pcall(GetModifiedClick, "MOUSEOVERCAST")
        if okKey and not isSecret(key) and key == "NONE" then return true end
    end
    if not IsModifiedClick then return false end
    local okHeld, held = pcall(IsModifiedClick, "MOUSEOVERCAST")
    return okHeld and not isSecret(held) and held == true
end

local function sentTargetKey(targetName)
    -- An attackable, living mouseover mob takes a native mouseover cast, unless the cast names some other mob.
    if nativeMouseoverCast() then
        local okA, attackable = pcall(UnitCanAttack, "player", "mouseover")
        local okD, dead = pcall(UnitIsDeadOrGhost, "mouseover")
        local okN, name = pcall(UnitName, "mouseover")
        local named = type(targetName) ~= "string" or isSecret(targetName) or targetName == ""
            or (okN and not isSecret(name) and name == targetName)
        if okA and not isSecret(attackable) and attackable == true and not (okD and not isSecret(dead) and dead == true) and named then
            local key = unitKey("mouseover")
            if key then return key end
        end
    end
    local okAttack, attackable = pcall(UnitCanAttack, "player", "target")
    -- With action targeting the corpse of the last kill can stay the hard target while the next mob (often of the
    -- same name) is the soft enemy: a corpse can't be cast at, so the cast goes to the soft enemy.
    local okDead, dead = pcall(UnitIsDeadOrGhost, "target")
    local targetDead = okDead and not isSecret(dead) and dead == true
    local targetKey
    if (okAttack and not isSecret(attackable) and attackable == false) or targetDead then
        targetKey = unitKey("softenemy")
    else
        -- Attackable, or the client cannot say: keep the old target behaviour.
        targetKey = unitKey("target")
    end
    if type(targetName) ~= "string" or isSecret(targetName) or targetName == "" then return targetKey end
    local function nameOf(unit)
        local ok, name = pcall(UnitName, unit)
        if ok and type(name) == "string" and not isSecret(name) then return name end
    end
    if not targetDead and nameOf("target") == targetName then return targetKey end
    if nameOf("focus") == targetName then return unitKey("focus") or false end
    -- A mouseover/soft-target cast names the soft enemy even while an attackable hard target is selected.
    if nameOf("softenemy") == targetName then return unitKey("softenemy") or false end
    -- A /cast [@mouseover] macro names the mob under the mouse, which is the soft enemy only with soft targeting
    -- on (CurseForge comment, 2026-11-07: markers only showed when the mob was selected).
    if nameOf("mouseover") == targetName then return unitKey("mouseover") or false end
    return targetKey
end

local function onCastSent(spellID, castGUID, targetName)
    local now = GetTime()
    for guid, sent in pairs(sentTargets) do
        if now - sent.at > SENT_TARGET_SECONDS then sentTargets[guid] = nil end
    end
    if castGUID and not isSecret(castGUID) then
        sentTargets[castGUID] = { key = sentTargetKey(targetName), at = now }
    end
    local ok, name, desc = pcall(spellNameAndDescription, spellID)
    if not ok or type(desc) ~= "string" or isSecret(desc) then return end
    if not isFinisherDescription(desc) and not DEATH_MARK.is(spellID, name) then
        -- A builder's points before it lands, for judging an avoid right after it (resolveComboCheck).
        if desc:match("Awards (%d+) combo point") or ns.locale.comboPointsAwarded(desc) then
            builderAtSend = readComboPoints()
        end
        return
    end
    local points, readings = readComboPoints()
    comboAtSend = points
    trace("COMBO at send: " .. readings .. ", counted=" .. countedPoints)
end

-- The mob a cast went to: the key chosen when it was sent (sentTargetKey: the target, or the focus, soft enemy or
-- mouseover the cast named; false when none could take it), else (no send seen) the target now.
local function castTargetKey(castGUID)
    local sent = castGUID and not isSecret(castGUID) and sentTargets[castGUID]
    if not sent then return unitKey("target") end
    sentTargets[castGUID] = nil
    return sent.key
end

-- An avoid on `key` that arrived just before the cast event (see OUTCOME_LOOKBACK), or nil. With
-- includeImmune, also an IMMUNE followed by a hit (a DoT's direct part landed, the DoT didn't); builders leave
-- it out, since their direct part landing awarded the points.
local function avoidJustBefore(key, includeImmune)
    if not lastOutcome or lastOutcome.key ~= key then return nil end
    local now = GetTime()
    if lastOutcome.avoided and now - lastOutcome.at <= OUTCOME_LOOKBACK then return lastOutcome end
    local immune = includeImmune and lastOutcome.immune
    if immune and now - immune.at <= OUTCOME_LOOKBACK then return immune end
end

-- A builder was cast: count its points unless it was already avoided, else wait for its outcome.
local function onBuilderCast(key, points)
    local avoided = avoidJustBefore(key)
    if avoided then
        trace("COMBO builder " .. avoided.action .. " (before cast event), counted=" .. countedPoints)
        return
    end
    countedPoints = math.min(COMBO_CAP, countedPoints + points)
    lastBuilder = { key = key, points = points, at = GetTime() }
end

-- A DoT cast whose result was avoided isn't on the target: drop it. (Waiting for a first tick to prove it
-- instead doesn't work for bleeds: melee white hits look just like ticks.) A recast replaced a DoT that is
-- still ticking, so that one is put back.
-- Spell DoTs are different: the pet and other players' melee miss all the time, and their ticks are told apart
-- from melee by school. So an avoid that can't be the spell's is ignored, and one that might not be (not
-- reported in the spell's school) makes a new DoT wait for its first tick instead of dropping it.
-- Returns false if the avoid was ignored, so the cast's own outcome may still come.
local function removeAvoidedDot(cast, action, school)
    local dot = cast.dot
    local dots = dotsByTarget[cast.key]
    if not dots or dots[cast.name] ~= dot then return true end
    local spellSchool = type(school) == "number" and not isSecret(school) and school == dot.school
    if dot.school ~= SCHOOL_MASKS.Physical and not spellSchool and not cast.pet then
        if MELEE_ONLY_AVOIDS[action] then
            trace(string.format("AVOID %s (school %s) right after %s: not the spell, ignored", action,
                tostring(school), cast.name))
            return false
        end
        if not cast.previous then
            dot.doubtful = true
            trace(string.format("AVOID %s (school %s) right after %s: may be someone else's, waiting for its first tick",
                action, tostring(school), cast.name))
            return true
        end
    end
    dot.avoided = true -- dealt nothing, so its missing ticks don't stop the meter learning (meterSkipReason)
    if cast.previous then
        dots[cast.name] = cast.previous
        cast.previous.stackedInto = nil
        trace(string.format("AVOID %s (school %s) right after %s recast; keeping the earlier one", action,
            tostring(school), cast.name))
    else
        dots[cast.name] = nil
        trace(string.format("AVOID %s (school %s) right after %s; dropped", action, tostring(school), cast.name))
    end
    -- A cat's or rogue's white swing missing in that instant looks the same as the finisher missing (in-game
    -- 2026-11-09: a Rip that landed was dropped). A finisher that misses keeps its combo points, one that lands
    -- spends them, so a finisher whose points were read at send is judged again once they've settled.
    -- Builders (Rake) the other way round: one that lands awards its points (in-game 2026-11-22: Rakes that
    -- ticked were dropped for a white swing's parry or dodge). At the cap the points can't rise, so a builder
    -- cast at full points stays dropped (errs low).
    if cast.comboRead then
        comboCheck = { cast = cast, dot = dot, replaced = dots[cast.name], action = action, school = school,
            at = GetTime() + COMBO_CHECK_DELAY }
    elseif cast.builderRead then
        if cast.builderRead >= COMBO_CAP then
            trace(string.format("COMBO after %s's %s: already %d points, can't tell, stays dropped", cast.name,
                action, cast.builderRead))
        else
            comboCheck = { cast = cast, dot = dot, replaced = dots[cast.name], action = action, school = school,
                at = GetTime() + COMBO_CHECK_DELAY }
        end
    end
    return true
end

-- The combo points after a dropped finisher: spent means it landed (the avoid was a white swing), so it's put
-- back; still there, unreadable, or the target changed (the points belong to the target) leaves it dropped.
-- After a dropped builder: more than at send means it landed. Unverified in-game that Forever keeps a missed
-- finisher's combo points.
local function resolveComboCheck(now)
    local check = comboCheck
    if not check or now < check.at then return end
    comboCheck = nil
    local cast = check.cast
    if unitKey("target") ~= cast.key then
        trace("COMBO after " .. cast.name .. "'s " .. check.action .. ": target changed, stays dropped")
        return
    end
    local points, readings = readComboPoints()
    local had = cast.comboRead or cast.builderRead
    local landed
    if cast.comboRead then
        landed = points and points < cast.comboRead
    else
        landed = points and points > cast.builderRead
    end
    if not landed then
        trace(string.format("COMBO after %s's %s: %s (had %d), it missed", cast.name, check.action, readings, had))
        return
    end
    local dots = dotsByTarget[cast.key]
    local current = dots and dots[cast.name]
    -- The DoT that this recast replaced may have expired during the 0.5s check window; that still leaves the slot clear.
    local expired = check.replaced and current == nil and now > check.replaced.expiresAt + TICK_MATCH_WINDOW
    if (current ~= check.replaced and not expired) or now >= check.dot.expiresAt then return end
    dotsByTarget[cast.key] = dots or {}
    dotsByTarget[cast.key][cast.name] = check.dot
    check.dot.avoided = nil
    if cast.previous and check.dot.stacks then cast.previous.stackedInto = check.dot end
    if cast.awarded then countedPoints = math.min(COMBO_CAP, countedPoints + cast.awarded) end
    trace(string.format("COMBO after %s's %s: %s (had %d), %s: it landed, restored", cast.name, check.action,
        readings, had, cast.comboRead and "spent" or "gained"))
end

local function onAvoided(key, action, school)
    local now = GetTime()
    lastOutcome = { key = key, avoided = true, action = action, school = school, at = now }
    if lastBuilder and lastBuilder.key == key then
        if now - lastBuilder.at <= OUTCOME_WINDOW then
            countedPoints = math.max(0, countedPoints - lastBuilder.points)
            trace("COMBO builder " .. action .. ", counted=" .. countedPoints)
        end
        lastBuilder = nil
    end
    if lastAmpCast and lastAmpCast.key == key then
        if now - lastAmpCast.at > OUTCOME_WINDOW then
            lastAmpCast = nil
        elseif not lastAmpCast.landedAt and ampOwnsAvoid(lastAmpCast.amp.school, action, school) then
            local amps = ampsByTarget[key]
            if amps and amps[lastAmpCast.slot] == lastAmpCast.amp then
                amps[lastAmpCast.slot] = lastAmpCast.previous
                if next(amps) == nil then ampsByTarget[key] = nil end
                trace(string.format("AVOID %s (school %s) right after %s; %s", action, tostring(school),
                    lastAmpCast.amp.name, lastAmpCast.previous and "keeping the earlier one" or "dropped"))
            end
            lastAmpCast = nil
        end
    end
    if lastDotCast and lastDotCast.key == key then
        if now - lastDotCast.at > OUTCOME_WINDOW then
            lastDotCast = nil
        elseif lastDotCast.landedAt then
            -- Its direct part hit: other avoids are someone else's, but the DoT itself may be immune.
            if action == "IMMUNE" then
                trace("IMMUNE after " .. lastDotCast.name .. "'s direct hit: the DoT didn't land")
                if removeAvoidedDot(lastDotCast, action, school) then lastDotCast = nil end
            end
        elseif removeAvoidedDot(lastDotCast, action, school) then
            lastDotCast = nil
        end
    end
    if lastPetCast and lastPetCast.key == key then
        if now - lastPetCast.at <= OUTCOME_WINDOW then removeAvoidedDot(lastPetCast, action, school) end
        lastPetCast = nil
    end
end

-- A hit on a mob: the pending casts on it landed (a later avoid belongs to something else, except an IMMUNE for
-- a DoT's own part). For a spell DoT only a hit in its school says so (Immolate's direct damage); a melee hit is
-- someone else's.
local function onHit(key, school)
    local now = GetTime()
    local prior = lastOutcome
    lastOutcome = { key = key, avoided = false, at = now }
    if prior and prior.key == key and prior.action == "IMMUNE" and now - prior.at <= OUTCOME_LOOKBACK then
        lastOutcome.immune = prior
    end
    if lastBuilder and lastBuilder.key == key then lastBuilder = nil end
    -- A spell amplifier deals no damage, so a hit on the mob (a DoT tick, a pet's swing) doesn't say it landed.
    if lastAmpCast and lastAmpCast.key == key and not lastAmpCast.landedAt and not lastAmpCast.amp.school then
        lastAmpCast.landedAt = now
    end
    -- UNIT_COMBAT can hand out a secret school; this runs before the amount/school guard, so never compare it.
    local schoolKnown = not isSecret(school)
    if lastDotCast and lastDotCast.key == key and not lastDotCast.landedAt
        and (lastDotCast.dot.school == SCHOOL_MASKS.Physical
            or (schoolKnown and lastDotCast.dot.school == school)) then
        lastDotCast.landedAt = now
    end
end

local function resetComboCount()
    countedPoints, lastBuilder = 0, nil
    -- The cached reading belongs to the old target too: a finisher on a new target would otherwise use the points
    -- built on the previous one (5 points' damage instead of the cautious 1-point entry).
    lastComboPoints, lastComboAt = nil, 0
end

-- The combo points right now, for Execute.lua's finisher icon: points and "read" (an API or Blizzard's display),
-- "counted" or nil and "unknown". A readable 0 from the APIs is a real 0; a count beats a 0 from the display only.
function ns.currentComboPoints()
    local points, _, fromApi = readComboPoints()
    if points and (points > 0 or fromApi) then return points, "read" end
    if lastComboPoints and GetTime() - lastComboAt <= COMBO_CACHE_SECONDS then return lastComboPoints, "read" end
    if countedPoints > 0 then return countedPoints, "counted" end
    if points then return points, "read" end
    return nil, "unknown"
end

-- Returns points and where they came from, or nil and "unknown".
local function comboPointsForCast()
    local points, source = comboAtSend, "read"
    if not (points and points > 0) then
        if lastComboPoints and GetTime() - lastComboAt <= COMBO_CACHE_SECONDS then
            points, source = lastComboPoints, "cached"
        elseif countedPoints > 0 then
            points, source = countedPoints, "counted"
        else
            points, source = nil, "unknown"
        end
    end
    comboAtSend = nil
    resetComboCount()
    return points, source
end

-- "<NPC ID>:<spell>" for a DoT on a mob keyed by a readable creature GUID; nil for plate keys and players.
local function immuneKeyFor(key, name)
    if type(key) ~= "string" or not name then return nil end
    local npc = key:match("^Creature%-%d+%-%d+%-%d+%-%d+%-(%d+)%-") or key:match("^Vehicle%-%d+%-%d+%-%d+%-%d+%-(%d+)%-")
    return npc and (npc .. ":" .. name) or nil
end

-- The DoT's first tick landed: its creature type isn't immune to it after all.
local function forgetImmune(dot)
    local ik = dot.immuneKey
    if ik and db.immune and db.immune[ik] then
        db.immune[ik] = nil
        trace("IMMUNE forgotten: " .. ik .. " took a tick")
    end
end

-- A DoT as it stands the moment it's applied, before any tick.
local function newDot(spellID, tickKey, name, total, school, duration, statedInterval, now)
    local interval = statedInterval or KNOWN_TICK_INTERVALS[name] or DEFAULT_TICK_INTERVAL
    return {
        spellID = spellID,
        tickKey = tickKey,
        name = name,
        -- The size learned before this cast: a same-slot collision is judged against it, not against the value
        -- the disputed tick just wrote (referenceTickSize).
        learnedAtApply = tickKey and db.ticks[tickKey] or nil,
        school = SCHOOL_BY_NAME[name] or school,
        total = total,
        duration = duration,
        interval = interval,
        totalTicks = math.max(1, math.floor(duration / interval + 0.5)),
        shape = TICK_SHAPES[name],
        travel = PROJECTILE_DOTS[name] and PROJECTILE_TRAVEL or nil,
        appliedAt = now,
        expiresAt = now + duration,
        nextTickAt = now + interval,
        tickSum = 0,        -- non-crit ticks only
        normalTicks = 0,
        ticksSeen = 0,      -- including crits
        missed = 0,
    }
end

-- A stacking DoT cast on a mob that already has it: one more application (up to `cap`), on the running tick
-- rhythm. The refreshed duration is counted from the latest tick slot, so a partial tick at the very end (the
-- 2026-11-13 log had one, 15s after the last stack) isn't counted and the estimate errs low. The previous DoT's
-- ticks carry over; it's kept as `previous` so an avoided stack puts it back (removeAvoidedDot).
local function stackOnto(dot, previous, cap)
    local anchor = previous.firstTickAt or previous.appliedAt
    local slot = anchor + math.max(0, math.floor((dot.appliedAt - anchor) / previous.interval)) * previous.interval
    -- If the tick for the next slot already landed slightly early (within TICK_MATCH_WINDOW), keep it
    -- in the past so the refreshed schedule doesn't roll back and double-count it.
    while dot.interval > 0 and previous.nextTickAt and slot + dot.interval < previous.nextTickAt - TICK_MATCH_WINDOW do
        slot = slot + dot.interval
    end
    dot.stacks = math.min(cap, (previous.stacks or 1) + 1)
    dot.appliedAt, dot.nextTickAt, dot.expiresAt = slot, slot + dot.interval, slot + dot.duration
    if previous.firstTickAt then dot.firstTickAt, dot.lastTickIndex = slot, 0 end
    dot.ticksSeen, dot.tickSum, dot.normalTicks = previous.ticksSeen, previous.tickSum, previous.normalTicks
    dot.lastTickAt, dot.lastTickAmount = previous.lastTickAt, previous.lastTickAmount
    dot.lastTickShape, dot.lastTickCrit = previous.lastTickShape, previous.lastTickCrit
    dot.missed, dot.doubtful, dot.learnedAtApply = previous.missed, previous.doubtful, previous.learnedAtApply
    previous.stackedInto = dot -- its own ticks now count for this one (meterSkipReason)
end

-- Up to v0.9.4 the parser read "1,002 Shadow damage" as 2, and sizes learned for such spells then stayed wrong
-- after the fix (Bane of Agony rank 6: /did reset fixed it). Which spells were hit depends on the player's gear
-- (Forever's tooltips include spell power), so instead of a fixed list, the first cast of each spell whose tooltip
-- now reads 1000 or more (the DoT, or the upfront hit that meter learning takes out) forgets what was learned for it (every combo point count too), once, before this cast reads
-- it. Spells under 1000 were read right and keep theirs. db.overThousandChecked holds the spells already done.
local function forgetPreFixLearning(spellID, total, desc)
    local done = db.overThousandChecked
    if not done or done[spellID] or not total then return end
    local direct = total < 1000 and parseDirectPart(desc) or 0
    if total < 1000 and not (type(direct) == "number" and direct >= 1000) then return end
    done[spellID] = true
    local prefix, forgot = spellID .. "x", {}
    for key in pairs(db.ticks) do
        if key == spellID or (type(key) == "string" and key:sub(1, #prefix) == prefix) then
            table.insert(forgot, tostring(key))
        end
    end
    for _, key in ipairs(forgot) do
        local stored = tonumber(key) or key
        db.ticks[stored] = nil
        if db.tickWeights then db.tickWeights[stored] = nil end
        if ns.dropSnapshots then ns.dropSnapshots(stored) end
    end
    trace(string.format("OVER 999 tooltip for spell %d (%d dmg): %s", spellID, total, #forgot > 0
        and ("forgot sizes learned under the old reading: " .. table.concat(forgot, ", ")) or "nothing learned to forget"))
end

-- Channels (Drain Life, Drain Soul, Mind Flay, Arcane Missiles): tracked like any DoT from their cast, plus the
-- player's own channel events, which say what a DoT can't: when the channel really started and ends.
-- * Start (UNIT_SPELLCAST_CHANNEL_START): UnitChannelInfo's start and end replace the cast's timing, and the
--   tooltip's tick count is spread over the real length, so haste shortens the interval instead of losing ticks.
-- * Pushback (UNIT_SPELLCAST_CHANNEL_UPDATE): damage taken moves the end earlier; the ticks keep their rhythm and the
--   ones past the new end are no longer counted.
-- * Stop (UNIT_SPELLCAST_CHANNEL_STOP): moving, an interrupt or a cancel ends it now; nothing more is counted.
-- CHANNEL_START and the cast's SUCCEEDED may come in either order: whichever comes first waits up to
-- CHANNEL_MATCH_SECONDS for the other (pending: the start's timing; recent: the cast's DoT). Expiry is the channel's
-- end plus how late its ticks land (channelShift, set by anchorTick): Arcane Missiles' missiles are still in flight
-- when the channel ends. Unverified on Forever: the events, UnitChannelInfo being readable, the event order.
local CHANNEL_MATCH_SECONDS = 1
local CHANNEL_END_SLACK = 0.15  -- a stop this close to the end is the channel finishing, not cut short
local channel = { pending = nil, recent = nil, dot = nil }

-- The player's channel from UnitChannelInfo: start and end on GetTime's clock, and its spell ID. Nil when not
-- channeling or unreadable.
function channel.read()
    if not UnitChannelInfo then return end
    local ok, _, _, _, startMS, endMS, _, _, spellID = pcall(UnitChannelInfo, "player")
    if not ok or isSecret(startMS) or isSecret(endMS) or type(startMS) ~= "number" or type(endMS) ~= "number"
        or endMS <= startMS then
        return
    end
    return startMS / 1000, endMS / 1000, not isSecret(spellID) and spellID or nil
end

function channel.setEnd(dot, endAt)
    dot.channelEndAt = endAt
    dot.expiresAt = endAt + (dot.channelShift or 0)
end

function channel.ticksLeft(dot)
    return math.max(0, math.floor((dot.expiresAt - dot.nextTickAt + 0.05) / dot.interval) + 1)
end

-- The cast's DoT is a channel: take its real timing (when UnitChannelInfo can be read) and follow its events.
function channel.begin(dot, startAt, endAt)
    dot.channel = true
    -- A different channel started before the previous one's stop arrived (Drain Life right after Drain Soul): that
    -- stop will be ignored (onStop: still channeling), so the previous one ends here. A recast of the same spell on
    -- the same mob replaced its DoT already, so ending it changes nothing.
    local previous = channel.dot
    if previous and previous ~= dot then
        local now = GetTime()
        local previousEnd = previous.channelEndAt or (previous.expiresAt - (previous.channelShift or 0))
        if now < previousEnd - CHANNEL_END_SLACK then
            channel.setEnd(previous, now)
            trace(string.format("CHANNEL %s replaced by %s %.2fs early, %d tick(s) still landing",
                tostring(previous.name), tostring(dot.name), previousEnd - now, channel.ticksLeft(previous)))
        end
    end
    channel.dot = dot
    if not startAt or dot.ticksSeen > 0 then
        trace("CHANNEL " .. tostring(dot.name) .. " started (timing unreadable: the tooltip's is kept)")
        return
    end
    local length = endAt - startAt
    dot.duration, dot.interval = length, length / dot.totalTicks
    dot.appliedAt, dot.channelStartAt, dot.nextTickAt = startAt, startAt, startAt + dot.interval
    channel.setEnd(dot, endAt)
    trace(string.format("CHANNEL %s started: %.2fs, %d ticks every %.2fs", tostring(dot.name), length,
        dot.totalTicks, dot.interval))
end

-- From onPlayerCast, for every new DoT: a channel start that came first claims it, else it waits for one.
function channel.cast(dot, spellID, now)
    local pending = channel.pending
    channel.pending = nil
    if pending and pending.spellID == spellID and now - pending.at <= CHANNEL_MATCH_SECONDS then
        channel.begin(dot, pending.startAt, pending.endAt)
    else
        channel.recent = { dot = dot, spellID = spellID, at = now }
    end
end

-- UNIT_SPELLCAST_CHANNEL_START (player). Returns true when the start matched a recent cast's DoT (its timing may
-- or may not have changed).
function channel.onStart(spellID)
    if isSecret(spellID) then return end
    local startAt, endAt = channel.read()
    local recent, now = channel.recent, GetTime()
    channel.recent = nil
    if recent and recent.spellID == spellID and now - recent.at <= CHANNEL_MATCH_SECONDS then
        channel.begin(recent.dot, startAt, endAt)
        return true
    end
    channel.pending = { spellID = spellID, startAt = startAt, endAt = endAt, at = now }
end

-- UNIT_SPELLCAST_CHANNEL_UPDATE (player): pushback. Returns true when the end moved.
function channel.onUpdate()
    local dot = channel.dot
    if not dot or not dot.channelStartAt then return end
    local startAt, endAt = channel.read()
    if not endAt or math.abs(startAt - dot.channelStartAt) > 0.05 or math.abs(endAt - dot.channelEndAt) < 0.01 then
        return
    end
    local moved = endAt - dot.channelEndAt
    channel.setEnd(dot, endAt)
    trace(string.format("CHANNEL %s pushed back: ends %.2fs %s, %d tick(s) left", tostring(dot.name),
        math.abs(moved), moved < 0 and "earlier" or "later", channel.ticksLeft(dot)))
    return true
end

-- UNIT_SPELLCAST_CHANNEL_STOP (player). Returns true when the channel was cut short.
function channel.onStop()
    local dot = channel.dot
    if not dot then return end
    -- Still channeling: this stop was for the channel the current one replaced (a Mind Flay recast whose old stop
    -- came late). The client reports no channel any more once its own one stops.
    if channel.read() then
        trace("CHANNEL stop ignored: " .. tostring(dot.name) .. " is still channeling")
        return
    end
    channel.dot = nil
    local now = GetTime()
    local endAt = dot.channelEndAt or (dot.expiresAt - (dot.channelShift or 0))
    if now >= endAt - CHANNEL_END_SLACK then return end
    channel.setEnd(dot, now)
    trace(string.format("CHANNEL %s stopped %.2fs early, %d tick(s) still landing", tostring(dot.name), endAt - now,
        channel.ticksLeft(dot)))
    return true
end

-- Nature's Grasp cast: arms its roots (see GRASP). The size comes from the first Entangling Roots tooltip that reads.
function GRASP.arm(spellID, name, desc)
    if type(desc) ~= "string" or isSecret(desc) then return end
    local rank = tonumber(desc:match("%(%a+ (%d+)%)")) -- "(Rank 6)"
    local candidates = {}
    if rank then
        candidates[#candidates + 1] = GRASP.rankIDs[rank]
        candidates[#candidates + 1] = GRASP.procIDs[rank]
    end
    local okInfo, info = pcall(function() return C_Spell.GetSpellInfo(GRASP.roots) end)
    if okInfo and type(info) == "table" and not isSecret(info.spellID) then candidates[#candidates + 1] = info.spellID end
    local rootsID, total, school, duration, interval
    for _, id in ipairs(candidates) do
        local ok, rootsName, rootsDesc = pcall(spellNameAndDescription, id)
        if ok and type(rootsDesc) == "string" and not isSecret(rootsDesc) then
            total, school, duration, interval = parseDot(rootsDesc, 1)
            if total then rootsID = id; break end
        end
    end
    if not total then
        trace(string.format("GRASP %s (id %d): no Entangling Roots tooltip read for rank %s, not tracked", name,
            spellID, tostring(rank)))
        return
    end
    local now = GetTime()
    armedTrap = { spellID = rootsID, name = GRASP.roots, total = total, school = SCHOOL_BY_NAME[GRASP.roots] or school,
        duration = duration, interval = interval or KNOWN_TICK_INTERVALS[GRASP.roots] or DEFAULT_TICK_INTERVAL,
        placedAt = now, expiresAt = now + (tonumber(desc:match("Lasts (%d+) sec")) or 45),
        charges = tonumber(desc:match("[Nn]ext (%d+) melee")) or 1, grasp = true }
    trapPreview = nil
    trace(string.format("GRASP %s (id %d) armed: roots id %d, %d dmg over %ss, %d charge(s), until %.0fs from now",
        name, spellID, rootsID, total, duration, armedTrap.charges, armedTrap.expiresAt - now))
end

-- An armed trap or Nature's Grasp has been used (sprung, or its roots never ticked): one charge less.
function GRASP.useTrap()
    local trap = armedTrap
    if trap and trap.grasp and (trap.charges or 1) > 1 then
        trap.charges, trap.triggeredAt = trap.charges - 1, nil
    else
        armedTrap = nil
    end
end

-- Whether an armed trap's first tick may land now. A Nature's Grasp only one interval after the melee hit that
-- triggered it (Wrath and Moonfire are Nature too); a trap any time from one interval after placing.
function GRASP.firstTickDue(trap, now)
    if trap.grasp then
        return trap.triggeredAt ~= nil and math.abs(now - trap.triggeredAt - trap.interval) <= GRASP.window
    end
    return now >= trap.placedAt + trap.interval - TICK_MATCH_WINDOW
end

-- Returns the target key the DoT was applied to and whether it waits for its first tick (isWaiting), or nil if the
-- cast wasn't a tracked DoT.
-- Death Mark landed on the mob behind `key`: its share and cap for the combo points spent, read from the tooltip now
-- (it follows gear, attack power and talents). Unknown points take the 1-point entry (errs low).
function DEATH_MARK.cast(key, spellID, name, desc)
    local points, source
    if isFinisherDescription(desc) then
        points, source = comboPointsForCast()
    else
        points, source = comboAtSend, "read"
        comboAtSend = nil
        if not (points and points > 0) then points, source = ns.currentComboPoints() end
    end
    if not key then return end
    local caps, pcts = DEATH_MARK.parse(desc)
    if not caps then
        trace(string.format("DEATH MARK (id %s): tooltip not read: %s", tostring(spellID), tostring(desc)))
        return
    end
    local avoided = avoidJustBefore(key)
    if avoided then
        trace(string.format("AVOID %s right before %s; skipped", avoided.action, name))
        return
    end
    local n = math.max(1, math.min(points and points > 0 and points or 1, #caps))
    local now = GetTime()
    DEATH_MARK.marks[key] = { name = name, spellID = spellID, castAt = now, expiresAt = now + DEATH_MARK.duration,
        points = n, pct = pcts[n], cap = caps[n], past = {} }
    trace(string.format("DEATH MARK %s (id %d) %d combo points (%s): %d%% stored, cap %d%s", name, spellID, n,
        tostring(source), pcts[n], caps[n], key ~= unitKey("target") and (" on " .. tostring(key)) or ""))
    return key, false
end

-- Mongoose Bite + Lacerating Strikes (see TRIGGERED_DOTS): the bite leaves the bleed, which is never cast itself.
-- Its tooltip sizes the base (errs low); the real 40% of the hit is learned from the meter after fights.
local function onTriggeredCast(trigger, key, spellID, name)
    local def = TALENT.def(trigger.talent)
    if not def or TALENT.rank(def) <= 0 then return end
    if not key then
        combatUntracked[trigger.dot] = true
        return
    end
    local okDot, dotName, dotDesc = pcall(spellNameAndDescription, trigger.dot)
    if not okDot or not dotName or isSecret(dotName) then return end
    local total, school, duration, statedInterval = parseDot(dotDesc, 1)
    if not total then return end
    local now = GetTime()
    dotsByTarget[key] = dotsByTarget[key] or {}
    local previous = dotsByTarget[key][dotName]
    local dot = newDot(trigger.dot, trigger.dot, dotName, total, school, duration, statedInterval, now)
    dot.name, dot.targetKey = dotName, key
    dotsByTarget[key][dotName] = dot
    dot.immuneKey = immuneKeyFor(key, dotName)
    if dot.immuneKey and dot.ticksSeen == 0 and db.immune and (db.immune[dot.immuneKey] or 0) >= IMMUNE_DROPS then
        dot.doubtful = true
        trace(string.format("IMMUNE? %s never ticked on this creature type before (%s): waiting for its first tick",
            dotName, dot.immuneKey))
    end
    lastDotCast = { key = key, name = dotName, dot = dot, previous = previous, at = now }
    tallyCast(dot, 0)
    dot.unsure = not db.ticks[trigger.dot]
    trace(string.format("CAST %s (id %d) from %s: %d dmg over %ss, school %d, tick every %ss, per-tick %s", dotName,
        trigger.dot, name, total, duration, dot.school, dot.interval,
        db.ticks[trigger.dot] and ("learned " .. db.ticks[trigger.dot]) or "from description"))
    local avoided = avoidJustBefore(key, true)
    if avoided and removeAvoidedDot(lastDotCast, avoided.action, avoided.school) then
        lastDotCast = nil
        if dotsByTarget[key] and dotsByTarget[key][dotName] == dot then return key, isWaiting(dot) end
        return nil
    end
    return key, isWaiting(dot)
end

local function onPlayerCast(spellID, castGUID)
    local key = castTargetKey(castGUID)
    local ok, name, desc = pcall(spellNameAndDescription, spellID)
    if not ok or not name or isSecret(name) then return end
    local awarded
    local pointsBefore = builderAtSend
    builderAtSend = nil
    if type(desc) == "string" and not isSecret(desc) then
        awarded = tonumber(desc:match("Awards (%d+) combo point")) or ns.locale.comboPointsAwarded(desc)
        if awarded then onBuilderCast(key, awarded) end
        -- Only one Fire trap can be active: any new one (Explosive Trap too) replaces the armed one.
        if armedTrap and desc:find("Fire trap") then armedTrap = nil end
    end
    if GRASP.spells[name] then return GRASP.arm(spellID, name, desc) end
    TALENT.onCast(name, desc, GetTime())
    if DEATH_MARK.is(spellID, name) then return DEATH_MARK.cast(key, spellID, name, desc) end
    if TRIGGERED_DOTS[name] then return onTriggeredCast(TRIGGERED_DOTS[name], key, spellID, name) end
    if IGNORED_SPELLS[name] then return end
    local isFinisher = isFinisherDescription(desc)
    local comboPoints, comboSource
    if isFinisher then comboPoints, comboSource = comboPointsForCast() end
    local ampSpec = DAMAGE_AMPLIFIERS[name]
    if ampSpec and ampSpec.class and select(2, UnitClass("player")) ~= ampSpec.class then ampSpec = nil end
    if ampSpec and ampSpec.talent and TALENT.bonusOf(ampSpec.talent) <= 0 then ampSpec = nil end -- no talent, no bonus
    if ampSpec and key then
        local avoided = avoidJustBefore(key)
        if avoided and not ampOwnsAvoid(ampSpec.school, avoided.action, avoided.school) then avoided = nil end
        if avoided then
            trace(string.format("AVOID %s right before %s; skipped", avoided.action, name))
        else
            local now = GetTime()
            local factor, ampDuration = parseAmplifier(desc, ampSpec, spellID)
            if ampSpec.talent then factor = 1 + TALENT.bonusOf(ampSpec.talent) end
            if ampSpec.perPoint then ampDuration = TALENT.durationForPoints(desc, comboPoints) or ampDuration end
            local slot = ampSpec.slot or name
            ampsByTarget[key] = ampsByTarget[key] or {}
            local previous = ampsByTarget[key][slot]
            local amp = { name = name, factor = factor, affects = ampSpec.affects, magic = ampSpec.magic,
                school = ampSpec.school, appliedAt = now, expiresAt = now + ampDuration }
            ampsByTarget[key][slot] = amp
            lastAmpCast = { key = key, slot = slot, amp = amp, previous = previous, at = now }
            trace(string.format("AMP %s (id %d): x%.2f for %gs%s", name, spellID, factor, ampDuration,
                key ~= unitKey("target") and (" on " .. tostring(key) .. ", the target when sent") or ""))
        end
    end
    -- Unknown points: parse the lowest entry (errs low), and don't use or teach learned tick sizes.
    local total, school, duration, statedInterval = parseDot(desc, comboPoints or 1)
    if not total and WRACK.is(spellID, name) then total, school, duration, statedInterval = WRACK.read(desc) end
    if not total then
        if not isSecret(desc) and ns.locale.shouldLogUnread(spellID, desc) then
            trace(string.format("NOT READ %s (id %d): %s", name, spellID, desc))
        end
        return
    end
    forgetPreFixLearning(spellID, total, desc)
    -- A finisher's tick size depends on the points spent, so learned sizes are kept per point count.
    local tickKey = spellID
    if isFinisher then tickKey = comboPoints and (spellID .. "x" .. comboPoints) or nil end

    local now = GetTime()
    if TRAP_DOTS[name] then
        -- A new trap replaces the armed one ("Only one Fire trap can be active at a time").
        local interval = statedInterval or KNOWN_TICK_INTERVALS[name] or DEFAULT_TICK_INTERVAL
        school = SCHOOL_BY_NAME[name] or school
        local lifetime = tonumber(desc:match("[Tt]rap will exist for (%d+) min"))
        armedTrap = { spellID = spellID, name = name, total = total, school = school, duration = duration,
            interval = interval, placedAt = now, expiresAt = now + (lifetime or 1) * 60 }
        trapPreview = nil -- a preview belongs to the trap it was started for
        trace(string.format("TRAP %s (id %d) armed: %d dmg over %ss, school %d, per-tick %s", name, spellID, total,
            duration, school, db.ticks[spellID] and ("learned " .. db.ticks[spellID]) or "from description"))
        return
    end

    if not key then
        combatUntracked[spellID] = true -- the damage meter still counts what this cast deals
        return
    end

    dotsByTarget[key] = dotsByTarget[key] or {}
    local previous = dotsByTarget[key][name]
    local dotSchool = SCHOOL_BY_NAME[name] or school
    local ratFactor = TALENT.castFactor(name, dotSchool)
    if ratFactor then TALENT.rescaleLearned(spellID, ratFactor) end -- before newDot reads the learned size
    TALENT.forgetMixedLearning(spellID, name, dotSchool)
    local talentFactor = TALENT.factorForCast(name, dotSchool, now)
    local dot = newDot(spellID, tickKey, name, total, school, duration, statedInterval, now)
    dot.targetKey = key
    dot.talentFactor = talentFactor
    -- An amplifier on the mob also raises the upfront hit (learnFromMeter). So may Rend and Tear (Rake's hit, if
    -- the mob already bleeds); counting it always errs low: the meter's total leaves less for the ticks.
    dot.directFactor = ampFactor(dot, now) * (talentFactor or 1) * TALENT.dotFactor(dot, now)
    local stacking = STACKING_DOTS[name]
    if stacking and stacking.class and select(2, UnitClass("player")) ~= stacking.class then stacking = nil end
    if previous and stacking then stackOnto(dot, previous, stacking.cap) end
    dotsByTarget[key][name] = dot
    dot.immuneKey = immuneKeyFor(key, name)
    if dot.immuneKey and dot.ticksSeen == 0 and (db.immune[dot.immuneKey] or 0) >= IMMUNE_DROPS then
        dot.doubtful = true -- waits for its first tick (isWaiting)
        trace(string.format("IMMUNE? %s never ticked on this creature type before (%s): waiting for its first tick",
            name, dot.immuneKey))
    end
    dot.name = dot.name or name
    channel.cast(dot, spellID, now)
    lastDotCast = { key = key, name = name, dot = dot, previous = previous, at = now,
        comboRead = isFinisher and comboSource == "read" and comboPoints or nil,
        builderRead = awarded and pointsBefore or nil, awarded = awarded }
    tallyCast(dot, isFinisher and 0 or parseDirectPart(desc)) -- a finisher's point table is no upfront hit
    wrackDoubt(dot, key, now)
    local learned = tickKey and db.ticks[tickKey]
    -- The starting estimate is shaky without a learned tick size (description numbers leave out spell power
    -- and attack power) or, for finishers, without knowing the combo points.
    dot.unsure = not learned
    trace(string.format("CAST %s (id %d)%s%s: %d dmg over %ss, school %d, tick every %ss, per-tick %s%s%s", name, spellID,
        isFinisher and string.format(" %s combo points (%s)", comboPoints or "?", comboSource) or "",
        dot.stacks and string.format(" stack %d (ticks kept on the beat, next at %+.1fs)", dot.stacks,
            dot.nextTickAt - now) or "",
        total, duration, dot.school, dot.interval, learned and ("learned " .. learned) or "from description",
        isWaiting(dot) and ", waiting for first tick" or "",
        key ~= unitKey("target") and (" on " .. tostring(key) .. ", the target when sent") or ""))
    local avoided = avoidJustBefore(key, true)
    if avoided and removeAvoidedDot(lastDotCast, avoided.action, avoided.school) then
        lastDotCast = nil
        if dotsByTarget[key] and dotsByTarget[key][name] == dot then return key, isWaiting(dot) end
        return nil
    end
    return key, isWaiting(dot)
end

-- "Estimate during casting": a DoT with a cast time shows from UNIT_SPELLCAST_START, with the estimate its
-- cast would make. It's kept out of dotsByTarget, so ticks never match it and housekeeping leaves it alone,
-- and it stands in for a DoT of the same name that the cast would refresh (replaces, never adds). On success
-- onPlayerCast takes over exactly as without it. A failed or interrupted cast, or a target change, just drops
-- it, so a DoT it was about to refresh keeps ticking as if nothing happened. STOP ends every cast, successful
-- or not, and may come just before SUCCEEDED, so a stopped cast is only dropped if no success follows shortly.
local CAST_STOP_GRACE = 0.5
local CAST_MAX_SECONDS = 15 -- a lost end event never leaves an estimate behind
local castInProgress -- { key, name, dot, castGUID, spellID, startedAt, stoppedAt }

-- Whether an event's castGUID (or, when either GUID is unreadable, its spell ID) is the cast in progress.
local function sameCast(cast, castGUID, spellID)
    if cast.castGUID and castGUID ~= nil and not isSecret(castGUID) then return castGUID == cast.castGUID end
    return not isSecret(spellID) and spellID == cast.spellID
end

local function dropCastInProgress(reason)
    if not castInProgress then return end
    trace("CASTING " .. castInProgress.name .. " " .. reason .. "; estimate removed")
    castInProgress = nil
end

-- UNIT_SPELLCAST_START (player). Returns the target key when the cast now has an estimate (one that waits for its
-- first tick stays hidden until then).
local function onCastStart(castGUID, spellID)
    castInProgress = nil
    if not db.estimateDuringCast or isSecret(spellID) then return end
    local ok, name, desc = pcall(spellNameAndDescription, spellID)
    if not ok or not name or isSecret(name) or IGNORED_SPELLS[name] or isFinisherDescription(desc) then return end
    local total, school, duration, statedInterval = parseDot(desc, 1)
    if not total then return end
    -- The mob it was sent at (a [@focus] macro's focus), else the target. Kept for the cast's success.
    local sent = castGUID and not isSecret(castGUID) and sentTargets[castGUID]
    local key
    if sent then key = sent.key else key = unitKey("target") end
    if not key then return end
    local now = GetTime()
    local dot = newDot(spellID, spellID, name, total, school, duration, statedInterval, now)
    dot.targetKey = key
    local learned = db.ticks[spellID]
    dot.unsure = not learned
    dot.provisional = true
    castInProgress = { key = key, name = name, dot = dot, spellID = spellID, startedAt = now,
        castGUID = not isSecret(castGUID) and castGUID or nil }
    trace(string.format("CASTING %s (id %d): %d dmg over %ss, per-tick %s%s", name, spellID, total, duration,
        learned and ("learned " .. learned) or "from description", isWaiting(dot) and ", waiting for first tick" or ""))
    return key
end

-- UNIT_SPELLCAST_SUCCEEDED (player), just before onPlayerCast: the cast's own DoT replaces the estimate.
local function onCastSucceeded(castGUID, spellID)
    if castInProgress and sameCast(castInProgress, castGUID, spellID) then castInProgress = nil end
end

-- UNIT_SPELLCAST_STOP / FAILED / INTERRUPTED (player). Returns true when the estimate was removed.
local function onCastEnded(event, castGUID, spellID)
    if not castInProgress or not sameCast(castInProgress, castGUID, spellID) then return end
    if event == "UNIT_SPELLCAST_STOP" then
        castInProgress.stoppedAt = castInProgress.stoppedAt or GetTime()
        return
    end
    dropCastInProgress(event == "UNIT_SPELLCAST_INTERRUPTED" and "interrupted" or "failed")
    return true
end

-- Seconds between now and the nearest expected tick time, and that tick's index. Anchored on the first tick
-- once seen (ticks keep its rhythm; anchoring on the latest tick would let jitter add up), else on the cast.
-- Using the nearest multiple of the interval means one missed tick doesn't lose the DoT.
local function distanceToExpectedTick(dot, now)
    local anchor = dot.firstTickAt or dot.appliedAt
    if not dot.firstTickAt and dot.travel then
        -- Still in flight: the DoT started anywhere up to `travel` seconds after the cast.
        local late = now - (anchor + dot.interval)
        if late > 0 then anchor = anchor + math.min(late, dot.travel) end
    end
    local k =math.max(1, math.floor((now - anchor) / dot.interval + 0.5))
    return math.abs(now - (anchor + k * dot.interval)), k
end

local function plausibleTickAmount(dot, amount, isCrit, number, now)
    local known, tolerance
    if dot.normalTicks > 0 then
        known, tolerance = dot.tickSum / dot.normalTicks, TICK_AMOUNT_TOLERANCE
    else
        known, tolerance = dot.tickKey and db.ticks[dot.tickKey], FIRST_TICK_AMOUNT_TOLERANCE
    end
    if not known then return true end
    known = known * tickMultiplier(dot, number, now)
    if isCrit then
        return amount >= known * CRIT_MIN_RATIO - 1 and amount <= known * CRIT_MAX_RATIO + 1
    end
    return math.abs(amount - known) <= math.max(1, known * tolerance)
end

-- Tick size to judge a same-slot collision by: the average of the DoT's earlier ticks, or with fewer than two
-- ticks the size learned before this cast, else the description's per-tick share. Learned first: descriptions
-- leave out spell and attack power, so their share sits far below real ticks (Rake: 13 vs 26), and judging by it
-- took a white hit for the tick and learned that.
local function referenceTickSize(dot)
    if dot.normalTicks > 1 then
        return (dot.tickSum - dot.lastTickAmount / dot.lastTickShape) / (dot.normalTicks - 1)
    end
    return dot.learnedAtApply or (dot.total / dot.totalTicks)
end

local function saveLearnedTick(dot)
    if ampDoubtful(dot) then
        local t = tallyFor(dot)
        if t then t.ampDoubt = true end
        return
    end
    if dot.tickKey and dot.normalTicks > 0 then
        db.ticks[dot.tickKey] = math.floor(dot.tickSum / dot.normalTicks * 10 + 0.5) / 10
        combatReadable[dot.tickKey] = true -- the meter's total then holds ticks the tally didn't count
    end
end

-- A running DoT that has not ticked yet keeps the size it was applied with (expectedTick). When the store is
-- reset, forgotten or relearned, that snapshot is as wrong as the store was: drop it so the DoT follows the store
-- again. key nil = every DoT.
local function dropSnapshots(key)
    for _, dots in pairs(dotsByTarget) do
        for _, dot in pairs(dots) do
            if dot.normalTicks == 0 and (key == nil or dot.tickKey == key) then dot.learnedAtApply = nil end
        end
    end
end
ns.dropSnapshots = dropSnapshots

-- Moves a DoT's tick bookkeeping to the tick in slot `index` that landed at `now`.
local function anchorTick(dot, index, now)
    dot.missed = 0
    if dot.firstTickAt then
        dot.lastTickIndex = index
    else
        dot.firstTickAt, dot.lastTickIndex = now, 0
        -- A projectile DoT started when it landed: count its ticks from there.
        if dot.travel then dot.appliedAt = now - index * dot.interval end
    end
    dot.lastTickAt = now
    dot.nextTickAt = now + dot.interval
    -- Re-anchor expiry on the observed tick: ticks arrive slightly after their nominal time, and an
    -- expiry based on the cast event would otherwise cut off the final tick.
    local tickIndex = math.max(1, math.floor((now - dot.appliedAt) / dot.interval + 0.5))
    dot.expiresAt = now + (dot.totalTicks - tickIndex) * dot.interval
    -- A channel ends with the channel (pushed back or stopped), as late as its ticks land.
    if dot.channelEndAt and dot.channelStartAt then
        dot.channelShift = now - (dot.channelStartAt + tickIndex * dot.interval)
        dot.expiresAt = dot.channelEndAt + dot.channelShift
    end
    return tickIndex
end

-- Two same-school hits in one tick slot (e.g. Shadow Bolt landing with a Corruption tick, log 123506.4): the
-- first one was taken as the tick. If this one is closer to the expected size, it was the real tick.
local SAME_SLOT_SECONDS = 0.2
local function trySwapSameSlot(dot, name, amount, isCrit, now)
    if isCrit or amount <= 0 or dot.lastTickCrit or not dot.lastTickAt
        or dot.lastTickAmount <= 0 or now - dot.lastTickAt > SAME_SLOT_SECONDS then
        return false
    end
    local factor = dot.lastTickShape
    local reference = referenceTickSize(dot) * factor
    if math.abs(amount - reference) >= math.abs(dot.lastTickAmount - reference) then return false end
    trace(string.format("SWAP %s tick: %d was another hit, %d is the tick", name, dot.lastTickAmount, amount))
    dot.tickSum = dot.tickSum + (amount - dot.lastTickAmount) / factor
    dot.lastTickAmount = amount
    saveLearnedTick(dot)
    return true
end

-- A learned size that's wrong rejects every real tick (log: Corruption learned 29 from Shadow Bolts, real ticks
-- 10-11, every cast dropped). Hits rejected only on size, but landing on the DoT's rhythm in two consecutive
-- slots and agreeing with each other, are the real ticks: relearn from them.
-- Description damage omits stat bonuses; a band around it or the old learned size can lock out real ticks.
local function tryRelearn(dot, name, amount, isCrit, index, distance, now)
    local window = dot.firstTickAt and TICK_MATCH_WINDOW_ANCHORED or TICK_MATCH_WINDOW
    local freshSlot = not dot.firstTickAt or index > dot.lastTickIndex
    if isCrit or amount <= 0 or not freshSlot or distance > window then return false end
    local previous = dot.offBeatCandidate
    local factor = tickMultiplier(dot, tickNumberAt(dot, now), now)
    local average = amount / factor
    dot.offBeatCandidate = { index = index, amount = amount, average = average, at = now }
    if not previous or index ~= previous.index + 1
        or math.abs(average - previous.average) > math.max(1, previous.average * TICK_AMOUNT_TOLERANCE) then
        return false
    end
    trace(string.format("RELEARN %s: ticks of %d and %d on its rhythm didn't fit %.1f/tick", name,
        previous.amount, amount, expectedTick(dot)))
    dot.offBeatCandidate = nil
    dot.tickSum, dot.normalTicks = previous.average + average, 2
    dot.ticksSeen = dot.ticksSeen + 2
    dot.lastTickAmount, dot.lastTickShape, dot.lastTickCrit = amount, factor, false
    saveLearnedTick(dot)
    if dot.tickKey then dropSnapshots(dot.tickKey) end -- other mobs' DoTs that haven't ticked must not keep the old size
    if not dot.firstTickAt then
        dot.firstTickAt, dot.lastTickIndex = previous.at, 0
        index = 1
    end
    anchorTick(dot, index, now)
    return true
end

-- Counts a hit as the DoT's tick in slot `index`. Returns the tick's number (1 = first) and shape factor.
local function recordTick(dot, amount, isCrit, index, now)
    local factor = tickMultiplier(dot, tickNumberAt(dot, now), now)
    if dot.ticksSeen == 0 then forgetImmune(dot) end
    dot.ticksSeen = dot.ticksSeen + 1
    dot.lastTickAmount, dot.lastTickShape, dot.lastTickCrit = amount, factor, isCrit
    dot.offBeatCandidate = nil
    CRIT.note(dot, isCrit)
    -- On a mob that may still hold a bonus we let go (ampDoubtful), the tick's size can't be trusted: it keeps the
    -- rhythm but feeds neither this DoT's average nor the store (saveLearnedTick notes the doubt for the meter).
    if ampDoubtful(dot) then
        saveLearnedTick(dot)
    elseif not isCrit and amount > 0 then
        dot.tickSum = dot.tickSum + amount / factor
        dot.normalTicks = dot.normalTicks + 1
        saveLearnedTick(dot)
    end
    return anchorTick(dot, index, now), factor
end

-- An armed trap's first tick: an unmatched hit of its school and size on any mob, from one tick interval (less
-- TICK_MATCH_WINDOW) after the trap was placed (the DoT ticks first one interval after it springs). Starts the DoT there, as tick
-- 1. Without a learned size the description's share is only a rough guide (it may leave out attack power), so
-- the range is wide (0.5-2.5x). If the trapped mob's first tick went unseen (not the target, focus or a visible
-- nameplate), a later tick is taken for the first and the estimate runs high for that trap.
local function springTrap(key, unit, amount, school, isCrit, now)
    local trap = armedTrap
    if not trap or school ~= trap.school then return false end
    if not trap.grasp and now > trap.expiresAt + trap.interval + TICK_MATCH_WINDOW then armedTrap = nil; return false end
    if not GRASP.firstTickDue(trap, now) then return false end
    local dot = newDot(trap.spellID, trap.spellID, trap.name, trap.total, trap.school, trap.duration,
        trap.interval, now - trap.interval)
    dot.targetKey = key
    if db.ticks[trap.spellID] then
        if not plausibleTickAmount(dot, amount, isCrit, 1, now) then return false end
    else
        local share = trap.total / dot.totalTicks
        local low, high = share * 0.5, share * 2.5
        if isCrit then low, high = low * CRIT_MIN_RATIO, high * CRIT_MAX_RATIO end
        if amount < low or amount > high then return false end
    end
    GRASP.useTrap()
    dotsByTarget[key] = dotsByTarget[key] or {}
    dotsByTarget[key][trap.name] = dot
    if trap.grasp then trapPreview = nil; combatUntracked[trap.spellID] = true end
    local tickIndex = recordTick(dot, amount, isCrit, 1, now)
    trace(string.format("TRAP %s sprung on %s: first tick %d%s %.1fs after placing (tick %d/%d)", trap.name, unit,
        amount, isCrit and " CRIT" or "", now - trap.placedAt, tickIndex, dot.totalTicks))
    return true
end

-- The same first tick when Forever hides its amount, which is the normal case: a trap springs in combat, and in
-- combat UNIT_COMBAT amounts are secret (issue #26). With no number there is nothing to check the size against, so
-- school and timing alone decide, exactly as they do for a cast DoT's later ticks. The estimate keeps the
-- description's share until the fight ends (it goes in the tally below, so the damage meter can correct it). A different
-- Fire hit on that mob in the window can spring it instead (another player's Immolate, a pet's Firebolt): that
-- trap's estimate then starts on that mob.
local function springTrapHidden(key, unit, school, now)
    local trap = armedTrap
    if not trap or school ~= trap.school then return false end
    local age = now - trap.placedAt
    if not trap.grasp and now > trap.expiresAt + trap.interval + TICK_MATCH_WINDOW then
        trace(string.format("TRAP %s expired after %.0fs with no first tick", trap.name, age))
        armedTrap = nil
        return false
    end
    if not GRASP.firstTickDue(trap, now) then
        if not trap.grasp then
            trace(string.format("TRAP %s: school %d hit %.1fs after placing, before its first tick could land",
                trap.name, school, age))
        end
        return false
    end
    local dot = newDot(trap.spellID, trap.spellID, trap.name, trap.total, trap.school, trap.duration,
        trap.interval, now - trap.interval)
    GRASP.useTrap()
    dotsByTarget[key] = dotsByTarget[key] or {}
    dotsByTarget[key][trap.name] = dot
    -- In this combat's tally so the damage meter can teach the trap's real tick size after the fight (a trap isn't
    -- a cast, so nothing else would put it there; the description's share is only a guess, e.g. it leaves out
    -- attack power). Not Nature's Grasp's roots: their meter row may be another spell ID than the size they share
    -- with cast roots, so that combat teaches the roots nothing.
    if trap.grasp then
        trapPreview = nil
        combatUntracked[trap.spellID] = true
    else
        tallyCast(dot, 0)
    end
    -- No amount to record, so count this tick by hand and let it anchor the rhythm (as a cast DoT's first hidden
    -- tick does).
    dot.ticksSeen = 1
    dot.lastTickAmount, dot.lastTickShape, dot.lastTickCrit = 0, 1, false
    local tickIndex = anchorTick(dot, 1, now)
    trace(string.format("TRAP %s sprung on %s (amount hidden): %.1fs after placing, tick %d/%d", trap.name, unit,
        now - trap.placedAt, tickIndex, dot.totalTicks))
    return true
end

-- UNIT_AURA (target): the trap has fired. That event is the only thing the client reports at the trigger — no cast,
-- no readable aura, no damage until one tick interval later — so the DoT is started here and the first real tick
-- confirms it (see onHiddenAmountHit). If no tick lands on its schedule, the preview is dropped and the trap stays
-- armed for the normal tick-based start, so a wrong guess costs one interval of a marker on that mob at most.
local TRAP_AURA_MIN_AGE = 0.1 -- an aura that was already on the mob before the placement isn't the trap
local function startTrapPreview()
    local trap = armedTrap
    -- Nature's Grasp previews from the melee hit that triggers it (GRASP.triggered); auras change on a druid's
    -- target all the time (Moonfire, Faerie Fire, Insect Swarm).
    if not trap or trapPreview or trap.grasp then return end
    local now = GetTime()
    if now - trap.placedAt < TRAP_AURA_MIN_AGE then return end
    -- A trap that never sprang is gone after its lifetime; an aura after that is something else (seen minutes
    -- later, from a pet's Demoralizing Screech, Serpent Sting...).
    if now > trap.expiresAt then return end
    local key = unitKey("target")
    if not key then return end
    -- This mob's aura changes already proved not to be the trap once (no first tick): the aura was something that
    -- keeps changing on it (a pet's debuff every 10s), so don't flash the trap's damage on it again. The trap's
    -- first tick still starts it there.
    if trap.noPreview and trap.noPreview[key] then return end
    local dot = newDot(trap.spellID, trap.spellID, trap.name, trap.total, trap.school, trap.duration,
        trap.interval, now)
    dot.name = trap.name -- newDot sets it too; the display and the promotion below key on it
    trapPreview = { key = key, dot = dot }
    trace(string.format("TRAP %s fired (target aura) %.1fs after placing: showing %d over %ss from now",
        trap.name, now - trap.placedAt, trap.total, trap.duration))
end

-- A melee hit on the player while Nature's Grasp is armed: its roots are going on the attacker now. Which mob hit
-- isn't reported, so they're shown on the target right away (usually the one beating on you), and the Nature tick
-- one interval later confirms them there or starts them on the mob that takes it (see springTrapHidden).
function GRASP.triggered(now)
    local trap = armedTrap
    if not trap or not trap.grasp or trap.triggeredAt then return end
    if now > trap.expiresAt then
        trace("GRASP Nature's Grasp ran out unused")
        armedTrap = nil
        return
    end
    trap.triggeredAt = now
    local key = unitKey("target")
    local ok, attackable = pcall(UnitCanAttack, "player", "target")
    local shown = key and not (ok and attackable == false)
    if shown then
        local dot = newDot(trap.spellID, trap.spellID, trap.name, trap.total, trap.school, trap.duration,
            trap.interval, now)
        dot.name = trap.name
        trapPreview = { key = key, dot = dot }
    end
    trace(string.format("GRASP triggered by a melee hit %.1fs after casting: roots %s", now - trap.placedAt,
        shown and "shown on the target until their first tick" or "waiting for their first tick"))
    return shown and key or nil
end

-- Returns the target key when this hit was the first tick of a DoT that was waiting for it (so the display
-- can flash now that the DoT shows), else nil.
-- The same hit arrives once per unit token showing the mob (target, nameplateN, focus...) and must count once. But
-- two DoTs of one school can tick for the same amount in the same instant: those are two hits from the same token.
-- So within an instant each signature (mob, amount, school) remembers its token and the DoTs it fed: a repeat
-- from the same token feeds another DoT, one from another token is a copy and is dropped (PR #14).
local combatFrameAt
local combatFrameHits = {}

-- Within one instant, the record for a hit's signature: a repeat from the same token feeds another DoT, one from
-- another token is a copy (returns nil). See combatFrameHits above.
local function hitRecord(signature, unit, now)
    if combatFrameAt ~= now then
        combatFrameHits = {}
        combatFrameAt = now
    end
    local hit = combatFrameHits[signature]
    if hit then
        if hit.unit ~= unit then return nil end
    else
        hit = { unit = unit, fed = {} }
        combatFrameHits[signature] = hit
    end
    return hit
end

-- Forever hides UNIT_COMBAT damage amounts in combat (secret; issue #26), while the action and school stay
-- readable. Without a size, a hit is matched on school and timing alone: one in a DoT's school, on its rhythm,
-- in a slot not yet taken, is its tick. That keeps the DoT (a resisted one still gets no ticks and is dropped)
-- and anchors its rhythm, but teaches no size: the estimate keeps the learned or description tick.
-- Physical bleeds can take a white hit landing in the window for a tick, so until a readable tick anchors them,
-- their hidden hits don't move the rhythm: they stay on the schedule from the cast (first ticks land within ~0.1s of it). Anchoring on white hits
-- let Rend's schedule drift a little earlier with each one, until the marker ran out a tick before Rend did
-- (CurseForge comment, 2026-11-07).
local function countHiddenTickOnSchedule(dot, index)
    dot.missed = 0
    dot.hiddenSlot = index
    local nextTickAt = dot.appliedAt + (index + 1) * dot.interval
    if nextTickAt > dot.nextTickAt then dot.nextTickAt = nextTickAt end
    return index
end

-- isCrit: the hit's CRITICAL flag, nil when it wasn't readable.
local function onHiddenAmountHit(key, unit, school, isCrit)
    local dots = dotsByTarget[key]
    if not dots and not armedTrap then return end
    local now = GetTime()
    local hit = hitRecord(key .. ":hidden:" .. school, unit, now)
    if not hit then return end
    local best, bestName, bestDistance, bestIndex
    for name, dot in pairs(dots or {}) do
        if not hit.fed[name] and dot.school == school then
            local distance, index = distanceToExpectedTick(dot, now)
            local window = dot.firstTickAt and TICK_MATCH_WINDOW_ANCHORED or TICK_MATCH_WINDOW
            local freshSlot
            if dot.firstTickAt then
                freshSlot = index > dot.lastTickIndex
            else
                freshSlot = index > (dot.hiddenSlot or 0)
            end
            if freshSlot and distance <= window and (not bestDistance or distance < bestDistance) then
                best, bestName, bestDistance, bestIndex = dot, name, distance, index
            end
        end
    end
    if not best then
        -- The aura preview's own first tick (see startTrapPreview): if it lands on the preview's schedule, that was
        -- the trap, and the DoT becomes real here with this tick counted as its first.
        local preview = trapPreview
        if preview and preview.key == key and preview.dot.school == school then
            local reached = distanceToExpectedTick(preview.dot, now)
            local dot = preview.dot
            trapPreview = nil
            if reached <= TICK_MATCH_WINDOW then
                local placedAt = armedTrap and armedTrap.placedAt
                local grasp = armedTrap and armedTrap.grasp
                GRASP.useTrap()
                dotsByTarget[key] = dotsByTarget[key] or {}
                dotsByTarget[key][dot.name] = dot
                if grasp then
                    combatUntracked[dot.spellID] = true -- see springTrapHidden
                else
                    tallyCast(dot, 0) -- the meter can teach the trap's real tick size after the fight
                end
                dot.ticksSeen = 1
                dot.lastTickAmount, dot.lastTickShape, dot.lastTickCrit = 0, 1, false
                local tickIndex = anchorTick(dot, 1, now)
                trace(string.format("TRAP %s: first tick %d/%d on %s, %.1fs after placing (aura preview confirmed)",
                    dot.name, tickIndex, dot.totalTicks, unit, placedAt and (now - placedAt) or 0))
                return key
            end
            -- Not on the preview's schedule: that aura wasn't this trap. Fall through to the tick-based start.
        end
        -- A trap springs in combat, where amounts are hidden: this is the only path its first tick can take.
        if springTrapHidden(key, unit, school, now) then return key end
        trace(string.format("HIT (amount hidden) school %d on %s not matched to a DoT", school, unit))
        return
    end
    local wasWaiting = isWaiting(best)
    if best.ticksSeen == 0 then forgetImmune(best) end
    best.ticksSeen = best.ticksSeen + 1
    best.lastTickAmount, best.lastTickShape, best.lastTickCrit = 0, tickMultiplier(best, tickNumberAt(best, now), now), false
    best.offBeatCandidate = nil
    local tickIndex
    if school == 1 and not best.firstTickAt then
        tickIndex = countHiddenTickOnSchedule(best, bestIndex)
    else
        tickIndex = anchorTick(best, bestIndex, now)
    end
    hit.fed[bestName] = true
    tallyHiddenTick(best, best.lastTickShape, isCrit)
    CRIT.note(best, isCrit)
    trace(string.format("TICK %s (amount hidden)%s on %s (tick %d/%d, expecting %.1f for this tick)%s", bestName,
        isCrit and " CRIT" or "", unit, tickIndex, best.totalTicks, expectedTick(best) * best.lastTickShape,
        wasWaiting and ", now shown" or ""))
    if wasWaiting then return key end
end

local LEARN_MIN_FACTORS = 2              -- at least two (average) ticks' worth this combat
local LEARN_RATIO_MIN, LEARN_RATIO_MAX = 0.5, 2.5  -- real vs description outside this: something else got mixed in
local LEARN_WEIGHT_CAP = 20             -- older fights count as at most this many ticks, so gear changes catch up

-- Why a key isn't learned from this combat, or nil. "" skips quietly (nothing was counted).
local function meterSkipReason(key, t, counted, totals, keysPerSpell)
    -- A base-only tooltip (see BASE_ONLY_DESCRIPTIONS) is no size at all: one tick of the meter's own row already
    -- is the real one, and short kills often land only that one.
    local minFactors = BASE_ONLY_DESCRIPTIONS[t.spellID] and 1 or LEARN_MIN_FACTORS
    if t.factors < minFactors then
        return t.ticks > 0 and string.format("only %d tick(s) counted", t.ticks) or ""
    end
    if counted.readable[key] then return "a readable tick already taught it" end
    if t.unclear then return "its upfront hit can't be told apart in this client's language" end
    if t.ampDoubt then return "a damage bonus let go early may still be on its mob" end
    if t.wrackDoubt then return "Wrack sped up its ticks, so the meter has more of them than were counted" end
    -- Ticks of a DoT cast before this combat (Feign Death, an evade) or by a trap sprung before it: the casts that fed the meter
    -- aren't in this tally, so nothing can say whether every tick was seen.
    if #t.dots == 0 then return "not cast this combat" end
    if counted.untracked[t.spellID] then return "a cast had no known target, so the meter has damage not counted here" end
    -- Not counted: an avoided cast (it dealt nothing) and a stack's earlier application (its ticks went on in
    -- the stack that replaced it).
    for _, dot in ipairs(t.dots) do
        if dot.ticksSeen == 0 and not dot.avoided and not dot.stackedInto then return "a cast's DoT never showed a tick (out of sight, or the mob died first)" end
    end
    if not totals[t.spellID] then return "no readable damage meter total" end
    if keysPerSpell[t.spellID] > 1 then return "several combo point sizes share one meter total" end
end

-- spells: the damage meter's per-spell rows for the combat that just ended ({ spellID, totalAmount }); counted:
-- that combat's tally (takeCombatTally; by default the current one, which then starts over). Learns a real average
-- tick for every DoT whose ticks were counted. Returns how many sizes were learned.
local function learnFromMeter(spells, counted)
    counted = counted or takeCombatTally()
    db.tickWeights = db.tickWeights or {}
    local totals = {}
    for _, sp in ipairs(spells or {}) do
        local id, amount = sp.spellID, sp.totalAmount
        if not isSecret(id) and not isSecret(amount) and type(amount) == "number" then totals[id] = amount end
    end
    local keysPerSpell = {}
    for _, t in pairs(counted.keys) do keysPerSpell[t.spellID] = (keysPerSpell[t.spellID] or 0) + 1 end
    local learned = 0
    for key, t in pairs(counted.keys) do
        local total, name = totals[t.spellID], t.name or tostring(t.spellID)
        local skip = meterSkipReason(key, t, counted, totals, keysPerSpell)
        if skip then
            if skip ~= "" then trace(string.format("LEARN %s skipped: %s", name, skip)) end
        else
            local direct = 0
            for _, dot in ipairs(t.dots) do
                if not dot.avoided and dot.directPart then direct = direct + dot.directPart * (dot.directFactor or 1) end
            end
            -- Crits out (see CRIT): each crit tick counts as its multiplier's worth of normal ticks, so the size
            -- learned is a normal tick's. Ticks whose crit flag was unreadable count at the spell's usual rate.
            local extra = CRIT.multiplier(t.school) - 1
            local critFactors = (t.critFactors or 0)
                + (t.unknownFactors or 0) * CRIT.rate(t.name, t.school)
            local ratio = total / (direct + t.descTick * (t.factors + critFactors * extra))
            if not BASE_ONLY_DESCRIPTIONS[t.spellID] and (ratio < LEARN_RATIO_MIN or ratio > LEARN_RATIO_MAX) then
                trace(string.format("LEARN %s skipped: meter %d over %d tick(s) is %.2fx the description", name,
                    total, t.ticks, ratio))
            else
                local tick = ratio * t.descTick
                local old, weight = db.ticks[key], math.min(db.tickWeights[key] or 0, LEARN_WEIGHT_CAP)
                if not old then weight = 0 end
                local blended = (((old or 0) * weight) + tick * t.factors) / (weight + t.factors)
                db.ticks[key] = math.floor(blended * 10 + 0.5) / 10
                db.tickWeights[key] = weight + t.factors
                dropSnapshots(key)
                learned = learned + 1
                trace(string.format("LEARN %s: meter %d over %d tick(s)%s%s = %.1f per tick (description %.1f), saved %.1f",
                    name, total, t.ticks, direct > 0 and " minus upfront hit" or "",
                    critFactors > 0 and string.format(", %d crit(s) out", t.crits or 0) or "", tick, t.descTick,
                    db.ticks[key]))
            end
        end
    end
    return learned
end
ns.learnFromMeter = learnFromMeter

local function onUnitCombat(unit, action, flag, amount, school)
    if isSecret(action) then return end
    -- A fully absorbed tick still landed (a shield ate it): it proves the DoT is on and keeps its rhythm, so ABSORB
    -- matches like WOUND, but a 0 never feeds tick sizes. A readable one is ignored when two DoTs could take it; with
    -- the amount hidden (in combat) it goes to the closest DoT on schedule, like any hidden hit (onHiddenAmountHit).
    local absorbed = action == "ABSORB"
    -- A melee attack striking you springs Nature's Grasp (a dodge or parry doesn't; a block or absorb still struck).
    if unit == "player" then
        if armedTrap and armedTrap.grasp and (action == "WOUND" or absorbed or action == "BLOCK")
            and (isSecret(school) or school == 1) then
            return GRASP.triggered(GetTime())
        end
        return
    end
    if not AVOIDED_ACTIONS[action] and action ~= "WOUND" and not absorbed then return end
    local key = unitKey(unit)
    if not key then return end
    if AVOIDED_ACTIONS[action] then return onAvoided(key, action, school) end
    if action == "WOUND" or absorbed then onHit(key, school) end
    if isSecret(amount) and not isSecret(school) and type(school) == "number" then
        local isCrit
        if not isSecret(flag) then isCrit = flag == "CRITICAL" end
        return onHiddenAmountHit(key, unit, school, isCrit)
    end
    if isSecret(amount) or isSecret(school) or type(amount) ~= "number" then return end
    local isCrit = not isSecret(flag) and flag == "CRITICAL"
    if not dotsByTarget[key] and not armedTrap then return end
    local dots = dotsByTarget[key] or {}

    -- The same hit fires for target, nameplateN, softenemy...: handle it once (see combatFrameHits above).
    local now = GetTime()
    local hit = hitRecord(key .. ":" .. amount .. ":" .. school, unit, now)
    if not hit then return end
    local lastCombatFed = hit.fed

    local best, bestName, bestDistance, bestIndex
    local zeroAbsorb = absorbed and amount == 0
    local candidates = 0
    for name, dot in pairs(dots) do
        if not lastCombatFed[name] and dot.school == school
            and (zeroAbsorb or plausibleTickAmount(dot, amount, isCrit, tickNumberAt(dot, now), now)) then
            local distance, index = distanceToExpectedTick(dot, now)
            local window = dot.firstTickAt and TICK_MATCH_WINDOW_ANCHORED or TICK_MATCH_WINDOW
            -- Each tick slot takes one hit: a second hit near an already-matched tick is someone else's.
            local freshSlot = not dot.firstTickAt or index > dot.lastTickIndex
            if freshSlot and distance <= window then
                candidates = candidates + 1
                if not bestDistance or distance < bestDistance then
                    best, bestName, bestDistance, bestIndex = dot, name, distance, index
                end
            end
        end
    end
    -- A zero absorb has no size to distinguish two same-school DoTs.
    if zeroAbsorb and candidates ~= 1 then return end
    if not best then
        -- Not a tick as things stand; it may still correct one (same-slot swap, or a wrong learned size).
        for name, dot in pairs(dots) do
            if not lastCombatFed[name] and dot.school == school then
                local distance, index = distanceToExpectedTick(dot, now)
                local wasWaiting = isWaiting(dot)
                if trySwapSameSlot(dot, name, amount, isCrit, now) then
                    lastCombatFed[name] = true
                    return
                end
                if tryRelearn(dot, name, amount, isCrit, index, distance, now) then
                    lastCombatFed[name] = true
                    return wasWaiting and key or nil
                end
            end
        end
        -- The aura preview's first tick, when its amount is readable (trap fired out of combat).
        local preview = trapPreview
        if preview and preview.key == key and preview.dot.school == school then
            local dot = preview.dot
            local reached = distanceToExpectedTick(dot, now)
            trapPreview = nil
            if reached <= TICK_MATCH_WINDOW and plausibleTickAmount(dot, amount, isCrit, 1, now) then
                if armedTrap and armedTrap.grasp then combatUntracked[dot.spellID] = true end
                GRASP.useTrap()
                dotsByTarget[key] = dotsByTarget[key] or {}
                dotsByTarget[key][dot.name] = dot
                local tickIndex = recordTick(dot, amount, isCrit, 1, now)
                trace(string.format("TRAP %s: first tick %d%s on %s (tick %d/%d, aura preview confirmed)",
                    dot.name, amount, isCrit and " CRIT" or "", unit, tickIndex, dot.totalTicks))
                return key
            end
        end
        -- Returned like a waiting DoT's first tick: the trap's DoT shows (and flashes) from now.
        if springTrap(key, unit, amount, school, isCrit, now) then return key end
        trace(string.format("HIT %d%s school %d on %s not matched to a DoT", amount, isCrit and " (crit)" or "",
            school, unit))
        return
    end

    local wasWaiting = isWaiting(best)
    local tickIndex, factor = recordTick(best, amount, isCrit, bestIndex, now)
    lastCombatFed[bestName] = true
    trace(string.format("TICK %s %d%s on %s (tick %d/%d, expecting %.1f for this tick)%s", bestName, amount,
        isCrit and " CRIT" or "", unit, tickIndex, best.totalTicks, expectedTick(best) * factor,
        wasWaiting and ", now shown" or ""))
    if wasWaiting then return key end
end

-- Whether hits on a mob reach the addon right now. UNIT_COMBAT only reports unit tokens (the target, focus and
-- visible nameplates), so a mob you tabbed away from, with nameplates off or out of their range, ticks unseen.
-- Its DoTs used to be dropped as "never ticked", which lost every earlier mob when chain pulling.
local function isObservable(key)
    if unitKey("target") == key or unitKey("focus") == key then return true end
    for i = 1, 40 do
        local unit = "nameplate" .. i
        if UnitExists(unit) and unitKey(unit) == key then return true end
    end
    return false
end

local function housekeep(now)
    resolveComboCheck(now)
    TALENT.expire(now)
    -- An aura preview whose first tick never came was some other aura: drop it and leave the trap armed.
    if trapPreview and now > trapPreview.dot.nextTickAt + TICK_MATCH_WINDOW + 0.5 then
        trace("TRAP aura preview dropped: no first tick on its schedule")
        if armedTrap then
            armedTrap.noPreview = armedTrap.noPreview or {}
            armedTrap.noPreview[trapPreview.key] = true
        end
        trapPreview = nil
    end
    -- Nature's Grasp whose roots never ticked one interval after the hit that triggered it (immune, or out of sight),
    -- or that ran out unused.
    local trap = armedTrap
    if trap and trap.grasp then
        if trap.triggeredAt and now > trap.triggeredAt + trap.interval + GRASP.window then
            trace("GRASP roots: no first tick seen after the melee hit (immune, or the attacker out of sight)")
            GRASP.useTrap()
        elseif not trap.triggeredAt and now > trap.expiresAt then
            trace("GRASP Nature's Grasp ran out unused")
            armedTrap = nil
        end
    end
    for key, dots in pairs(dotsByTarget) do
        for name, dot in pairs(dots) do
            local late = (dot.ticksSeen == 0 and dot.travel) or 0
            -- Just past this tick's window (a tenth of a second or so), not a backlog from looking away.
            -- A gap of a whole interval is ticks we couldn't have seen; those don't break a root (BREAKABLE_ROOTS).
            local overdueBy = now - TICK_MATCH_WINDOW - late - dot.nextTickAt
            local broke = BREAKABLE_ROOTS[name] and overdueBy >= 0 and overdueBy < dot.interval
                and dot.nextTickAt <= dot.expiresAt and isObservable(key)
            while dot.nextTickAt < now - TICK_MATCH_WINDOW - late and dot.nextTickAt <= dot.expiresAt do
                dot.nextTickAt = dot.nextTickAt + dot.interval
                -- Only a tick that could have been seen counts as missed.
                if dot.ticksSeen == 0 and isObservable(key) then dot.missed = dot.missed + 1 end
            end
            if now > dot.expiresAt + TICK_MATCH_WINDOW then
                dots[name] = nil
                trace("EXPIRE " .. name)
            elseif broke then
                dots[name] = nil
                trace("BREAK " .. name .. " (a tick we could see didn't land)")
            elseif dot.ticksSeen == 0 and dot.missed >= MISSED_TICKS_BEFORE_DROP then
                dots[name] = nil
                trace("DROP " .. name .. " never ticked (resisted or immune?)")
                -- No avoid came for it: count it toward its creature type being immune.
                local ik = dot.immuneKey
                if ik and not dot.avoided then
                    db.immune[ik] = (db.immune[ik] or 0) + 1
                    trace(string.format("IMMUNE %s: %d of %d drops", ik, db.immune[ik], IMMUNE_DROPS))
                end
            end
        end
        if next(dots) == nil then dotsByTarget[key] = nil end
    end
    for key, amps in pairs(ampsByTarget) do
        -- A mob we've left lets its debuffs go early: no DoTs of ours on it and not watched for AMP_UNSEEN_SECONDS.
        -- It may have evaded (and lost the Curse) while we were away, and the bonus would still widen the marker when
        -- we came back. A forgotten debuff stays listed until it would have expired: the estimate leaves it out (a
        -- mob that's still cursed only loses the bonus until the next cast; errs low), and nothing is learned on that
        -- mob meanwhile, since its ticks may still hold the bonus (ampDoubtful). Only mobs without our DoTs are
        -- checked, at most once a second each (isObservable walks the nameplates).
        local idle = dotsByTarget[key] == nil
        for slot, amp in pairs(amps) do
            if now > amp.expiresAt + TICK_MATCH_WINDOW then
                amps[slot] = nil
                trace("EXPIRE " .. amp.name)
            elseif amp.forgotten then
                -- Kept only to keep learning off on that mob (see above).
            elseif not idle then
                amp.seenAt = now
            elseif not amp.checkedAt or now - amp.checkedAt >= 1 then
                amp.checkedAt = now
                if isObservable(key) then
                    amp.seenAt = now
                elseif now - (amp.seenAt or amp.appliedAt) > AMP_UNSEEN_SECONDS then
                    amp.forgotten = true
                    trace(string.format("FORGET %s: no DoTs on its mob and not seen for %ds", amp.name,
                        AMP_UNSEEN_SECONDS))
                end
            end
        end
        if next(amps) == nil then ampsByTarget[key] = nil end
    end
    for key, mark in pairs(DEATH_MARK.marks) do
        if now > mark.expiresAt + DEATH_MARK.burstGrace then DEATH_MARK.marks[key] = nil end
    end
    if castInProgress then
        if castInProgress.stoppedAt and now - castInProgress.stoppedAt > CAST_STOP_GRACE then
            dropCastInProgress("stopped without succeeding")
        elseif now - castInProgress.startedAt > CAST_MAX_SECONDS then
            dropCastInProgress("never finished")
        end
    end
end

local function remainingDamage(dot)
    local ticksLeft
    if dot.channel then
        -- A channel's end is exact (and a pushback can land it anywhere between ticks): no rounding up.
        ticksLeft = channel.ticksLeft(dot)
        if ticksLeft == 0 then return 0 end
    else
        if dot.nextTickAt > dot.expiresAt + dot.interval / 2 then return 0 end
        ticksLeft = math.floor((dot.expiresAt - dot.nextTickAt) / dot.interval + 0.5) + 1
    end
    local crits = CRIT.factor(dot)
    local hasAmps = dot.targetKey and ampsByTarget[dot.targetKey] ~= nil
    if not dot.shape and not hasAmps and not TALENT.varies(dot) then
        return ticksLeft * expectedTick(dot) * (dot.stacks or 1) * (dot.talentFactor or 1) * crits
    end
    local average, total = expectedTick(dot), 0
    local first = math.max(1, dot.totalTicks - ticksLeft + 1)
    for offset = 0, ticksLeft - 1 do
        local number = first + offset
        local tickAt = dot.nextTickAt + offset * dot.interval
        total = total + average * tickMultiplier(dot, number, tickAt)
    end
    return total * crits
end

-- Remaining damage per DoT on a mob (by unitKey), oldest application first. DoTs still waiting for their first
-- tick are left out. A DoT being cast on the mob replaces the one of the same name it would refresh. Also a trap's
-- aura preview (provisional, like a cast) and party members' DoTs (remote).
local function dotBreakdown(key)
    local dots = key and dotsByTarget[key]
    local cast = key and castInProgress and castInProgress.key == key and castInProgress or nil
    local preview = key and trapPreview and trapPreview.key == key and trapPreview.dot or nil
    local list = {}
    -- No early return when this mob has none of my DoTs: a party member's may still be on it (Party.lua).
    for name, dot in pairs(dots or {}) do
        if not isWaiting(dot) and not (cast and name == cast.name) then
            table.insert(list, { name = name, spellID = dot.spellID, school = dot.school, appliedAt = dot.appliedAt,
                expiresAt = dot.expiresAt, damage = remainingDamage(dot), stacks = dot.stacks })
        end
    end
    if cast and not isWaiting(cast.dot) then
        table.insert(list, { name = cast.name, spellID = cast.spellID, school = cast.dot.school,
            appliedAt = cast.dot.appliedAt, expiresAt = cast.dot.expiresAt, damage = remainingDamage(cast.dot),
            provisional = true })
    end
    if preview and not isWaiting(preview) then
        table.insert(list, { name = preview.name or tostring(preview.spellID), spellID = preview.spellID,
            school = preview.school, appliedAt = preview.appliedAt, expiresAt = preview.expiresAt,
            damage = remainingDamage(preview), provisional = true })
    end
    -- Death Mark's burst (see DEATH_MARK.entry).
    local burst = DEATH_MARK.entry(key, GetTime())
    if burst then table.insert(list, burst) end
    -- Party members' DoTs on the same mob (Party.lua), when shared: entries with remote = true.
    if ns.party then ns.party.addRemote(key, list) end
    table.sort(list, function(a, b) return a.appliedAt < b.appliedAt end)
    return list
end

-- Returns what the target's DoTs still have to deal, how many DoTs count toward it, and the per-DoT
-- breakdown (see dotBreakdown).
local function targetRemainingDamage()
    local list = dotBreakdown(unitKey("target"))
    local total = 0
    for _, entry in ipairs(list) do total = total + entry.damage end
    return math.floor(total + 0.5), #list, list
end

---------------------------------------------------------------------------
-- Settings, and what the options window (Options.lua) needs
---------------------------------------------------------------------------

local function applyDefaults()
    -- Settings from earlier versions.
    if db.showMarkers == nil and db.showLine ~= nil then db.showMarkers = db.showLine end
    db.showLine, db.showRemaining = nil, nil
    db.showFullLine, db.lineThickness, db.lineColor = nil, nil, nil
    db.preview, db.previewPercent, db.previewOffInCombat = nil, nil, nil
    for key, value in pairs(DEFAULTS) do
        if db[key] == nil then db[key] = value end
    end
end

-- ns.db is set on ADDON_LOADED.
ns.DEFAULTS = DEFAULTS
ns.lists = { waitModes = WAIT_MODES, deathMarkModes = DEATH_MARK.modes } -- Display.lua and Nameplates.lua add the look lists

-- A frame that may be anchored to another addon's health bar. The client refuses SetPoint/SetAllPoints to a frame with
-- the UntrustedLayoutScriptExecution "forbidden aspect" (aura containers and buttons have it, and it spreads to
-- whatever is anchored to them or parented under them) unless the frame being anchored has it too: "Anchoring
-- disabled as dependent object would inherit forbidden aspects" (Platynator's health bar, CurseForge 2026-12-26).
-- Blizzard's template gives ours the aspect from the start; all it costs is OnSizeChanged scripts, which these
-- frames don't use. A client without the template gets a plain frame.
do
    local template = "DisableUntrustedLayoutScriptsTemplate"
    function ns.newAnchoredFrame(kind, parent)
        local ok, frame = pcall(CreateFrame, kind, nil, parent, template)
        if ok and frame then return frame end
        return CreateFrame(kind, nil, parent)
    end
end

-- For the displays' "did any look setting change?" check, run on every refresh: nil when db's `keys` (and `extra`)
-- still hold the values in `applied` (what the last call returned), else a new table of the current ones, to keep
-- and pass next time. Allocates only on a change (issue #78: a tostring signature every pass made steady garbage).
-- Tables (colors) compare by identity, as their tostring did.
function ns.settingsChanged(applied, db, keys, extra)
    if applied and applied.extra == extra then
        local same = true
        for _, key in ipairs(keys) do
            if applied.values[key] ~= db[key] then same = false; break end
        end
        if same then return nil end
    end
    local values = {}
    for _, key in ipairs(keys) do values[key] = db[key] end
    return { values = values, extra = extra }
end
-- What Display.lua needs from the tracking above.
ns.tracking = { housekeep = housekeep, targetRemainingDamage = targetRemainingDamage, unitKey = unitKey }

-- What Party.lua shares: every mob's own DoTs (never party members'), key -> list of plain entries with their tick
-- timing. Keys are as in dotsByTarget (GUID, plate:nameplateN or target); Party.lua only sends GUID keys.
function ns.tracking.ownDots()
    local out = {}
    for key, dots in pairs(dotsByTarget) do
        local list = {}
        for name, dot in pairs(dots) do
            if not isWaiting(dot) then
                list[#list + 1] = { name = name, spellID = dot.spellID, school = dot.school,
                    damage = remainingDamage(dot), nextTickAt = dot.nextTickAt, expiresAt = dot.expiresAt,
                    interval = dot.interval }
            end
        end
        if #list > 0 then out[key] = list end
    end
    return out
end

-- Rend and Tear's factor for a melee hit (Ferocious Bite) on the mob behind `unit`: the talent's bonus while one
-- of our bleeds is running there (one waiting for its first tick may have missed, so it doesn't count), else 1.
-- The second value says whether a bleed was found (for the log). Others' bleeds can't be seen: errs low.
function ns.tracking.rendAndTearFactor(unit)
    return TALENT.bleedingFactor(unitKey(unit or "target"))
end

-- For Execute.lua's Bite ratio: how much to rescale an old ratio given its saved entry, and the entry to save (nil:
-- leave it). See TALENT.migrateRAT.
function ns.tracking.rendAndTearMigrate(entry)
    local _, factor = ns.tracking.rendAndTearRank()
    return TALENT.migrateRAT(entry, factor)
end

-- Rend and Tear's rank (nil while it couldn't be read; 0 for other classes) and its whole factor.
function ns.tracking.rendAndTearRank()
    if select(2, UnitClass("player")) ~= "DRUID" then return 0, 1 end
    local bonus = TALENT.bonusOf("Rend and Tear")
    return TALENT.known["Rend and Tear"], 1 + bonus
end

-- What raises an execute hit (Execute.lua) of the spell `name` (English) in school `school` on the mob behind `unit`
-- right now: our amplifiers there that list it by name (Improved Kidney Shot's stun for Eviscerate; not Curse of the
-- Elements, which Shadowburn's estimate leaves out to stay low), Rend and Tear for Ferocious Bite while one of our bleeds runs there, and
-- the talent buffs (Death Wish, Shadow and Flame). The factor, and their names for the log ("" when none).
function ns.tracking.hitFactor(unit, name, school)
    return TALENT.hitFactor(unitKey(unit or "target"), name, school)
end

-- The DoTs on the mob behind `unit` (e.g. "nameplate3"): per-DoT breakdown and total remaining damage.
function ns.dotBreakdownForUnit(unit)
    local list = dotBreakdown(unitKey(unit))
    local total = 0
    for _, entry in ipairs(list) do total = total + entry.damage end
    return list, total
end
ns.print = print
ns.trace = trace

function ns.resetLearnedTicks()
    wipe(db.ticks)
    if db.tickWeights then wipe(db.tickWeights) end
    if ns.forgetExecuteLearning then ns.forgetExecuteLearning() end
    if db.immune then wipe(db.immune) end
    if db.crits then wipe(db.crits) end
    dropSnapshots()
    print(T("Learned tick sizes cleared."))
end

function ns.forgetLearnedTick(key)
    db.ticks[key] = nil
    if db.tickWeights then db.tickWeights[key] = nil end
    dropSnapshots(key)
    trace("FORGET learned tick size for " .. tostring(key))
end

-- The options window's list of learned tick sizes: per entry its key in db.ticks, spellID, comboPoints (finishers,
-- whose keys are "spellIDxN"), perTick, and when the client has them the spell's name and what its description
-- predicts (tooltipPerTick, ticks, interval, duration, school). Shaped DoTs (Agony) learn their average tick.
-- Sorted by name, then combo points.
function ns.learnedTickList()
    local list = {}
    for key, perTick in pairs(db.ticks) do
        local spellID, points = key, nil
        if type(key) == "string" then
            local id, n = key:match("^(%d+)x(%d+)$")
            spellID, points = tonumber(id), tonumber(n)
        end
        if type(spellID) == "number" and type(perTick) == "number" then
            local entry = { key = key, spellID = spellID, comboPoints = points, perTick = perTick }
            local ok, name, desc = pcall(spellNameAndDescription, spellID)
            if ok and type(name) == "string" and not isSecret(name) then entry.name = name end
            if ok and entry.name and type(desc) == "string" and not isSecret(desc) then
                local total, school, duration, stated = parseDot(desc, points or 1)
                if total then
                    local interval = stated or KNOWN_TICK_INTERVALS[name] or DEFAULT_TICK_INTERVAL
                    entry.ticks = math.max(1, math.floor(duration / interval + 0.5))
                    entry.interval, entry.duration = interval, duration
                    entry.school = SCHOOL_BY_NAME[name] or school
                    entry.tooltipPerTick = total / entry.ticks
                end
            end
            entry.color = entry.school and ns.display.schoolColors[entry.school]
            table.insert(list, entry)
        end
    end
    table.sort(list, function(a, b)
        local an, bn = a.name or ("~" .. a.spellID), b.name or ("~" .. b.spellID)
        if an ~= bn then return an < bn end
        return (a.comboPoints or 0) < (b.comboPoints or 0)
    end)
    return list
end

---------------------------------------------------------------------------
-- Events
---------------------------------------------------------------------------

-- Pet DoTs (Scorpid Poison): cast by the pet, so the player cast path never sees them. Each application stacks.
local function onPetCast(spellID, ok, name, desc)
    local stacking = ok and name and not isSecret(name) and STACKING_DOTS[name]
    if not stacking or type(desc) ~= "string" or isSecret(desc) then return end
    local total, school, duration, statedInterval = parseDot(desc, 1)
    if not total then return end
    -- The pet's target names the mob (the player's target when the pet has none); without a readable key (secret
    -- GUID and no plate) skip rather than put the DoT on a different mob than the one poisoned.
    local key
    if UnitExists("pettarget") then key = unitKey("pettarget") else key = unitKey("target") end
    if not key then return end
    local now = GetTime()
    dotsByTarget[key] = dotsByTarget[key] or {}
    local previous = dotsByTarget[key][name]
    local dot = newDot(spellID, spellID, name, total, school, duration, statedInterval, now)
    dot.targetKey = key
    if previous then stackOnto(dot, previous, stacking.cap) end
    dotsByTarget[key][name] = dot
    -- A dodged, parried or missed poison adds no stack: an avoid on the mob just before or right after the cast puts
    -- the earlier stacks back (removeAvoidedDot, see lastPetCast). Without this a dodged stack on a poison that had
    -- already ticked stayed until it expired: stackOnto carries ticksSeen over, so missed ticks never dropped it.
    tallyCast(dot, parseDirectPart(desc))
    lastPetCast = { key = key, name = name, dot = dot, previous = previous, at = now, pet = true }
    local avoided = avoidJustBefore(key)
    if avoided then
        removeAvoidedDot(lastPetCast, avoided.action, avoided.school)
        lastPetCast = nil
        return
    end
    dot.unsure = not db.ticks[spellID]
    if not previous or (previous.stacks or 1) < (dot.stacks or 1) then
        trace(string.format("PETDOT %s (id %d): stacks %d/%d", name, spellID, dot.stacks or 1, stacking.cap))
    end
end

-- The pet's casts come on their own frame: RegisterUnitEvent replaces the filter an event already has.
local petCastFrame = CreateFrame("Frame")
petCastFrame:RegisterUnitEvent("UNIT_SPELLCAST_SUCCEEDED", "pet")
petCastFrame:SetScript("OnEvent", function(_, _, _, _, spellID)
    if isSecret(spellID) then return end
    local ok, name, desc = pcall(spellNameAndDescription, spellID)
    onPetCast(spellID, ok, name, desc)
end)

local frame = CreateFrame("Frame")
frame:RegisterEvent("ADDON_LOADED")
frame:RegisterEvent("PLAYER_TARGET_CHANGED")
frame:RegisterEvent("PLAYER_FOCUS_CHANGED")     -- wakes the update loops (see idle)
frame:RegisterEvent("PLAYER_REGEN_DISABLED")    -- wakes the update loops (see idle)
frame:RegisterEvent("PLAYER_ENTERING_WORLD")    -- custom target frames (Frames.lua) exist by then
frame:RegisterUnitEvent("UNIT_SPELLCAST_SUCCEEDED", "player")
frame:RegisterUnitEvent("UNIT_SPELLCAST_SENT", "player")   -- every cast's target ([@focus], mouseover...) and
                                                            -- combo points before a finisher spends them
-- Estimate during casting: DoTs with a cast time show from the cast's start until it ends.
frame:RegisterUnitEvent("UNIT_SPELLCAST_START", "player")
frame:RegisterUnitEvent("UNIT_SPELLCAST_STOP", "player")
frame:RegisterUnitEvent("UNIT_SPELLCAST_FAILED", "player")
frame:RegisterUnitEvent("UNIT_SPELLCAST_INTERRUPTED", "player")
-- Channels: their real start and end, pushback and being cut short (see channel.begin).
frame:RegisterUnitEvent("UNIT_SPELLCAST_CHANNEL_START", "player")
frame:RegisterUnitEvent("UNIT_SPELLCAST_CHANNEL_UPDATE", "player")
frame:RegisterUnitEvent("UNIT_SPELLCAST_CHANNEL_STOP", "player")
frame:RegisterUnitEvent("UNIT_POWER_FREQUENT", "player")   -- keeps a recent combo point reading as backup
frame:RegisterEvent("UNIT_COMBAT")
-- The target's auras are secret in combat, but the event itself still fires when one changes: that's what tells the
-- addon an armed trap has fired, one tick interval before its first readable damage tick (see startTrapPreview).
frame:RegisterUnitEvent("UNIT_AURA", "target")
frame:RegisterEvent("NAME_PLATE_UNIT_ADDED")   -- plate tokens stand in for secret GUIDs (see plateTokenFor)
frame:RegisterEvent("NAME_PLATE_UNIT_REMOVED")
-- Never register COMBAT_LOG_EVENT_UNFILTERED: Forever forbids it and shows a "blocked" popup.

frame:SetScript("OnEvent", function(self, event, ...)
    if event == "ADDON_LOADED" then
        if ... ~= ADDON_NAME then return end
        DoesItDieDB = DoesItDieDB or {}
        db = DoesItDieDB
        if db.version ~= DB_VERSION then
            db.ticks, db.intervals, db.version = nil, nil, DB_VERSION
        end
        db.ticks = db.ticks or {}
        db.overThousandChecked = db.overThousandChecked or {} -- see forgetPreFixLearning
        db.immune = db.immune or {} -- see IMMUNE_DROPS
        db.log = db.log or {}
        applyDefaults()
        ns.db = db
        ns.display.setDb(db)
        trace("===== session start =====")
        local added = ns.locale.addClientNames(NAME_TABLES, function(spellID)
            local name = C_Spell and C_Spell.GetSpellName and C_Spell.GetSpellName(spellID)
            if name and not isSecret(name) and type(name) == "string" then return name end
        end)
        if #added > 0 then trace("NAMES from this client: " .. table.concat(added, ", ")) end
        local ok, err = pcall(ns.registerOptions)
        if not ok then
            trace("Options panel registration failed: " .. tostring(err))
            print(T("Couldn't create the options panel; slash commands still work (/did help)."))
        end
        if not ns.display.attach() then print(T("Target portrait not found; kill icon shown beside the target frame.")) end
        self:UnregisterEvent("ADDON_LOADED")

    elseif not db then
        return

    elseif event == "PLAYER_ENTERING_WORLD" then
        ns.display.attach()

    elseif event == "PLAYER_TARGET_CHANGED" then
        dotsByTarget.target = nil -- only used when the target's GUID is secret
        ampsByTarget.target = nil
        DEATH_MARK.marks.target = nil
        resetComboCount() -- combo points belong to the target they were built on
        dropCastInProgress("target changed")
        ns.display.forgetTracedDamage()
        ns.display.attach() -- custom frames may only exist (or be rebuilt) by now
        trace("TARGET changed to " .. (unitKey("target") or "none"))
        ns.refresh()

    elseif event == "UNIT_SPELLCAST_SENT" then
        local _, targetName, castGUID, spellID = ...
        onCastSent(spellID, castGUID, targetName)

    elseif event == "UNIT_POWER_FREQUENT" then
        local _, powerType = ...
        if not isSecret(powerType) and powerType == "COMBO_POINTS" then rememberComboPoints() end

    elseif event == "UNIT_SPELLCAST_START" then
        local _, castGUID, spellID = ...
        if onCastStart(castGUID, spellID) then ns.refresh() end

    elseif event == "UNIT_SPELLCAST_STOP" or event == "UNIT_SPELLCAST_FAILED"
        or event == "UNIT_SPELLCAST_INTERRUPTED" then
        local _, castGUID, spellID = ...
        if onCastEnded(event, castGUID, spellID) then ns.refresh() end

    elseif event == "UNIT_SPELLCAST_CHANNEL_START" then
        local _, _, spellID = ...
        if channel.onStart(spellID) then ns.refresh() end

    elseif event == "UNIT_SPELLCAST_CHANNEL_UPDATE" then
        if channel.onUpdate() then ns.refresh() end

    elseif event == "UNIT_SPELLCAST_CHANNEL_STOP" then
        if channel.onStop() then ns.refresh() end

    elseif event == "UNIT_SPELLCAST_SUCCEEDED" then
        local _, castGUID, spellID = ...
        onCastSucceeded(castGUID, spellID)
        local appliedTo, waiting = onPlayerCast(spellID, castGUID)
        ns.refresh()
        -- A DoT waiting for its first tick isn't drawn yet; it flashes when that tick lands instead.
        if appliedTo and not waiting and appliedTo == unitKey("target") then ns.playFlash() end

    elseif event == "NAME_PLATE_UNIT_ADDED" or event == "NAME_PLATE_UNIT_REMOVED" then
        -- A plate token goes to the next mob that gets a plate: DoTs keyed by it belonged to the old one.
        local token = ...
        if type(token) == "string" and not isSecret(token) then
            local plateKey = "plate:" .. token
            ampsByTarget[plateKey] = nil
            DEATH_MARK.marks[plateKey] = nil
            if dotsByTarget[plateKey] then
                dotsByTarget[plateKey] = nil
                trace("PLATE " .. token .. (event == "NAME_PLATE_UNIT_REMOVED" and " removed" or " reused")
                    .. ": its DoTs were for the mob it showed before")
                ns.refresh()
            end
        end

    elseif event == "UNIT_AURA" then
        startTrapPreview()

    elseif event == "UNIT_COMBAT" then
        local revealed = onUnitCombat(...)
        if revealed and revealed == unitKey("target") then
            ns.refresh()
            ns.playFlash()
        end
    end
end)

-- Idle sleep (issue #78, measured by knockatnight: a third of all addon time while nothing was drawn). The update
-- loops here and in Display, Nameplates, Focus and Execute (each registered with ns.addDriver) run 10 times a second.
-- With nothing to show for IDLE_GRACE seconds (no combat, target, focus, DoTs, amplifiers, cast, channel, trap,
-- combo check, party DoTs or options preview), their frames are hidden, which stops OnUpdate; hidden frames still
-- get events, so the tracking goes on. An event that leaves something to show (idle.check after each event of the
-- main and pet frames), the options preview, a party message or a /did command (6 s, the tests run 5) wakes them.
-- While asleep, Execute's icon beside low-health plates isn't updated (it comes back with a target or combat).
local IDLE_GRACE = 2
local idle = { drivers = {}, asleep = false, busyAt = 0, awakeUntil = 0 }
ns.idle = idle -- for the tests

function ns.addDriver(driverFrame)
    idle.drivers[#idle.drivers + 1] = driverFrame
    if idle.asleep then driverFrame:Hide() end
end

-- Shows the loops again; `seconds` keeps them awake at least that long.
function ns.wake(seconds)
    local now = GetTime()
    idle.busyAt = now
    if seconds then idle.awakeUntil = math.max(idle.awakeUntil, now + seconds) end
    if not idle.asleep then return end
    idle.asleep = false
    for _, driverFrame in ipairs(idle.drivers) do driverFrame:Show() end
    trace("IDLE awake")
end

local function readableTrue(fn, ...)
    local ok, value = pcall(fn, ...)
    return ok and not isSecret(value) and value == true
end

-- Why the loops must keep running (a reason, for the log and /did party-style checks), or nil.
function idle.somethingToShow(now)
    if not db then return "loading" end
    if ns.previewing then return "options preview" end
    -- Each only while it can still matter: some are cleared lazily, and a stale one mustn't keep the loops up.
    if castInProgress or comboCheck then return "a cast" end
    if lastAmpCast and now - lastAmpCast.at < 2 then return "a cast" end
    if armedTrap and now < armedTrap.expiresAt + armedTrap.interval + TICK_MATCH_WINDOW then return "a trap" end
    if trapPreview and now < trapPreview.dot.expiresAt then return "a trap" end
    if channel.dot and now < channel.dot.expiresAt then return "a channel" end
    local pending, recent = channel.pending, channel.recent
    if (pending and now - pending.at <= CHANNEL_MATCH_SECONDS) or (recent and now - recent.at <= CHANNEL_MATCH_SECONDS) then
        return "a channel"
    end
    if readableTrue(UnitAffectingCombat, "player") then return "combat" end
    if readableTrue(UnitExists, "target") then return "a target" end
    if readableTrue(UnitExists, "focus") then return "a focus" end
    for _, dots in pairs(dotsByTarget) do
        if next(dots) then return "DoTs" end
    end
    for _, amps in pairs(ampsByTarget) do
        for _, amp in pairs(amps) do
            if amp.expiresAt > now then return "a damage bonus" end
        end
    end
    for _, mark in pairs(DEATH_MARK.marks) do
        if mark.expiresAt > now then return "Death Mark" end
    end
    -- Party DoTs still running: a sender's table stays (maybe empty) after their mobs are dropped, and expired
    -- mobs are only dropped when a display looks at them, so check the times themselves.
    local remote = ns.party and ns.party.remote
    if remote then
        for _, mobs in pairs(remote) do
            for _, dots in pairs(mobs) do
                for _, d in ipairs(dots) do
                    if d.expiresAt > now then return "party DoTs" end
                end
            end
        end
    end
end

-- After an event: wake the loops when it left something to show.
function idle.check()
    if idle.asleep and idle.somethingToShow(GetTime()) then ns.wake() end
end

-- From the main loop, after a refresh: sleep once nothing has been there to show for IDLE_GRACE seconds.
function idle.tick(now)
    if idle.somethingToShow(now) then
        idle.busyAt = now
    elseif now - idle.busyAt >= IDLE_GRACE and now >= idle.awakeUntil then
        idle.asleep = true
        for _, driverFrame in ipairs(idle.drivers) do driverFrame:Hide() end
        trace("IDLE asleep: nothing to show")
    end
end

do
    -- Its own frame, not the event frame: hiding it must not stop anything else.
    local driver = CreateFrame("Frame")
    local sinceUpdate = 0
    driver:SetScript("OnUpdate", function(_, elapsed)
        if db then ns.display.animate(elapsed) end
        sinceUpdate = sinceUpdate + elapsed
        if sinceUpdate < UPDATE_INTERVAL or not db then return end
        sinceUpdate = 0
        ns.refresh()
        idle.tick(GetTime())
    end)
    ns.addDriver(driver)
    for _, eventFrame in ipairs({ frame, petCastFrame }) do
        local handler = eventFrame:GetScript("OnEvent")
        eventFrame:SetScript("OnEvent", function(...)
            handler(...)
            idle.check()
        end)
    end
end

-- After combat: read this combat's per-spell totals from the damage meter and learn tick sizes from them. The
-- totals can take a few seconds to show up and stop being secret, so it tries again for a while ("wait"). Every
-- table is checked before it's read (a row can be secret or off limits), all under one pcall: an error here would
-- otherwise come back after every combat.
local METER_TRIES, METER_RETRY_SECONDS = 20, 0.5

local function readableTable(v)
    if isSecret(v) or type(v) ~= "table" then return false end
    if type(canaccesstable) ~= "function" then return true end
    local ok, allowed = pcall(canaccesstable, v)
    return ok and allowed == true
end

local function meterSpellsNow()
    local DM = C_DamageMeter
    if type(DM) ~= "table" or type(DM.GetCombatSessionSourceFromType) ~= "function" then return nil, "no damage meter" end
    if type(DM.IsDamageMeterAvailable) == "function" then
        local okAvailable, available = pcall(DM.IsDamageMeterAvailable)
        if okAvailable and available == false then return nil, "switched off" end
    end
    local dmgType = Enum and Enum.DamageMeterType and Enum.DamageMeterType.DamageDone or 0
    local current = Enum and Enum.DamageMeterSessionType and Enum.DamageMeterSessionType.Current or 1
    local ok, spells, why = pcall(function()
        local src = DM.GetCombatSessionSourceFromType(current, dmgType, UnitGUID("player"))
        if not readableTable(src) or not readableTable(src.combatSpells) then return nil, "wait" end
        local list = src.combatSpells
        local n = #list
        if isSecret(n) or type(n) ~= "number" or n == 0 then return nil, "wait" end
        local rows = {}
        for i = 1, n do
            local sp = list[i]
            if readableTable(sp) then
                if isSecret(sp.totalAmount) or isSecret(sp.spellID) then return nil, "wait" end
                rows[#rows + 1] = { spellID = sp.spellID, totalAmount = sp.totalAmount }
            end
        end
        return rows
    end)
    if not ok then return nil, "unreadable" end
    return spells, why
end
ns.readDamageMeter = meterSpellsNow -- Execute.lua learns its hit sizes from the same totals

local function learnAfterCombat(counted, triesLeft)
    if InCombatLockdown() then
        trace("LEARN skipped: a new fight started before the damage meter could be read")
        return
    end
    local spells, why = meterSpellsNow()
    if not spells and why == "wait" and triesLeft > 0 then
        C_Timer.After(METER_RETRY_SECONDS, function() learnAfterCombat(counted, triesLeft - 1) end)
        return
    end
    if not spells then
        trace("LEARN skipped: damage meter " .. (why == "wait" and "still empty or hidden" or tostring(why)))
        return
    end
    learnFromMeter(spells, counted)
end

local meterFrame = CreateFrame("Frame")
meterFrame:RegisterEvent("PLAYER_REGEN_ENABLED")
meterFrame:SetScript("OnEvent", function()
    local counted = takeCombatTally()
    if not db or next(counted.keys) == nil then return end
    C_Timer.After(METER_RETRY_SECONDS, function() learnAfterCombat(counted, METER_TRIES) end)
end)

---------------------------------------------------------------------------
-- Slash commands
---------------------------------------------------------------------------

SLASH_DOESITDIE1 = "/did"
SLASH_DOESITDIE2 = "/doesitdie"
SlashCmdList.DOESITDIE = function(msg)
    ns.wake(6) -- tests (/did skull, exec, plates, procs test) run 5 s
    local cmd = strlower(strtrim(msg or ""))
    local procsArg = cmd:match("^procs%s*(.*)$")
    if procsArg and ns.procs then
        ns.procs.command(procsArg)
    elseif cmd == "" or cmd == "options" or cmd == "config" then
        ns.openOptions()
    elseif cmd == "line" then
        db.showMarkers = not db.showMarkers
        if db.showMarkers and not ns.display.hasHealthBar() then
            print(T("Target frame health bar not found; health bar markers unavailable."))
        else
            print(db.showMarkers and T("Health bar markers ON.") or T("Health bar markers OFF."))
        end
    elseif cmd == "plates" then
        ns.probeNameplates()
    elseif cmd == "exec" then
        ns.executeCommand()
    elseif cmd == "skull" then
        ns.display.testSkull(5)
        print(T("Kill icon test for 5 seconds: one icon ON the portrait (the real one) and one ABOVE it (plain test)."))
    elseif cmd == "debug" then
        db.debug = not db.debug
        print(db.debug and T("Debug ON.") or T("Debug OFF."))
    elseif cmd == "reset" then
        ns.resetLearnedTicks()
    elseif cmd == "ticks" then
        ns.toggleTickViewer()
    elseif cmd == "party" then
        if ns.party then ns.party.status() end
    elseif cmd == "talents" then
        TALENT.status()
    else
        for _, line in ipairs({
            "The kill icon on the target's portrait means your DoTs will kill it.",
            "/did - open the options window",
            "/did line - toggle health bar markers on/off",
            "/did skull - show the kill icon for 5 seconds to check its position",
            "/did plates - check what the addon can reach on visible nameplates (logged)",
            "/did exec - show the execute icon for 5 seconds and what its hit is estimated at",
            "/did debug - toggle echoing the trace log (casts, ticks, estimates) to chat",
            "/did ticks - show learned tick sizes",
            "/did reset - forget learned tick sizes",
            "/did talents - which talent ranks are counted, and where they were read (logged)",
            "/did party - party DoTs: who's sharing and whether their DoTs match your target (logged)",
            "/did procs - procs and poisons: what's drawn (/did procs test draws one of your own DoTs that way)",
        }) do print(T(line)) end
    end
end
