# DoesItDie

A World of Warcraft: **Forever** addon (released from `v*` tags; see `.github/workflows/release.yml`). It tracks
the player's damage-over-time spells on the current target (and on enemy nameplates) and shows whether they will
finish it off:

- a **damage marker** on the target frame's health bar, covering the damage the DoTs still have to deal
  (if the green health ends inside it, the target dies), and
- a **kill icon** on the target's portrait when the DoTs are lethal (skull, X, checkmark or sunglasses; the
  code still calls it the "skull").

Both are styled from the addon's own options window (`/did`), which has a live preview: while it's open, the
real marker and icon are attached to a mock target frame inside it and fed the preview's plain numbers. The project folder is still called `WillItDie` (the addon's
original name); everything inside the addon is `DoesItDie`.

## Why it's built the way it is: Forever's addon restrictions

Forever runs on the modern (Midnight-era) client, so many combat values are **secret** to addon code: they can
be displayed but not compared or used in math. Verified in-game on the 1.60.1 beta:

| Hidden in combat (secret or erroring) | Readable |
|---|---|
| Target health / max health (even out of combat) | Your own casts (`UNIT_SPELLCAST_SUCCEEDED/SENT`) |
| Your spell power and attack power | Spell descriptions (`C_Spell.GetSpellDescription`) |
| Auras on the target (reading them errors) | `UNIT_COMBAT` damage amounts, school, crit flag, dodge/miss/etc. |
| Combo points | Enemy GUIDs |
| Some Blizzard frames' strata/level | Your stats **out** of combat |
| `UNIT_COMBAT` damage **amounts** in combat (since 2026-11, issue #26) | `UNIT_COMBAT` action and school |
| | Damage meter per-spell totals (`C_DamageMeter`) after combat |
| Party members' casts (instants fire nothing; cast-time spells' ID, name and GUID are secret) | Addon messages (`C_ChatInfo.SendAddonMessage`) in combat, open world and dungeons; refused during boss encounters |
| Mob GUIDs, `UnitIsUnit` and raid marks in **dungeons** | Mob GUIDs in the open world (they match across clients) |

Registering `COMBAT_LOG_EVENT_UNFILTERED` is forbidden: it raises a "blocked action" popup even under `pcall`.

Midnight's curve APIs exist (`C_CurveUtil.CreateCurve/CreateColorCurve`, `Enum.LuaCurveType.Step`), but
`curve:Evaluate(secret)` errors from addon code ("Secret values are only allowed during untainted execution"),
even out of combat. Secret values only reach a curve through Blizzard functions such as
`UnitHealthPercent(unit, false, curve)`, which fits a fixed percent (execute range) but not the kill icon: its
threshold, damage / max health, can't be computed. Tested with `/did exec` icon C on 2026-09-24.

Consequences for the design:

- **The addon never computes "will it die" itself.** It feeds secret values straight into `StatusBar` widgets,
  which *can* use them. The marker is a StatusBar with max = the target's max health and value = remaining DoT
  damage. The skull is a 10,000px StatusBar (max = current health, value = remaining damage) inside a small
  clipping frame on the portrait: the skull rides the end of the fill and only becomes visible when the fill
  reaches 100%, i.e. when damage ≥ health.
- **DoT damage is estimated from events, not auras.** On cast, the spell description gives damage, school and
  duration. Once ticks land, `UNIT_COMBAT` damage on the target is matched to DoTs by school, timing and size,
  and the observed tick size replaces the description's number (descriptions leave out spell/attack power).

## Layout

