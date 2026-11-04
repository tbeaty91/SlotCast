-- SlotCast :: Slots
-- Bar number -> action slot range, reading a slot's contents, and turning that
-- into the secure attributes a click binding needs.

local ADDON, ns = ...

ns.Slots = {}
local Slots = ns.Slots

------------------------------------------------------------------------------
-- bar -> first action slot
--
-- Nothing here is hard-coded if it can be asked for instead. Slot ranges differ
-- between clients (and the aliasing is genuinely confusing: slots 25-72 are both
-- "pages 3-6 of the main bar" and "the four side/bottom multibars"), so the real
-- mapping is read off the action buttons themselves at runtime.
------------------------------------------------------------------------------

ns.BAR_NAMES = {
    [1] = "Bar 1 (main)",
    [2] = "Bar 2 (bottom left)",
    [3] = "Bar 3 (bottom right)",
    [4] = "Bar 4 (right)",
    [5] = "Bar 5 (right 2)",
    [6] = "Bar 6",
    [7] = "Bar 7",
    [8] = "Bar 8",
}

ns.SLOTS_PER_BAR = 12

-- The button that owns slot 1 of each bar. Asking the button which action slot
-- it drives is the only mapping that survives a client we have never seen:
-- whatever the ranges are, and however many bars exist, the buttons know.
local BAR_BUTTON = {
    [1] = "ActionButton",
    [2] = "MultiBarBottomLeftButton",
    [3] = "MultiBarBottomRightButton",
    [4] = "MultiBarRightButton",
    [5] = "MultiBarLeftButton",
    [6] = "MultiBar5Button",
    [7] = "MultiBar6Button",
    [8] = "MultiBar7Button",
}

function ns.BarButtonPrefix(bar)
    return BAR_BUTTON[bar]
end

-- Ask bar `bar`'s first button which action slot it is currently driving.
-- Returns nil if that bar does not exist on this client.
local function ProbeBase(bar)
    local name = BAR_BUTTON[bar]
    if not name then return nil end

    local button = _G[name .. "1"]
    if type(button) ~= "table" then return nil end
    if button.IsForbidden and button:IsForbidden() then return nil end

    -- `action` is the field Blizzard's action button mixin keeps up to date;
    -- the attribute is the secure copy of the same thing. Either will do.
    local ok, slot = pcall(function() return button.action end)
    if not ok or type(slot) ~= "number" then
        if type(button.GetAttribute) ~= "function" then return nil end
        local ok2, value = pcall(button.GetAttribute, button, "action")
        slot = ok2 and value or nil
    end

    if type(slot) == "number" and slot >= 1 then return slot end
    return nil
end

-- Does this bar exist on this client at all?
function Slots.BarExists(bar)
    return ProbeBase(bar) ~= nil
end

-- Highest bar number this client actually has.
function Slots.MaxBar()
    local max = 0
    for bar = 1, 8 do
        if Slots.BarExists(bar) then max = bar end
    end
    return max
end

-- First action slot of the given bar. Probing wins; the table below is only a
-- fallback for the moment before the bars are built, or a client that names its
-- buttons differently.
-- Only the ranges that have held across every client go here, and 12.1
-- confirmed all five. Bars 6-8 are deliberately absent: they sat at 73-108 when
-- they were introduced and are at 145-180 on 12.1.0, so there is no safe value
-- to guess. An unprobeable bar reports as unavailable instead, because binding
-- the wrong action slot is far worse than binding nothing.
local FALLBACK_BASE = {
    [1] = 1,    -- Action Bar 1  (main bar, page 1)      1-12
    [2] = 61,   -- Action Bar 2  (MultiBarBottomLeft)   61-72
    [3] = 49,   -- Action Bar 3  (MultiBarBottomRight)  49-60
    [4] = 25,   -- Action Bar 4  (MultiBarRight)        25-36
    [5] = 37,   -- Action Bar 5  (MultiBarLeft)         37-48
}

