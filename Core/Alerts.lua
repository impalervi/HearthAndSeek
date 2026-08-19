-------------------------------------------------------------------------------
-- HearthAndSeek: Alerts.lua
--
-- User-defined zone alerts. An alert is a named, toggleable filter combination;
-- when the player enters a zone the notifier (Modules/AlertsNotifier.lua) reports
-- how many UNCOLLECTED items matching that combination are obtainable there.
--
-- Account-wide, and a close sibling of `Collections` in shape/behaviour. Each
-- alert stores an `enabled` flag and a `filters` table with the SAME layout as
-- the catalog's live filter state (see Core/ItemFilter.lua), minus the Zone
-- dimension (the zone is the dynamic trigger) and the Collected dimension (the
-- count is always of uncollected items).
--
-- SavedVariables shape (top-level `HearthAndSeekDB.alerts`):
--
--     {
--       _order = { "Bedroom Decor", "Outdoor Set", ... },   -- creation order
--       ["Bedroom Decor"] = {
--         enabled = true,
--         filters = { sources = {...}, professions = {...}, subcategories = {...},
--                     themes = {...}, qualities = {...}, factions = {...},
--                     onlyFavorites = false, ... },
--       },
--       ["Outdoor Set"] = { ... },
--     }
--
-- Names starting with "_" are reserved for sentinels (`_order`).
-------------------------------------------------------------------------------
local _, NS = ...

NS.Alerts = NS.Alerts or {}
local Alerts = NS.Alerts

-------------------------------------------------------------------------------
-- Configuration
-------------------------------------------------------------------------------
Alerts.MAX_COUNT    = 20   -- soft cap; Create() refuses past this
Alerts.MAX_NAME_LEN = 24   -- fits the manager row's name column

-- Public-facing failure reasons returned by Create / Rename.
Alerts.ERR_EMPTY     = "empty"     -- name is "" after trim
Alerts.ERR_RESERVED  = "reserved"  -- starts with "_"
Alerts.ERR_BAD_CHAR  = "bad_char"  -- contains "|" (would corrupt chat markup)
Alerts.ERR_TOO_LONG  = "too_long"
Alerts.ERR_DUPLICATE = "duplicate"
Alerts.ERR_AT_CAP    = "at_cap"
Alerts.ERR_NOT_FOUND = "not_found"
Alerts.ERR_NO_DB     = "no_db"     -- called before Init()

-------------------------------------------------------------------------------
-- Internals
-------------------------------------------------------------------------------
local function trim(s)
    if type(s) ~= "string" then return "" end
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

--- Validate a candidate alert name. Returns nil on success, or an ERR_* string.
--- Pass `existingName` when validating a rename so the current name doesn't
--- collide with itself.
local function validateName(name, existingName)
    name = trim(name)
    if name == "" then return Alerts.ERR_EMPTY end
    if name:sub(1, 1) == "_" then return Alerts.ERR_RESERVED end
    if name:find("|", 1, true) then return Alerts.ERR_BAD_CHAR end
    if #name > Alerts.MAX_NAME_LEN then return Alerts.ERR_TOO_LONG end
    local db = Alerts._db
    if db and db[name] and name ~= existingName then
        return Alerts.ERR_DUPLICATE
    end
    return nil
end

--- Locate `name` in the order array. Returns the 1-based index or nil.
local function indexOf(name)
    local order = Alerts._db and Alerts._db._order
    if not order then return nil end
    for i, v in ipairs(order) do
        if v == name then return i end
    end
    return nil
end

-------------------------------------------------------------------------------
-- Init: bound to SavedVariables. Call from InitSavedVars after the
-- HearthAndSeekDB table is materialized. Non-destructive: only ever seeds the
-- `alerts` sub-table and reconciles it — never touches other DB keys.
-------------------------------------------------------------------------------
function Alerts.Init(saved)
    if type(saved) ~= "table" then return end
    saved.alerts = saved.alerts or {}
    saved.alerts._order = saved.alerts._order or {}
    Alerts._db = saved.alerts

    -- Reconcile _order vs actual keys: drop names whose backing record is gone,
    -- append any record present as a key but not yet in _order. Defensive
    -- against hand-edited SavedVariables.
    local present = {}
    for _, name in ipairs(Alerts._db._order) do
        present[name] = true
    end
    for i = #Alerts._db._order, 1, -1 do
        local n = Alerts._db._order[i]
        if type(Alerts._db[n]) ~= "table" then
            table.remove(Alerts._db._order, i)
            present[n] = nil
        end
    end
    for name, val in pairs(Alerts._db) do
        if name:sub(1, 1) ~= "_" and type(val) == "table" and not present[name] then
            table.insert(Alerts._db._order, name)
        end
    end

    -- Backfill fields on any record that predates them / was hand-edited, and
    -- clean up legacy data: alerts filter by top-level `categories` now and
    -- never by `subcategories`, so drop any stray subcategory set left by an
    -- earlier build (it would otherwise be counted + filtered on invisibly).
    for _, name in ipairs(Alerts._db._order) do
        local a = Alerts._db[name]
        if type(a) == "table" then
            if a.enabled == nil then a.enabled = true end
            if type(a.filters) ~= "table" then a.filters = {} end
            a.filters.subcategories = nil
        end
    end
