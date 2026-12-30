local DB_DEFAULTS = {
    autolog = true, hud = false, locked = false, onlyBuffs = false, announce = true,
    point = { "CENTER", "UIParent", "CENTER", 0, 200 },
    winPoint = { "CENTER", "UIParent", "CENTER", 0, 0 },
}
local WORLD_BUFFS = {
    "Rallying Cry of the Dragonslayer", "Warchief's Blessing", "Might of Stormwind",
    "Fengus' Ferocity", "Mol'dar's Moxie", "Slip'kik's Savvy", "Songflower Serenade",
    "Spirit of Zandalar", "Sayge's Dark Fortune",
}
local MAX_LIVE = 500
local issecret = issecretvalue or function() return false end
local hud, hudText, win
local seen = {}          -- enemy players seen lately: key -> {name, level, class, race, guild, buffs = {name = time}}
local lastLive = 0       -- time of the last kill added live

local function say(msg) print("|cff9d7cffBuffBreaker|r: " .. msg) end

local function data()
    return BuffBreakerData or { total = 0, kb_buffs = 0, kills = 0, kb = 0, by_buff = {}, updated = "never", log = {} }
end

-- a value from the game, or nil if the call failed or the game keeps it hidden
local function get(f, ...)
    if type(f) ~= "function" then return nil end
    local ok, a, b = pcall(f, ...)
    if not ok or issecret(a) then return nil end
    if issecret(b) then b = nil end
    return a, b
end