-- Returns nil when the bar cannot be located on this client.
function Slots.BaseFor(bar)
    local probed = ProbeBase(bar)
    if probed then return probed end

    if bar == 1 then
        -- Bar 1 pages on stance, stealth, dragonriding and vehicles. Probing
        -- handles that for free (the button reports its current slot); this is
        -- the arithmetic version for when probing is unavailable.
        local page
        if HasOverrideActionBar and HasOverrideActionBar() and GetOverrideBarIndex then
            page = GetOverrideBarIndex()
        elseif HasVehicleActionBar and HasVehicleActionBar() and GetVehicleBarIndex then
            page = GetVehicleBarIndex()
        else
            page = GetActionBarPage() or 1
        end
        return (page - 1) * ns.SLOTS_PER_BAR + 1
    end

    return FALLBACK_BASE[bar]
end

-- Kept for display only; BaseFor is the truth.
ns.BAR_BASE = FALLBACK_BASE

-- Absolute action slot for index 1..12 on the configured bar, or nil if the bar
-- cannot be located. Every caller must handle nil: no binding beats a wrong one.
function Slots.SlotFor(index)
    local base = Slots.BaseFor(ns.db and ns.db.bar or 8)
    if not base then return nil end
    return base + index - 1
end

-- Does this absolute slot belong to the bar we are sourcing from?
function Slots.OwnsSlot(slot)
    local base = Slots.BaseFor(ns.db and ns.db.bar or 8)
    if not base then return false end
    return slot >= base and slot < base + ns.SLOTS_PER_BAR
end

------------------------------------------------------------------------------
-- visual grid
--
-- Edit Mode lets a bar be laid out as rows x columns, and the order slots fill
-- that shape differs between clients. Rather than hard-code a fold order (which
-- would also break the moment the bar is reshaped), read where the buttons
-- actually are on screen and cluster them into rows and columns. This measures
-- the real layout on any client, including ones that did not exist when this
-- was written.
------------------------------------------------------------------------------