end

-------------------------------------------------------------------------------
-- Read API
-------------------------------------------------------------------------------

--- Array of alert names in creation order.
function Alerts.List()
    local db = Alerts._db
    if not db then return {} end
    local out = {}
    for i, name in ipairs(db._order) do
        out[i] = name
    end
    return out
end

--- Number of alerts.
function Alerts.Total()
    local db = Alerts._db
    return db and #db._order or 0
end

--- Whether an alert with this exact name exists.
function Alerts.Exists(name)
    local db = Alerts._db
    return db and type(db[name]) == "table" and not name:match("^_") or false
end

--- The alert record { enabled, filters } for `name`, or nil.
function Alerts.Get(name)
    if not Alerts.Exists(name) then return nil end
    return Alerts._db[name]
end

--- The alert's filters table (by reference — callers may mutate it in place),
--- or nil if the alert doesn't exist.
function Alerts.GetFilters(name)
    local a = Alerts.Get(name)
    return a and a.filters or nil
end

--- Whether the alert is enabled. False for a missing alert.
function Alerts.IsEnabled(name)
    local a = Alerts.Get(name)
    return a and a.enabled == true or false
end

--- Whether the alert has at least one filter value selected in any dimension.
--- Filter-less alerts can't be enabled and don't fire / show as presets.
function Alerts.HasFilters(name)
    local f = Alerts.GetFilters(name)
    if type(f) ~= "table" then return false end
    -- NB: `subcategories` is intentionally absent — alerts filter by top-level
    -- `categories`, and Init() strips any legacy subcategory set on load. Keeping
    -- this list in lockstep with UI/AlertsManager's filterSummary.
    for _, key in ipairs({ "sources", "professions", "categories",
                           "themes", "qualities", "factions" }) do
        if type(f[key]) == "table" and next(f[key]) ~= nil then return true end
    end
    if f.onlyFavorites or f.recentlyAdded then return true end
    for k, v in pairs(f) do
        if v and type(k) == "string" and k:sub(1, 8) == "userCol_" then return true end
    end
    return false
end

-------------------------------------------------------------------------------
-- Write API
-------------------------------------------------------------------------------

--- Create a new (enabled, empty-filter) alert. Returns (true) on success, or
--- (false, reason) where reason is one of the ERR_* constants.
function Alerts.Create(name)
    if not Alerts._db then return false, Alerts.ERR_NO_DB end
    name = trim(name)
    local err = validateName(name)
    if err then return false, err end
    if #Alerts._db._order >= Alerts.MAX_COUNT then
        return false, Alerts.ERR_AT_CAP
    end
    Alerts._db[name] = { enabled = true, filters = {} }
    table.insert(Alerts._db._order, name)
    return true
end

--- Rename an alert, preserving its record and order position.
function Alerts.Rename(oldName, newName)
    if not Alerts._db then return false, Alerts.ERR_NO_DB end
    if not Alerts.Exists(oldName) then return false, Alerts.ERR_NOT_FOUND end
    newName = trim(newName)
    if newName == oldName then return true end
    local err = validateName(newName, oldName)
    if err then return false, err end
    Alerts._db[newName] = Alerts._db[oldName]
    Alerts._db[oldName] = nil
    local idx = indexOf(oldName)
    if idx then Alerts._db._order[idx] = newName end
    return true
end

--- Delete an alert.
function Alerts.Delete(name)
    if not Alerts._db then return false, Alerts.ERR_NO_DB end
    if not Alerts.Exists(name) then return false, Alerts.ERR_NOT_FOUND end
    Alerts._db[name] = nil
    local idx = indexOf(name)
    if idx then table.remove(Alerts._db._order, idx) end
    return true
end

--- Enable / disable an alert. Silent no-op if it doesn't exist.
function Alerts.SetEnabled(name, enabled)
    local a = Alerts.Get(name)
    if not a then return false, Alerts.ERR_NOT_FOUND end
    a.enabled = enabled and true or false
    return true
end
