-------------------------------------------------------------------------------
-- HearthAndSeek: AlertsNotifier.lua
--
-- The event-driven glue for zone alerts. Watches for zone changes, resolves the
-- player's current map to catalog-zone granularity, and — for each enabled alert
-- — reports in chat how many UNCOLLECTED items matching that alert's filters are
-- obtainable in the zone. All the real logic lives in Core/AlertsEngine.lua
-- (pure, unit-tested); this file is the WoW-API wiring: events, C_Map, ownership
-- priming, and chat output.
--
-- Cadence: fires whenever the resolved zone CHANGES (a short debounce collapses
-- the burst of ZONE_CHANGED* events for one transition, and indoor/outdoor or
-- sub-area flips within the same zone don't re-fire; leaving and returning does).
-- Zero-count alerts are suppressed.
-------------------------------------------------------------------------------
local _, NS = ...

NS.AlertsNotifier = NS.AlertsNotifier or {}
local AlertsNotifier = NS.AlertsNotifier

local DEBOUNCE = 1.0          -- seconds; collapses the ZONE_CHANGED* burst
local zoneIndex = nil         -- cached mapID -> { decorID, ... }
local lastZone  = nil         -- last resolved zone we notified for
local pending   = false       -- debounce guard
local ownershipWait = false   -- retry guard while the ownership cache warms up

-------------------------------------------------------------------------------
-- Helpers
-------------------------------------------------------------------------------
local function getPlayerFaction()
    local f = UnitFactionGroup and UnitFactionGroup("player")
    if f == "Alliance" or f == "Horde" then return f end
    return nil  -- Neutral (unchosen Pandaren) -> count both factions' vendors
end

-- Build (once) the mapID -> decorIDs index from the full catalog, unioning every
-- obtainable location and respecting the player's faction. Cached; rebuilt only
-- if invalidated (see below).
local function ensureIndex()
    if zoneIndex then return zoneIndex end
    if not (NS.CatalogData and NS.CatalogData.Items and NS.AlertsEngine) then return nil end
    zoneIndex = NS.AlertsEngine.BuildZoneIndex(NS.CatalogData.Items, {
        dropMobs      = NS.CatalogData.DropMobs,
        playerFaction = getPlayerFaction(),
    })
    return zoneIndex
end

-- Drop the cached index (e.g. if faction/catalog ever change under us).
function AlertsNotifier.InvalidateIndex()
    zoneIndex = nil
end

local function alertsGloballyEnabled()
    -- Opt-out: only an explicit false disables. Missing key = on by default.
    return not (NS.db and NS.db.settings and NS.db.settings.alertsEnabled == false)
end

-- Resolve the player's current map up to a catalog zone the index knows.
local function currentZoneMapID(index)
    if not (C_Map and C_Map.GetBestMapForUnit) then return nil end
    local playerMap = C_Map.GetBestMapForUnit("player")
    if not playerMap then return nil end
    return NS.AlertsEngine.ResolvePlayerZone(playerMap, index, {
        getParent = function(m)
            local info = C_Map.GetMapInfo(m)
            return info and info.parentMapID
        end,
        trustedZoneIDs = NS.CatalogData and NS.CatalogData.TrustedZoneIDs,
    })
end

-- Public: the set of decorIDs obtainable in the player's CURRENT zone, using the
-- exact same union + faction logic the notifications count with, plus the zone's
-- display name. Powers the "current zone only" Alert Filters option so its
-- catalog view matches the chat notification. Returns:
--   set, zoneName  when the zone resolves (set may be empty for a known-but-empty
--                  zone — e.g. a city the catalog treats as its own zone)
--   nil            when the zone can't be resolved (not in the world, an instance…)
-- Same, for an explicit zone mapID (used by the chat "[View]" link, whose
-- notification may be clicked long after the player has moved on).
function AlertsNotifier.GetZoneItemSet(zoneMap)
    local index = ensureIndex()
    if not index or type(zoneMap) ~= "number" then return nil end
    local set = {}
    local list = index[zoneMap]
    if list then
        for _, id in ipairs(list) do set[id] = true end
    end
    local info = C_Map and C_Map.GetMapInfo and C_Map.GetMapInfo(zoneMap)
    return set, (info and info.name) or nil
end

function AlertsNotifier.GetCurrentZoneItemSet()
    local index = ensureIndex()
    if not index then return nil end
    local zoneMap = currentZoneMapID(index)
    if not zoneMap then return nil end
    return AlertsNotifier.GetZoneItemSet(zoneMap)
end

local function notify(name, count, zoneName, zoneMap)
    if not (NS.Utils and NS.Utils.PrintMessage) then return end
    local noun = (count == 1) and "item" or "items"
    -- Trailing "[View]" hyperlink opens the catalog pre-filtered to this
    -- alert + zone (see the SetItemRef posthook below).
    local link = NS.AlertsEngine and NS.AlertsEngine.BuildAlertViewLink
        and NS.AlertsEngine.BuildAlertViewLink(zoneMap, name)
    NS.Utils.PrintMessage(string.format(
        "|cffffd200%s|r - %d uncollected %s in |cff40c8c8%s|r.%s",
        name, count, noun, zoneName, link and (" " .. link) or ""))
end

-------------------------------------------------------------------------------
-- The zone check (runs debounced after a zone-change burst)
-------------------------------------------------------------------------------
local function runCheck()
    if not (NS.Alerts and NS.Alerts.List and NS.AlertsEngine) then return end
    if not alertsGloballyEnabled() then return end

    local index = ensureIndex()
    if not index then return end

    local zoneMap = currentZoneMapID(index)
    if not zoneMap then return end
    -- Only when the resolved zone actually changed.
    if zoneMap == lastZone then return end

    local zoneIds = index[zoneMap]
    if not zoneIds then return end

    if NS.Alerts.Total() == 0 then return end

    -- Prime the ownership cache and require it to reflect REAL collection data
    -- before counting. Until the Housing API is warm (Dashboard not opened this
    -- session) it reads everything as uncollected, which would inflate the count.
    -- In that case DON'T notify and DON'T latch the zone — retry shortly so the
    -- eventual notification matches the catalog view. (This was the 44-vs-26
    -- discrepancy: an inflated cold-cache count.)
    if NS.UI and NS.UI.CatalogGrid_EnsureOwnership then
        NS.UI.CatalogGrid_EnsureOwnership()
    end
    if NS.UI and NS.UI.CatalogGrid_IsOwnershipReady
        and not NS.UI.CatalogGrid_IsOwnershipReady() then
        if not ownershipWait then
            ownershipWait = true
            C_Timer.After(1.5, function()
                ownershipWait = false
                runCheck()
            end)
        end
        return
    end

    lastZone = zoneMap   -- ownership is warm: safe to latch + notify

    local deps = NS.UI and NS.UI.CatalogGrid_BuildFilterDeps and NS.UI.CatalogGrid_BuildFilterDeps()
    if not deps then return end

    local items = NS.CatalogData.Items
    local zoneName = (C_Map.GetMapInfo(zoneMap) or {}).name or "this zone"

    for _, name in ipairs(NS.Alerts.List()) do
        -- Skip disabled alerts, and filter-less ones (which would otherwise
        -- match every uncollected item in the zone — spammy and unintended).
        if NS.Alerts.IsEnabled(name)
            and (not NS.Alerts.HasFilters or NS.Alerts.HasFilters(name)) then
            local filters = NS.Alerts.GetFilters(name)
            local uncollected = NS.AlertsEngine.CountUncollectedInZone(items, zoneIds, filters, deps)
            if uncollected and uncollected > 0 then
                notify(name, uncollected, zoneName, zoneMap)
            end
        end
    end
end

-- Manual re-check hook (e.g. after the user edits an alert while standing still).
function AlertsNotifier.CheckNow()
    lastZone = nil
    runCheck()
end

-------------------------------------------------------------------------------
-- Event wiring (debounced)
-------------------------------------------------------------------------------
local function schedule()
    if pending then return end
    pending = true
    C_Timer.After(DEBOUNCE, function()
        pending = false
        runCheck()
    end)
end

local frame = CreateFrame("Frame")
frame:RegisterEvent("PLAYER_ENTERING_WORLD")
frame:RegisterEvent("ZONE_CHANGED_NEW_AREA")
frame:RegisterEvent("ZONE_CHANGED")
frame:RegisterEvent("ZONE_CHANGED_INDOORS")
frame:SetScript("OnEvent", schedule)

-------------------------------------------------------------------------------
-- Chat-link click: "[View]" on an alert notification opens the catalog with
-- that alert's filters + the notified zone's item set applied — the same view
-- the chat count was computed from. hooksecurefunc posthook is taint-safe;
-- unknown "addon:" links are no-ops for Blizzard, so this only ADDs behavior.
-------------------------------------------------------------------------------
hooksecurefunc("SetItemRef", function(link)
    if not (NS.AlertsEngine and NS.AlertsEngine.ParseAlertViewLink) then return end
    local mapID, alertName = NS.AlertsEngine.ParseAlertViewLink(link)
    if not mapID then return end

    if not (NS.Alerts and NS.Alerts.Exists and NS.Alerts.Exists(alertName)) then
        if NS.Utils and NS.Utils.PrintMessage then
            NS.Utils.PrintMessage(string.format(
                "Alert |cffffd200%s|r no longer exists.", tostring(alertName)))
        end
        return
    end

    local filters = NS.Alerts.GetFilters(alertName)
    local set, zoneLabel = AlertsNotifier.GetZoneItemSet(mapID)

    -- Ensure the catalog is open with the grid visible (close any manager
    -- overlay), then load the alert + zone restriction as the active filters
    -- (shown as normal Active Filters pills).
    local cf = _G["HearthAndSeekCatalogFrame"]
    if cf and not cf:IsShown() and NS.UI and NS.UI.ToggleCatalog then
        NS.UI.ToggleCatalog()
    end
    if NS.UI and NS.UI.CloseAlertsManager then NS.UI.CloseAlertsManager() end
    if NS.UI and NS.UI.CloseCollectionsManager then NS.UI.CloseCollectionsManager() end
    if NS.UI and NS.UI.ApplyAlertFilterSet then
        NS.UI.ApplyAlertFilterSet(filters, alertName, set or {}, zoneLabel)
    end
end)
