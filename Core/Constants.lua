-------------------------------------------------------------------------------
-- HearthAndSeek: Constants.lua
-- Enums, color definitions, sizing constants, and other shared values.
-------------------------------------------------------------------------------
local addonName, NS = ...

-------------------------------------------------------------------------------
-- Dev Mode: set to true to enable /hseek dump and /hseek debug commands.
-- MUST be false for releases. Only enable during data pipeline work.
-------------------------------------------------------------------------------
NS.DEV_MODE = false

-------------------------------------------------------------------------------
-- Addon metadata
-------------------------------------------------------------------------------
NS.ADDON_NAME    = "HearthAndSeek"
NS.ADDON_VERSION = "2.3.0"
-- Addon logo (128x128 RGBA TGA/PNG) — usable in |T...|t texture escapes.
NS.LOGO_TEXTURE  = "Interface\\AddOns\\HearthAndSeek\\Media\\Icons\\HearthAndSeek"
NS.ADDON_PREFIX  = "|T" .. NS.LOGO_TEXTURE .. ":16|t |cffffd700[Hearth & Seek]|r "

-------------------------------------------------------------------------------
-- Catalog UI Constants
-------------------------------------------------------------------------------
NS.CatalogSizing = {
    FrameWidth          = 1100,
    FrameHeight         = 788,
    FilterBarHeight     = 32,
    DetailPanelWidth    = 330,
    DropdownMaxHeight   = 450,
    ProgressBarHeight   = 10,
    GridItemSize        = 110,
    GridItemSpacing     = 10,
    GridColumns         = 4,
    GridRows            = 5,
    ItemsPerPage        = 20,
    SearchBoxWidth      = 260,
    ModelViewerHeight   = 240,
}

NS.QualityColors = {
    [0] = { 0.62, 0.62, 0.62, 1 },
    [1] = { 1.00, 1.00, 1.00, 1 },
    [2] = { 0.12, 1.00, 0.00, 1 },
    [3] = { 0.00, 0.44, 0.87, 1 },
    [4] = { 0.64, 0.21, 0.93, 1 },
    [5] = { 1.00, 0.50, 0.00, 1 },
}



NS.QualityNames = {
    [0] = "Poor",
    [1] = "Common",
    [2] = "Uncommon",
    [3] = "Rare",
    [4] = "Epic",
    [5] = "Legendary",
}

NS.QualityOrder = { 1, 2, 3, 4, 5, 0 }

NS.SourceIcons = {
    Vendor      = "Interface\\Icons\\INV_Misc_Bag_07",
    Quest       = "Interface\\GossipFrame\\AvailableQuestIcon",
    Achievement = "Interface\\Icons\\Achievement_Level_100",
    Prey        = "Interface\\Icons\\INV_Misc_Bone_HumanSkull_01",
    Profession  = "Interface\\Icons\\Trade_Tailoring",
    Drop        = "Interface\\Icons\\Achievement_Boss_Blackhand",
    Treasure    = "Interface\\Icons\\INV_Misc_Map02",
    Shop        = "Interface\\Icons\\WoW_Store",
    Other       = "Interface\\Icons\\INV_Misc_QuestionMark",
}

NS.SourceColors = {
    Vendor      = { 0.40, 0.70, 1.00, 1.00 },
    Quest       = { 1.00, 0.82, 0.00, 1.00 },
    Achievement = { 0.90, 0.80, 0.20, 1.00 },
    Prey        = { 0.85, 0.20, 0.20, 1.00 },
    Profession  = { 0.60, 0.40, 0.20, 1.00 },
    Drop        = { 0.80, 0.40, 0.80, 1.00 },
    Treasure    = { 0.60, 0.90, 0.60, 1.00 },
    Shop        = { 0.30, 0.80, 1.00, 1.00 },
    Other       = { 0.60, 0.60, 0.60, 1.00 },
}

