-------------------------------------------------------------------------------
-- HearthAndSeek: BlueprintImport.lua
--
-- Import a WoW housing Blueprint share code as a decor collection. The code is
-- validated locally (C_HousingBlueprint.IsShareCodeValid) and its contents are
-- fetched from the server (RequestBlueprintContents), which answers via
-- HOUSING_BLUEPRINT_CONTENTS_RECEIVED / _FAILURE — or, for some codes, not at
-- all (observed server-side silent drops), so every request carries a timeout.
--
-- Only contentType 3 (Decor) entries are imported: their recordID is the same
-- keyspace as C_HousingCatalog / our CatalogData.Items decorIDs. Dye entries
-- (contentType 4) use the itemID keyspace and are deliberately skipped, as is
-- any recordID our catalog doesn't know.
--
-- Public API:
--   ids, stats = NS.BlueprintImport.ExtractDecorIDs(contentGroups, items)
--   NS.BlueprintImport.Request(code, cb)
--     cb(true,  decorIDs, stats)       on success (ids sorted, unique)
--     cb(false, why, reasonCode)       why: "unsupported" | "invalid" |
--                                      "pending" | "failure" | "timeout"
-------------------------------------------------------------------------------
local _, NS = ...

NS.BlueprintImport = NS.BlueprintImport or {}
local BlueprintImport = NS.BlueprintImport

local CONTENT_TYPE_DECOR = 3   -- HousingBlueprint manifest content type (Decor)
BlueprintImport.TIMEOUT = 30   -- seconds; mirrors Blizzard's own request timeout

-------------------------------------------------------------------------------
-- Pure: HousingBlueprintContentInfo.contentGroups + a decorID-keyed items
-- table -> sorted unique catalog decorIDs, plus tallies for user messaging.
-- stats = { entries = <all manifest entries>, decor = <unique imported>,
--           unknown = <decor entries our catalog doesn't know> }
-------------------------------------------------------------------------------
function BlueprintImport.ExtractDecorIDs(contentGroups, items)
    local ids, seen = {}, {}
    local stats = { entries = 0, decor = 0, unknown = 0 }
    if type(contentGroups) ~= "table" then return ids, stats end
    for _, group in ipairs(contentGroups) do
        local entries = type(group) == "table" and group.entries
        if type(entries) == "table" then
            for _, e in ipairs(entries) do
                if type(e) == "table" then
                    stats.entries = stats.entries + 1
                    if e.contentType == CONTENT_TYPE_DECOR and e.recordID ~= nil then
                        if items and items[e.recordID] then
                            if not seen[e.recordID] then
                                seen[e.recordID] = true
                                ids[#ids + 1] = e.recordID
                                stats.decor = stats.decor + 1
                            end
                        else
                            stats.unknown = stats.unknown + 1
                        end
                    end
                end
            end
        end
    end
    table.sort(ids)
    return ids, stats
end

-------------------------------------------------------------------------------
-- Async request plumbing
-------------------------------------------------------------------------------
local pending = {}   -- shareCode -> { cb = fn }
local eventFrame     -- lazily created on first request

local function finish(code, ok, a, b)
    local p = pending[code]
    if not p then return end   -- already answered (or timed out) — no double-fire
    pending[code] = nil
    if p.cb then p.cb(ok, a, b) end
end

local function onEvent(_, event, arg1, arg2)
    if event == "HOUSING_BLUEPRINT_CONTENTS_RECEIVED" then
        -- arg1 = HousingBlueprintContentInfo { shareCode, contentGroups, ... }
        local info = arg1
        local code = type(info) == "table" and info.shareCode
        if not (code and pending[code]) then return end
        local items = NS.CatalogData and NS.CatalogData.Items
        local ids, stats = BlueprintImport.ExtractDecorIDs(info.contentGroups, items)
        finish(code, true, ids, stats)
    elseif event == "HOUSING_BLUEPRINT_CONTENTS_FAILURE" then
        -- arg1 = shareCode, arg2 = reasonCode
        if arg1 and pending[arg1] then
            finish(arg1, false, "failure", arg2)
        end
    end
end

--- Request a blueprint's contents by share code. See header for cb contract.
function BlueprintImport.Request(code, cb)
    code = tostring(code or ""):gsub("^%s+", ""):gsub("%s+$", "")
    if not (C_HousingBlueprint and C_HousingBlueprint.RequestBlueprintContents) then
        cb(false, "unsupported")
        return
    end
    if code == "" or (C_HousingBlueprint.IsShareCodeValid
        and not C_HousingBlueprint.IsShareCodeValid(code)) then
        cb(false, "invalid")
        return
    end
    if pending[code] then
        cb(false, "pending")
        return
    end

    if not eventFrame then
        eventFrame = CreateFrame("Frame")
        eventFrame:RegisterEvent("HOUSING_BLUEPRINT_CONTENTS_RECEIVED")
        eventFrame:RegisterEvent("HOUSING_BLUEPRINT_CONTENTS_FAILURE")
        eventFrame:SetScript("OnEvent", onEvent)
    end

    pending[code] = { cb = cb }
    -- Some codes never get a reply (server-side silent drop): self-timeout.
    C_Timer.After(BlueprintImport.TIMEOUT, function()
        finish(code, false, "timeout")
    end)
    C_HousingBlueprint.RequestBlueprintContents(code)
end
