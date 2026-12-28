# DoesItDie

## v1.0.1

- **Platynator nameplates: fixed "Nameplate display error ... Anchoring disabled as dependent object would inherit forbidden aspects".** The game only lets specially marked frames attach to some of Platynator's health bars, and the marker wasn't one, so the markers and kill icons on nameplates stopped. Each failed try also left unused frames behind, ten times a second, which can explain the stutters that built up while playing. The marker, kill icon and execute icon now carry that mark. If a nameplate's bar still can't be used, the kill icon shows beside the plate and the other plates keep working. Thanks to l3obby_Digital and sirbobbydanger for the reports.
- **Execute icon: Ferocious Bite (and Execute) learn how hard they really hit again.** Forever hides your energy (and, the same way, rage) in combat, so every fight was skipped and the icon never learned from the damage meter: it stayed at the tooltip's low end. Now the energy it can't see counts as none and the fight is learned from. Each fight's crits are read from the hit itself instead of assumed from your crit chance (a fight without a crit used to make the icon later), a Bite or Eviscerate that misses (it keeps its combo points) is left out, and a fight where a crit can't be told apart is skipped. What the icon learned before is forgotten once. Built by Bibazavr from the trace log.
- **Platynator: the marker also shows on its fixed target display.** If Platynator shows your target's plate at a fixed place on screen, the marker and kill icon now go there too, not only on the plate over the mob.
- **Survival hunters: Lacerating Strikes is tracked.** With the talent, each Mongoose Bite puts its bleed on the marker. The tooltip only gives a small base number, so the estimate is low until a fight or two has taught it the real size. Built by jakubrpawlowski.
- **Warlocks on non-English clients: Wrack is recognized.** Fights with Wrack no longer teach Corruption, Siphon Life and Bane of Agony doubled tick sizes. If those look too high, `/did reset` clears what was learned.
- **More fixes by Ironship:** Hammer of Wrath's execute icon also learns from casts at range, leftover combo points from your last target no longer count as a missed finisher, and unreadable frames no longer cause marker layering errors (issue #88).

## v1.0.0

- **Plater nameplates: the marker now shows on Plater's health bars.** Plater keeps its plates outside the game's own nameplate frames, so DoesItDie never found its health bar and only drew the kill icon beside the plate. It now finds Plater's bar and draws the marker on top of it. Joe installed Plater and checked it in-game. Thanks to opsser, whose patch and write-up (issue #34) showed where the bar was, and to everyone who asked for Plater support.
- **The options window's close button works in combat.** The X in the corner of `/did` did nothing during a fight; it now closes the window right away.

## v0.14.0