-- Returns grid (slot index -> {row, col}), rowCount, colCount -- or nil.
function Slots.GridLayout(bar)
    bar = bar or (ns.db and ns.db.bar) or 8
    local prefix = BAR_BUTTON[bar]
    if not prefix then return nil end

    local points, w, h = {}, nil, nil
    for index = 1, ns.SLOTS_PER_BAR do
        local button = _G[prefix .. index]
        if type(button) == "table" and not (button.IsForbidden and button:IsForbidden()) then
            local ok, x, y = pcall(function() return button:GetCenter() end)
            if ok and type(x) == "number" and type(y) == "number" then
                points[#points + 1] = { index = index, x = x, y = y }
                if not w then
                    local okw, bw, bh = pcall(function() return button:GetWidth(), button:GetHeight() end)
                    if okw then w, h = bw, bh end
                end
            end
        end
    end

    if #points < 2 then return nil end

    -- Half a button is a forgiving threshold: comfortably larger than the gap
    -- within a row, comfortably smaller than the step between rows.
    local tolY = math.max(4, (h or 30) * 0.5)
    local tolX = math.max(4, (w or 30) * 0.5)

    -- Cluster both axes globally rather than per row, so a ragged final row
    -- still lands in the right columns.
    local byY = {}
    for i, p in ipairs(points) do byY[i] = p end
    table.sort(byY, function(a, b) return a.y > b.y end)  -- top row first
    local row, lastY = 0, nil
    for _, p in ipairs(byY) do
        if lastY == nil or math.abs(p.y - lastY) > tolY then
            row = row + 1
            lastY = p.y
        end
        p.row = row
    end

    local byX = {}
    for i, p in ipairs(points) do byX[i] = p end
    table.sort(byX, function(a, b) return a.x < b.x end)  -- left column first
    local col, lastX = 0, nil
    for _, p in ipairs(byX) do
        if lastX == nil or math.abs(p.x - lastX) > tolX then
            col = col + 1
            lastX = p.x
        end
        p.col = col
    end

    local grid = {}
    for _, p in ipairs(points) do
        grid[p.index] = { row = p.row, col = p.col }
    end
    return grid, row, col
end

-- Which axis of a grid should carry the mouse button.
--
-- Mouse buttons are scarce -- three comfortable, five at the absolute most --
-- while modifier combinations are plentiful, eight of them. So the shorter axis
-- carries buttons and the longer one carries modifiers. That reads a 3-wide bar
-- and a 3-tall bar correctly without anyone having to say which is which.
--
-- Returns "col", "row", or "enumerate" for shapes with no usable axis (a single
-- line of twelve, or a grid too big on both sides).
function ns.GridButtonAxis(rows, cols)
    if not rows or not cols then return "enumerate" end
    if rows <= 1 or cols <= 1 then return "enumerate" end
    if cols <= rows and cols <= 5 then return "col" end
    if rows < cols and rows <= 5 then return "row" end
    return "enumerate"
end

-- Honours an explicit override, otherwise decides from the shape.
function ns.ResolvedGridAxis(rows, cols)
    local setting = (ns.db and ns.db.gridAxis) or "auto"
    if setting == "col" or setting == "row" then return setting, true end
    return ns.GridButtonAxis(rows, cols), false
end

------------------------------------------------------------------------------
-- combos
------------------------------------------------------------------------------

ns.BUTTON_NAMES = { [1] = "Left", [2] = "Right", [3] = "Middle", [4] = "Button 4", [5] = "Button 5" }

local BUTTON_FROM_ARG = {
    LeftButton = 1, RightButton = 2, MiddleButton = 3, Button4 = 4, Button5 = 5,
}

function ns.ButtonNumber(arg)
    return BUTTON_FROM_ARG[arg] or tonumber(arg:match("^Button(%d)$") or "")
end

function ns.MakeCombo(button, alt, ctrl, shift)
    local p = ""
    if alt   then p = p .. "alt-"   end
    if ctrl  then p = p .. "ctrl-"  end
    if shift then p = p .. "shift-" end
    return p .. button
end

-- "alt-shift-1" -> "alt-shift-", "1"
function ns.SplitCombo(combo)
    local prefix, button = combo:match("^(.-)(%d+)$")
    return prefix or "", tonumber(button)
end

function ns.ComboText(combo)
    local prefix, button = ns.SplitCombo(combo)
    local parts = {}
    if prefix:find("alt-")   then parts[#parts + 1] = "Alt"   end
    if prefix:find("ctrl-")  then parts[#parts + 1] = "Ctrl"  end
    if prefix:find("shift-") then parts[#parts + 1] = "Shift" end
    parts[#parts + 1] = ns.BUTTON_NAMES[button] or ("Button " .. tostring(button))
    return table.concat(parts, " + ")
end

------------------------------------------------------------------------------
-- special (non-slot) bindings
--
-- These exist so the ordinary left-click-to-target and right-click-for-menu
-- behaviour is something you own rather than something you lose. Anything not
-- listed in the config is left exactly as the unit frame had it.
------------------------------------------------------------------------------

ns.SPECIALS = {
    { key = "target", label = "Target unit" },
    { key = "menu",   label = "Unit menu"   },
    { key = "focus",  label = "Set focus"   },
    { key = "assist", label = "Assist unit" },
    { key = "follow", label = "Follow unit" },
}

-- What this client calls "target the unit" and "open the unit menu".
--
-- Do not guess these. SecureActionButtonTemplate documents "togglemenu", but
-- Blizzard's own unit frames carry "*type2 = menu" -- a different verb, handled
-- by SecureUnitButton_OnClick rather than the generic action handler. Setting
-- the wrong one produces a click that silently does nothing.
--
-- So read the verbs off a real frame instead. Whatever this client uses to open
-- its own menus is what SlotCast uses too.
local DEFAULT_VERBS = { target = "target", menu = "togglemenu" }
local detectedVerbs

function ns.FrameVerb(which)
    -- Manual override, for when detection picks the wrong one on a client
    -- nobody has seen. "auto" defers to the detection below.
    if which == "menu" then
        local override = ns.db and ns.db.menuVerb
        if override == "menu" or override == "togglemenu" then return override end
    end

    if detectedVerbs then return detectedVerbs[which] end

    local sample = ns.Secure and ns.Secure.SampleFrame and ns.Secure.SampleFrame()
    if not sample then
        -- Nothing to learn from yet; answer from the defaults without caching,
        -- so the real values are picked up once frames exist.
        return DEFAULT_VERBS[which]
    end

    local verbs = { target = DEFAULT_VERBS.target, menu = DEFAULT_VERBS.menu }

    local okTarget, targetVerb = pcall(sample.GetAttribute, sample, "*type1")
    if okTarget and type(targetVerb) == "string" and targetVerb ~= "" then
        verbs.target = targetVerb
    end

    -- "menu" is not a generic action type. SecureUnitButton_OnClick special-
    -- cases it and calls frame.menu(); if that function does not exist the
    -- click falls through to the generic handler, which has never heard of
    -- "menu", and silently does nothing.
    --
    -- On 12.1 the frames still carry "*type2 = menu" but have no menu
    -- function -- the real right-click menu comes from C_ClickBindings now.
    -- So the attribute is not evidence; the function is.
    local okMenuFn, menuFn = pcall(function() return sample.menu end)
    local hasMenuFn = okMenuFn and type(menuFn) == "function"

    local okMenu, menuVerb = pcall(sample.GetAttribute, sample, "*type2")
    if hasMenuFn and okMenu and type(menuVerb) == "string" and menuVerb ~= "" then
        verbs.menu = menuVerb
    else
        verbs.menu = "togglemenu"
    end

    detectedVerbs = verbs
    return verbs[which]
end

function ns.WipeFrameVerbs()
    detectedVerbs = nil
end

-- Can this client open a unit menu from a secure attribute at all?
--
-- Two verbs exist and both are dead on 12.1: "menu" needs frame.menu, which no
-- longer exists, and "togglemenu" is not handled either. Unit menus moved to
-- C_ClickBindings, which an addon cannot invoke from an attribute. Rather than
-- keep offering a binding that silently does nothing, say so.
------------------------------------------------------------------------------
-- delegating to Blizzard's click bindings
--
-- Unit menus (and targeting) moved to C_ClickBindings, which an addon cannot
-- drive from a secure attribute -- but it CAN be written to. So for those two
-- actions, hand the click to Blizzard's system and make sure SlotCast writes
-- nothing for it: our specific attribute would otherwise override the wildcard
-- one their binding produces.
------------------------------------------------------------------------------

-- Actions that Blizzard's click-binding system owns on clients that have one.
-- Targeting and the unit menu both live there now, so SlotCast shows what is
-- bound rather than offering a second, competing place to bind it.
local BLIZZARD_OWNED = { menu = true, target = true }

function ns.BlizzardOwns(value)
    if type(value) ~= "string" or not BLIZZARD_OWNED[value] then return false end
    if (ns.db and ns.db.blizzDelegate) == "off" then return false end
    return ns.Conflicts and ns.Conflicts.Available() and true or false
end

-- Kept as the old name for the plan builder.
ns.IsDelegated = ns.BlizzardOwns

function ns.MenuSupported()
    local sample = ns.Secure and ns.Secure.SampleFrame and ns.Secure.SampleFrame()
    if not sample then return true end  -- unknown; do not cry wolf
    local ok, menuFn = pcall(function() return sample.menu end)
    return ok and type(menuFn) == "function"
end

------------------------------------------------------------------------------
-- which stroke bindings fire on
--
-- RegisterForClicks is per FRAME, not per binding, so the whole frame commits
-- to press or release. That matters: casting on press is worth real milliseconds
-- in competitive play, which is why the client has a cvar for it at all.
--
-- The catch is that the built-in action types "target", "focus", "assist" and
-- "menu" do not run on the press stroke. But three of those four have macro
-- equivalents that do -- a macro is just script execution and runs whenever the
-- click handler runs. So only the unit menu genuinely forces release, and only
-- when it is actually bound.
------------------------------------------------------------------------------

-- Bindings that have no press-stroke equivalent.
local NEEDS_RELEASE = { menu = true }

function ns.ClickStroke()
    local mode = (ns.db and ns.db.clickStroke) or "auto"
    if mode ~= "auto" then return mode end

    for _, value in pairs(ns.db.binds) do
        if type(value) == "string" and NEEDS_RELEASE[value] then return "up" end
    end

    -- When Blizzard's click bindings own the unit menu, the menu is bound
    -- THERE, not in ns.db.binds -- so the loop above never sees it, and every
    -- managed frame used to go to press-stroke and silently lose right-click
    -- (and Blizzard's click-to-target), which also run on release. Found
    -- live on WoW Forever launch day. The menu is always reachable through
    -- Blizzard's bindings, so treat it as bound.
    if ns.BlizzardOwns("menu") then return "up" end
    return "down"
end

function ns.FiresOnDown()
    local stroke = ns.ClickStroke()
    return stroke == "down" or stroke == "both"
end

-- Bindings that need the release stroke but are configured not to get it.
function ns.StrandedBindings()
    if not ns.FiresOnDown() then return {} end
    local out = {}
    for combo, value in pairs(ns.db.binds) do
        if type(value) == "string" and NEEDS_RELEASE[value] then
            out[#out + 1] = { combo = combo, action = value }
        end
    end
    return out
end

local SPECIAL_SPEC = {
    -- On the press stroke these become macros, which run on either stroke.
    -- Same effect, no loss of cast responsiveness elsewhere on the frame.
    -- Always the macro form, on either stroke. The built-in "target" / "focus"
    -- / "assist" action types are increasingly vestigial -- 12.1 frames still
    -- advertise "*type1 = target" while the real targeting comes from
    -- C_ClickBindings -- whereas a macro is plain script execution and cannot
    -- quietly stop being supported. @mouseover is exactly right for a click
    -- binding: the cursor is over the frame by definition.
    target = function()
        return { type = "macro", key = "macrotext", value = "/target [@mouseover,exists]" }
    end,

    focus = function()
        return { type = "macro", key = "macrotext", value = "/focus [@mouseover,exists]" }
    end,

    assist = function()
        return { type = "macro", key = "macrotext", value = "/assist [@mouseover,exists]" }
    end,

    -- No macro command opens a unit menu, so this one has no press-stroke form.
    menu = function() return { type = ns.FrameVerb("menu") } end,

    -- There is no "follow" action type, and RunMacroText gets no unit, so this
    -- one leans on mouseover -- which is always correct for a click-cast, since
    -- the cursor is over the frame by definition.
    follow = function() return { type = "macro", key = "macrotext", value = "/follow [@mouseover,exists]" } end,
}

------------------------------------------------------------------------------
-- reading a slot
------------------------------------------------------------------------------

local function SpellName(id)
    if C_Spell and C_Spell.GetSpellInfo then
        local info = C_Spell.GetSpellInfo(id)
        if info and info.name then return info.name end
    end
    if GetSpellInfo then return (GetSpellInfo(id)) end
    return nil
end

-- A spell's subtext. On a rank-enabled client this is the localised rank
-- string -- "Rank 2", "Rang 2", "Rango 2" -- which is exactly the text the
-- cast parser expects inside the parentheses. Never build it by hand: the
-- word is translated and only the client knows the right one.
local function SpellRank(id)
    local rank

    if C_Spell and C_Spell.GetSpellSubtext then
        local ok, value = pcall(C_Spell.GetSpellSubtext, id)
        if ok then rank = value end
    end
    if (not rank or rank == "") and GetSpellSubtext then
        local ok, value = pcall(GetSpellSubtext, id)
        if ok then rank = value end
    end
    if (not rank or rank == "") and GetSpellInfo then
        -- Classic-era signature returns rank as the second value.
        local ok, _, value = pcall(GetSpellInfo, id)
        if ok then rank = value end
    end

    if type(rank) ~= "string" or rank == "" then return nil end

    -- Retail uses subtext for all sorts of things that are not ranks: dungeon
    -- names ("Pit of Saron"), systems ("Skyriding", "Battle Pets") -- and, on
    -- 12.1, "Battle for Azeroth Pathfinder" whose subtext is literally
    -- "Rank 2". A digit test alone is not enough.
    if not rank:find("%d") then return nil end

    return rank
end

-- Is "Name(Rank 2)" a real rank selector on this client?
--
-- The obvious test -- does the parenthesised form resolve to a spell -- is
-- worthless, and retail 12.1 proved it: C_Spell.GetSpellInfo strips the
-- parenthetical and happily resolves the base name, so
-- "Revive Battle Pets(Battle Pets)" came back valid. Every non-rank subtext
-- passed.
--
-- What a parenthetical cannot fake is CHANGING which spell is named. On a
-- client with ranks, "Renew" resolves to the highest rank and "Renew(Rank 2)"
-- resolves to rank 2 -- different spell ids. On a client without ranks both
-- resolve to the same id, because the suffix was ignored.
--
-- The one case this reports "no" on a genuinely ranked client is a slot holding
-- the HIGHEST rank, where both forms name the same spell. Casting rankless
-- there is identical in effect, so the false negative is free.
--
-- Backstop in case a client's resolver ever strips the parenthetical: a second
-- test that needs no name parsing at all. The slot holds a different spell than
-- the bare name resolves to, and that spell's subtext is ALSO a rank string,
-- and a different one. Retail flavour fails it (the bare name resolves to the
-- slot's own spell); a lower rank in the slot passes it. (WoW Forever 1.60.1
-- does honour the parenthetical -- the name test alone works there.)
local rankFormCache = {}

local function ResolveSpellID(identifier)
    if C_Spell and C_Spell.GetSpellInfo then
        local ok, info = pcall(C_Spell.GetSpellInfo, identifier)
        if ok and type(info) == "table" then return info.spellID end
        return nil
    end
    if _G.GetSpellInfo then
        -- Classic signature: name, rank, icon, castTime, minRange, maxRange, spellID
        local packed = { pcall(_G.GetSpellInfo, identifier) }
        if packed[1] and packed[2] then return packed[8] end
    end
    return nil
end

ns.ResolveSpellID = ResolveSpellID

-- Returns usable, plainID, rankedID (the ids are for diagnostics).
-- `slotID` is optional; without it only the name test runs.
local function RankIsSelectable(name, rank, slotID)
    local key = name .. "\1" .. rank .. "\1" .. tostring(slotID)
    local cached = rankFormCache[key]
    if cached ~= nil then return cached[1], cached[2], cached[3] end

    local plainID  = ResolveSpellID(name)
    local rankedID = ResolveSpellID(("%s(%s)"):format(name, rank))

    local usable = (rankedID ~= nil) and (plainID ~= nil) and (rankedID ~= plainID)

    if not usable and slotID and plainID and slotID ~= plainID then
        local topRank = SpellRank(plainID)
        usable = (topRank ~= nil) and (topRank ~= rank)
    end

    rankFormCache[key] = { usable, plainID, rankedID }
    return usable, plainID, rankedID
end

ns.RankIsSelectable = RankIsSelectable
ns.SpellRank = SpellRank

function ns.WipeRankCache()
    wipe(rankFormCache)
end

local SHORT_BUTTON = { [1] = "L", [2] = "R", [3] = "M", [4] = "4", [5] = "5" }

-- "alt-shift-1" -> "AS-L", for drawing on an action button.
function ns.ShortCombo(combo)
    if not combo then return "" end
    local prefix, button = ns.SplitCombo(combo)
    local mods = ""
    if prefix:find("alt-")   then mods = mods .. "A" end
    if prefix:find("ctrl-")  then mods = mods .. "C" end
    if prefix:find("shift-") then mods = mods .. "S" end
    return (mods ~= "" and (mods .. "-") or "") .. (SHORT_BUTTON[button] or tostring(button))
end

-- Which combo, if any, is bound to this slot index.
function ns.ComboForSlot(index)
    for combo, value in pairs(ns.db.binds) do
        if value == index then return combo end
    end
end

-- "Rank 2" -> "R2", for the cramped options row.
function ns.ShortRank(rank)
    local n = rank and rank:match("%d+")
    return n and ("R" .. n) or "R?"
end

------------------------------------------------------------------------------
-- rank mode
--
-- Every action slot holds one specific rank -- in Classic each rank is its own
-- spell ID and its own spellbook entry, so there is no rankless thing to drag.
-- The binding therefore has to choose which string to emit:
--
--   "slot"    -> "Renew(Rank 2)"  cast exactly what is in the slot
--   "highest" -> "Renew"          cast the highest rank learned
--
-- This is per-slot on purpose. Downranking is the entire reason ranks matter,
-- and a healer wants Flash Heal at max and Greater Heal at Rank 3 at the same
-- time, from two different clicks.
------------------------------------------------------------------------------

ns.RANK_MODES = { slot = "slot", highest = "highest" }

function ns.RankModeFor(index)
    if type(index) ~= "number" then return ns.db and ns.db.rankMode or "slot" end
    local overrides = ns.db and ns.db.rankOverrides
    return (overrides and overrides[index]) or (ns.db and ns.db.rankMode) or "slot"
end

function ns.SetRankModeFor(index, mode)
    if not ns.db.rankOverrides then ns.db.rankOverrides = {} end
    ns.db.rankOverrides[index] = (mode ~= ns.db.rankMode) and mode or nil
end

-- Returns a spec table describing what to put on the button, or nil for empty.
--   { type = <secure action type>, key = <payload attribute>, value = <payload>,
--     label = <human text>, icon = <texture>, note = <caveat for the UI> }
-- Wrap a cast string for the configured cast mode.
--   "spell" -> type="spell",  the secure handler passes the frame's unit
--   "macro" -> type="macro",  "/cast [@mouseover] ..." as a fallback if a
--              client's CastSpellByName rejects the parenthesised rank form
local function CastSpec(castString, label, icon, rank, mode)
    -- /stopcasting has to travel with the cast, so this forces the macro form.
    -- The cost is losing the frame's unit inheritance, hence @mouseover -- which
    -- is correct for a click binding anyway, since the cursor is over the frame.
    local stopFirst = ns.db and ns.db.stopCastingFix

    if stopFirst or (ns.db and ns.db.castMode) == "macro" then
        local macrotext = (stopFirst and "/stopcasting\n" or "")
            .. "/cast [@mouseover,exists][] " .. castString
        return {
            type = "macro", key = "macrotext", value = macrotext,
            label = label, icon = icon, rank = rank, rankMode = mode, cast = castString,
        }
    end
    return {
        type = "spell", key = "spell", value = castString,
        label = label, icon = icon, rank = rank, rankMode = mode, cast = castString,
    }
end

-- `index` is the 1..12 slot position, needed to look up its rank mode. It is
-- optional: without it the global default applies.
function Slots.ReadSlot(slot, index)
    if not slot or not HasAction(slot) then return nil end

    local kind, id = GetActionInfo(slot)
    local icon = GetActionTexture(slot)
    if not kind then return nil end

    if kind == "spell" then
        local name = SpellName(id)
        if not name then return nil end

        local rank = SpellRank(id)
        local mode = ns.RankModeFor(index)

        -- "Renew(Rank 2)" casts that rank exactly; "Renew" casts the highest
        -- rank known. The parentheses are the cast parser's own syntax, so the
        -- rank string has to be the client's localised one, not a rebuilt one.
        -- A subtext is only usable as a rank if naming it actually selects a
        -- different spell than the bare name. Anything else is flavour text.
        -- A rank subtext that fails the test is usually the HIGHEST rank known.
        -- It still gets the rank/max toggle: the two cast the same spell today,
        -- but differ once a higher rank is learned. The cast stays rankless
        -- until then (identical in effect, and safe if the subtext was only
        -- flavour); the next refresh after learning a rank sees a real rank.
        local topRank
        if rank and not RankIsSelectable(name, rank, id) then
            if ResolveSpellID(name) == id then topRank = rank end
            rank = nil
        end

        local castString = name
        local label = name
        if rank then
            if mode == "highest" then
                label = ("%s |cff808080(max)|r"):format(name)
            else
                castString = ("%s(%s)"):format(name, rank)
                label = ("%s |cff80c0ff(%s)|r"):format(name, rank)
            end
        elseif topRank then
            label = mode == "highest" and ("%s |cff808080(max)|r"):format(name)
                or ("%s |cff80c0ff(%s)|r"):format(name, topRank)
        end

        -- type="spell" is the one that matters: SecureActionButton_OnClick
        -- resolves the frame's own unit attribute and casts on it, so this
        -- works on any registered unit frame with no per-frame macro text.
        local spec = CastSpec(castString, label, icon, rank, mode)
        spec.topRank = topRank
        return spec

    elseif kind == "item" then
        local name = (C_Item and C_Item.GetItemNameByID and C_Item.GetItemNameByID(id))
                  or (GetItemInfo and GetItemInfo(id))
                  or ("item:" .. id)
        return { type = "item", key = "item", value = "item:" .. id, label = name, icon = icon }

    elseif kind == "macro" then
        local body = GetMacroBody(id) or ""
        local name = (GetMacroInfo(id)) or ("Macro " .. id)
        -- A macro gets no unit from the secure handler; it runs exactly as
        -- typed. Unless it carries its own @mouseover/@target conditional it
        -- will act on the current target, not the frame you clicked.
        local note = not body:find("@", 1, true)
            and "Macro has no @mouseover - it will act on your current target, not the clicked unit."
            or nil
        return { type = "macro", key = "macrotext", value = body, label = name, icon = icon, note = note }

    elseif kind == "summonmount" then
        local mountName = C_MountJournal and C_MountJournal.GetMountInfoByID and (C_MountJournal.GetMountInfoByID(id))
        if mountName then
            return { type = "macro", key = "macrotext", value = "/cast " .. mountName, label = mountName, icon = icon }
        end
        return { unsupported = true, label = "Mount", icon = icon, note = "Mount could not be resolved." }

    elseif kind == "equipmentset" then
        local name = tostring(id)
        return { type = "macro", key = "macrotext", value = "/equipset " .. name, label = "Equip: " .. name, icon = icon }

    elseif kind == "flyout" then
        return { unsupported = true, label = "Flyout", icon = icon,
                 note = "Flyouts cannot be click-cast - they need a popup. Put the individual spell in the slot instead." }

    else
        return { unsupported = true, label = kind, icon = icon,
                 note = ("Action type '%s' is not supported as a click binding."):format(kind) }
    end
end

-- What a bind value resolves to, whether it is a slot index or a special.
function Slots.ResolveBind(value)
    if type(value) == "number" then
        return Slots.ReadSlot(Slots.SlotFor(value), value)  -- SlotFor may be nil; ReadSlot handles it
    end
    local build = SPECIAL_SPEC[value]
    if not build then return nil end
    local spec = build()
    local label
    for _, s in ipairs(ns.SPECIALS) do
        if s.key == value then label = s.label break end
    end
    return { type = spec.type, key = spec.key, value = spec.value, label = label or value, special = true }
end

------------------------------------------------------------------------------
-- the plan
--
-- A flat list of {attribute name, value} pairs that describes the whole binding
-- set. Building it once and handing the same list to every frame keeps the
-- secure writes identical across frames and makes restoring originals easy.
------------------------------------------------------------------------------

ns.PAYLOAD_KEYS = { "spell", "item", "macrotext", "macro", "action" }

Slots.plan = {}
Slots.planAttrs = {}

function Slots.BuildPlan()
    local plan, attrs = {}, {}

    local function put(name, value)
        plan[#plan + 1] = { attr = name, value = value }
        attrs[name] = true
    end

    if ns.db.enabled then
        for combo, value in pairs(ns.db.binds) do
            local prefix, button = ns.SplitCombo(combo)
            if button then
                -- A delegated click is Blizzard's. Write nils rather than
                -- skipping, so any attribute we set previously is cleared --
                -- a leftover would override their binding and look like this
                -- feature simply not working.
                local spec = not ns.IsDelegated(value) and Slots.ResolveBind(value) or nil
                local live = spec and not spec.unsupported and spec.type

                put(prefix .. "type" .. button, live or nil)
                -- Always write every payload key, nil included. Otherwise a
                -- stale "shift-spell1" survives a change from spell to item and
                -- the secure handler picks up the wrong one.
                for _, key in ipairs(ns.PAYLOAD_KEYS) do
                    put(prefix .. key .. button, (live and spec.key == key) and spec.value or nil)
                end
            end
        end
    end

    Slots.plan, Slots.planAttrs = plan, attrs
    return plan
end

function Slots.PrintPlan()
    local n = 0
    for combo, value in pairs(ns.db.binds) do
        local spec = Slots.ResolveBind(value)
        local what = spec and spec.label or "|cff888888empty|r"
        if spec and spec.unsupported then what = "|cffff5555" .. (spec.label or "?") .. " (unsupported)|r" end
        local src = type(value) == "number" and ("slot %d"):format(value) or "action"
        if spec and spec.cast then src = ("%s, casts \"%s\""):format(src, spec.cast) end
        ns.Print("  %s -> %s (%s)", ns.ComboText(combo), what, src)
        n = n + 1
    end
    if n == 0 then ns.Print("  no bindings configured") end
end
