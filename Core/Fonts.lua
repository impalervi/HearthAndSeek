-------------------------------------------------------------------------------
-- HearthAndSeek: Fonts.lua
-- User-selectable font support. Defines addon-owned FontObjects seeded from the
-- Blizzard templates the UI inherits from; every addon FontString uses one of
-- these, so changing the face here restyles the whole addon live (frames that
-- inherit a FontObject update automatically, including ones built later).
--
-- The two MORPHEUS titles (main + footer) use raw SetFont and are deliberately
-- NOT routed through here, so they keep their font.
--
-- Fonts come from LibSharedMedia-3.0 (shared with the user's other addons);
-- the default is Blizzard's locale-correct font, restored via CopyFontObject.
-------------------------------------------------------------------------------
local _, NS = ...

local LSM = LibStub and LibStub("LibSharedMedia-3.0", true)

-- One addon FontObject per Blizzard template the UI inherits from.
local SLOTS = {
    HearthAndSeek_Normal              = "GameFontNormal",
    HearthAndSeek_NormalSmall         = "GameFontNormalSmall",
    HearthAndSeek_NormalLarge         = "GameFontNormalLarge",
    HearthAndSeek_Highlight           = "GameFontHighlight",
    HearthAndSeek_HighlightSmall      = "GameFontHighlightSmall",
    HearthAndSeek_HighlightExtraSmall = "GameFontHighlightExtraSmall",
}

local fontObjects = {}  -- [fontObject] = baseGlobalName
for name, base in pairs(SLOTS) do
    if _G[base] then
        local f = _G[name] or CreateFont(name)
        f:CopyFontObject(_G[base])  -- inherit Blizzard's face/size/flags/color
        fontObjects[f] = base
    end
end

-- Fonts we deliberately don't offer in the picker, keyed by EXACT LSM name.
-- Add a name here to hide it. Most of these are LibSharedMedia's built-in
-- "client default" fonts: their paths point inside the WoW client (e.g.
-- Fonts\ARKai_T.TTF), which the modern unified client actually ships, so they
-- genuinely load and render -- an automatic "does it look like the default?"
-- test cannot catch them. They're just legacy/locale cruft we don't want to
-- offer: the "AR ...GBK" and MoK faces are CJK, 2002 is a bitmap font, Skurri
-- is runic symbols, and "Friz Quadrata TT" duplicates Default. Arial Narrow
-- and Morpheus are intentionally kept (useful, readable Latin faces).
local EXCLUDED = {
    ["Harry P"]                        = true,  -- novelty handwriting
    ["2002"]                           = true,  -- bitmap font
    ["2002 Bold"]                      = true,
    ["AR CrystalzcuheiGBK Demibold"]   = true,  -- CJK
    ["AR ZhongkaiGBK Medium"]          = true,  -- CJK
    ["AR ZhongkaiGBK Medium (Combat)"] = true,  -- CJK
    ["MoK"]                            = true,  -- CJK page font
    ["Nimrod MT"]                      = true,  -- legacy serif
    ["Skurri"]                         = true,  -- runic symbols, unreadable
    ["Friz Quadrata TT"]               = true,  -- identical to Default
}

NS.Fonts = NS.Fonts or {}

-- Restore Blizzard's (locale-correct) fonts — the "Default" choice.
function NS.Fonts.RestoreDefault()
    for f, base in pairs(fontObjects) do
        if _G[base] then f:CopyFontObject(_G[base]) end
    end
end

-- Fonts differ wildly in width/weight at the same point size, so a flat boost
-- makes wide faces (e.g. Diablo Heavy) overflow tabs/buttons while narrow ones
-- stay small. Instead we AUTO-FIT: measure a reference string in the default
-- face and in the candidate, then scale every slot's size by that ratio so the
-- font occupies about the same width as the default. The result is clamped so
-- nothing gets extreme, and a per-font entry in FONT_SCALE overrides the
-- measurement when a face needs hand-tuning.
local FONT_SCALE = {
    -- ["Some Font"] = 0.9,  -- manual override; otherwise auto-measured
}
local SCALE_MIN, SCALE_MAX = 0.70, 1.20
local SCALE_REF = "Collections Aesthetic Category Rarity 0123"
local SCALE_SIZE = 16

local scaleProbe, scaleDefaultFace, scaleBaseWidth
local scaleCache = {}

-- Multiplier that makes `path` render at roughly the default face's width.
local function FontScale(name, path)
    if name and FONT_SCALE[name] then return FONT_SCALE[name] end
    local cached = scaleCache[path]
    if cached == nil then
        if not scaleProbe then
            scaleProbe = UIParent:CreateFontString(nil, "BACKGROUND", "GameFontNormal")
            scaleDefaultFace = scaleProbe:GetFont()
            scaleProbe:SetText(SCALE_REF)
            scaleProbe:SetFont(scaleDefaultFace, SCALE_SIZE, "")
            scaleBaseWidth = scaleProbe:GetStringWidth()
        end
        -- Reset to the default face FIRST (load-bearing, not redundant): if the
        -- next SetFont fails to load, the probe stays on this default face, so a
        -- missing font measures as the baseline (scale 1) instead of inheriting
        -- the previous candidate's width.
        scaleProbe:SetFont(scaleDefaultFace, SCALE_SIZE, "")
        scaleProbe:SetFont(path, SCALE_SIZE, "")
        local w = scaleProbe:GetStringWidth()
        cached = (w and w > 0 and scaleBaseWidth) and (scaleBaseWidth / w) or 1
        cached = math.max(SCALE_MIN, math.min(SCALE_MAX, cached))
        scaleCache[path] = cached
    end
    return cached
end

-- Apply a font face to every addon FontObject. Each slot's size is the original
-- Blizzard template size scaled by FontScale (so the face fits the same
-- footprint as the default), read from the template rather than the object's
-- current size so repeated switches don't compound. nil/empty path restores
-- the Blizzard defaults. `name` is the LSM key, used for per-font overrides.
function NS.Fonts.SetFace(path, name)
    if not path or path == "" then return NS.Fonts.RestoreDefault() end
    local scale = FontScale(name, path)
    for f, base in pairs(fontObjects) do
        local baseObj = _G[base]
        if baseObj then
            local _, size, flags = baseObj:GetFont()
            f:SetFont(path, math.max(8, math.floor((size or 12) * scale + 0.5)), flags)
        end
    end
end

-- Resolve and apply the saved setting (an LSM font name, e.g. "Lato"). Called
-- on login and whenever the setting changes.
function NS.Fonts.ApplySaved()
    local key = NS.db and NS.db.settings and NS.db.settings.font
    if not key or key == "" or not LSM or EXCLUDED[key] then return NS.Fonts.RestoreDefault() end
    local path = LSM:Fetch("font", key, true)  -- silent if the font isn't registered
    if path then NS.Fonts.SetFace(path, key) else NS.Fonts.RestoreDefault() end
end

-- Sorted list of offered font names for the settings dropdown (live; the
-- registry grows as other addons load), minus EXCLUDED. nil if LibSharedMedia
-- is unavailable.
function NS.Fonts.List()
    if not LSM then return nil end
    local out = {}
    for _, name in ipairs(LSM:List("font")) do  -- LSM's table is shared; copy, don't mutate
        if not EXCLUDED[name] then
            out[#out + 1] = name
        end
    end
    return out
end

-- Resolve a font name to its file path (to preview a dropdown row in its font).
function NS.Fonts.Fetch(name)
    return (LSM and name) and LSM:Fetch("font", name, true) or nil
end

-- Re-apply the saved font once its provider addon registers it. LibSharedMedia
-- media can be registered at any point during login, so if the saved font
-- comes from an addon that loads after us, the ADDON_LOADED ApplySaved misses
-- it (LSM:Fetch returns nil -> we fall back to default). This callback fires
-- when the matching font registers and applies it then; without it the saved
-- choice silently reverts to default on every reload.
if LSM and LSM.RegisterCallback then
    LSM.RegisterCallback(NS.Fonts, "LibSharedMedia_Registered", function(_, mediatype, key)
        if mediatype == "font" and NS.db and NS.db.settings and NS.db.settings.font == key then
            NS.Fonts.ApplySaved()
        end
    end)
end