- **Platynator nameplates: the marker stays on the health bar.** With Platynator, the marker could float away from the plate, because DoesItDie sometimes picked up a Platynator display that wasn't on that mob's plate. It now only uses the display anchored to the mob's own plate. Joe installed Platynator and checked it in-game. Thanks to everyone who reported it and sent screenshots and `/did plates` output.
- **Rogues: Death Mark's burst counts toward the kill.** While Death Mark is on your target, the marker and kill icon include the damage it will burst for. Advanced > Death Mark burst picks how it's counted: the stored damage of your DoTs (the default, which runs a little low since your melee is stored too), the full cap, or off. Built by nicolasbrugneaux, using the spell IDs and tooltip reading from h2q4's DeathMarkLine addon, and requested by Vlad3390.
- **Talents that come and go in a fight now count:**
  - Druids: **Rend and Tear** on your bleeds (Rake, Rip, Lacerate, Pounce) and on the Ferocious Bite execute icon while one of your bleeds is up.
  - Warlocks: **Soul Siphon** (Drain Life, Drain Soul and Wrack, per Corruption, Siphon Life and Bane of Agony of yours on the mob), **Shadow and Flame** (after Conflagrate or Shadowburn, also on Shadowburn's execute icon) and **Amplify Curse** (your next Bane of Agony).
  - Mages: **Fire Power** (per Fire effect of yours on the mob) and **Arcane Power**.
  - Warriors: **Death Wish**, on Rend and the Execute icon.
  - Rogues: **Improved Kidney Shot**, on Garrote, Rupture and the Eviscerate icon for the stun's length.
  - Type `/did talents` to see which ranks DoesItDie found. Drain Life, Drain Soul, Wrack and your Fire DoTs relearn their tick sizes once after updating, so they use tooltip numbers for a fight or two. On non-English clients most of these talents aren't recognized yet (the estimate stays a little low).
- **Rogues: Hemorrhage adds 40% to Garrote and Rupture**, as after Forever's December 4 hotfix (it was 15%). Thanks to GitHelge.

## v0.13.0

- **Less CPU when nothing is showing** (issue #78). Out of combat with no target, no focus and none of your DoTs up, DoesItDie now stops its update loops; a target, combat or a cast starts them again at once. Nameplates and the execute icon also only look at the plates on screen, and the marker no longer rebuilds its look 10 times a second. knockatnight measured the addon at a third of all addon time while idle and found all three fixes. One trade-off: while idle, the execute icon beside a low-health mob's nameplate is hidden until you target something or enter combat.
- **Warlocks: Curse of the Elements counts toward your DoTs.** On Forever it raises all Magic damage the target takes, so while it's on your target the marker includes the bonus on your Shadow, Fire and other spell DoTs, and casting another Curse removes it. Thanks to zDju, who built it.
- **Party DoTs now show when party members see different IDs for the same mob.** Each copy also shares what its player is targeting, so your party member's DoTs land on the right mob even when the game gives it a different ID on their side. New `/did party` shows whether sharing is working and, if not, why. Thanks to jordo0 and loopuleasa for the reports.
- **Warlocks: Wrack no longer makes the kill icon show early** (issue #80). While you channel Wrack, your Corruption, Bane of Agony and Siphon Life tick twice as fast, and the extra ticks made their learned sizes creep up after each fight. Fights with Wrack on their target no longer teach them a size. Wrack's own damage counts toward the marker again (its new tooltip wasn't read). Thanks to zDju for the report and the detailed analysis.
- **Channels: switching straight from one channel to another** (Drain Soul into Drain Life, say) no longer leaves the first one's remaining damage on the marker until it would have ended. Also from zDju.
- **Hunters: a dodged Scorpid Poison no longer adds a stack.** Your pet's poison that was dodged, parried or missed used to count as one more stack until the poison wore off. Thanks to knockatnight, whose comment review (issue #79) found it.
- **Custom frame paths** (Advanced tab): a path with a missing middle part no longer picks up an unrelated frame named like its last part.

## v0.12.0

- **Count crits (off by default):** tick "Count crits" on the Advanced tab to have the estimate include your DoTs' usual crits, so it shows the damage they'll deal on average instead of with no crits at all. It learns how often each spell's ticks crit as you play. Off by default because then the kill icon can show for a target that survives when your ticks don't crit. Thanks to tadiaki14303 for the idea.
- **Channeled spells are tracked:** Drain Life, Drain Soul, Mind Flay and Arcane Missiles count toward the marker and kill icon while you channel them. They follow your real channel: haste, pushback and stopping early (moving, an interrupt, cancelling) all change what's left.
- **Rogues: Hemorrhage counts toward Garrote and Rupture.** While your Hemorrhage is on the target, their remaining ticks count its 15% bonus, so the marker widens as soon as it lands. Thanks to happymintyo, who built it.
- **Druids: Nature's Grasp's roots are tracked.** The roots it casts when you're hit show on your target right away and are confirmed by their first tick.
- **Druids: Entangling Roots leaves the marker when the root breaks.** The root and its damage are the same effect, so a break stops the rest of the ticks, but the marker kept counting them until the spell would have ended. It now clears when the next tick doesn't land, within about 3 seconds. A Roots tick still keeps it up. Thanks to stanislasbardoux, who fixed it.
- **Reversed target health bars** (like EllesmereUI's option to drain to the right): the marker now fills from the right end on them, like it already did on nameplates and the focus frame. Advanced > "Target marker fills" can also set it by hand. Thanks to zefrogi for the request.
- **Move the execute icon on nameplates.** It always sat right of the health bar, where some nameplate addons (Plater) draw over it. The Execute tab now has a position (right, left or above the bar) and horizontal and vertical offsets for it. Thanks to tuwzz for the report.
- **Search the options:** type in the search box in the options window's title bar to list every setting that matches, grouped by tab, and change them right there.
- **The execute icon has its own tab** in the options (`/did`), next to Kill icon, with shorter labels: its settings used to crowd the bottom of the Kill icon tab with labels wrapping onto two lines. The options window is a little wider so every label fits on one line, and the Advanced tab scrolls when its settings don't fit.
- **Learned tick sizes no longer include crits.** Sizes learned from the damage meter after a fight counted that fight's crit ticks as normal ones, so a lucky fight could make the estimate run high. Crit ticks are now taken out first, as the addon always meant to.

## v0.11.0

**Restart the game fully after updating** (not just /reload): this version adds a new file.

- **Procs and poisons (experimental, off by default)** (issue #49): tick "Procs and poisons" on the Marker tab to see DoTs you don't cast yourself: Deadly Poison (with its stacks), Explosive Trap, Flamestrike's burn and Devouring Plague spread by Devouring Contagion. Forever hides these from addons, so the game's own aura display draws each one after the marker on the target frame and nameplates, in the marker's own look (one more colored segment), draining with its real time left, with the kill icon at its end when it finishes the mob. The kill icon on the portrait and the remaining-damage number can't count them. Sizes come from the spell's tooltip (English clients only), so they don't learn from your hits the way the marker does. Rogues: it starts after your first coating. Not yet tried in-game with these spells, so reports are very welcome. `/did procs` says what's being drawn, and `/did procs test` draws one of your own DoTs this way (counted twice) so any class can see how it looks. Thanks to Ironship for the idea.
- **DoTs on mobs immune to them no longer show for 8 seconds every cast** (issue #62). The game doesn't always say when a mob is immune (Serpent Sting on a Harvest Watcher, for example), so the marker showed the full DoT until its ticks failed to come. Now, after a spell fails to tick twice on one kind of mob, it waits for its first tick on that kind before showing. If it does tick later, it's back to normal. Open world only. `/did reset` forgets these. Thanks to epriv for the report.
- **German:** the options and messages added since the German translation (execute icon, party DoTs, fill direction) are now in German. Thanks to byi77.

## v0.10.1

- **The marker and kill icon show on the target frame again.** In v0.10.0 they could end up drawn underneath Blizzard's target frame, so for many players nothing showed (or only sometimes). They're back where v0.9.4 put them, and hide while the world map is open so they don't cover it. Same for the focus frame. Thanks to stoned301 and Slator for the reports.
- **Learned sizes from before the over-999 fix are forgotten automatically.** Spells whose tooltip reads 1,000 or more (Bane of Agony and Shadow Word: Pain at high ranks, for example) kept a wrong learned size after v0.10.0 until `/did reset`. Now the first cast of each such spell forgets it once and the addon learns it again over a fight or two. Other spells keep what they learned. Thanks to pazzypaz.
- **Hunters: no more phantom Immolation Trap damage on the marker.** After placing an Immolation Trap, any new debuff on your target (your pet's Demoralizing Screech, your own Serpent Sting) could be taken for the trap going off, so its damage appeared on the mob you were fighting and vanished a few seconds later, again and again, even minutes after the trap was gone. Now that only happens within the trap's minute and at most once per mob, and the trap's own first tick still starts it as before. Thanks to epriv for the fix.
- **Hunters: your pet's Scorpid Poison is tracked**, with up to 5 stacks, on the mob your pet is attacking. Thanks to jakubrpawlowski.

## v0.10.0

**Restart the game fully after updating** (not just /reload): this version adds a new file.

- **Party DoTs** (issue #25): with "Share DoTs with party" ticked (Marker tab), your DoTs and your party members' add up on the marker and the kill icon, with theirs in their own color ("Party DoT color"). Everyone in the group needs DoesItDie with the option on: Forever hides other players' casts from addons, so each copy sends its own DoTs to the others. Open world only: in dungeons the game hides which mob is which, and it blocks addon messages during boss fights. Off by default. Only group members' messages are taken, so nobody outside your group can put DoTs on your marker. Thanks to epriv for the patch.
- **Execute kill icon:** when your execute or finisher would kill the target (Execute, Hammer of Wrath, Shadow Word: Death, Shadowburn, Ferocious Bite or Eviscerate), its icon shows above the kill icon. Finishers use your current combo points. The hit is estimated on the low side (from the tooltip, then learned from the damage meter after each fight), so it may show a little late but shouldn't show too early. It watches your strongest known rank. On by default; turn it off, resize or move it on the Kill icon tab. `/did exec` shows it for 5 seconds with its estimate, and says when you have no combo points or a tooltip it couldn't read.
- **Execute icon on nameplates:** the same icon also shows beside every enemy nameplate whose mob your execute would kill (finishers only on your target's plate, since combo points are your target's). Turn it on or off and size it on the Kill icon tab.
- **Immolation Trap is tracked again**, and its marker starts as the trap springs instead of a tick later. Thanks to jakubrpawlowski for the fix.
- **Rake no longer vanishes when an auto-attack is dodged or parried at the same moment.** As with Rip in v0.9.4, the addon now checks your combo points: if Rake gave you one, it landed and its marker stays. (Rake cast at 5 combo points can't be checked this way and is still dropped on a dodge.)
- **Druid Lacerate:** recasting it adds a stack and refreshes the duration instead of losing the DoT, and the marker counts every stack.
- **No more once-a-second stutter after long sessions** (issue #36). A layering check on the target frame ran every second even with nothing to show, and got slower as other addons hung frames there. It now only runs while the marker or kill icon is showing, and stops after 300 frames. If it's ever slow, the `/did debug` log says so once (`SLOW layer check`).
- **Spells that deal over 999 damage are read correctly**, for DoTs and for the execute icon. Tooltips like "1,002 Shadow damage" were read as 2 damage, so the marker for high ranks (Shadow Word: Pain and Bane of Agony rank 6, among others) was only a sliver. Thanks to pazzypaz, octy and everyone who reported it on CurseForge.
- **Options window:** tabs with many settings (Nameplates, Focus) scroll instead of running into the buttons at the bottom.
- **Smaller fixes**, thanks to Ironship: the marker and kill icon no longer show over the world map; Pick (Advanced tab) no longer picks an overlay bar on the target frame where the marker can't show; no false finisher icon at 0 combo points; `/did reset` and the options window's reset now forget the same things; steadier learned sizes for Immolate, Rake and other spells with an upfront hit when a cast was resisted; Rip and Rupture kept when their old DoT ran out just as a white swing missed; and Lacerate no longer counts a tick twice when stacked just after one.

## v0.9.4

- **Rip and Rupture no longer vanish when an auto-attack misses at the same moment.** A miss right after a finisher was always taken as the finisher missing. Now the addon checks your combo points: if they were spent, the finisher landed and its marker stays.
- **Blizzard's own Mouseover Cast** (Options > Combat, no macro needed): DoTs now go on the mob under your mouse, even when it has the same name as your target. Thanks to gagunk for the report.

## v0.9.3

**Restart the game fully after updating** (not just /reload): this version adds a new file.

- **Russian client:** your DoTs are read on Russian (ruRU) clients, and the options window, `/did help` and chat messages are in Russian (Advanced > Window language, or Auto on a Russian client). Thanks to donesvad for the translation. If a DoT isn't picked up, a `/did debug` log helps.
- **Targeting the next mob over a corpse:** with action targeting, a DoT no longer lands on the corpse of your last kill when the next mob is your soft target.
- **Steadier estimates:** a DoT that hasn't ticked yet keeps the size it was cast with, so ticks on another mob don't shift its marker.
- **Learning from the damage meter is more careful:** it no longer learns wrong sizes when a cast had no known target, a DoT was out of sight, or two pulls ran together, and it splits off upfront hits (Rake, Flame Shock) correctly.
- **Pick (Advanced tab)** finds health bars that unit frame addons moved into unnamed holders (EllesmereUI).
- Thanks to Ironship for the last four.

- **Rend and other bleeds:** the marker no longer runs out before the last tick. Melee hits landing just before a tick were taken for it and pulled the DoT's timing earlier. Thanks to Nomad1506 for the report.
- **Mouseover casts:** DoTs cast with a `/cast [@mouseover]` macro now go on the mob under your mouse, not only on your target. Thanks to user_yvdmerb29jzj4lxi for the report.
- **Nameplates and focus frame: health bars that drain to the right.** A new "Marker fills" setting (Nameplates and Focus tabs) puts the marker on the right end of the bar. By default it follows the health bar's own direction. Thanks to huldan_megroyn for the idea.

## v0.9.1

- **DoTs no longer vanish a few seconds after casting.** Forever now hides the damage numbers of hits during combat, so no tick was ever recognized and every DoT was dropped as resisted. Ticks are now recognized by their timing and school, and the marker counts down for the DoT's whole duration. Thanks to quintanilha6 for the fix and jasondotsetHacked for finding the cause (issue #26).
- **Estimates include your spell power and attack power again:** after each fight, the real size of your DoTs' ticks is learned from Blizzard's damage meter, so the next casts start from it. Thanks to w4sspr.
- **ElvUI:** no more stuttering with a custom ElvUI target or focus frame set under Advanced. Thanks to timoschuetzle.
- **BetterBlizzFrames:** the marker now matches its bigger health bars, on the target and focus frames. Thanks to user_z6d65m38isuskaek for the report.

## v0.9.0

**Restart the game fully after updating** (not just /reload): this version adds a new file.

- **For addon authors:** a public API, so unit frame, nameplate and UI addons can show DoesItDie's estimate on their own frames. See API.md on GitHub. Thanks to curse-wa for the idea.

## v0.8.4

- **Threat Plates:** the nameplate marker now really shows on its health bar (v0.8.2's fix looked in the wrong place). No setting needed: you can clear anything typed under Advanced > Nameplate health bar. Thanks to adamkm123 and WEEDWIZARD420__.
- **German:** the addon's chat messages and its description in the AddOns list are in German too. Thanks to Cortexyn.

## v0.8.3

**Restart the game fully after updating** (not just /reload): this version adds new files.

- **Portuguese (Brazil) and Chinese (Traditional and Simplified) clients:** your DoTs are read there too. If one isn't picked up, a `/did debug` log helps (issues #19 and #20 on GitHub).

## v0.8.2

**Restart the game fully after updating** (not just /reload): this version adds a new file.

- **Plater:** the nameplate kill icon is back (it went missing in v0.7.0 with some nameplate addons), and Plater's health bar is found more reliably. Thanks to tuwzz for the report.
- **Threat Plates:** the nameplate marker finds its health bar too.
- **Korean client:** your DoTs are read on Korean (koKR) clients. If one isn't picked up, a `/did debug` log helps (issue #18 on GitHub).
- **German options window:** set Advanced > Window language to Deutsch (or Auto on a German client), then /reload. Thanks to thecodingcortex.
- **French client fixes:** Immolation and Plaie d'agonie are read again. Thanks to gou-gouze.
- **Tracking fixes** (thanks to Ironship):
  - Two DoTs of the same school ticking at the same moment are both counted (one was dropped before).
  - A DoT whose ticks a shield absorbs is no longer dropped.
  - A melee hit landing just before a bleed's tick is no longer learned as the bleed's size.
  - Combo points built on one mob are no longer used for a finisher on the next.
  - DoTs cast on your soft or mouseover target go on that mob, and never on a friendly target.

## v0.8.1

- **Plater and other nameplate addons:** the nameplate marker finds their health bars automatically. If yours still doesn't show it, Advanced > Nameplate health bar takes the path to its bar.

## v0.8.0

**Restart the game fully after updating** (not just /reload): this version adds new files.

- **Focus frame:** the marker and kill icon also show on your focus's health bar (Blizzard's, EllesmereUI's, or a custom one under Advanced), with its own tab (Focus) for its look and a focus frame in the options preview. `/cast [@focus]` macros put the DoT on your focus. Thanks to toughnuts99 for the patch.
- **Dungeons:** where mobs can't be told apart by ID, DoTs are tracked per mob through its nameplate, so tab-dotting a pack works (needs enemy nameplates on). Thanks to Staypuft.
- **Window language** setting (Advanced): the options window can now be translated. No translations yet; see issue #10 on GitHub if you'd like to help.
- The options window is a little wider, so all tabs fit.

## v0.7.1

- **Immolation Trap** is tracked. The DoT starts on whichever mob springs the trap.

## v0.7.0

**Other UIs**

- **EllesmereUI:** the marker sits on EllesmereUI's nameplates and target frame health bars, and the kill icon on
  its portrait.
- **Platynator:** the nameplate marker and kill icon anchor to Platynator's plates.
- Nameplate addons that hide Blizzard's bar no longer get a stray box above the plate.

**Languages:** German, Spanish and French clients read your DoTs. If something isn't picked up on your client, a
`/did debug` log helps a lot.

**New**

- **Estimate while casting:** DoTs with a cast time (Immolate) show as soon as you start casting, and disappear if
  the cast is interrupted. Can be turned off under Advanced.
- **Learned tick sizes viewer** (Advanced > View, or `/did ticks`): what each of your DoTs really ticks for next to
  its tooltip, with spell icons and tooltips. Shift-click a spell to link it.
- Kill icon size up to 128, on the target frame and on nameplates.
- New default nameplate look: school colors, stripes and a dashed gold outline. Saved settings are kept.
- An icon in the AddOns list.

**Fixes**

- A bleed on a mob immune to it no longer shows on the health bar.
- The kill icon and marker no longer stay on a dead mob's nameplate.

Thanks to Merryfett, cdhawke, Ironship, 13Karl, gou-gouze, toughnuts99 and Zephancode on GitHub.