-- Forever names have a first and a last name. Returns "first last" and "first", lower case.
local function nameKey(name)
    if type(name) ~= "string" or issecret(name) then return nil end
    local words = {}
    for w in name:gsub("%-", " "):gmatch("%S+") do words[#words + 1] = w:lower() end
    if #words == 0 then return nil end
    return words[1] .. (words[2] and (" " .. words[2]) or ""), words[1]
end
local function norm(name) return (nameKey(name)) end

-- same player, even when one side only has the first name
local function sameName(a, b)
    local ka, fa = nameKey(a)
    local kb, fb = nameKey(b)
    if not ka or not kb then return false end
    if ka == kb then return true end
    return fa == fb and (ka == fa or kb == fb)
end

-- full name of a unit: the game gives the last name where other versions give the realm
local function unitFullName(unit)
    local first, last = get(UnitName, unit)
    if unit == "player" and not last then first, last = get(UnitFullName, "player") end
    if type(first) ~= "string" then return nil end
    if type(last) == "string" and last ~= "" then
        last = last:gsub("%-.*$", "")
        if last ~= "" then return first .. " " .. last end
    end
    return first
end

local function wbName(name)
    if type(name) ~= "string" then return nil end
    for _, w in ipairs(WORLD_BUFFS) do
        if name == w or name:sub(1, #w) == w then return w == "Sayge's Dark Fortune" and name or w end
    end
end

local function titleClass(file)
    if type(file) ~= "string" then return nil end
    return file:sub(1, 1) .. file:sub(2):lower()
end

local function ensureLogging()
    if not BuffBreakerDB.autolog or InCombatLockdown() then return end
    local ok, on = pcall(LoggingCombat)
    if ok and not on and pcall(LoggingCombat, true) then say("combat logging on") end
end

local function classColor(cls)
    local c = type(cls) == "string" and RAID_CLASS_COLORS and RAID_CLASS_COLORS[cls:upper()]
    return c and ("|c" .. (c.colorStr or "ffffffff")) or "|cffffffff"
end

-- remember enemy players you see -------------------------------------------------
local function scanUnit(unit)
    if not get(UnitExists, unit) or not get(UnitIsPlayer, unit) or not get(UnitIsEnemy, "player", unit) then return end
    local name = unitFullName(unit)
    local key = norm(name)
    if not key then return end
    local e = seen[key] or { buffs = {} }
    seen[key] = e
    e.name, e.t = name, time()
    local lvl = get(UnitLevel, unit)
    if type(lvl) == "number" and lvl > 0 then e.level = lvl end
    local _, file = get(UnitClass, unit)
    e.class = titleClass(file) or e.class
    e.race = get(UnitRace, unit) or e.race
    e.guild = get(GetGuildInfo, unit) or e.guild
    -- world buffs: the game may hide another player's buffs, mostly in combat
    local reader = C_UnitAuras and C_UnitAuras.GetAuraDataByIndex
    if not reader then return end
    local found, readable, now = {}, true, time()
    for i = 1, 40 do
        local ok, aura = pcall(reader, unit, i, "HELPFUL")
        if not ok or issecret(aura) then readable = false break end
        if not aura then break end
        local ok2, nm = pcall(function() return aura.name end)
        if not ok2 or issecret(nm) then readable = false break end
        local w = wbName(nm)
        if w then found[w] = true end
    end
    if readable then
        e.buffs = {}
        for w in pairs(found) do e.buffs[w] = now end
    end
end

local function pruneSeen()
    local cutoff = time() - 7200
    for k, e in pairs(seen) do if (e.t or 0) < cutoff then seen[k] = nil end end
end

-- a kill, the moment it happens -----------------------------------------------------
local refreshWin, refreshHud

local UNKNOWN = "Unknown player"
local PAIR_WINDOW = 6    -- seconds: an unnamed kill this close to a named one is the same kill

local function addLive(name, rank, honor)
    local now = time()
    local key = norm(name)
    if not key and now - lastLive <= PAIR_WINDOW then return end
    local reuse
    if key then
        for i, l in ipairs(BuffBreakerDB.live) do
            if (l.at or 0) < now - PAIR_WINDOW then break end
            if l.victim == UNKNOWN then reuse = i break end
        end
    end
    for _, l in ipairs(BuffBreakerDB.live) do   -- the same kill seen twice: keep one, add what's new
        if key and (l.at or 0) >= now - 10 and sameName(l.victim, name) then
            l.rank, l.honor = l.rank or rank, l.honor or honor
            if #(l.victim or "") < #(name or "") and not name:find("%-") then l.victim = name end
            return
        end
    end
    local e = key and seen[key]
    if not e and key then   -- only the first name: the player seen most recently with it
        local best
        for _, s in pairs(seen) do
            if sameName(s.name, name) and (not best or (s.t or 0) > (best.t or 0)) then best = s end
        end
        e = best
    end
    e = e or {}
    local buffs = {}
    for w, t in pairs(e.buffs or {}) do if now - t < 3600 then buffs[#buffs + 1] = w end end
    table.sort(buffs)
    local k = {
        t = date("%Y-%m-%d %H:%M:%S"), at = now, live = true,
        victim = e.name or (name and name:gsub("%-", " ")) or UNKNOWN, level = e.level, class = e.class, race = e.race, guild = e.guild,
        zone = get(GetRealZoneText) or get(GetZoneText), subzone = get(GetSubZoneText),
        rank = rank, honor = honor, buffs = buffs, me = unitFullName("player"),
    }
    if k.subzone == "" then k.subzone = nil end
    local map = C_Map and get(C_Map.GetBestMapForUnit, "player")
    local pos = map and get(C_Map.GetPlayerMapPosition, map, "player")
    if pos then
        local ok, x, y = pcall(pos.GetXY, pos)
        if ok and not issecret(x) and not issecret(y) and x and y then
            k.x, k.y = math.floor(x * 1000 + 0.5) / 10, math.floor(y * 1000 + 0.5) / 10
        end
    end
    if reuse then
        local old = BuffBreakerDB.live[reuse]
        k.t, k.at = old.t, old.at
        k.rank, k.honor = k.rank or old.rank, k.honor or old.honor
        BuffBreakerDB.live[reuse] = k
    else
        table.insert(BuffBreakerDB.live, 1, k)
    end
    while #BuffBreakerDB.live > MAX_LIVE do table.remove(BuffBreakerDB.live) end
    lastLive = now
    if BuffBreakerDB.announce then
        local bits = {}
        if k.level then bits[#bits + 1] = tostring(k.level) end
        if k.class then bits[#bits + 1] = k.class end
        local who = k.victim .. (#bits > 0 and (" (" .. table.concat(bits, " ") .. ")") or "")
        say("killed " .. who .. ". " .. (#buffs > 0 and ("World buffs: |cffffd100" .. table.concat(buffs, ", ") .. "|r") or "No world buffs seen."))
    end
    if refreshHud then refreshHud() end
    if refreshWin and win and win:IsShown() then refreshWin() end
end

-- deaths you see: catches kills that give no honor, like low-level players ----------
local HIT_WINDOW = 25    -- seconds since you last cast at them (DoTs can finish them)
local recentHit = {}     -- key -> time you last cast at them
local alive = {}         -- key -> true once seen alive
local lastCombat = 0

local function markHit(name)
    local key, first = nameKey(name)
    if key then recentHit[key] = time() end
    if first then recentHit[first] = time() end
end

local function checkUnit(unit)
    if not get(UnitExists, unit) or not get(UnitIsPlayer, unit) or not get(UnitIsEnemy, "player", unit) then return end
    local name = unitFullName(unit)
    local key, first = nameKey(name)
    if not key then return end
    local ok, dead = pcall(UnitIsDeadOrGhost, unit)
    if not ok or issecret(dead) then return end
    if not dead then
        alive[key] = true
        return
    end
    if not alive[key] or get(UnitIsFeignDeath, unit) then return end
    alive[key] = nil
    local now = time()
    local last = recentHit[key] or recentHit[first]
    local hit = last and now - last <= HIT_WINDOW
    local fighting = (InCombatLockdown() or now - lastCombat <= HIT_WINDOW)
        and (get(UnitIsUnit, unit, "target") or get(UnitIsUnit, unit, "focus"))
    if hit or fighting then addLive(name) end
end

local function checkAll()
    pcall(checkUnit, "target")
    pcall(checkUnit, "focus")
    pcall(checkUnit, "mouseover")
    for i = 1, 40 do pcall(checkUnit, "nameplate" .. i) end
end

local HONOR_FORMATS = {
    { COMBATLOG_HONORGAIN or "%s dies, honorable kill Rank: %s (Estimated Honor Points: %d)", rank = 2, honor = 3 },
    { COMBATLOG_HONORGAIN_NO_RANK or "%s dies, honorable kill (Estimated Honor Points: %d)", honor = 2 },
}
for _, f in ipairs(HONOR_FORMATS) do
    local p = f[1]:gsub("([%(%)%.%+%-%*%?%[%]%^%$])", "%%%1")
    p = p:gsub("%%s", "(.+)"):gsub("%%d", "(%%d+)")
    f.pattern = "^" .. p .. "$"
end

local function noteUnmatched(msg)
    local d = BuffBreakerDB.honorDebug or {}
    BuffBreakerDB.honorDebug = d
    table.insert(d, 1, { t = date("%Y-%m-%d %H:%M:%S"), zone = get(GetRealZoneText),
                         msg = (type(msg) == "string" and not issecret(msg)) and msg or nil,
                         hidden = issecret(msg) or nil, kind = type(msg) })
    while #d > 5 do table.remove(d) end
end

local function onHonorMessage(msg)
    if type(msg) ~= "string" or issecret(msg) then noteUnmatched(msg) return false end
    for _, f in ipairs(HONOR_FORMATS) do
        local caps = { msg:match(f.pattern) }
        if caps[1] then
            addLive(caps[1], f.rank and caps[f.rank], f.honor and tonumber(caps[f.honor]))
            return true
        end
    end
    noteUnmatched(msg)
    return false
end

local lastHK
local function hkCount()
    local hk = get(GetPVPSessionStats)
    return type(hk) == "number" and hk or nil
end

local function onPvPKillCount()
    -- backup for when the honor message can't be read: only when the kill count really went up
    local hk = hkCount()
    if not hk or not lastHK or hk <= lastHK then lastHK = hk or lastHK return end
    lastHK = hk
    C_Timer.After(3, function()
        if time() - lastLive <= PAIR_WINDOW then return end
        local name
        if get(UnitIsPlayer, "target") and get(UnitIsEnemy, "player", "target") and get(UnitIsDeadOrGhost, "target") then
            scanUnit("target")
            name = unitFullName("target")
        end
        addLive(name)
    end)
end

-- synced kills from the combat log, merged with live ones ---------------------------
local function toTime(s)
    if type(s) ~= "string" then return nil end
    local y, mo, d, h, mi, se = s:match("(%d+)-(%d+)-(%d+) (%d+):(%d+):?(%d*)")
    if not y then return nil end
    return time({ year = tonumber(y), month = tonumber(mo), day = tonumber(d), hour = tonumber(h), min = tonumber(mi), sec = tonumber(se) or 0 })
end

local function mergedKills()
    local out, used, liveOnlyBuffs, liveOnlyKills = {}, {}, 0, 0
    local live = BuffBreakerDB.live
    for _, s in ipairs(data().log or {}) do
        local st, m = toTime(s.t), nil
        for i, l in ipairs(live) do
            if not used[i] and st and l.at and sameName(l.victim, s.victim) and math.abs(l.at - st) <= 120 then
                m = l
                used[i] = true
                break
            end
        end
        if m then
            local c = {}
            for a, v in pairs(s) do c[a] = v end
            for _, f in ipairs({ "level", "race", "guild", "subzone", "x", "y", "rank", "honor" }) do c[f] = m[f] end
            c.class = c.class or m.class
            out[#out + 1] = c
        else
            out[#out + 1] = s
        end
    end
    for i, l in ipairs(live) do
        if not used[i] then
            out[#out + 1] = l
            liveOnlyKills = liveOnlyKills + 1
            liveOnlyBuffs = liveOnlyBuffs + #(l.buffs or {})
        end
    end
    table.sort(out, function(a, b) return (a.t or "") > (b.t or "") end)
    return out, liveOnlyBuffs, liveOnlyKills
end

local function savePoint(frame, key)
    local a, _, b, x, y = frame:GetPoint()
    BuffBreakerDB[key] = { a, "UIParent", b, x, y }
end

local function backdrop(f, alpha)
    f:SetBackdrop({ bgFile = "Interface\\Buttons\\WHITE8x8", edgeFile = "Interface\\Buttons\\WHITE8x8", edgeSize = 1 })
    f:SetBackdropColor(0.05, 0.05, 0.07, alpha)
    f:SetBackdropBorderColor(0.62, 0.49, 1, 0.8)
end

-- small counter box, off unless /bb hud ---------------------------------------------
refreshHud = function()
    if not hud then return end
    local _, liveBuffs = mergedKills()
    hudText:SetText(("World buffs taken: |cffffffff%d|r"):format((data().total or 0) + liveBuffs))
    hud:SetWidth(hudText:GetStringWidth() + 16)
    hud:SetShown(BuffBreakerDB.hud)
end

local function buildHud()
    hud = CreateFrame("Frame", "BuffBreakerHud", UIParent, "BackdropTemplate")
    hud:SetHeight(22)
    backdrop(hud, 0.6)
    local p = BuffBreakerDB.point
    hud:SetPoint(p[1], UIParent, p[3], p[4], p[5])
    hud:SetMovable(true)
    hud:EnableMouse(true)
    hud:RegisterForDrag("LeftButton")
    hud:SetScript("OnDragStart", function(self)
        if not BuffBreakerDB.locked then self.dragging = true; self:StartMoving() end
    end)
    hud:SetScript("OnDragStop", function(self) self:StopMovingOrSizing(); savePoint(self, "point") end)
    hud:SetScript("OnMouseUp", function(self)   -- a click opens the kill log; a drag only moves the box
        if self.dragging then self.dragging = nil return end
        if win then win:SetShown(not win:IsShown()) end
    end)
    hud:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_BOTTOM")
        GameTooltip:AddLine("Click to open the kill log")
        if not BuffBreakerDB.locked then GameTooltip:AddLine("Drag to move", 0.7, 0.7, 0.7) end
        GameTooltip:Show()
    end)
    hud:SetScript("OnLeave", function() GameTooltip:Hide() end)
    hudText = hud:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    hudText:SetPoint("CENTER")
end

-- kill log window ---------------------------------------------------------------------
local COLS = {
    { key = "t", title = "When", w = 124 },
    { key = "victim", title = "Player", w = 128 },
    { key = "level", title = "Lvl", w = 30, right = true },
    { key = "class", title = "Class", w = 62 },
    { key = "zone", title = "Where", w = 138 },
    { key = "buffs", title = "World buffs", w = 210 },
    { key = "killer", title = "Killing blow", w = 104 },
}
local ROW_H, rows = 18, {}
local GRAY = "|cff888888"

local function cellText(k, key)
    if key == "t" then return (k.live and "|cff9d7cff\226\128\162|r " or "") .. (k.t or ""):sub(1, 16) end
    if key == "level" then return k.level and tostring(k.level) or (k.ilvl and (GRAY .. "i" .. k.ilvl .. "|r") or "") end
    if key == "class" then return k.class and (classColor(k.class) .. k.class .. "|r") or (GRAY .. "?|r") end
    if key == "zone" then return k.subzone and (k.subzone .. GRAY .. ", " .. (k.zone or "") .. "|r") or (k.zone or "") end
    if key == "buffs" then
        if not k.buffs or #k.buffs == 0 then return GRAY .. (k.live and "none seen" or "none") .. "|r" end
        return "|cffffd100" .. #k.buffs .. "|r  " .. table.concat(k.buffs, ", ")
    end
    if key == "killer" then
        if k.kind == "kb" then return "|cff9d7cffYou|r" end
        if k.live then return GRAY .. "\226\128\148|r" end
        return k.killer or (GRAY .. "?|r")
    end
    return k[key] and tostring(k[key]) or ""
end

local function tipLine(label, value)
    if value ~= nil and value ~= "" then GameTooltip:AddDoubleLine(label, tostring(value), 0.7, 0.7, 0.7, 1, 1, 1) end
end

local function showRowTip(row)
    local k = row.kill
    if not k then return end
    GameTooltip:SetOwner(row, "ANCHOR_CURSOR")
    GameTooltip:AddLine(classColor(k.class) .. (k.victim or "?") .. "|r")
    tipLine("When", k.t)
    tipLine("Where", k.subzone and (k.subzone .. ", " .. (k.zone or "")) or k.zone)
    if k.x and k.y then tipLine("Coordinates", ("%.1f, %.1f"):format(k.x, k.y)) end
    tipLine("Level", k.level)
    tipLine("Race", k.race)
    tipLine("Class", k.class)
    tipLine("Guild", k.guild)
    tipLine("Item level", k.ilvl)
    tipLine("Max health", k.hp)
    tipLine("PvP rank", k.rank)
    tipLine("Honor", k.honor)
    if not k.live then
        tipLine("Killing blow", (k.kind == "kb" and "You" or (k.killer or "?")) .. (k.spell and (" (" .. k.spell .. ")") or ""))
        tipLine("Your damage", k.dmg)
    end
    tipLine("Your character", k.me)
    GameTooltip:AddLine(" ")
    if k.buffs and #k.buffs > 0 then
        GameTooltip:AddLine(k.live and "World buffs seen on them" or "World buffs taken", 1, 0.82, 0)
        for _, b in ipairs(k.buffs) do GameTooltip:AddLine("  " .. b, 1, 1, 1) end
    else
        GameTooltip:AddLine(k.live and "No world buffs seen" or "No world buffs", 0.6, 0.6, 0.6)
    end
    if k.live then GameTooltip:AddLine("Logged live. The killing blow, spell and your damage come from your combat log, and fill in when it's checked.", 0.6, 0.6, 0.6, true) end
    GameTooltip:Show()
end

local function makeRow(parent, i)
    local row = CreateFrame("Button", nil, parent)
    row:SetHeight(ROW_H)
    row:SetPoint("TOPLEFT", 0, -(i - 1) * ROW_H)
    row:SetPoint("RIGHT", parent, "RIGHT")
    local bg = row:CreateTexture(nil, "BACKGROUND")
    bg:SetAllPoints()
    bg:SetColorTexture(1, 1, 1, i % 2 == 0 and 0.04 or 0)
    local hl = row:CreateTexture(nil, "HIGHLIGHT")
    hl:SetAllPoints()
    hl:SetColorTexture(0.62, 0.49, 1, 0.15)
    row.cells = {}
    local x = 4
    for c, col in ipairs(COLS) do
        local fs = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        fs:SetPoint("LEFT", x, 0)
        fs:SetWidth(col.w - 6)
        fs:SetJustifyH(col.right and "RIGHT" or "LEFT")
        fs:SetWordWrap(false)
        row.cells[c] = fs
        x = x + col.w
    end
    row:SetScript("OnEnter", showRowTip)
    row:SetScript("OnLeave", function() GameTooltip:Hide() end)
    return row
end

refreshWin = function()
    if not win then return end
    local d = data()
    local all, liveBuffs, liveKills = mergedKills()
    local liveWithBuffs = 0
    for _, k in ipairs(all) do if k.live and k.buffs and #k.buffs > 0 then liveWithBuffs = liveWithBuffs + 1 end end
    win.summary:SetText(("World buffs taken |cffffffff%d|r    kills with world buffs |cffffffff%d|r    your killing blows |cffffffff%d|r    player kills |cffffffff%d|r")
        :format((d.total or 0) + liveBuffs, (d.kills or 0) + liveWithBuffs, d.kb or 0, (d.kb or 0) + (d.assist or 0) + liveKills))
    win.updated:SetText("Combat log checked " .. (d.updated or "never") .. (liveKills > 0 and ("  \194\183  " .. liveKills .. " live, not checked yet") or ""))
    local list = {}
    for _, k in ipairs(all) do
        if not BuffBreakerDB.onlyBuffs or (k.buffs and #k.buffs > 0) then list[#list + 1] = k end
    end
    for i, k in ipairs(list) do
        local row = rows[i] or makeRow(win.content, i)
        rows[i] = row
        row.kill = k
        for c, col in ipairs(COLS) do row.cells[c]:SetText(cellText(k, col.key)) end
        row:Show()
    end
    for i = #list + 1, #rows do rows[i]:Hide(); rows[i].kill = nil end
    win.content:SetHeight(math.max(1, #list * ROW_H))
    win.empty:SetShown(#list == 0)
end

local function buildWin()
    local width = 12
    for _, col in ipairs(COLS) do width = width + col.w end
    win = CreateFrame("Frame", "BuffBreakerWindow", UIParent, "BackdropTemplate")
    win:SetSize(width + 30, 420)
    backdrop(win, 0.95)
    local p = BuffBreakerDB.winPoint
    win:SetPoint(p[1], UIParent, p[3], p[4], p[5])
    win:SetFrameStrata("DIALOG")
    win:SetMovable(true)
    win:SetClampedToScreen(true)
    win:EnableMouse(true)
    win:RegisterForDrag("LeftButton")
    win:SetScript("OnDragStart", win.StartMoving)
    win:SetScript("OnDragStop", function(self) self:StopMovingOrSizing(); savePoint(self, "winPoint") end)
    win:Hide()
    tinsert(UISpecialFrames, "BuffBreakerWindow")

    local title = win:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
    title:SetPoint("TOPLEFT", 12, -10)
    title:SetText("BuffBreaker")
    local close = CreateFrame("Button", nil, win, "UIPanelCloseButton")
    close:SetPoint("TOPRIGHT", 2, 2)

    win.summary = win:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    win.summary:SetPoint("TOPLEFT", 12, -36)

    local only = CreateFrame("CheckButton", nil, win, "UICheckButtonTemplate")
    only:SetSize(22, 22)
    only:SetPoint("TOPRIGHT", -150, -30)
    only:SetChecked(BuffBreakerDB.onlyBuffs)
    only:SetScript("OnClick", function(self) BuffBreakerDB.onlyBuffs = self:GetChecked() and true or false; refreshWin() end)
    local onlyText = win:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    onlyText:SetPoint("LEFT", only, "RIGHT", 2, 0)
    onlyText:SetText("Only world buff kills")

    local x = 16
    for _, col in ipairs(COLS) do
        local h = win:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
        h:SetPoint("TOPLEFT", x, -60)
        h:SetWidth(col.w - 6)
        h:SetJustifyH(col.right and "RIGHT" or "LEFT")
        h:SetText(col.title)
        x = x + col.w
    end
    local rule = win:CreateTexture(nil, "ARTWORK")
    rule:SetColorTexture(0.62, 0.49, 1, 0.5)
    rule:SetPoint("TOPLEFT", 12, -74)
    rule:SetPoint("TOPRIGHT", -12, -74)
    rule:SetHeight(1)

    local scroll = CreateFrame("ScrollFrame", "BuffBreakerScroll", win, "UIPanelScrollFrameTemplate")
    scroll:SetPoint("TOPLEFT", 12, -78)
    scroll:SetPoint("BOTTOMRIGHT", -30, 28)
    win.content = CreateFrame("Frame", nil, scroll)
    win.content:SetSize(width, 1)
    scroll:SetScrollChild(win.content)

    win.empty = win:CreateFontString(nil, "OVERLAY", "GameFontDisable")
    win.empty:SetPoint("CENTER", 0, -20)
    win.empty:SetText("No kills logged yet.")

    win.updated = win:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
    win.updated:SetPoint("BOTTOMLEFT", 12, 10)
    local hint = win:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
    hint:SetPoint("BOTTOMRIGHT", -12, 10)
    hint:SetText("|cff9d7cff\226\128\162|r live")

    win:SetScript("OnShow", refreshWin)
end

-- events and commands --------------------------------------------------------------
local ev = CreateFrame("Frame")
for _, e in ipairs({ "ADDON_LOADED", "PLAYER_ENTERING_WORLD", "ZONE_CHANGED_NEW_AREA", "PLAYER_REGEN_ENABLED",
                     "PLAYER_REGEN_DISABLED", "CHAT_MSG_COMBAT_HONOR_GAIN", "PLAYER_PVP_KILLS_CHANGED",
                     "PLAYER_TARGET_CHANGED", "UPDATE_MOUSEOVER_UNIT", "NAME_PLATE_UNIT_ADDED", "PLAYER_FOCUS_CHANGED",
                     "NAME_PLATE_UNIT_REMOVED", "UNIT_HEALTH", "UNIT_FLAGS", "UNIT_SPELLCAST_SENT", "UNIT_SPELLCAST_SUCCEEDED" }) do
    pcall(ev.RegisterEvent, ev, e)
end
local lastScanAll = 0
ev:SetScript("OnEvent", function(_, event, arg, ...)
    if event == "ADDON_LOADED" then
        if arg ~= "BuffBreaker" then return end
        BuffBreakerDB = BuffBreakerDB or {}
        BuffBreakerDB.shown = nil
        for k, v in pairs(DB_DEFAULTS) do if BuffBreakerDB[k] == nil then BuffBreakerDB[k] = v end end
        BuffBreakerDB.live = BuffBreakerDB.live or {}
        if not BuffBreakerDB.v3 then
            BuffBreakerDB.onlyBuffs = false
            BuffBreakerDB.v3 = true
        end
        local live, keep = BuffBreakerDB.live, {}
        for i, l in ipairs(live) do
            local dupe = false
            if l.victim == UNKNOWN then
                for j = math.max(1, i - 3), math.min(#live, i + 3) do
                    local o = live[j]
                    if j ~= i and o.victim ~= UNKNOWN and math.abs((o.at or 0) - (l.at or 0)) <= PAIR_WINDOW then dupe = true break end
                end
            end
            if not dupe then keep[#keep + 1] = l end
        end
        BuffBreakerDB.live = keep
        buildHud()
        buildWin()
        refreshHud()
        if C_Timer and C_Timer.NewTicker then C_Timer.NewTicker(0.5, checkAll) end
    elseif event == "UNIT_HEALTH" or event == "UNIT_FLAGS" or event == "NAME_PLATE_UNIT_REMOVED" then
        pcall(checkUnit, arg)
    elseif event == "UNIT_SPELLCAST_SENT" then
        if arg == "player" then
            local target = ...  -- UNIT_SPELLCAST_SENT: unit, target name, cast id, spell id
            if type(target) == "string" and not issecret(target) and target ~= "" then markHit(target) end
        end
    elseif event == "UNIT_SPELLCAST_SUCCEEDED" then
        if arg == "player" and get(UnitIsPlayer, "target") and get(UnitIsEnemy, "player", "target") then
            markHit(unitFullName("target"))
        end
    elseif event == "CHAT_MSG_COMBAT_HONOR_GAIN" then
        pcall(onHonorMessage, arg)
    elseif event == "PLAYER_PVP_KILLS_CHANGED" then
        pcall(onPvPKillCount)
    elseif event == "PLAYER_TARGET_CHANGED" then
        pcall(scanUnit, "target")
        pcall(checkUnit, "target")
    elseif event == "UPDATE_MOUSEOVER_UNIT" then
        pcall(scanUnit, "mouseover")
    elseif event == "PLAYER_FOCUS_CHANGED" then
        pcall(scanUnit, "focus")
    elseif event == "NAME_PLATE_UNIT_ADDED" then
        pcall(scanUnit, arg)
        pcall(checkUnit, arg)
    elseif event == "PLAYER_REGEN_DISABLED" then
        lastCombat = time()
        -- last look at everyone around before buffs go hidden in combat
        if time() - lastScanAll > 2 then
            lastScanAll = time()
            pcall(scanUnit, "target")
            for i = 1, 40 do pcall(scanUnit, "nameplate" .. i) end
        end
    else
        if event == "PLAYER_ENTERING_WORLD" then lastHK = hkCount() end
        if event == "PLAYER_REGEN_ENABLED" then lastCombat = time() end
        local cutoff = time() - 600
        for k, t in pairs(recentHit) do if t < cutoff then recentHit[k] = nil end end
        pruneSeen()
        ensureLogging()
    end
end)

SLASH_BUFFBREAKER1 = "/bb"
SLASH_BUFFBREAKER2 = "/buffbreaker"
SlashCmdList.BUFFBREAKER = function(msg)
    msg = (msg or ""):lower():match("^%s*(.-)%s*$")
    if msg == "" then
        win:SetShown(not win:IsShown())
    elseif msg == "hud" then
        BuffBreakerDB.hud = not BuffBreakerDB.hud
        refreshHud()
    elseif msg == "lock" or msg == "unlock" then
        BuffBreakerDB.locked = (msg == "lock")
        say(BuffBreakerDB.locked and "counter box locked" or "counter box unlocked, drag to move")
    elseif msg == "log" then
        BuffBreakerDB.autolog = not BuffBreakerDB.autolog
        say("auto combat logging " .. (BuffBreakerDB.autolog and "on" or "off"))
        ensureLogging()
    elseif msg == "chat" then
        BuffBreakerDB.announce = not BuffBreakerDB.announce
        say("kill messages in chat " .. (BuffBreakerDB.announce and "on" or "off"))
    else
        say("/bb  kill log  |  /bb hud  counter box  |  /bb chat  kill messages  |  /bb log  auto combat logging  |  /bb lock, /bb unlock")
    end
end