| Path | What |
|---|---|
| `DoesItDie/DoesItDie.lua` | The addon's core, in sections: constants and tables, helpers, description parsing, DoT tracking (combo points, cast outcomes, tick matching), settings and what `Options.lua` needs (`ns.*`), events, slash commands. Reaches the display through `ns.display`, `ns.refresh`, `ns.playFlash` (runtime only: it loads first) and hands it the tracking through `ns.tracking` |
| `DoesItDie/Display.lua` | The target frame display: the marker on the health bar, the kill icon on the portrait, their look lists, animations, layering, attaching to Blizzard's, a custom or the options preview's frame, and `refresh`. Layering: above the highest shown frame under the target frame; on Blizzard's target frame never below MEDIUM/1000 (`blizzardFloor`: v0.10.0 stopped counting Edit Mode's hidden MEDIUM/1000 frame, the walk then landed in LOW and the marker didn't show for players; v0.9.4 had that floor by accident), hidden while the world map is open (`coveredByWorldMap`, it shares MEDIUM). Focus.lua does the same for Blizzard's focus frame. The marker fills from the bar's left end, or the right (`targetFillDirection`, Advanced tab: auto follows the attached bar's `GetReverseFill()`, as on nameplates and focus; EllesmereUI can reverse its target frame, CurseForge request 2026-12-01): `setFillDirection` mirrors the segments, dividers, spark, gradient and shine; untested in-game. Procs' strips still assume left to right, there and on plates. Loaded right after `DoesItDie.lua`; gets `db` on ADDON_LOADED (`ns.display.setDb`) |
| `DoesItDie/Options.lua` | The options window: live preview with a mock target frame, tabs (Kill icon, Execute, Marker, Effects, Text, Nameplates, Focus, Advanced: one row in English, `layoutTabs` wraps longer translations to a second; each a scrolling page, `addScrollPage`: its scrollbar only shows when the rows don't fit, as on Nameplates and Focus; the wheel scrolls it even over sliders), presets, hand-built controls; a search box in the title bar (`applySearch`: rows whose label, tooltip or choice names, in the window language or English, hold every typed word move to a results page under their tab's name, and back when it's cleared; untested in-game); the learned tick sizes viewer (Advanced > View, `/did ticks`: per spell its icon, rank, learned vs tooltip tick, hover tooltip, shift-click link, forget); plus a small page in Options > AddOns that opens it. Shares data with `DoesItDie.lua` through the addon namespace (`local _, ns = ...`) |
| `DoesItDie/Frames.lua` | Custom target frame (options' Advanced tab): attach the marker and kill icon to another addon's target frame instead of Blizzard's (which unit frame replacements hide). Settings hold frame paths (`GlobalName.key.key`); a Pick mode highlights and takes the frame under the mouse. The marker only needs the bar's rectangle, so the bar must fill sideways (`targetFillDirection` for right to left) and be exactly the fill area. With the setting empty (or its path not found), a known replacement target frame is used before Blizzard's: EllesmereUI's (`EllesmereUIUnitFrames_Target.Health`, which only exists while EllesmereUI draws the target frame; `ns.knownTargetFrame`), with the kill icon on its `.Portrait` when that's shown (EllesmereUI hides the portrait's backdrop when portraits are off), else on the bar. BetterBlizzFrames' bigger health bars are its own unnamed bar over Blizzard's (alpha 0, old size): `ns.betterBlizzHealthBar` asks `BBF.HealthBar(frame)` for it, on target and focus (from its source, `shared/healthbarMirror.lua`; untested in-game); the target's bar is rechecked once a second since BBF can switch without a target change. When the attached frame (custom or Blizzard's) isn't visible, the display hides. Typed EllesmereUI path verified in-game by users |
| `DoesItDie/Nameplates.lua` | The marker and a small kill icon on every enemy nameplate with your DoTs (per-plate widgets parented to Blizzard's recycled plate frames, fed via `ns.dotBreakdownForUnit`; with EllesmereUI's nameplates, parented to its own pooled plate frame instead, found in `EllesmereNameplates_NS.plates[unit]`, in its health bar's strata since it flattens the plate's render layers; verified in-game; with Platynator's, anchored to its health widget's bar (its displays are found by scanning UIParent's and the plate's children, throttled; only a display anchored to the plate counts, so one still claiming the unit elsewhere can't make the marker float, CurseForge 2026-12-07; `platyForUnit=` in `/did plates` lists each with its anchor and screen rects; from Platynator 554's source, untested in-game) and re-anchored when Platynator reassigns a display, in that bar's strata; Platynator's target display at a fixed place on screen (CurseForge, 2026-12-10: the marker showed on the mob's own plate, not there) gets the target's marker and kill icon a second time (`findPlatyTargetBar`, `updatePlatyTarget`: on the target's plate only, matched by frame, a shown display claiming its token or `target` that's anchored to neither this plate nor another nameplate; widgets on a host of our own; deep scan also looks inside UIParent frames named `Platynator...`; `platyTarget=` in `/did plates`; guessed from the report, not Platynator's source, untested in-game; Execute's and Procs' plate strips don't go there)); with Threat Plates', anchored the same way to `plate.TPFrame.visual.Healthbar` (`.healthbar` in older versions) while `TPFrame.Active`: its plate frame is parented to WorldFrame, not the plate, so the search below can't reach it (`findThreatPlatesBar`, from its source: Backupiseasy/ThreatPlates `Nameplate.lua`, `Elements/Healthbar.lua`); with Plater's, anchored to `plate.unitFramePlater.healthBar` while `PlaterOnScreen` and parented to that unit frame (`findPlaterBar`: with its default `use_ui_parent` the unit frame is parented to UIParent, so the search can't reach it either; from Plater v664's source; in game 2026-12-09, `/did plates` first showed the search finding nothing, `kill icon only`, then widgets on Blizzard's plate were drawn under Plater's bar whatever their strata and level; on its unit frame, verified in game the same day: markers on two mobs' Plater bars); with any other nameplate addon that hides Blizzard's bar (Plater, KUI, ...), an automatic search finds a shown StatusBar under a field named like `health` among the frames inside the plate (`searchHealthBar`: breadth-first through frames inside the plate and plain tables up to 200 entries; Blizzard's UnitFrame skipped; each field checked under its own pcall, since framework objects can throw when read and one used to abort the whole search; cached per plate and searched again at most once a second); the Advanced tab's Nameplate health bar (`customPlateHealthBar`, keys from the plate) overrides it. The marker fills from the bar's left end, or from the right (`plateFillDirection`, `focusFillDirection`: auto follows the bar's `GetReverseFill()`) for bars that drain to the right; untested in-game. When nothing is found and Blizzard's bar is hidden, only the kill icon is drawn beside the plate (as before v0.7.0; a marker there would float). Threat Plates untested in-game, with their own look settings (`plate*`, since enemy plates are red) and a mock plate in the options preview; plus the `/did plates` probe. Probe verified plates are reachable and anchorable in the open world, in and out of combat; markers work in dungeons too (mobs keyed by plate, see How the tracking works) |
| `DoesItDie/Focus.lua` | The marker (and kill icon) on the focus frame's health bar for your DoTs on the focused mob, using the nameplate widgets (`ns.barMarker` from `Nameplates.lua`, its host pinned so the plate refresh leaves it alone) in its own look: the Focus tab's `focus*` settings, read through a view mapping the widgets' `plate*` keys (`FOCUS_KEYS`). The options preview has a mock focus frame (`ns.setFocusPreview`). Bar: the Advanced tab's custom path, else EllesmereUI's focus frame (`ns.knownFocusFrame`), else Blizzard's. `[@focus]` casts go on the focus: `UNIT_SPELLCAST_SENT` names the target, matched against the focus's name (`sentTargetKey` in `DoesItDie.lua`; a same-named target wins). From toughnuts99's patch (issue #12). Verified in-game on Blizzard's focus frame, including the layering (its art sits far above the bar, so the widgets go above the frame's top strata/level, rechecked once a second) |
| `DoesItDie/Execute.lua` | Execute kill icon: the player's execute ability or finisher (Execute, Hammer of Wrath, Shadow Word: Death, Shadowburn, Ferocious Bite, Eviscerate; `EXECUTES`, by class; of every known rank found by its Classic IDs, by name and in the spellbook, the one whose tooltip hits hardest at 5 points, since Forever renumbers some ranks: with Bite rank 3 learned, the ID list alone found rank 1, log 2026-11-23; looked for again every 3 s while none is found, and `EXEC no ability watched` says why) shown above the kill icon's anchor (`ns.display.killIconAnchor`) when its hit would kill, with the kill icon's clipped-StatusBar trick (max = target health, value = estimated hit). The hit errs low: the tooltip's low end (`parseHit`; other languages: first number, percentages left out), plus Execute's extra rage when `UnitPower` is readable, times a ratio learned after each combat from the damage meter (`ns.readDamageMeter`): the spell's total over the casts that succeeded vs the tooltip's average (`db.execRatios[spellID]`, blended, capped at 10 casts; with nothing learned yet the tooltip counts as 3 casts, `LEARN_PRIOR_WEIGHT`, so one fight can't move it far). Crits are taken out cast by cast: `UNIT_COMBAT`'s CRITICAL flag stays readable when the amount is hidden, so 0.4 s after each cast (`OUTCOME_DELAY`) the Physical (or the spell's school) `WOUND` on the target nearest its cast event (`critOfCastAt`, 0.25 s before to 0.4 s after; glancing blows left out) says whether it crit, and it counts at its crit size (spells 1.5x, melee 2x) or its normal one. A combat with a cast whose hit wasn't clear (none seen, or a hit with the other flag within 0.1 s of as close, a white swing in the same instant) isn't learned from; only a cast still unresolved when learning runs (or a projectile such as Hammer of Wrath, `projectile = true`, still in flight with no hit seen yet at `OUTCOME_DELAY`) falls back on the crit chance read out of combat. The crit chance for every cast made each fight's reading swing with its luck (log 2026-12-18: six Bites without a crit read 0.80-0.89x, the icon later after each fight). At the same moment a finisher sent with 2+ read points that still has them (checked via `apiComboPoints`, preferring readable `GetComboPoints` over `UnitPower`) missed (dodged, parried: Forever keeps a missed finisher's points, seen in game) and is taken out of the tally (log 2026-12-18: a dodged Bite had read 0.41x). Ratios learned before this are forgotten once (`LEARN_VERSION`, `db.execLearnVersion`). Finishers take their per-point table's row for the current combo points (`ns.currentComboPoints` in `DoesItDie.lua`: read, else counted; unknown = 1 point, a read 0 hides it). Execute and Ferocious Bite add the extra rage/energy their tooltips convert when `UnitPower` reads it; Forever hides it in combat (energy seen in game 2026-12-18), so the estimate and the learning both count none, and the ratio takes in what's usually spent (a cast at exactly the cost can run a little high). Skipping those combats instead had left Bite never learned. A spell isn't learned from a combat where (finishers) the combo points were only counted at a cast (an undercount, e.g. Primal Fury, would learn too high). The hit is multiplied by the talents and our debuffs that raise it right now (`ns.tracking.hitFactor`: Rend and Tear for Bite, Improved Kidney Shot for Eviscerate, Death Wish for Execute, Shadow and Flame for Shadowburn; see Talents under How the tracking works). Hidden when `C_Spell.IsSpellUsable` plainly says no (above 20%, no rage). Also beside every enemy nameplate's health bar it would kill (`execPlates`, `execPlateSize`; right by default, `execPlatePosition` (right, left, above; the plate kill icon's list) and `execPlateOffsetX/Y`, since Plater drew over its right; bar and host from `Nameplates.lua`'s `findHealthBar` via `ns.plateHealthBar`, max = that mob's health): finishers only on the target's plate (matched by frame, `GetNamePlateForUnit("target")`, since `UnitIsUnit` is secret in dungeons), and the usable check only there (Execute's 20% can't be checked for other mobs). Shown always in the options preview (target and mock plate) and for 5 s by `/did exec` (which prints the estimate). Replaced the 20% execute range probe (its curve findings are above). Learning seen in game for Ferocious Bite (2026-12-18, druid): energy unreadable in combat, a dodged Bite keeping its points, the Bite's own hit arriving with its cast event (`+0.00`, a white swing at `-0.06`), readable no-crit flags; a crit Bite read by this code not seen yet. Rest unverified in-game |
| `DoesItDie/Locale.lua` | Other client languages: a registry (`ns.locale.register`) that each language file joins with its own description patterns (`parseDot`, `isFinisher`, `comboPointsAwarded`) and English name -> local names for the name-keyed tables (`NAME_TABLES` in `DoesItDie.lua`). English patterns always run first, unchanged; descriptions they don't read go to every language in turn, whatever `GetLocale()` says (one language's patterns can't match another's text). At load the tables also get the names the client reports for known spell IDs (`L.SPELL_IDS`), in any language. Unread non-English descriptions are logged once per spell (`NOT READ`). Also the addon's own text: `T("English text")` returns it in the window language (`uiLanguage` setting, Advanced > Window language: auto = `GetLocale()`, applies after `/reload`) from that language's `strings` table, else English. `python tools/test_load.py --dump-strings FILE` writes every key as a table to fill in. Covers the options window, tick viewer, `/did help` and the chat messages (PR #23); the probes are English only |
| `DoesItDie/Locale_deDE.lua`, `Locale_esES.lua`, `Locale_frFR.lua`, `Locale_koKR.lua`, `Locale_ptBR.lua`, `Locale_zhCN.lua`, `Locale_ruRU.lua` | German (PR #2), Spanish (ported from PR #6), French (ported from PR #11; non-breaking spaces fixed in PR #15), Korean (issue #18), Brazilian Portuguese (issue #19), Chinese (issue #20) and Russian (options window text from PR #33). Korean, Portuguese, Chinese and Russian are from Forever's own tooltips via Wowhead's tooltip API: `https://nether.wowhead.com/forever/tooltip/spell/<id>?locale=N` (1 Korean, 4 Simplified Chinese, 7 Russian, 8 Portuguese). Russian: Wowhead prints "е" where the client may print "ё" (приём, тёмной), so the patterns accept both; bleeds are worded as lost health ("теряет ... здоровья за N сек."), only read with "теряет" so heals never are. Wowhead has no Traditional Chinese for Forever, but zhTW's text is zhCN's wording in traditional characters (issue #20's log), so `Locale_zhCN.lua` turns traditional characters into simplified ones first and reads both. Some Chinese tooltips name no school (Corruption, Pyroblast, Fireball's DoT part): `SCHOOL_BY_NAME`. German is Classic Era wording; Spanish and French are Forever's (Wowhead). None verified on a non-English client yet. German also has the options window's text (`STRINGS`); Spanish and French are still English there |
| `DoesItDie/Party.lua` | Party DoTs (issue #25), behind the Marker tab's `partyDots` option (off by default; `partyDotColor`). Other players' casts can't be read (instants fire no event for party units; cast-time spells fire with secret spell ID, name and GUID), so each copy sends its own DoTs: every 0.2s it compares `ns.tracking.ownDots()` per mob with what it last sent and sends `M;1;<guid>;spellID:school:damage:nextTickIn:ticksLeft:interval,...` on a change, every 6s unchanged, and once empty when the mob's DoTs are gone. Times go as seconds from now and the receiver anchors them to its own clock; the damage steps down per tick from there. Received DoTs join `dotBreakdown`'s list (`party.addRemote`) with `remote = true` and `sender`, so the marker, skull, nameplates, focus and API include them; `Display.lua` colors them `partyDotColor`. Received only on group channels (PARTY, RAID, INSTANCE_CHAT) from group members. Sending: open world only (`IsInInstance`: dungeons make mob GUIDs, `UnitIsUnit` and raid marks secret, so mobs can't be matched across clients), not during `IsEncounterInProgress` (sends there return 11), only after a hello (`H;1;q`, retried every 20s until someone answers `H;1;a`), through a token bucket (6, refilling 1/s): result 3 (throttled; the client allows a burst of about 10) backs off 1s, other errors pause 5s. Messages over 255 bytes would be cut silently, so encode drops DoTs to fit. Peers and their DoTs are dropped when they leave the group. Mob GUIDs can differ between clients (CurseForge, jordo0, 2026-12-02: "MOB iD as something different for each party member", maybe layering), so each copy also sends `T;1;<guid>` when its target changes (before its `M` messages; older versions drop the unknown kind): the receiver reads that member's target itself (`party1target`) and, once the sender has kept it 1.5 s (`TARGET_SETTLE`) with no newer `T` and no `UNIT_TARGET` for them, maps their GUID to its own key (`aliases`, `PARTY alias` in the log) when no unit it can see (target, focus, mouseover, soft enemy, nameplates) carries their GUID and both have the same NPC ID; kept across recasts, forgotten after 5 min unused or when they leave. `/did party` (`party.statusLines`) prints and logs whether it's sending and why not, who answered, message counts and refusals, and per member whether their DoTs land on your target (same ID or matched by their target) or their mob IDs and target. Probe results (2026-11-15, Forever 1.60.1, open world and dungeon) are in issue #25. Untested with two players in-game |
| `DoesItDie/Procs.lua` | Procs and poisons (issue #49; Marker tab `nativeProcs`, off by default, experimental): DoTs no cast announces, drawn by Blizzard's AuraContainer (`CustomAuraContainerTemplate`, loads `Blizzard_AuraContainer`). One `HARMFUL\|PLAYER` slot per spec (`SPECS`: Deadly Poison, stacked; Explosive Trap; Flamestrike's burn; Devouring Plague spread by Devouring Contagion, `stepAside` where the tracking has its own; Classic debuff IDs, unverified on Forever), on the target frame's bar (`ns.display.healthBar`, in the marker's layer, `ns.display.layer`) and every enemy plate's (`ns.plateHealthBar`). The game shows each slot only while that debuff of yours is up and drains its duration bar (and stack bar) itself; Lua never reads it. Layout: a plain StatusBar fill (max health, value = `dotBreakdownForUnit`'s total) where the strip starts; another, value = the spec's whole damage (x5 stacks for stacked ones, scaled back by the stack bar), where it ends; the next spec starts after this one's whole size. Drawn like one of the marker's per-DoT segments (full height, the marker's fill texture, color mode, opacity and outline; `plate*` keys on plates), hosts made again when those settings change. A kill icon on each strip's end in a clip from the green's end: only position, so the portrait icon, number, execute, party sync and API don't include procs. Size: the DoT part of the rank's tooltip (`parseDotPart`, English only; rank = last cast/coated, `db.procRanks`, else highest known; poisons only after a coating). `/did procs` status, `/did procs test` adds one of your own DoTs as a spec (counted twice) to try it on any class. Probe findings (`/did native`, removed; in-game 2026-11-23, druid): slots draw on target frame and plates in and out of combat, plate containers can be made in combat; nothing reads back (values secret, `HookScript` refused, child `OnUpdate` never runs, regions unmeasurable, the button forbidden in combat); `UNIT_AURA` payload readable out of combat only; a frame anchored to a region inside another slot's button never shows, so strips are placed from plain StatusBars set by our numbers. Untested in-game with a real proc |
| `DoesItDie/API.lua` | Public API for other addons (issue #24), documented for them in `API.md`: the global `DoesItDie` with `GetRemainingDamage(unit)`, `GetDoTs(unit)` (copies of `ns.dotBreakdownForUnit`'s entries) and `RegisterCallback(owner, func)` (`DOTS_CHANGED`, unit: target, focus and nameplates compared after every refresh, only while someone is registered). Loaded last: it wraps `ns.refresh`. Bump `API_VERSION` when it changes incompatibly |
| `DoesItDie/Textures/` | Generated TGAs: patterns (dashes, stripes, spark, shine) and the sunglasses icon |
| `tools/make_textures.py` | Regenerates the textures |
| `tools/scrape_forever_spellbook.py` | Scrapes all nine class spellbooks from foreverchanges.pro into `tools/data/forever_spellbook.json` |
| `tools/test_parse.py` | Runs the addon's real description parser (in Lua, via `lupa`) on hand-written tooltips |
| `tools/test_spellbook.py` | Runs every scraped Forever damage tooltip through the parser and compares with a reviewed snapshot (`tools/data/spellbook_expected.json`) |
| `tools/test_tracking.py` | Plays scripted fights through the real tracking code with game APIs stubbed: tick matching, dodges/misses, recasts, combo points, first-tick waiting. Includes replays of real in-game logs |
| `tools/test_display.py` | Loads the real display code (`Display.lua`) with mocked frames and checks the per-DoT segments (running totals, colors, dividers, text breakdown) |
| `tools/test_party.py` | `Party.lua` alone with a fake client: the message format, receiving and the per-tick countdown, hellos and peers, sending (throttle, results 3 and 11, instance/encounter gating, refresh, clearing), `T` messages and GUID aliases (settling, tabbing, visible GUIDs, other NPCs, recasts, leaving), `/did party` |
| `tools/test_load.py` | Smoke test: loads every file in the .toc with a fake WoW environment and drives it like a player (load, `/did`, tabs, presets, controls, Simulate fight, close). Catches runtime errors, not visual ones |
| `tools/test_locale.py` | Runs `tools/test_locale.lua`: every English and German tooltip in `tools/data/locale_cases.lua` through the real parser, English checked against the v0.5.0 parser (`tools/data/upstream_parser_v0.5.0.lua`), plus the language registry |
| `tools/test_locale_fr_es.py` | French (Forever's own tooltips) and Spanish tooltips through the real parser and name tables, English patterns first as in game |
| `tools/test_locale_ko.py`, `test_locale_pt.py`, `test_locale_ru.py`, `test_locale_zh.py` | Forever's Korean, Portuguese, Russian and Chinese tooltips for every tracked and ignored spell (plus heals, poisons, builders) through the real parser and name tables; the Chinese ones again in traditional characters (OpenCC `s2tw`, `pip install opencc-python-reimplemented` to regenerate), plus issue #20's logged zhTW tooltips |
| `WillItDieProbe/` | The original diagnostic addon that established the restrictions above. Not linked into the game any more |

## How the tracking works (high level)

1. **Cast** (`UNIT_SPELLCAST_SUCCEEDED`, player only): parse the description (`parseDot`). Skip ignored spells
   (AoE, channels that aren't single-target damage, Explosive Trap, delayed damage), heals and weapon poisons. Finishers (Rip, Rupture) read the
   per-combo-point table. The DoT goes on the mob that was targeted at `UNIT_SPELLCAST_SENT` (matched by cast
   GUID): players who tab-dot have often changed target by the time an instant's cast event arrives. The send
   event names the cast's target: a name matching the focus, the soft enemy or the mouseover unit (and not the
   target) puts it on that mob, and a friendly hard target never takes a cast (the soft enemy does; `sentTargetKey`).
   With Blizzard's native Mouseover Cast on (`enableMouseoverCast` CVar, its `MOUSEOVERCAST` key held or `NONE`),
   an attackable mouseover mob takes the cast first, unless the cast names another mob: names can't tell
   same-named pack mobs apart (`nativeMouseoverCast`; CVar and binding names from retail, unverified on Forever).
   **Immolation Trap** (`TRAP_DOTS`) only arms on cast: the trap casts the DoT when it springs, with no event for
   the player. The first unmatched Fire hit of a plausible size on any mob, at least one tick after placing and
   within the trap's minute, becomes its tick 1 (`springTrap`). Placing another Fire trap disarms it.
   A `UNIT_AURA` on the target while it's armed previews it there (`startTrapPreview`), dropped when no first tick
   follows. Only within the trap's minute, and once per mob per trap: a pet's debuff (Demoralizing Screech every
   10s) otherwise flashed the trap's damage on the mob being fought.
   **Lacerating Strikes** (`TRIGGERED_DOTS`): the Survival hunter talent makes Mongoose Bite apply its bleed (spell
   1310536, Physical, 21 s, 3 s ticks) without casting it. A Mongoose Bite cast while the talent is read
   (`TALENT.list`, kind `trigger`) puts the bleed on the cast's target, refreshed by the next Bite; a dodged Bite
   leaves none (`lastDotCast`). Its tooltip's "7 damage over 21 sec" is the base, not the 40% of the hit: the
   meter has a row of its own, so the real per-tick size is learned after fights (in-game 2026-12-14: Mongoose
   Bite 147 / Lacerating Strikes 35, 539 / 75); its meter totals are exempt from the "far from the description"
   guard (`BASE_ONLY_DESCRIPTIONS`), since 40% of a Bite is far above the base, and one tick is enough to teach
   it (short kills often land only one). `Mongoose Bite` (`1495`) is in `L.SPELL_IDS` so it works on every client
   language, and untracked casts and bleed-immune creature memory match `onPlayerCast`.
   **Nature's Grasp** (`GRASP`) arms like a trap: the buff, not the player, casts its Entangling Roots on the next
   mob that strikes you in melee. The next Physical WOUND/ABSORB/BLOCK on `"player"` (UNIT_COMBAT) is the trigger:
   the roots show on the target at once (`trapPreview`) and the Nature tick one interval later confirms them there,
   or starts them on the mob that takes it. Nature hits alone never spring it (Wrath, Moonfire). Sized from the
   tooltip's "(Rank N)" Entangling Roots (Classic cast IDs, so it shares learned sizes; else the roots the buff casts,
   else the highest rank by name); breaks like cast roots; the meter learns nothing from it (`combatUntracked`).
   Charges ("next N melee attacks") and the 45 s buff are read from its tooltip. Unverified in-game (2026-12-01).
   **Channels** (Drain Life, Drain Soul, Mind Flay, Arcane Missiles; `channel` in `DoesItDie.lua`): the cast makes a
   DoT as usual, and the player's own `UNIT_SPELLCAST_CHANNEL_START/UPDATE/STOP` follow it. At start,
   `UnitChannelInfo("player")`'s start and end replace the cast's timing and the tooltip's tick count is spread over
   the real length (haste shortens the interval). UPDATE is pushback: the end moves earlier, the ticks keep their
   rhythm and those past the new end stop counting. STOP before the end (moving, interrupt, cancel) ends it there;
   a STOP while `UnitChannelInfo` still reports a channel belongs to the channel the current one replaced (Mind Flay
   recast) and is ignored; so a different channel's START (Drain Life right after Drain Soul) ends the previous one
   itself (`channel.begin`, issue #80). START and SUCCEEDED may come in either order (each waits 1 s for the other). Expiry is the
   channel's end plus how late its ticks land (`channelShift`, from `anchorTick`), so Arcane Missiles' missiles in
   flight still count (`PROJECTILE_DOTS` gives its first tick the travel allowance). Remaining ticks are counted
   without rounding up (`channel.ticksLeft`). Tick rhythm: Drain Life and Arcane Missiles state it, Mind Flay 1 s
   (`KNOWN_TICK_INTERVALS`), Drain Soul the 3 s default (Classic's; unverified on Forever). Starshards stays ignored
   (its rhythm is unknown). Arcane Missiles' "damage each second for N sec" is read in English and Russian only.
   Unverified in-game: the channel events, `UnitChannelInfo` being readable, the event order and Forever's pushback.
   `CHANNEL` log lines show each step.
   **Wrack** (Forever warlock talent, issue #80) is a channel too; its hotfixed tooltip names the duration first
   ("for 6 sec, inflicting 60 Shadow damage every 1 sec", read by `parseDot`). While channeled it makes Corruption,
   Bane of Agony and Siphon Life on its mob tick twice as often (`WRACK_SPEEDS`; seen in-game by zDju: each tick
   during the channel schedules the next half an interval later, the end doesn't move). Those extra ticks aren't
   counted, so the marker runs a little low during Wrack, and a combat where Wrack was on their mob doesn't teach them
   a size from the meter (`wrackDoubt`, `meterSkipReason`; `WRACK` in the log): the meter has the extra ticks and they
   learned high. Wrack is known by its spell ID (1316697, Forever's, from Wowhead) or name (`WRACK.is`: every language's
   name, and the client's own name for the ID via `L.SPELL_IDS`); `WRACK_SPEEDS` also takes `Curse of Agony`, the key
   spell 980's client name (Forever's Bane of Agony) is added under. Only the English tooltip is read by `parseDot`, so
   `WRACK.read` reads it in any language (of its first three numbers that aren't a percentage: smallest the interval,
   largest the tick, the other the duration): before, a non-English Wrack made no DoT and nothing stopped the meter
   learning doubled sizes (German player, CurseForge 2026-12-13). Unverified in game on a non-English client.
   Wrack's own ticks can be confused with the sped-up ones (same school, hidden amounts), so its learned size may err a little.
2. **Combo points** are secret, so they're **counted** from builders ("Awards N combo point"), with dodges and
   misses taken back and resets on finishers and target changes (which also clear the cached reading). When the
   APIs give no number, Blizzard's combo point display is read (`displayedComboPoints`, PR #14; unverified
   in-game), never over a readable API number. If unknown, finishers assume the lowest entry.
3. **Cast outcomes:** a dodge/parry/miss/resist/immune on the cast's mob right after a cast removes that DoT (or
   restores the previous one on a recast). `UNIT_COMBAT` doesn't say which attack was avoided; the first outcome
   right after the cast decides. For spell (non-Physical) DoTs, the pet's melee is the usual culprit: dodges and
   parries are ignored, and a miss/resist not reported in the spell's school makes a new DoT wait for its first
   tick instead of dropping it. (Which school `UNIT_COMBAT` reports for a spell's own miss is unverified; AVOID
   log lines include it.) The exception to "first outcome decides": a DoT with a direct part (Rake) can hit and
   still have its DoT come back IMMUNE (bleed-immune mobs), so an IMMUNE later in the window still drops it.
   Unverified in-game that Forever reports that IMMUNE through `UNIT_COMBAT`.
   Finishers (Rip, Rupture) get a second look, since a white swing missing in that instant looks the same: when
   the combo points were readable at send, they're read again 0.5 s after the drop (`resolveComboCheck`, from
   `housekeep`); spent means the finisher landed and it's put back, still there means it missed. Skipped if the
   target changed (the points are the target's). Unverified in-game that Forever keeps a missed finisher's points
   (log lines `COMBO after Rip's MISS`). Builder DoTs (Rake) get the same look the other way round: points read
   at send, and more points 0.5 s after the drop means it landed (in-game 2026-11-22: Rakes that ticked were
   dropped for a white swing's parry/dodge). At 5 points they can't rise, so a Rake cast at full points that
   meets an avoid stays dropped (errs low).
4. **Ticks:** each `UNIT_COMBAT` hit on the target is matched to at most one DoT: same school, within a tight
   timing window of the DoT's rhythm, and a plausible size (crits 1.3–2.3×). Physical bleeds and melee white hits
   look alike, hence the tight windows. Learned tick sizes are saved per spell (per combo point count for
   finishers). The same hit arrives once per unit token showing the mob and counts once, but two DoTs of one
   school ticking the same amount in the same instant are two hits from one token and feed both
   (`combatFrameHits`). A fully absorbed tick (ABSORB, 0) keeps a DoT's rhythm without teaching a size, when only
   one DoT fits. Same-slot swaps are judged by the size learned before the cast, not the tooltip's (which leaves
   out attack/spell power). A DoT that never ticks is dropped after two missed ticks, but only ticks that could have been
   seen count: `UNIT_COMBAT` only covers the target, focus and visible nameplates, so a mob you tabbed away from
   keeps its DoTs until they expire.
   **Immune mobs** (issue #62): Forever doesn't always report IMMUNE (Serpent Sting on a Harvest Watcher showed ~8 s,
   then "never ticked"). Each such drop without an avoid is counted per creature type and spell (`db.immune`,
   `"<NPC ID>:<spell>"` from the GUID, so open world only); after `IMMUNE_DROPS` (2) that spell waits for its first
   tick on that type (`doubtful`), and a first tick forgets it. `/did reset` clears it. Unverified in-game.
   Entangling Roots (`BREAKABLE_ROOTS`) is the exception. The root and the
   damage are one aura ("Damage caused may interrupt the effect"; a new cast ends it on every other mob, "You
   may only have 1 target Rooted at a time"), so once it breaks the later ticks never land. Reading the aura
   errors, and the break chance needs the hit size and max health, both secret in combat, so a tick that just
   passed its window while the mob was on screen removes it (`BREAK` in the log). A gap of a whole tick is time
   the mob wasn't being watched and doesn't. Verified in-game (druid, 2026-11-29): after the root breaks, its
   damage leaves the marker.
   **Hidden amounts** (issue #26): when a hit's amount is secret but its school isn't, it's matched on school and
   timing alone (`onHiddenAmountHit`): it counts as a tick and keeps the rhythm, but teaches no size, so the
   estimate stays on the learned or description tick. A resisted DoT still gets no ticks and is dropped.
   Physical DoTs' hidden hits never re-anchor the rhythm or expiry (`countHiddenTickOnSchedule`): white hits just
   ahead of each tick used to pull Rend's schedule early, until its last tick was dropped before it landed.
   **Sizes from the damage meter:** each hidden tick is tallied per learned-size key (`combatTally`, with Agony's
   shape factor), plus the description's upfront hit for spells like Immolate (`parseDirectPart`). On
   `PLAYER_REGEN_ENABLED` the damage meter's per-spell totals for the combat that just ended
   (`C_DamageMeter.GetCombatSessionSourceFromType`, Current, DamageDone, the player) are read, retried while
   secret, and `learnFromMeter` turns each total into an average tick: total / (upfront + description tick ×
   factors) × description tick. Skipped below two ticks' worth, outside 0.5–2.5× the description, or when one
   spell has several combo point keys. Blended with the saved size by tick count (`db.tickWeights`, older fights
   capped at 20 ticks). The upfront hit is the damage named before the DoT's clause in any English wording
   ("and then", "and an additional", "immediately and") or before German "sowie"; in other languages it can't be
   told apart, so such a spell isn't learned. The meter counts every mob and the tally only what was seen, so a
   combat is skipped for a spell when one of its casts had no known target (`combatUntracked`), a cast's DoT never
   showed a tick (out of sight, or the mob died first), the spell wasn't cast that combat (Feign Death, a trap), or
   a readable tick already taught the key (`combatReadable`). Ticks a seen mob took out of plate range still count
   as missing, so such a fight learns a bit high. `PLAYER_REGEN_ENABLED` takes the tally (`takeCombatTally`) and
   starts a fresh one, so a new pull can't mix in; the meter read is one pcall with `canaccesstable` on every row,
   retried for up to 10 s while empty or secret. Verified in-game (2026-11-05, warlock): after combat, Current gave readable per-spell totals for
   Corruption, Bane of Agony and Immolate, with every tick of the fight counted as hidden.
   **Damage-amplifying debuffs** (`DAMAGE_AMPLIFIERS`, e.g. Rogue **Hemorrhage**, +40% to Garrote and Rupture for 15 s):
   tracked per mob (`ampsByTarget`) from the player's casts, with the same `avoidJustBefore` / `OUTCOME_WINDOW` drop
   handling as builders and DoTs (a dodged/missed recast restores the earlier debuff). `tickMultiplier` combines
   `tickShape` with any active amplifier covering a tick's time (`when <= amp.expiresAt`), so remaining damage
   updates immediately when Hemorrhage is applied or refreshed, only ticks landing before Hemorrhage expires get the
   bonus, and both readable ticks and `learnFromMeter` divide the multiplier out so `db.ticks` stays an unbuffed
   baseline. Verified in-game (2026-11-30, Subtlety Rogue): Garrote and Rupture markers widen when Hemorrhage is applied.
   Warlock **Curse of the Elements** is one too: on Forever it raises all Magic damage taken ("increasing Magic damage
   taken by 8%" for 5 min at rank 3; Classic's only raised Fire and Frost, and Forever has no Curse of Shadows), so it
   covers every non-Physical DoT (`magic`, by the DoT's school) instead of a name list. Amplifiers sharing a `slot`
   replace each other on a mob: the other Curses (Weakness, Recklessness, Tongues, Exhaustion) sit in the "Curse" slot
   with no bonus, so casting one ends Curse of the Elements there ("Only one Curse per Warlock") and a resisted one
   keeps it. `parseAmplifier` also reads "damage taken by N%" and "for N min". Verified in-game (2026-12-02, warlock
   43, English client): the cast reads as `AMP Curse of the Elements (id 1311677): x1.08 for 300s`, the estimate grows
   8% when it lands (Corruption 564 -> 609, Bane of Agony 910 -> 982) and drops back when Curse of Weakness replaces it
   (1093 -> 1012), and the meter learns the uncursed size (458 over 5 Corruption ticks, 4 cursed: 86.1 per tick). The
   bonus is read from the cast rank's tooltip: Forever's ranks are 4% (level 20), 6% (30), 8% (40) and 10% (50), per
   foreverchanges.pro (its rank 3 ID, 1311677, is the one seen in game). When the tooltip isn't read (other languages),
   `bonusByID` gives the bonus by the cast's rank ID, and an ID not in it gets the lowest rank's 4% (errs low). The
   other Curses keep their Classic IDs on Forever (Curse of Weakness rank 4, 7646, seen in game), so their names reach
   other languages through `L.SPELL_IDS`. The Curses are Shadow spells (`school = 32`, `ampOwnsAvoid`): a DODGE, PARRY
   or DEFLECT on the mob (a pet's or party member's swing) or an avoid in another known school (an Imp's resisted
   Firebolt) around the cast isn't their outcome, and since they deal no damage a hit on the mob doesn't mark them
   landed, so their own RESIST still counts. An upfront hit is amplified too: each cast keeps `dot.directFactor`
   (the amplifiers on the mob when it landed) and `learnFromMeter` scales the description's upfront part by it
   (Immolate under the Curse). Not verified in game: the other ranks, and that a resisted Curse reports a RESIST
   through `UNIT_COMBAT`. Not covered: another warlock's Curse, party members' shared DoTs (their own estimate) and
   Shadowburn's execute estimate (kept low on purpose).
   **Talents** (`TALENT` in `DoesItDie.lua`, texts from wowforevertalents.com, 2026-12-06). A talent that adds the
   same bonus to every tick (Improved Corruption, Shadow Mastery, Darkness, Improved Rend, Serrated Blades, Savage
   Fury, Genesis, Naturalist; Coup de Grace and Aggression for Eviscerate) needs nothing: learned tick sizes and
   execute ratios already hold it. `TALENT` covers the ones that come and go in a fight, each through
   `tickMultiplier` (so learned sizes stay unbuffed) and, for execute hits, `ns.tracking.hitFactor`:
   - **Rend and Tear** (druid, `bleeding`): "Increases damage done by your melee abilities on Bleeding targets by 3%"
     per rank (2% at launch); the 2026-11-11 hotfix made it "work on Pounce Bleed", so bleed ticks get it. A druid's
     Physical DoTs always tick on a bleeding mob, so each keeps its cast's factor (`dot.talentFactor`). Rake's upfront
     hit is counted with it in `learnFromMeter` (errs low if it isn't). Sizes learned before it were divided by the
     factor once per bleed (`TALENT.rescaleLearned`, `db.rendAndTearScaled`). Ferocious Bite gets it while one of our
     bleeds is on the target (others' bleeds can't be seen, errs low); old Bite ratios are divided once in Execute.lua.
   - **Soul Siphon** (warlock, `count`): Drain Life, Drain Soul and Wrack +4% per rank for each of our Corruption,
     Siphon Life and Bane of Agony on the mob when the tick lands (cap 3). **Fire Power** (mage, `count`): Fire spells
     +1% per rank per Fire effect of ours there (cap 4, mixed schools don't count; Ignite and Living Bomb aren't seen,
     errs low). Their spells' sizes learned before held a varying bonus: forgotten once per spell
     (`TALENT.forgetMixedLearning`, `db.talentScaled`).
   - **Shadow and Flame** (warlock, `buff`): Conflagrate gives Shadow +4% per rank for 20 s, Shadowburn Fire.
     Talent abilities (`TALENT.casts`, numbers from their tooltips): **Arcane Power** (spells +30%, 15 s), **Death
     Wish** (Physical +20%, 30 s), **Amplify Curse** (the next Bane of Agony x1.5; Curse of Weakness or Exhaustion
     uses it up). Buffs count for ticks landing while they run (`TALENT.buffs`, `BUFF` in the log).
   - **Improved Kidney Shot** (rogue): an amplifier (`DAMAGE_AMPLIFIERS["Kidney Shot"]`, `talent`): +5% per rank to
     Garrote, Rupture and the Eviscerate icon for the stun's seconds at the points spent (`TALENT.durationForPoints`;
     a stun-immune mob that reports no IMMUNE keeps it, errs high). No amplifier at rank 0.
   Ranks: Forever's talents are traits (its talent window, `Blizzard_PlayerSpells/Camelot`, reads `C_Traits` through
   the spec group's combat config), so `TALENT.readTraits` walks that config's nodes
   (`C_SpecializationInfo.GetCombatConfigIDForSpecGroup(GetActiveSpecGroup())`) and `C_ClassTalents.
   GetActiveConfigID`'s, the highest rank of each talent winning (in game, 2026-12-08, druid: one session read config
   10494469 with Rend and Tear at 0, the next after a `/reload` config 759569 at 5; the log line now names which
   config is which): each entry's definition by spell ID or name, the rank from the node's active entry, or for a
   one-entry node the highest of `activeRank`, `currentRank` and `ranksPurchased` (Forever fills all three, 5/5/5). A tree that says 0 for a talent whose spell `IsPlayerSpell` knows counts rank 1 (2026-12-07 evening,
   druid: Rend and Tear read as 0 with the talent taken; that build used `C_ClassTalents` first and `activeRank` only).
   `/did talents` rereads and prints (and logs) the source, each rank and the node's fields. The old talent API (`GetTalentInfo`, else
   `C_SpecializationInfo.GetTalentInfo`) is the fallback: in game (2026-12-07, druid) it read nothing and Rend and Tear
   fell back to `IsPlayerSpell` = rank 1. `TALENT tree: ...` in the log says which source read it. A size or Bite ratio
   divided by that guess is corrected by guess / real once the rank is read (`TALENT.migrateRAT`); a rank 0 read
   counts as a guess too, so sizes learned under a wrong 0 are divided once a real rank is read (a druid who really
   had none and takes the talent later gets sizes 3% per rank low, errs low). Reread every 5 s,
   `TALENT` in the log; by English name (or the client's name for a `spellID`), so other languages count most as 0.
   Execute hits (`ns.tracking.hitFactor`) also take our amplifiers that name them (not Curse of the Elements: Shadowburn
   stays low on purpose). Each cast's expected hit includes the factor at send, so learned ratios stay unbuffed.
   Unverified in-game: the trait tree walk, that these bonuses apply when a tick lands (not snapshotted at the cast),
   and that Forever's tooltips leave them out. A trigger or ability that misses still starts its buff (errs high for
   its seconds). Left out on purpose (proc chances, crits or other state the addon can't see): Shadow Weaving,
   Improved Scorch, Improved Shadow Bolt, Improved Mind Flay, Moonkin Form, Lone Wolf, Demonic Sacrifice, Master
   Demonologist, Soul Link, Vengeance, Enrage.
   A mob we've left lets its amplifiers go early (PR #77 review): once it has none of our DoTs and hasn't been
   watched (`isObservable`: target, focus or a nameplate) for `AMP_UNSEEN_SECONDS` (30 s), its entries in
   `ampsByTarget` are marked `forgotten` (`FORGET` in the log). The Curse lasts 5 min, and a mob that evaded while we
   were away has lost it, yet the bonus would still widen the marker when we came back. A forgotten amplifier no
   longer counts in the estimate (`ampFactor`; a mob that's still cursed only loses the bonus until the next cast,
   errs low), but it stays listed until it would have expired: its mob may still be cursed, so its ticks may hold the
   bonus, and nothing is learned there meanwhile (`ampDoubtful`: `saveLearnedTick` skips, and the tally's `ampDoubt`
   makes `meterSkipReason` skip). Only mobs without our DoTs are checked, at most once a second each (`isObservable`
   walks the nameplates; issue #78 is about idle CPU). Not caught: a mob that evades while still in sight; mouseover
   and soft-target aren't in `isObservable` (such a mob with plates off is let go 30 s after its DoTs end, errs low).
   **Death Mark** (Forever rogue, `DEATH_MARK`): for 6 s it stores a share of the rogue's damage on the mob, then
   bursts for it, up to a cap; Garrote and Rupture store double. The cast (by Death Mark's rank IDs or name) reads the
   share and cap for the combo points spent from the tooltip's five "points, %, cap" triples (`DEATH_MARK.parse`,
   language-independent, as the DeathMarkLine addon reads it; combo points read at send as for finishers, unknown =
   1 point) and keeps a mark per mob (`DEATH_MARK.marks`, dropped like the mob's DoTs on target and plate changes).
   While it's up, `dotBreakdown` adds the burst as one more entry, so the marker, kill icon, nameplates, focus and
   API count it (not sent to the party). Hit amounts are secret in combat, so the default (`deathMark` = "dots",
   Advanced > Death Mark burst) counts only the player's DoT ticks inside the window on their own schedule
   (`DEATH_MARK.windowDamage`: ticks already due once the DoT has ticked, kept per DoT object after it expires or is
   recast; ticks to come while it counts toward the marker), times the share, capped: it errs low, since melee
   damage is stored too. "cap" counts the full cap (can call a kill early), "off" leaves it out. Kept 0.1 s past the
   burst so the marker doesn't dip before the burst lands. Verified in-game (2026-12-07, rogue, English client): the
   cast reads its share and cap, and the burst shows on the marker and kill icon. Unverified: that Forever stores
   Rupture double (player report), crits, and what happens when Death Mark is dodged after the cast.
   **Crits** are left out of the estimate by default (no kill called early): readable crit ticks never feed sizes,
   and `learnFromMeter` takes the combat's crit ticks out of the meter total (each counts as its multiplier's worth
   of normal ticks: spells 1.5x, Physical 2x, unverified for DoT ticks on Forever; ticks whose flag was unreadable
   at the spell's usual rate). Hidden hits keep their `CRITICAL` flag (readable for HoTs, DoesItLive's probe). The
   Advanced tab's "Count crits" (`countCrits`, off; CurseForge request) multiplies each DoT's remaining damage by
   1 + crit rate x (multiplier - 1): the rate seen per spell name (`db.crits`: ticks, crits; halved past 200),
   pulled toward the character sheet's crit chance (read out of combat, kept for combat) for its first 10 ticks
   (`CRIT` in `DoesItDie.lua`). `/did reset` clears `db.crits`. Unverified in-game.
5. **Mob keys:** DoTs are kept per mob by GUID. In instances creature GUIDs are reportedly secret (PR #8), so a
   mob with a nameplate is keyed `plate:nameplateN` instead (`plateTokenFor`: the token stays the mob's while its
   plate is up; `NAME_PLATE_UNIT_ADDED/REMOVED` drop that key's DoTs before the token goes to another mob). With
   no plate either, only the current target is tracked (key `target`, dropped on target change). Needs enemy
   nameplates on. Verified in a Forever dungeon (2026-10-20, druid): GUIDs were secret, three mobs kept apart by
   plate key while tab-dotting Moonfire and Rip, every tick matched its own mob. A plate removed mid-DoT is untested
   in-game. `/did plates` logs each plate's `key=`.
6. **Display** (every 0.1s): the remaining damage of all DoTs on the target goes to the marker and the skull.
   **Idle sleep** (issue #78, knockatnight's measurements: a third of all addon time with nothing drawn): the update
   loops of `DoesItDie.lua`, `Nameplates.lua`, `Focus.lua` and `Execute.lua` register with `ns.addDriver`. After
   2 s with nothing to show (`idle.somethingToShow`: no combat, target, focus, DoTs, unexpired amplifier, cast,
   channel, trap, combo check, party DoTs or options preview; stale pending state doesn't count), their frames are
   hidden, which stops `OnUpdate` (`IDLE asleep` in the log); events still arrive. Any event of the main or pet frame
   that leaves something to show (`PLAYER_FOCUS_CHANGED` and `PLAYER_REGEN_DISABLED` registered for it), the options
   preview, a party `M` message with DoTs and every `/did` command (6 s) call `ns.wake` (`IDLE awake`). While asleep,
   Execute's plate icons are hidden (its driver's OnHide: frozen ones sat on recycled plate frames). Party DoTs keep
   the loops awake only while one is still running (by `expiresAt`). Procs and Party keep their own loops (they return at once when off).
   Nameplates and Execute walk `ns.visiblePlates` (from `NAME_PLATE_UNIT_ADDED/REMOVED`, seeded at load and on
   `PLAYER_ENTERING_WORLD`) instead of all 40 tokens; `isObservable` still walks 1..40 (only while DoTs exist). The
   displays' look checks compare each setting's value (`ns.settingsChanged`) instead of building a string per pass.

Tuning constants (tick windows, tolerances, fallbacks) are at the top of `DoesItDie.lua` with the reasoning.

## External pull requests (strict review)

Pull requests from anyone but swirllyman get a full review before they merge, written down and seen by the owner:

- **Claude never merges an external pull request**, and never tells the owner one is ready, without a full written
  review: every changed file read, posted on the pull request (or in the project thread) and acknowledged by the
  owner. Green tests are not a review.
- The review covers security as well as correctness: chat output and addon messages (`SendChatMessage`,
  `C_ChatInfo.SendAddonMessage`, `CHAT_MSG_*` handlers: which channels, from whom), anything that runs code from a
  string (`loadstring`, `RunScript`), global hooks, CVars and bindings, saved data, obfuscated or encoded code, and
  every change to `.github/` (the release workflow holds the `CF_API_KEY` secret), `.pkgmeta`, the `.toc` and
  `tools/`.
- Read an external pull request's `tools/*.py` changes **before** running its tests locally: they're Python and run
  with your rights. CI runs them on `pull_request` with a read-only token and no secrets; never switch it to
  `pull_request_target`.
- Changes to `.github/`, `.pkgmeta` or the release setup in an external pull request go in their own pull request,
  never bundled with a feature.
- Audit of the community pull requests merged in November 2026 (#28, #29, #30, #32, #33, #37): no malicious code;
  Party.lua's receiver then took addon messages from any channel and sender, now only group channels and group
  members.

## Working on it

- **Game install:** Forever lives in `C:\Program Files (x86)\World of Warcraft\_forever_\` (the old beta was `_classic_beta_`).
  `Interface\AddOns\DoesItDie` there is a **junction** to this project's `DoesItDie/`, so edits here are live.
- **Reload:** `/reload` picks up Lua changes. **New files** (textures) need a full client restart.
- **Releasing:** add the version's notes to the top of `CHANGELOG.md` (player-facing wording), commit, then push a
  `v*` tag. The packager uploads the whole file as the release's changelog (`.pkgmeta` `manual-changelog`).
- **Trace log:** the addon always logs casts, ticks, estimates and decisions to its SavedVariables (`db.log`,
  last 500 lines), written on reload or logout to
  `…\_forever_\WTF\Account\<account>\SavedVariables\DoesItDie.lua`. Reading this after the user plays is
  the main debugging loop. `/did debug` echoes the log to chat.
- **Slash commands:** `/did` (options window), `/did skull` (5-second kill icon test with geometry logged), `/did line`,
  `/did debug`, `/did ticks` (learned tick sizes viewer), `/did reset` (forget learned tick sizes and their weights, execute hit ratios, immune counts and crit rates), `/did plates` (nameplate probe, logged), `/did exec`
  (execute icon for 5 seconds, prints its estimate), `/did talents` (talent ranks counted, where they were read; logged), `/did procs` (procs and poisons status; `test` draws one of your
  own DoTs that way), `/did party` (party DoTs status, logged).
- **Tests:** `pip install lupa`, then run the twelve `tools/test_*.py` scripts (`.github/workflows/tests.yml` runs
  them on every pull request and push to main) (use `--update` on
  `test_spellbook.py` only after reviewing a change). There's no Lua install; `luaparser` (pip) works as a
  syntax check.
- **Gotchas:**
  - WoW runs **Lua 5.1**; `lupa` runs 5.5 (loop variables are read-only there, which is fine for 5.1 code too).
  - Bash heredocs in this environment collapse backslashes, which silently breaks texture paths like
    `"Interface\\Buttons\\WHITE8X8"`. Edit Lua with file tools, and grep `Interface` after scripted edits.
  - **Forbidden aspects:** `SetPoint`/`SetAllPoints` throws ("Anchoring disabled as dependent object would inherit
    forbidden aspects: UntrustedLayoutScriptExecution") when the target has that aspect and the anchored frame doesn't.
    It spreads to children and to whatever is anchored to such a frame; aura containers and buttons start with it, and
    Platynator's health bar has it in versions after 558 (CurseForge 2026-12-26/27, players; its source wasn't read).
    Frames that go on another addon's bar are made with `ns.newAnchoredFrame` (`DoesItDie.lua`), which uses Blizzard's
    `DisableUntrustedLayoutScriptsTemplate` (Blizzard_SharedXMLBase, meant for this). Used by the nameplate and focus
    widgets, Execute's plate icon and Procs; Display.lua's target marker and Execute's target icon are plain frames, so
    a custom target bar with the aspect would still fail. A bar that refuses anyway goes in `refusedBars`
    (`Nameplates.lua`): kill icon beside the plate, `PLATES anchor refused` in the log. `/did plates` logs
    `barAspects=`. Unverified in-game with Platynator.
  - Guard every value that might be secret with `isSecret()` before comparing or indexing with it.
  - Lua's `%d` and `%s` follow the C library's locale. In WoW they're plain ASCII (a French non-breaking space
    isn't `%s`, PR #15), but Python on Windows sets code page 1252, where byte 0xB9 is a digit and 0xA0 a space:
    the tests set the "C" locale before starting Lua so they behave like the game. Patterns over multibyte text
    (Korean, Chinese) spell digits `[0-9]`.
  - Bump `DB_VERSION` when learned tick data from older versions would be wrong. It only clears `db.ticks` and
    `db.intervals`.
  - When a change alters what a function returns, which fields a table holds or where something lives, update the
    comments that describe it (and this file, `API.md`) in the same change: comments that no longer match the code
    mislead the next reader, human or AI (issue #79).
  - Sizes learned while tooltips over 999 were misread (up to v0.9.4) are forgotten once per spell, at its first cast
    whose tooltip (or upfront hit) reads 1000+ (`forgetPreFixLearning`, `db.overThousandChecked`). Not a
    `DB_VERSION` bump: which spells crossed 999 depends on gear (Forever's tooltips include spell power), and the rest
    were read right.
  - Lua allows 200 locals per function scope, including a file's top level. `DoesItDie.lua` uses 171 (2026-12-08, after `DEATH_MARK` and `TALENT`) and
    `Display.lua` 117 (2026-12-02; measure by appending `local` lines until `loadstring` in Lua 5.1 fails); features with many top-level locals still belong in a new file (added to the .toc) sharing
    `ns`, and setup-only locals go in `do ... end` blocks (as in `Display.lua`). `test_load.py` runs Lua 5.1
    (`lupa.lua51`), so going over fails it.

## Status

Verified in-game: Hunter (Serpent Sting, early version), low-level Warlock (Immolate, Corruption), Druid
(Rip with counted combo points, Moonfire, misses, Entangling Roots clearing after the root breaks, 2026-11-29),
Warlock 43 (Curse of the Elements widening Corruption and Bane of Agony, Curse of Weakness ending it, 2026-12-02),
Rogue (Death Mark's burst on the marker and kill icon, 2026-12-07), Druid (Rend and Tear read as rank 5 from the
trait tree, 2026-12-08).
Every Forever damage tooltip for all classes goes through
`test_spellbook.py`: 27 are tracked as DoTs (Drain Soul, Mind Flay and Arcane Missiles among them, as channels; Drain
Life too, though its "Transfers ... health" tooltip isn't in that list), plus Immolation Trap (unverified in-game: tick
interval and whether its first tick lands one interval after springing are assumed from Classic), 9 deliberately ignored.

Known limitations:

- Only the **player's** DoTs (and the hunter pet's Scorpid Poison) are tracked, plus party members' with "Share
  DoTs with party" on, when they run DoesItDie too, and only in the open world. A party member's DoT shows about a second late (message delay plus the
  0.2s check), and what they send is their own estimate.
- Immolation Trap: if the trapped mob's first tick isn't seen (not target, focus or a visible nameplate), a later
  tick is taken as tick 1 and that trap's estimate runs high. Someone else's Fire tick of a similar size while the
  trap is armed can also be taken for it.
- Proc DoTs with no cast (Deep Wounds, Ignite, rogue poisons) aren't tracked. Their ticks show up as unmatched
  hits. With "Procs and poisons" on, Deadly Poison, Explosive Trap, Flamestrike's burn and spread Devouring Plague
  are drawn after the marker from their auras (`Procs.lua`), sized from tooltips; two of them on one mob place the
  second as if the first were still at full size, so its kill icon can show early. Pet DoTs are: the pet's casts come on their own frame (see `onPetCast`). A pet poison avoided (dodge, parry, miss...) just before or within `OUTCOME_WINDOW` after its cast adds no stack (`lastPetCast`; the pet's own white swings can't be told apart, so a landed one is sometimes dropped, errs low; issue #79).
- Uneven DoTs need a tick shape in `TICK_SHAPES` (Bane/Curse of Agony: 4 ticks at 0.5x, 4 at 1x, 4 at 1.5x the
  average, confirmed in-game); anything uneven that isn't listed is treated as even.
- Stacking DoTs (`STACKING_DOTS`: the druid's Lacerate, up to 5; the hunter pet's Scorpid Poison, up to 5, 2 s
  ticks; Forever's hunter Lacerate doesn't stack, hence the class check): a recast adds a stack on the running tick rhythm and
  refreshes the duration from the latest tick slot (`stackOnto`; both seen in-game, log 2026-11-13). Each tick
  is assumed to be one application's tick times the stacks (unverified on Forever: its tooltip's "plus 10% weapon
  damage per existing application" may mean something else); sizes are learned and tallied per application (the
  stacks are part of `tickShape`'s factor), so meter-learned sizes that stay level across fights with different
  stack counts confirm it. The partial tick at the very end of a refreshed Lacerate isn't counted (errs low).
- Extra combo points from crits (Primal Fury, Seal Fate) aren't counted, so estimates err low.
- Hunter **Lacerating Strikes**: the bleed's tooltip is a base ("7 damage over 21 sec", 1 per tick), so until a
  fight teaches its size from the meter the estimate is far too low. Each Mongoose Bite replaces the bleed (it
  does not stack), and the meter's per-fight total depends on how long each one ran.
- Hunter **Black Arrow** (Forever reuses Classic's "150 Shadow damage and draining 150 mana over 30 sec")
  isn't tracked; its tick behavior is unverified.
- Healing on the target isn't accounted for (by design).
- Entangling Roots stays on the marker until a tick that could have been seen doesn't arrive, up to one tick
  (3 seconds) after the root breaks. A hit too small to break it leaves the marker up. The break itself was
  verified in-game (druid, 2026-11-29).

## Ideas / next steps

- **Party DoTs in dungeons.** Mobs can't be matched across clients there (GUIDs, `UnitIsUnit` and raid marks are
  secret), so it would need some other value both clients can read.
- **Rupture's duration** depends on combo points; if combo counting proves unreliable, consider waiting for
  the first tick for finishers.