-------------------------------------------------------------------------------
-- Expansion colors (hex strings for inline color codes)
-------------------------------------------------------------------------------
NS.ExpansionColors = {
    ["Classic"]                 = "CC8800",
    ["The Burning Crusade"]     = "1EFF00",
    ["Wrath of the Lich King"]  = "69CCF0",
    ["Cataclysm"]              = "FF4444",
    ["Mists of Pandaria"]      = "00FF96",
    ["Warlords of Draenor"]    = "B32D2D",
    ["Legion"]                 = "198C19",
    ["Battle for Azeroth"]     = "668FD6",
    ["Shadowlands"]            = "AA6666",
    ["Dragonflight"]           = "DDAA00",
    ["The War Within"]         = "CC6600",
    ["Midnight"]               = "9955CC",
    ["Neighborhoods"]          = "FFFFFF",
    ["Unknown"]                = "888888",
}

-- Continent name → expansion name (for cross-continent color coding)
NS.ContinentExpansion = {
    ["Eastern Kingdoms"]    = "Classic",
    ["Kalimdor"]            = "Classic",
    ["Outland"]             = "The Burning Crusade",
    ["Northrend"]           = "Wrath of the Lich King",
    ["The Maelstrom"]       = "Cataclysm",
    ["Pandaria"]            = "Mists of Pandaria",
    ["Draenor"]             = "Warlords of Draenor",
    ["Broken Isles"]        = "Legion",
    ["Argus"]               = "Legion",
    ["Zandalar"]            = "Battle for Azeroth",
    ["Kul Tiras"]           = "Battle for Azeroth",
    ["Mechagon"]            = "Battle for Azeroth",
    ["The Shadowlands"]     = "Shadowlands",
    ["Dragon Isles"]        = "Dragonflight",
    ["Khaz Algar"]          = "The War Within",
    ["Quel'Thalas"]         = "Midnight",
    ["The Voidstorm"]       = "Midnight",
    ["Harandar"]            = "Midnight",
    ["Neighborhoods"]       = "Neighborhoods",
}

-------------------------------------------------------------------------------
-- Zidormi zones: destination zone → Zidormi NPC location
-- The Zidormi NPC may be in a different zone than the destination (e.g.,
-- Quel'Thalas zones all share the Thalassian Pass Zidormi).
-- Coords are approximate and may need in-game verification.
-------------------------------------------------------------------------------
NS.ZidormiZones = {
    -- BfA war-changed zones
    ["Darkshore"]               = { npcID = 141489, x = 48.4, y = 25.0, npcZone = "Darkshore" },
    ["Tirisfal Glades"]         = { npcID = 141488, x = 69.4, y = 62.8, npcZone = "Tirisfal Glades" },
    ["Arathi Highlands"]        = { npcID = 141649, x = 38.2, y = 90.0, npcZone = "Arathi Highlands" },
    -- Cataclysm / pre-event zones
    ["Blasted Lands"]           = { npcID = 88206,  x = 48.2, y = 7.2,  npcZone = "Blasted Lands" },
    ["Silithus"]                = { npcID = 128607, x = 78.8, y = 22.0, npcZone = "Silithus" },
    -- N'Zoth assault zones
    ["Uldum"]                   = { npcID = 162419, x = 56.0, y = 35.2, npcZone = "Uldum" },
    ["Vale of Eternal Blossoms"]= { npcID = 163463, x = 81.0, y = 29.6, npcZone = "Vale of Eternal Blossoms" },
    -- Older revamps
    ["Dustwallow Marsh"]        = { npcID = 63546,  x = 55.8, y = 49.6, npcZone = "Dustwallow Marsh" },
    ["Eastern Plaguelands"]     = { npcID = 0,      x = 53.8, y = 8.8,  npcZone = "Eastern Plaguelands" }, -- NPC ID unconfirmed
    -- Midnight: Quel'Thalas zones share Zidormi at Thalassian Pass
    -- NPC ID and exact coords need in-game verification
    ["Eversong Woods"]          = { npcID = 0, x = 53.8, y = 8.8, npcZone = "Eastern Plaguelands" },
    ["Ghostlands"]              = { npcID = 0, x = 53.8, y = 8.8, npcZone = "Eastern Plaguelands" },
    ["Silvermoon City"]         = { npcID = 0, x = 53.8, y = 8.8, npcZone = "Eastern Plaguelands" },
    ["Isle of Quel'Danas"]      = { npcID = 0, x = 53.8, y = 8.8, npcZone = "Eastern Plaguelands" },
}

NS.ContinentColors = {
    ["Eastern Kingdoms"]    = "CC8800",
    ["Kalimdor"]            = "CC8800",
    ["Outland"]             = "4CB34C",
    ["Northrend"]           = "69CCF0",
    ["Pandaria"]            = "00FF96",
    ["Draenor"]             = "B32D2D",
    ["Broken Isles"]        = "198C19",
    ["Zandalar"]            = "668FD6",
    ["Kul Tiras"]           = "668FD6",
    ["Mechagon"]            = "668FD6",
    ["The Shadowlands"]     = "AA6666",
    ["Dragon Isles"]        = "DDAA00",
    ["Khaz Algar"]          = "CC6600",
    ["Quel'Thalas"]         = "9955CC",
    ["Neighborhoods"]       = "FFFFFF",
    ["Unknown"]             = "888888",
}

-------------------------------------------------------------------------------
-- Faction filter metadata
-- Item-level `faction` is "alliance" | "horde" | "neutral", and is often
-- absent entirely (the pipeline omits it when no faction restriction
-- applies). For filtering, a missing/empty/"neutral" value all mean the
-- same thing to a player: not faction-locked. GetFactionBucket() collapses
-- every item into exactly one of these three buckets.
-------------------------------------------------------------------------------
NS.FactionOrder = { "alliance", "horde", "neutral" }

NS.FactionNames = {
    alliance = "Alliance",
    horde    = "Horde",
    neutral  = "Neutral",
}

NS.FactionColors = {
    alliance = { 0.20, 0.60, 1.00, 1.00 },
    horde    = { 1.00, 0.20, 0.20, 1.00 },
    neutral  = { 1.00, 1.00, 0.80, 1.00 },
}

function NS.GetFactionBucket(item)
    local f = item and item.faction
    if f == "alliance" then return "alliance" end
    if f == "horde" then return "horde" end
    return "neutral"
end

NS.ProfessionIcons = {
    Alchemy         = "Interface\\Icons\\Trade_Alchemy",
    Blacksmithing   = "Interface\\Icons\\Trade_BlackSmithing",
    Cooking         = "Interface\\Icons\\INV_Misc_Food_15",
    Enchanting      = "Interface\\Icons\\Trade_Engraving",
    Engineering     = "Interface\\Icons\\Trade_Engineering",
    Inscription     = "Interface\\Icons\\INV_Inscription_Tradeskill01",
    Jewelcrafting   = "Interface\\Icons\\INV_Misc_Gem_01",
    Leatherworking  = "Interface\\Icons\\Trade_LeatherWorking",
    Tailoring       = "Interface\\Icons\\Trade_Tailoring",
}

-------------------------------------------------------------------------------
-- Theme colors — canonical per-theme RGB, keyed by themeID. The single source
-- of truth for theme coloring across the UI: the Aesthetic filter dropdown
-- derives its colors from this (see CatalogFrame.lua), and the detail-panel
-- theme tags use it for both Aesthetic and Culture chips.
--   IDs  1-18 = Culture themes   (NS.CatalogData.ThemeGroupThemes[1])
--   IDs 19-33 = Aesthetic themes (NS.CatalogData.ThemeGroupThemes[2])
--   IDs 34+   = themes added later (34 Vulpera, Culture; 35 Holiday, Aesthetic);
--               IDs never shift
-- Names live in NS.CatalogData.ThemeNames (generated). Keep the two in sync.
-------------------------------------------------------------------------------
NS.ThemeColors = {
    -- Culture (race-evocative)
    [1]  = { 0.85, 0.20, 0.25 },  -- Blood Elf — crimson
    [2]  = { 0.30, 0.70, 0.62 },  -- Dracthyr — bronze-teal
    [3]  = { 0.55, 0.55, 0.92 },  -- Draenei — periwinkle
    [4]  = { 0.80, 0.55, 0.30 },  -- Dwarven — bronze
    [5]  = { 0.50, 0.82, 0.70 },  -- Elven — jade
    [6]  = { 0.58, 0.58, 0.66 },  -- Gilnean — slate
    [7]  = { 0.40, 0.80, 0.85 },  -- Gnomish — cyan
    [8]  = { 0.55, 0.80, 0.25 },  -- Goblin — green
    [9]  = { 0.45, 0.78, 0.55 },  -- Haranir — verdant
    [10] = { 0.35, 0.58, 0.95 },  -- Human — blue
    [11] = { 0.62, 0.45, 0.92 },  -- Night Elf — violet
    [12] = { 0.82, 0.45, 0.88 },  -- Nightborne — arcane magenta
    [13] = { 0.82, 0.40, 0.25 },  -- Orcish — rust
    [14] = { 0.30, 0.76, 0.52 },  -- Pandaren — jade-green
    [15] = { 0.78, 0.56, 0.36 },  -- Tauren — tan
    [16] = { 0.25, 0.78, 0.72 },  -- Troll — turquoise
    [17] = { 0.52, 0.72, 0.46 },  -- Undead — sickly green
    [18] = { 0.58, 0.38, 0.85 },  -- Void Elf — void purple
    -- Aesthetic (matches the Aesthetic filter dropdown)
    [19] = { 0.65, 0.40, 0.95 },  -- Arcane Sanctum — bright purple
    [20] = { 0.85, 0.60, 0.30 },  -- Cottage Hearth — warm orange
    [21] = { 0.30, 0.80, 0.70 },  -- Enchanted Grove — teal/cyan
    [22] = { 0.85, 0.40, 0.30 },  -- Feast Hall — warm red
    [23] = { 0.45, 0.85, 0.20 },  -- Fel Forge — toxic green
    [24] = { 0.55, 0.50, 0.65 },  -- Haunted Manor — muted violet
    [25] = { 0.70, 0.50, 0.30 },  -- Primal Camp — earth brown
    [26] = { 0.90, 0.78, 0.25 },  -- Royal Court — gold
    [27] = { 0.95, 0.88, 0.50 },  -- Sacred Temple — holy light
    [28] = { 0.78, 0.65, 0.45 },  -- Scholar's Archive — parchment tan
    [29] = { 0.30, 0.60, 0.80 },  -- Seafarer's Haven — ocean blue
    [30] = { 0.65, 0.72, 0.78 },  -- Tinker's Workshop — steel grey
    [31] = { 0.45, 0.25, 0.70 },  -- Void Rift — deep indigo
    [32] = { 0.80, 0.35, 0.30 },  -- War Room — crimson
    [33] = { 0.35, 0.72, 0.35 },  -- Wild Garden — forest green
    -- Themes added later (either group) get the next ID (IDs never shift)
    [34] = { 0.92, 0.62, 0.28 },  -- Vulpera — desert amber
    [35] = { 0.90, 0.25, 0.35 },  -- Holiday — festive red (Aesthetic)
}

-- Fallback for any theme without an explicit color.
NS.ThemeColorDefault = { 0.70, 0.70, 0.70 }

--- Return the {r,g,b} color for a themeID (never nil).
function NS.GetThemeColor(themeID)
    return NS.ThemeColors[themeID] or NS.ThemeColorDefault
end

-- Cached { themeID = true } membership set for a theme group (Culture = 1,
-- Aesthetic = 2), built once from NS.CatalogData.ThemeGroupThemes. Returns an
-- empty table (uncached) until the generated data has loaded, so a caller that
-- runs early doesn't latch onto an empty set.
local _themeGroupSets
function NS.GetThemeGroupSet(groupID)
    local groups = NS.CatalogData and NS.CatalogData.ThemeGroupThemes
    if not groups then return {} end
    if not _themeGroupSets then
        _themeGroupSets = {}
        for gid, ids in pairs(groups) do
            local set = {}
            for _, tid in ipairs(ids) do set[tid] = true end
            _themeGroupSets[gid] = set
        end
    end
    return _themeGroupSets[groupID] or {}
end

--- Convert an {r,g,b} color (0-1) to a "rrggbb" hex string for |cffRRGGBB.
function NS.ColorToHex(c)
    local function ch(v)
        v = v or 0
        if v < 0 then v = 0 elseif v > 1 then v = 1 end
        return math.floor(v * 255 + 0.5)
    end
    return string.format("%02x%02x%02x", ch(c[1]), ch(c[2]), ch(c[3]))
end

-- Boss floor maps are generated into NS.CatalogData.BossFloorMaps
-- by the data pipeline. See Tools/scraper/README.md.
