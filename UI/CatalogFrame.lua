-------------------------------------------------------------------------------
-- HearthAndSeek: CatalogFrame.lua
-- Main catalog browser frame: title bar, search box, top filter bar with
-- dropdown panels, progress bar, and footer (active filter tags).
-- Dynamic filter counts update after every filter change.
-- Toggle with /hseek catalog
-------------------------------------------------------------------------------
local addonName, NS = ...

NS.UI = NS.UI or {}

local CatSizing = nil

local catalogFrame = nil
local footerFrame = nil
local footerTags = {}

-- Solid dark backdrop — uses WHITE8X8 (1px white) tinted via SetBackdropColor.
local BACKDROP_SOLID = {
    bgFile   = "Interface\\Buttons\\WHITE8X8",
    edgeFile = "Interface\\Buttons\\WHITE8X8",
    edgeSize = 1,
    insets   = { left = 1, right = 1, top = 1, bottom = 1 },
}

-- Feedback link target. WoW addons can't write to the system clipboard
-- (Blizzard doesn't expose that API), so the Settings → THANK YOU
-- button opens a StaticPopup with this URL pre-selected and focused.
-- A single Ctrl+C in the popup finishes the copy.
local FEEDBACK_URL = "https://www.curseforge.com/wow/addons/hearth-and-seek"

StaticPopupDialogs["HEARTHANDSEEK_FEEDBACK_URL"] = {
    text         = "Press Ctrl+C to copy the link, then paste it into your browser:",
    button1      = "Close",
    hasEditBox   = true,
    editBoxWidth = 300,
    timeout      = 0,
    whileDead    = true,
    hideOnEscape = true,
    OnShow       = function(self)
        -- Field casing varies across WoW versions: retail-DF used
        -- `editBox`, current builds expose `EditBox`. Fall through to
        -- the global name as a last resort so this stays robust if
        -- Blizzard renames again.
        local eb = self.editBox or self.EditBox
            or (self.GetName and _G[self:GetName() .. "EditBox"])
        if eb then
            eb:SetText(FEEDBACK_URL)
            eb:HighlightText()
            eb:SetFocus()
            eb:SetScript("OnEscapePressed", function() self:Hide() end)
            eb:SetScript("OnEnterPressed",  function() self:Hide() end)
        end
    end,
}

-- Widget references for dynamic count updates
-- Each entry: { check = CheckButton, label = FontString, namePrefix = "display name" }
local filterWidgets = {
    favorites     = {},   -- ["onlyFavorites"] = { check, label, namePrefix }
    collection    = {},   -- ["collected"] = {...}, ["notCollected"] = {...}
    categories    = {},   -- [catID] = { check, label, namePrefix, childKeys }
    subcategories = {},   -- [subcatID] = { check, label, namePrefix }
    sources       = {},   -- ["Vendor"] = {...}, ...
    professions   = {},   -- ["Tailoring"] = {...}, ...
    factions      = {},   -- ["alliance"] = {...}, ["horde"] = {...}, ["neutral"] = {...}
    expansions    = {},   -- ["Midnight"] = { check, label, toggle, container, expanded, childKeys, namePrefix }
    zones         = {},   -- ["Stormwind City"] = { check, label, namePrefix }
    qualities     = {},   -- [1] = {...}, [2] = {...}, ...
    themes        = {},   -- [themeID] = { check, label, namePrefix }
}

-------------------------------------------------------------------------------
-- FILTER_SECTIONS — data-driven filter layout config
-------------------------------------------------------------------------------
local FILTER_SECTIONS = {
    {
        id = "favorites",
        title = "COLLECTIONS",
        type = "boolean",
        items = {
            { key = "onlyFavorites",     label = "Only Favorites",  color = {0.25, 0.78, 0.78},
              countKey = "favorites",      countColor = "888888" },
            { key = "recentlyAdded", label = "Recently Added",  color = {0.95, 0.75, 0.25},
              countKey = "recentlyAdded",  countColor = "888888" },
        },
        toggle = "CatalogGrid_ToggleCollections",
    },
    {
        id = "collection",
        title = "MY COLLECTION",
        type = "boolean_pair",
        items = {
            -- countKey: each toggle shows how many items you'd SEE with it on,
            -- i.e. the opposite bucket from the one it hides.
            { key = "collected",    label = "Hide Collected",      color = {1.00, 0.27, 0.27}, countKey = "notCollected" },
            { key = "notCollected", label = "Show Only Collected", color = {0.12, 1.00, 0.00}, countKey = "collected" },
        },
        toggle = "CatalogGrid_ToggleCollection",
    },
    {
        id = "themes_aesthetic",
        title = "AESTHETIC",
        type = "theme_group",
        groupID = 2,
        widgetTable = "themes",

        toggle = "CatalogGrid_ToggleTheme",
        themeColors = nil,  -- derived from NS.ThemeColors after FILTER_SECTIONS
    },
    {
        id = "categories",
        title = "CATEGORY",
        type = "hierarchical",
        groupOrder = "CategoryOrder",
        groupNames = "CategoryNames",
        childMap = "CategorySubcategories",
        childNames = "SubcategoryNames",
        childCounts = "BySubcategory",
        toggleChild = "CatalogGrid_ToggleSubcategory",
        toggleGroup = "CatalogGrid_ToggleCategory",
        widgetTable = "categories",
        childWidgetTable = "subcategories",
        uniformColor = { 0.85, 0.70, 0.30 },  -- gold
    },
    {
        id = "themes_culture",
        title = "CULTURE",
        type = "theme_group",
        groupID = 1,
        widgetTable = "themes",

        toggle = "CatalogGrid_ToggleTheme",
        uniformColor = { 0.70, 0.55, 0.30 },  -- warm bronze
        defaultCollapsed = true,
    },
    {
        id = "sources",
        title = "SOURCE",
        type = "multiselect",
        order = "SourceOrder",
        counts = "BySource",
        colors = "SourceColors",
        toggle = "CatalogGrid_ToggleSource",
        widgetTable = "sources",
        defaultCollapsed = true,
        subGroup = {
            parentKey = "Profession",
            order = "ProfessionOrder",
            counts = "ByProfession",
            icons = "ProfessionIcons",
            color = { 0.60, 0.40, 0.20 },
            toggleChild = "CatalogGrid_ToggleProfession",
            toggleGroup = "CatalogGrid_ToggleAllProfessions",
            widgetTable = "professions",
        },
    },
    {
        id = "expansions",
        title = "ZONE",
        type = "hierarchical",
        groupOrder = "ExpansionOrder",
        groupColors = "ExpansionColors",
        childSource = "ZoneToExpansionMap",
        childCounts = "ByZone",
        toggleChild = "CatalogGrid_ToggleZone",
        toggleGroup = "CatalogGrid_ToggleExpansion",
        widgetTable = "expansions",
        childWidgetTable = "zones",
        defaultCollapsed = true,
        childColorOverrides = {
            ["Founder's Point"] = "3399FF",
            ["Razorwind Shores"] = "FF3333",
        },
    },
    {
        id = "qualities",
        title = "RARITY",
        type = "multiselect",
        order = "QualityOrder",
        names = "QualityNames",
        colors = "QualityColors",
        toggle = "CatalogGrid_ToggleQuality",
        widgetTable = "qualities",
        defaultCollapsed = true,
    },
    {
        id = "factions",
        title = "FACTION",
        type = "multiselect",
        order = "FactionOrder",
        names = "FactionNames",
        colors = "FactionColors",
        toggle = "CatalogGrid_ToggleFaction",
        widgetTable = "factions",
        defaultCollapsed = true,
    },
}

-- Populate BOTH theme sections' name-keyed color maps from the canonical
-- id-keyed NS.ThemeColors (single source of truth shared with the detail-panel
-- theme tags), so the Aesthetic AND Culture dropdowns are colored consistently
-- with their tags. CatalogData loads before this file (TOC order), so
-- ThemeNames / ThemeGroupThemes are available. No-op if data is missing.
do
    local cd = NS.CatalogData
    local names = cd and cd.ThemeNames
    local groups = cd and cd.ThemeGroupThemes
    if names and groups and NS.ThemeColors then
        local SECTION_GROUP = { themes_aesthetic = 2, themes_culture = 1 }
        for _, sec in ipairs(FILTER_SECTIONS) do
            local gid = SECTION_GROUP[sec.id]
            if gid and groups[gid] then
                sec.themeColors = {}
                for _, tid in ipairs(groups[gid]) do
                    local n = names[tid]
                    if n and NS.ThemeColors[tid] then
                        sec.themeColors[n] = NS.ThemeColors[tid]
                    end
                end
            end
        end
    end
end

-------------------------------------------------------------------------------
-- Dropdown panel helpers
-------------------------------------------------------------------------------

--- Ensure a checkbox has an indeterminate (partial) glow indicator.
--- Uses a soft gold glow behind the checkbox on first call; reuses it thereafter.
local function GetOrCreateIndeterminate(checkBtn)
    if checkBtn._indeterminate then return checkBtn._indeterminate end
    local glow = checkBtn:CreateTexture(nil, "OVERLAY", nil, 2)
    glow:SetTexture("Interface\\Buttons\\CheckButtonGlow")
    glow:SetSize(28, 28)
    glow:SetPoint("CENTER", checkBtn, "CENTER", 0, 0)
    glow:SetVertexColor(1.0, 0.82, 0.0, 0.7)
    glow:SetBlendMode("ADD")
    glow:Hide()
    checkBtn._indeterminate = glow
    return glow
end

--- Generic: update a parent checkbox to reflect child state.
--- Three states: all checked (checked), none checked (unchecked), partial (gold glow).
local function UpdateParentCheckState(parentWidget, childKeys, childWidgetTable)
    if not parentWidget then return end
    local anyChecked = false
    local allChecked = true
    for _, cKey in ipairs(childKeys) do
        local cWidget = childWidgetTable[cKey]
        if cWidget then
            if cWidget.check:GetChecked() then
                anyChecked = true
            else
                allChecked = false
            end
        end
    end
    if allChecked then
        parentWidget.check:SetChecked(true)
        if parentWidget.check._indeterminate then parentWidget.check._indeterminate:Hide() end
    elseif anyChecked then
        -- Partial: uncheck so the checkmark hides, show indeterminate glow
        parentWidget.check:SetChecked(false)
        GetOrCreateIndeterminate(parentWidget.check):Show()
    else
        parentWidget.check:SetChecked(false)
        if parentWidget.check._indeterminate then parentWidget.check._indeterminate:Hide() end
    end
end

-------------------------------------------------------------------------------
-- Dropdown panel infrastructure
-------------------------------------------------------------------------------
local activeDropdown      = nil   -- currently open dropdown panel (or nil)
local clickCatcher        = nil   -- full-screen click-catcher frame
local filterBar           = nil   -- the 30px filter bar frame
local filterBarButtons    = {}    -- ordered list of bar button frames
local dropdownPanels      = {}    -- buttonKey -> dropdown panel frame
local progressBar         = nil   -- bottom progress bar frame
local progressFill        = nil   -- progress bar fill texture
local progressLabel       = nil   -- progress bar FontString

--- Close whichever dropdown is currently shown.
local function CloseActiveDropdown()
    if activeDropdown then
        activeDropdown:Hide()
        -- Reset the owning button's dropdown-open state
        if activeDropdown._ownerBtn then
            local ownerBtn = activeDropdown._ownerBtn
            ownerBtn._isDropdownOpen = false
            -- Only reset appearance if no active filters on this button
            if not ownerBtn._isActive then
                ownerBtn._bg:SetTexture("Interface\\AddOns\\HearthAndSeek\\Media\\Textures\\FilterButtonNormal")
                ownerBtn._label:SetTextColor(1, 0.82, 0, 1)
            end
        end
        activeDropdown = nil
    end
    if clickCatcher then clickCatcher:Hide() end
end

--- Open a specific dropdown panel (closing any other first).
local function OpenDropdown(panel, ownerBtn)
    if activeDropdown == panel then
        CloseActiveDropdown()
        return
    end
    CloseActiveDropdown()
    activeDropdown = panel
    panel._ownerBtn = ownerBtn
    -- Reset scroll position to top
    panel._scrollOffset = 0
    if panel._scrollChild and panel._scroll then
        panel._scrollChild:ClearAllPoints()
        panel._scrollChild:SetPoint("TOPLEFT", panel._scroll, "TOPLEFT", 0, 0)
    end
    if panel._scrollThumb then panel._scrollThumb:Hide() end
    panel:Show()
    -- Set the button to active/open appearance
    if ownerBtn then
        ownerBtn._isDropdownOpen = true
        ownerBtn._bg:SetTexture("Interface\\AddOns\\HearthAndSeek\\Media\\Textures\\FilterButtonActive")
    end
    if clickCatcher then
        clickCatcher:Show()
    end
end

--- Create a dropdown panel anchored below a filter-bar button.
--- @param parent  Frame  The main catalogFrame.
--- @param button  Frame  The bar button this dropdown hangs from.
--- @param width   number Panel width (px).
--- @return Frame  The dropdown panel (hidden by default).
local function CreateDropdownPanel(parent, button, width)
    local panel = CreateFrame("Frame", nil, UIParent, "BackdropTemplate")
    panel:SetBackdrop(BACKDROP_SOLID)
    panel:SetBackdropColor(0.08, 0.08, 0.10, 0.97)
    panel:SetBackdropBorderColor(0.4, 0.35, 0.2, 1)
    panel:SetFrameStrata("DIALOG")
    panel:SetFrameLevel(10)
    panel:SetClampedToScreen(true)
    panel:SetWidth(width)
    panel:SetPoint("TOPLEFT", button, "BOTTOMLEFT", 0, -2)
    panel:EnableMouse(true)
    panel:Hide()
    return panel
end

--- Add a scrollable content area inside a dropdown panel.
--- clipFrame clips visual overflow; mouse wheel on panel scrolls content.
--- Returns clipFrame, scrollChild.
local function AddDropdownScroll(panel, panelWidth)
    -- Clip frame: visual clipping only (no EnableMouse to avoid eating clicks)
    local clipFrame = CreateFrame("Frame", nil, panel)
    clipFrame:SetPoint("TOPLEFT", 4, -4)
    clipFrame:SetPoint("BOTTOMRIGHT", -4, 4)
    clipFrame:SetClipsChildren(true)

    -- Scroll child: holds all dropdown content
    local scrollChild = CreateFrame("Frame", nil, clipFrame)
    scrollChild:SetWidth(panelWidth - 12) -- leave room for scroll thumb
    scrollChild:SetPoint("TOPLEFT", clipFrame, "TOPLEFT", 0, 0)

    -- Scroll thumb (thin vertical bar, right side)
    local scrollThumb = panel:CreateTexture(nil, "OVERLAY")
    scrollThumb:SetWidth(3)
    scrollThumb:SetColorTexture(0.5, 0.45, 0.3, 0.5)
    scrollThumb:Hide()
    panel._scrollThumb = scrollThumb

    local function UpdateScrollThumb(scrollOffset)
        local clipH = clipFrame:GetHeight()
        local contentH = scrollChild:GetHeight()
        if contentH <= clipH or clipH <= 0 then
            scrollThumb:Hide()
            return
        end
        local thumbH = math.max(20, clipH * (clipH / contentH))
        local maxScroll = contentH - clipH
        local thumbTravel = clipH - thumbH
        local thumbOffset = maxScroll > 0 and (thumbTravel * (scrollOffset / maxScroll)) or 0
        scrollThumb:SetHeight(thumbH)
        scrollThumb:ClearAllPoints()
        scrollThumb:SetPoint("TOPRIGHT", clipFrame, "TOPRIGHT", 0, -thumbOffset)
        scrollThumb:Show()
    end

    -- Mouse wheel scrolling (on panel, so it works even over checkboxes)
    panel._scrollOffset = 0
    panel:EnableMouseWheel(true)
    panel:SetScript("OnMouseWheel", function(self, delta)
        local maxScroll = math.max(0, scrollChild:GetHeight() - clipFrame:GetHeight())
        local newOffset = math.max(0, math.min(maxScroll, self._scrollOffset + delta * -30))
        self._scrollOffset = newOffset
        scrollChild:ClearAllPoints()
        scrollChild:SetPoint("TOPLEFT", clipFrame, "TOPLEFT", 0, newOffset)
        UpdateScrollThumb(newOffset)
    end)

    panel._scroll = clipFrame
    panel._scrollChild = scrollChild

    -- Expose scroll updater for use after group expand/collapse
    panel._updateScrollThumb = function()
        UpdateScrollThumb(panel._scrollOffset)
    end

    return clipFrame, scrollChild
end

--- Compute actual content height inside a dropdown scrollChild and resize panel
--- (capped at DropdownMaxHeight). Panels with a pinned footer strip (see
--- AttachPinnedFooter) reserve its height OUTSIDE the scrollable content:
--- when content fits, the panel is sized to content + footer exactly so
--- the footer sits right below the content with no dead gap; when capped
--- at max height, only the content region scrolls and the footer stays put.
local function FitDropdownToContent(panel, scrollChild)
    local contentH = scrollChild:GetHeight()
    local maxH = (CatSizing and CatSizing.DropdownMaxHeight) or 400
    local footerH = panel._pinnedFooterHeight or 0
    local panelH = math.min(contentH + 8 + footerH, maxH)
    panel:SetHeight(panelH)
end

--- Attach a footer strip (separator + one full-width button) pinned to the
--- BOTTOM of a dropdown panel, outside the scroll clip: the clip frame's
--- bottom edge is raised above the strip, so wheel-scrolling moves only the
--- list content and the button never scrolls out of view. Records the
--- reserved height in panel._pinnedFooterHeight, which
--- FitDropdownToContent folds into the panel-height calculation.
--- Returns the footer button.
local PINNED_FOOTER_H = 41   -- 6 gap + 1 sep + 8 gap + 22 button + 4 pad
local function AttachPinnedFooter(panel, buttonText, onClick)
    local footer = CreateFrame("Frame", nil, panel)
    footer:SetHeight(PINNED_FOOTER_H)
    footer:SetPoint("BOTTOMLEFT",  panel, "BOTTOMLEFT",  4, 4)
    footer:SetPoint("BOTTOMRIGHT", panel, "BOTTOMRIGHT", -4, 4)
    -- Swallow wheel events so hovering the footer doesn't scroll the list
    -- (the panel itself is the wheel handler — see AddDropdownScroll).
    footer:EnableMouseWheel(true)
    footer:SetScript("OnMouseWheel", function() end)

    local sep = footer:CreateTexture(nil, "ARTWORK")
    sep:SetHeight(1)
    sep:SetPoint("TOPLEFT",  footer, "TOPLEFT",  4, -6)
    sep:SetPoint("TOPRIGHT", footer, "TOPRIGHT", -4, -6)
    sep:SetColorTexture(0.4, 0.35, 0.2, 0.8)

    local btn = CreateFrame("Button", nil, footer, "UIPanelButtonTemplate")
    btn:SetHeight(22)
    btn:SetPoint("TOPLEFT",  footer, "TOPLEFT",  2, -15)
    btn:SetPoint("TOPRIGHT", footer, "TOPRIGHT", -2, -15)
    btn:SetText(buttonText)
    btn:SetScript("OnClick", onClick)

    -- Raise the scroll clip's bottom above the footer so scrolled content
    -- clips at the separator instead of sliding underneath the button.
    if panel._scroll then
        panel._scroll:SetPoint("BOTTOMRIGHT", panel, "BOTTOMRIGHT",
            -4, 4 + PINNED_FOOTER_H)
    end
    panel._pinnedFooterHeight = PINNED_FOOTER_H
    panel._pinnedFooter = footer
    return btn
end

local function CreateFilterCheckbox(parent, labelText, yOffset, color, onClick)
    local check = CreateFrame("CheckButton", nil, parent, "UICheckButtonTemplate")
    check:SetSize(22, 22)
    check:SetPoint("TOPLEFT", parent, "TOPLEFT", 6, yOffset)
    -- Extend the click region rightward so clicking the label (which
    -- is a sibling FontString, not part of the button) also toggles
    -- the checkbox. Negative `right` inset grows the hit rect; rows
    -- are stacked vertically with no horizontal neighbors, so this
    -- doesn't steal clicks from anything.
    check:SetHitRectInsets(0, -260, 0, 0)

    local label = parent:CreateFontString(nil, "OVERLAY", "HearthAndSeek_NormalSmall")
    label:SetPoint("LEFT", check, "RIGHT", 2, 0)
    label:SetText(labelText)
    if color then
        label:SetTextColor(color[1], color[2], color[3], 1)
    else
        label:SetTextColor(0.70, 0.70, 0.70, 1)
    end
    check._label = label

    check:SetScript("OnClick", function(self)
        local checked = self:GetChecked()
        if onClick then onClick(checked) end
    end)

    return check, yOffset - 22
end

-------------------------------------------------------------------------------
-- Alert Filters dropdown: a list of saved alerts. Picking one clears the current
-- filters and loads that alert's saved filter-set as the active filters (shown
-- as normal Active Filters pills; cleared via Reset) — see ApplyAlertFilterSet.
-- Rebuilt on each open so create/rename/delete are always reflected.
-------------------------------------------------------------------------------
local function PopulateAlertDropdown(panel)
    local sc = panel._scrollChild
    if not sc then return end
    panel._alertRows = panel._alertRows or {}

    local ROW_H = 22
    local allNames = (NS.Alerts and NS.Alerts.List) and NS.Alerts.List() or {}
    -- Only alerts that actually have filters can be applied here (a filter-less
    -- alert would just load an empty set); hide them from the list.
    local names, anyAlerts = {}, #allNames > 0
    for _, n in ipairs(allNames) do
        if not (NS.Alerts.HasFilters) or NS.Alerts.HasFilters(n) then
            names[#names + 1] = n
        end
    end

    local active = NS.UI._activeAlertFilter

    local y = -6

    -- Header option: "Show current zone only". When on, picking an alert also
    -- restricts the view to the player's current zone (same set the chat
    -- notification counts), so the numbers match. Persisted in settings.
    if not panel._zoneCheck then
        local cb = CreateFrame("CheckButton", nil, sc, "UICheckButtonTemplate")
        cb:SetSize(20, 20)
        cb:SetHitRectInsets(0, -190, 0, 0)
        local lbl = sc:CreateFontString(nil, "OVERLAY", "HearthAndSeek_NormalSmall")
        lbl:SetPoint("LEFT", cb, "RIGHT", 2, 0)
        lbl:SetText("Show current zone only")
        lbl:SetTextColor(0.85, 0.88, 0.95, 1)
        cb._label = lbl
        cb:SetScript("OnClick", function(self)
            local on = self:GetChecked() and true or false
            if NS.db and NS.db.settings then
                NS.db.settings.alertFilterZoneOnly = on
            end
            -- Reflect the toggle immediately on the current view: checking adds
            -- the current-zone pill to whatever filters are active; unchecking
            -- removes it. (Selecting an alert row also honours this setting.)
            if not NS.UI.CatalogGrid_SetZoneRestriction then return end
            if on then
                local set, zoneName
                if NS.AlertsNotifier and NS.AlertsNotifier.GetCurrentZoneItemSet then
                    set, zoneName = NS.AlertsNotifier.GetCurrentZoneItemSet()
                end
                if not set and NS.Utils and NS.Utils.PrintMessage then
                    NS.Utils.PrintMessage(
                        "|cffffd200Zone Alerts|r - couldn't determine your current zone; showing no items.")
                end
                NS.UI.CatalogGrid_SetZoneRestriction(set or {}, zoneName)
            else
                NS.UI.CatalogGrid_SetZoneRestriction(nil, nil)
            end
        end)
        cb:SetScript("OnEnter", function(self)
            GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
            GameTooltip:SetText("Show current zone only", 1, 1, 1)
            GameTooltip:AddLine(
                "Also restrict the alert's items to your current zone, matching the chat notification's count.",
                0.8, 0.8, 0.8, true)
            GameTooltip:Show()
        end)
        cb:SetScript("OnLeave", function() GameTooltip:Hide() end)
        panel._zoneCheck = cb

        local sep = sc:CreateTexture(nil, "ARTWORK")
        sep:SetHeight(1)
        sep:SetColorTexture(0.35, 0.30, 0.18, 0.8)
        panel._zoneSep = sep
    end
    panel._zoneCheck:ClearAllPoints()
    panel._zoneCheck:SetPoint("TOPLEFT", sc, "TOPLEFT", 6, y)
    panel._zoneCheck:SetChecked(
        NS.db and NS.db.settings and NS.db.settings.alertFilterZoneOnly and true or false)
    panel._zoneCheck:Show()
    panel._zoneCheck._label:Show()
    y = y - 24
    panel._zoneSep:ClearAllPoints()
    panel._zoneSep:SetPoint("TOPLEFT", sc, "TOPLEFT", 6, y)
    panel._zoneSep:SetPoint("TOPRIGHT", sc, "TOPRIGHT", -6, y)
    panel._zoneSep:Show()
    y = y - 6

    local idx = 0
    local function nextRow()
        idx = idx + 1
        local row = panel._alertRows[idx]
        if not row then
            row = CreateFrame("Button", nil, sc)
            row:SetHeight(ROW_H)
            local hl = row:CreateTexture(nil, "HIGHLIGHT")
            hl:SetAllPoints()
            hl:SetColorTexture(1, 0.82, 0, 0.15)
            -- Radio button (single-select: only one alert loads at a time). It's
            -- display-only — mouse disabled so the whole row handles the click.
            row._radio = CreateFrame("CheckButton", nil, row, "UIRadioButtonTemplate")
            row._radio:SetSize(16, 16)
            row._radio:SetPoint("LEFT", row, "LEFT", 8, 0)
            row._radio:EnableMouse(false)
            row._label = row:CreateFontString(nil, "OVERLAY", "HearthAndSeek_NormalSmall")
            row._label:SetPoint("LEFT", row._radio, "RIGHT", 4, 0)
            row._label:SetPoint("RIGHT", row, "RIGHT", -8, 0)
            row._label:SetJustifyH("LEFT")
            row._label:SetWordWrap(false)
            panel._alertRows[idx] = row
        end
        row:ClearAllPoints()
        row:SetPoint("TOPLEFT", sc, "TOPLEFT", 0, y)
        row:SetPoint("TOPRIGHT", sc, "TOPRIGHT", 0, y)
        row:EnableMouse(true)
        row:Show()
        y = y - ROW_H
        return row
    end

    -- One row per alert: picking it loads the alert's saved filters as the
    -- active catalog filters (see NS.UI.ApplyAlertFilterSet). The radio reflects
    -- which alert (if any) is currently loaded; Reset clears it.
    for _, name in ipairs(names) do
        local thisName = name
        local row = nextRow()
        row._radio:Show()
        row._radio:SetChecked(active == thisName)
        row._label:SetText(thisName)
        row._label:SetTextColor(1, 0.95, 0.85, 1)
        row:SetScript("OnClick", function()
            CloseActiveDropdown()
            local f = NS.Alerts and NS.Alerts.GetFilters and NS.Alerts.GetFilters(thisName)
            if not (f and NS.UI.ApplyAlertFilterSet) then return end
            -- "Current zone only": restrict to the same item set the chat
            -- notification counts. If the zone can't be resolved, restrict to
            -- nothing (an empty set) — matching "no notification here".
            local zoneSet, zoneLabel
            local zoneOnly = NS.db and NS.db.settings and NS.db.settings.alertFilterZoneOnly
            if zoneOnly and NS.AlertsNotifier and NS.AlertsNotifier.GetCurrentZoneItemSet then
                local set, zoneName = NS.AlertsNotifier.GetCurrentZoneItemSet()
                zoneSet = set or {}
                zoneLabel = zoneName   -- nil if the zone couldn't be resolved
                if not set and NS.Utils and NS.Utils.PrintMessage then
                    NS.Utils.PrintMessage(
                        "|cffffd200Zone Alerts|r - couldn't determine your current zone; showing no items.")
                end
            end
            NS.UI.ApplyAlertFilterSet(f, thisName, zoneSet, zoneLabel)
        end)
    end

    if #names == 0 then
        local row = nextRow()
        row._radio:Hide()
        if anyAlerts then
            row._label:SetText("No alerts with filters yet \226\128\148 add filters with the bell.")
        else
            row._label:SetText("No alerts yet \226\128\148 create some with the bell.")
        end
        row._label:SetTextColor(0.55, 0.55, 0.60, 1)
        row:SetScript("OnClick", nil)
        row:EnableMouse(false)
    end

    -- Hide any leftover pooled rows from a previous (longer) open.
    for i = idx + 1, #panel._alertRows do
        panel._alertRows[i]:Hide()
    end

    -- Footer: separator + "Manage Alerts" (mirrors the Collections dropdown).
    y = y - 6
    if not panel._manageAlertsBtn then
        local sep = sc:CreateTexture(nil, "ARTWORK")
        sep:SetHeight(1)
        sep:SetColorTexture(0.4, 0.35, 0.2, 0.8)
        panel._alertSep = sep
        local mb = CreateFrame("Button", nil, sc, "UIPanelButtonTemplate")
        mb:SetHeight(22)
        mb:SetText("Manage Alerts")
        mb:SetScript("OnClick", function()
            CloseActiveDropdown()
            if NS.UI.OpenAlertsManager then NS.UI.OpenAlertsManager() end
        end)
        panel._manageAlertsBtn = mb
    end
    panel._alertSep:ClearAllPoints()
    panel._alertSep:SetPoint("TOPLEFT", sc, "TOPLEFT", 8, y)
    panel._alertSep:SetPoint("TOPRIGHT", sc, "TOPRIGHT", -8, y)
    panel._alertSep:Show()
    y = y - 9
    panel._manageAlertsBtn:ClearAllPoints()
    panel._manageAlertsBtn:SetPoint("TOPLEFT", sc, "TOPLEFT", 6, y)
    panel._manageAlertsBtn:SetPoint("TOPRIGHT", sc, "TOPRIGHT", -6, y)
    panel._manageAlertsBtn:Show()
    y = y - 22 - 4

    sc:SetHeight(math.max(1, -y + 4))
    FitDropdownToContent(panel, sc)
end

local function CreateFilterGroup(contentFrame, groupName, anchorFrame, color, childList, dropdownPanel, groupsListRef, childWidgetTbl, groupWidgetTbl, toggleGroupFn, toggleKey)
    local group = CreateFrame("Frame", nil, contentFrame)
    group:SetPoint("LEFT", contentFrame, "LEFT", 0, 0)
    group:SetPoint("RIGHT", contentFrame, "RIGHT", 0, 0)
    if anchorFrame then
        group:SetPoint("TOP", anchorFrame, "BOTTOM", 0, 0)
    else
        group:SetPoint("TOP", contentFrame, "TOP", 0, 0)
    end

    -- Header row (22px)
    local row = CreateFrame("Frame", nil, group)
    row:SetHeight(22)
    row:SetPoint("TOPLEFT", group, "TOPLEFT", 0, 0)
    row:SetPoint("TOPRIGHT", group, "TOPRIGHT", 0, 0)

    -- Checkbox for mass toggle (leftmost)
    local groupCheck = CreateFrame("CheckButton", nil, row, "UICheckButtonTemplate")
    groupCheck:SetSize(22, 22)
    groupCheck:SetPoint("LEFT", row, "LEFT", 4, 0)

    -- Label (after checkbox)
    local label = row:CreateFontString(nil, "OVERLAY", "HearthAndSeek_NormalSmall")
    label:SetPoint("LEFT", groupCheck, "RIGHT", 2, 0)
    if color then
        label:SetText("|cff" .. color .. groupName .. "|r")
    else
        label:SetText(groupName)
    end
    groupCheck._label = label

    -- Toggle indicator (+/- at right edge of row, gold, larger font)
    local toggleText = row:CreateFontString(nil, "OVERLAY", "HearthAndSeek_Normal")
    toggleText:SetPoint("RIGHT", row, "RIGHT", -8, 0)
    toggleText:SetText("+")
    toggleText:SetTextColor(1.00, 0.82, 0.00, 1)

    -- Child container (below row, inside group)
    local childFrame = CreateFrame("Frame", nil, group)
    childFrame:SetPoint("TOPLEFT", row, "BOTTOMLEFT", 0, 0)
    childFrame:SetPoint("RIGHT", group, "RIGHT", 0, 0)
    childFrame:SetHeight(1)
    childFrame:Hide()

    -- Group starts collapsed: height = just the header row
    group:SetHeight(22)

    local numChildren = #childList

    -- Mass toggle callback
    groupCheck:SetScript("OnClick", function(self)
        local checked = self:GetChecked()
        -- Clear indeterminate indicator on direct click
        if self._indeterminate then self._indeterminate:Hide() end
        -- Update child checkboxes FIRST so RefreshFooterBar sees correct state
        local gData = groupWidgetTbl[groupName]
        if gData and gData.childKeys then
            for _, cKey in ipairs(gData.childKeys) do
                local cWidget = childWidgetTbl[cKey]
                if cWidget then cWidget.check:SetChecked(checked) end
            end
        end
        if toggleGroupFn then
            toggleGroupFn(toggleKey or groupName, checked)
        end
    end)

    -- Recalculate total content height for all groups in the dropdown
    local function RecalcDropdownGroupHeights()
        local totalH = 0
        for _, g in ipairs(groupsListRef) do
            totalH = totalH + g:GetHeight()
        end
        contentFrame:SetHeight(totalH)
        -- Update scrollChild height + panel size (handles scroll clipping)
        if dropdownPanel and dropdownPanel._recalcScrollHeight then
            dropdownPanel._recalcScrollHeight()
        elseif dropdownPanel and dropdownPanel._scrollChild then
            FitDropdownToContent(dropdownPanel, dropdownPanel._scrollChild)
        end
    end

    -- Toggle expand/collapse
    group._expanded = false
    local function ToggleExpand()
        group._expanded = not group._expanded
        if group._expanded then
            toggleText:SetText("-")
            childFrame:SetHeight(numChildren * 22)
            childFrame:Show()
            group:SetHeight(22 + numChildren * 22)
        else
            toggleText:SetText("+")
            childFrame:SetHeight(1)
            childFrame:Hide()
            group:SetHeight(22)
        end
        RecalcDropdownGroupHeights()
    end

    -- Click area covers label + toggle (everything right of checkbox)
    local clickArea = CreateFrame("Button", nil, row)
    clickArea:SetPoint("LEFT", groupCheck, "RIGHT", 0, 0)
    clickArea:SetPoint("RIGHT", row, "RIGHT", 0, 0)
    clickArea:SetHeight(22)
    clickArea:SetScript("OnClick", ToggleExpand)

    groupsListRef[#groupsListRef + 1] = group
    return group, groupCheck, label, childFrame
end

-------------------------------------------------------------------------------
-- SectionBuilders — dispatch table for building each section type
-- Each builder receives (content, sectionDef, panel) where:
--   content = scrollChild frame inside the dropdown panel
--   panel   = the dropdown panel frame (for resizing)
-------------------------------------------------------------------------------
local SectionBuilders = {}

--- boolean: single toggle checkbox (e.g. Favorites)
function SectionBuilders.boolean(content, sectionDef)
    local items = sectionDef.items or {}

    local yOff = 0
    for _, itemDef in ipairs(items) do
        -- Per-item count color (defaults to teal to preserve the original
        -- Favorites styling; pass "888888" for a neutral-gray count like
        -- the boolean_pair sections).
        local countColor = itemDef.countColor or "40c8c8"
        local displayLabel = itemDef.label .. "  |cff" .. countColor .. "(0)|r"
        local itemKey = itemDef.key
        local chk, newY = CreateFilterCheckbox(content, displayLabel, yOff, itemDef.color,
            function(checked)
                local fn = NS.UI[sectionDef.toggle]
                if not fn then return end
                -- Sections with multiple toggles (e.g. Collections = Favorites
                -- + Recently Added) need the item key so the callback can
                -- route to the right filter. Single-toggle sections ignore
                -- the first arg and just read `checked`.
                if #items > 1 then
                    fn(itemKey, checked)
                else
                    fn(checked)
                end
            end)
        chk:SetChecked(false)
        filterWidgets[sectionDef.id][itemDef.key] = {
            check      = chk,
            label      = chk._label,
            namePrefix = itemDef.label,
            countKey   = itemDef.countKey,
            countColor = countColor,
        }
        yOff = newY
    end

    content:SetHeight(math.abs(yOff))
end

--- boolean_pair: inverted toggle pair (e.g. Collection — checked = hide)
function SectionBuilders.boolean_pair(content, sectionDef)
    local items = sectionDef.items or {}

    local yOff = 0
    for _, itemDef in ipairs(items) do
        local chk, newY = CreateFilterCheckbox(content, itemDef.label, yOff, itemDef.color,
            function(checked)
                -- checked = "Hide X" is active -> invert for filterState (true = show)
                local fn = NS.UI[sectionDef.toggle]
                if fn then fn(itemDef.key, not checked) end
            end)
        chk:SetChecked(false)
        filterWidgets[sectionDef.id][itemDef.key] = {
            check      = chk,
            label      = chk._label,
            namePrefix = itemDef.label,
            countKey   = itemDef.countKey,
        }
        yOff = newY
    end

    content:SetHeight(math.abs(yOff))
end

--- multiselect: flat checkbox list with optional embedded sub-group (e.g. Source, Rarity)
function SectionBuilders.multiselect(content, sectionDef, panel)
    local wTable = sectionDef.widgetTable   -- e.g. "sources", "qualities"
    local subDef = sectionDef.subGroup

    -- Resolve order list
    local orderList
    if sectionDef.order then
        orderList = (NS.CatalogData and NS.CatalogData[sectionDef.order])
            or NS[sectionDef.order]
    end
    if not orderList then
        if wTable == "sources" then
            orderList = { "Vendor", "Quest", "Achievement", "Prey", "Profession", "Drop", "Treasure", "Other" }
        elseif wTable == "qualities" then
            orderList = { 1, 2, 3, 4, 5, 0 }
        else
            orderList = {}
        end
    end

    -- Resolve counts table
    local countsTable
    if sectionDef.counts then
        countsTable = NS.CatalogData and NS.CatalogData[sectionDef.counts]
    end

    -- Resolve colors table (check NS root first, then CatalogData)
    local colorsTable
    if sectionDef.colors then
        colorsTable = NS[sectionDef.colors] or (NS.CatalogData and NS.CatalogData[sectionDef.colors])
    end

    -- Resolve names table
    local namesTable
    if sectionDef.names then
        namesTable = NS[sectionDef.names] or (NS.CatalogData and NS.CatalogData[sectionDef.names])
    end

    -- Determine the sub-group parent key to skip in main loop
    local skipKey = subDef and subDef.parentKey or nil

    -- Pass 1: create checkboxes for all items except the sub-group parent
    local yOff = 0
    local itemCount = 0
    for _, key in ipairs(orderList) do
        if key ~= skipKey then
            -- Compute count for this key
            local count = 0
            if countsTable and countsTable[key] then
                if type(countsTable[key]) == "table" then
                    count = #countsTable[key]
                else
                    count = countsTable[key]
                end
            elseif wTable == "qualities" then
                if NS.CatalogData and NS.CatalogData.Items then
                    for _, item in pairs(NS.CatalogData.Items) do
                        if item.quality == key then count = count + 1 end
                    end
                end
            elseif wTable == "factions" then
                -- No pre-generated ByFaction table; tally at render time.
                -- Bucket matches the grid predicate (missing = neutral).
                if NS.CatalogData and NS.CatalogData.Items then
                    for _, item in pairs(NS.CatalogData.Items) do
                        if NS.GetFactionBucket(item) == key then count = count + 1 end
                    end
                end
            end

            if count > 0 then
                local displayName = (namesTable and namesTable[key]) or (type(key) == "string" and key or ("Quality " .. key))
                local itemColor = colorsTable and colorsTable[key] or nil
                local labelText = displayName .. "  |cff888888(" .. count .. ")|r"

                local chk, newY = CreateFilterCheckbox(content, labelText, yOff, itemColor,
                    function(checked)
                        local fn = NS.UI[sectionDef.toggle]
                        if fn then fn(key, checked) end
                    end)
                filterWidgets[wTable][key] = {
                    check      = chk,
                    label      = chk._label,
                    namePrefix = displayName,
                }
                yOff = newY
                itemCount = itemCount + 1
            end
        end
    end

    -- Pass 2: create expandable sub-group if defined (e.g. Profession inside Source)
    if subDef then
        local subOrderList = NS.CatalogData and NS.CatalogData[subDef.order] or {}
        local subCountsTable = NS.CatalogData and NS.CatalogData[subDef.counts] or {}
        local subIconsTable = NS[subDef.icons] or {}
        local subColor = subDef.color
        local subWTable = subDef.widgetTable   -- e.g. "professions"

        -- Compute total count for the parent key
        local parentCount = 0
        if countsTable and countsTable[skipKey] then
            if type(countsTable[skipKey]) == "table" then
                parentCount = #countsTable[skipKey]
            else
                parentCount = countsTable[skipKey]
            end
        end

        local hasSubGroup = parentCount > 0 and #subOrderList > 0
        if hasSubGroup then
            local profGroup = CreateFrame("Frame", nil, content)
            profGroup:SetPoint("LEFT", content, "LEFT", 0, 0)
            profGroup:SetPoint("RIGHT", content, "RIGHT", 0, 0)
            profGroup:SetPoint("TOP", content, "TOP", 0, yOff)

            -- Header row (22px) with checkbox + label + toggle
            local profRow = CreateFrame("Frame", nil, profGroup)
            profRow:SetHeight(22)
            profRow:SetPoint("TOPLEFT", profGroup, "TOPLEFT", 0, 0)
            profRow:SetPoint("TOPRIGHT", profGroup, "TOPRIGHT", 0, 0)

            local parentColor = colorsTable and colorsTable[skipKey] or nil
            local profCheck = CreateFrame("CheckButton", nil, profRow, "UICheckButtonTemplate")
            profCheck:SetSize(22, 22)
            profCheck:SetPoint("TOPLEFT", profRow, "TOPLEFT", 6, 0)

            local profLabel = profRow:CreateFontString(nil, "OVERLAY", "HearthAndSeek_NormalSmall")
            profLabel:SetPoint("LEFT", profCheck, "RIGHT", 2, 0)
            profLabel:SetText(skipKey .. "  |cff888888(" .. parentCount .. ")|r")
            if parentColor then
                profLabel:SetTextColor(parentColor[1], parentColor[2], parentColor[3], 1)
            end
            profCheck._label = profLabel

            -- Toggle indicator (+/- at right edge, gold)
            local profToggle = profRow:CreateFontString(nil, "OVERLAY", "HearthAndSeek_Normal")
            profToggle:SetPoint("RIGHT", profRow, "RIGHT", -8, 0)
            profToggle:SetText("+")
            profToggle:SetTextColor(1.00, 0.82, 0.00, 1)

            -- Sub-checkboxes container
            local subsFrame = CreateFrame("Frame", nil, profGroup)
            subsFrame:SetPoint("TOPLEFT", profRow, "BOTTOMLEFT", 0, 0)
            subsFrame:SetPoint("RIGHT", profGroup, "RIGHT", 0, 0)
            subsFrame:SetHeight(1)
            subsFrame:Hide()

            -- Build sub-checkboxes
            local subYOff = 0
            local subCount = 0
            local childNames = {}
            for _, childKey in ipairs(subOrderList) do
                local cCount = 0
                if subCountsTable[childKey] then
                    if type(subCountsTable[childKey]) == "table" then
                        cCount = #subCountsTable[childKey]
                    else
                        cCount = subCountsTable[childKey]
                    end
                end
                if cCount > 0 then
                    local childIcon = subIconsTable[childKey]
                    local cLabel = childKey .. "  |cff888888(" .. cCount .. ")|r"
                    local cChk, newCY = CreateFilterCheckbox(subsFrame, cLabel, subYOff, subColor,
                        function(checked)
                            local fn = NS.UI[subDef.toggleChild]
                            if fn then fn(childKey, checked) end
                            UpdateParentCheckState(
                                filterWidgets[wTable][skipKey],
                                filterWidgets[wTable][skipKey] and filterWidgets[wTable][skipKey].childKeys or {},
                                filterWidgets[subWTable]
                            )
                        end)
                    -- Indent sub-checkboxes
                    cChk:ClearAllPoints()
                    cChk:SetPoint("TOPLEFT", subsFrame, "TOPLEFT", 28, subYOff)

                    local displayPrefix = childKey
                    if childIcon then
                        displayPrefix = "|T" .. childIcon .. ":14:14|t " .. childKey
                        cChk._label:SetText("|T" .. childIcon .. ":14:14|t " .. cLabel)
                    end

                    filterWidgets[subWTable][childKey] = {
                        check      = cChk,
                        label      = cChk._label,
                        namePrefix = displayPrefix,
                    }
                    childNames[#childNames + 1] = childKey
                    subYOff = newCY
                    subCount = subCount + 1
                end
            end

            -- Group starts collapsed
            profGroup:SetHeight(22)
            profGroup._expanded = false

            -- Mass-toggle: checking header checks all sub-items
            profCheck:SetScript("OnClick", function(self)
                local checked = self:GetChecked()
                -- Clear indeterminate indicator on direct click
                if self._indeterminate then self._indeterminate:Hide() end
                for _, cName in ipairs(childNames) do
                    local cWidget = filterWidgets[subWTable][cName]
                    if cWidget then cWidget.check:SetChecked(checked) end
                end
                local fn = NS.UI[subDef.toggleGroup]
                if fn then fn(checked) end
            end)

            -- Expand/collapse sub-group and resize dropdown
            local function ToggleSubGroupExpand()
                profGroup._expanded = not profGroup._expanded
                if profGroup._expanded then
                    profToggle:SetText("-")
                    subsFrame:SetHeight(subCount * 22)
                    subsFrame:Show()
                    profGroup:SetHeight(22 + subCount * 22)
                else
                    profToggle:SetText("+")
                    subsFrame:SetHeight(1)
                    subsFrame:Hide()
                    profGroup:SetHeight(22)
                end
                -- Recalc content height: base items + profGroup height
                local newH = (itemCount * 22) + profGroup:GetHeight()
                content:SetHeight(newH)
                if panel and panel._recalcScrollHeight then
                    panel._recalcScrollHeight()
                elseif panel then
                    FitDropdownToContent(panel, content)
                end
            end

            local profClickArea = CreateFrame("Button", nil, profRow)
            profClickArea:SetPoint("LEFT", profCheck, "RIGHT", 0, 0)
            profClickArea:SetPoint("RIGHT", profRow, "RIGHT", 0, 0)
            profClickArea:SetHeight(22)
            profClickArea:SetScript("OnClick", ToggleSubGroupExpand)

            filterWidgets[wTable][skipKey] = {
                check        = profCheck,
                label        = profLabel,
                namePrefix   = skipKey,
                childKeys    = childNames,
                _isProfMaster = true,
            }
            itemCount = itemCount + 1
        end
    end

    content:SetHeight(itemCount * 22)
end

--- hierarchical: expandable groups with children (e.g. Category, Expansion)
function SectionBuilders.hierarchical(content, sectionDef, panel)
    local wTable = sectionDef.widgetTable        -- e.g. "expansions", "categories"
    local cwTable = sectionDef.childWidgetTable   -- e.g. "zones", "subcategories"

    local groupsList = {}

    -- Resolve the group order list
    local groupOrder = NS.CatalogData and NS.CatalogData[sectionDef.groupOrder] or {}

    -- Resolve toggle functions
    local toggleChildFn = sectionDef.toggleChild and function(key, checked)
        local fn = NS.UI[sectionDef.toggleChild]
        if fn then fn(key, checked) end
    end or nil
    local toggleGroupFn = sectionDef.toggleGroup and function(groupName, checked)
        local fn = NS.UI[sectionDef.toggleGroup]
        if fn then fn(groupName, checked) end
    end or nil

    -- Resolve group colors (hex string table)
    local groupColorsTable
    if sectionDef.groupColors then
        groupColorsTable = NS[sectionDef.groupColors]
            or (NS.CatalogData and NS.CatalogData[sectionDef.groupColors])
    end

    -- uniformColor: single RGB {r,g,b} applied to all groups/children as fallback
    local uniformHex
    if sectionDef.uniformColor then
        local uc = sectionDef.uniformColor
        uniformHex = string.format("%02X%02X%02X",
            math.floor(uc[1] * 255 + 0.5),
            math.floor(uc[2] * 255 + 0.5),
            math.floor(uc[3] * 255 + 0.5))
    end

    -- Resolve group names (for named groups like categories)
    local groupNamesTable
    if sectionDef.groupNames then
        groupNamesTable = NS.CatalogData and NS.CatalogData[sectionDef.groupNames]
    end

    -- Resolve child color overrides
    local childColorOverrides = sectionDef.childColorOverrides or {}

    -- Build the children map: groupKey -> sorted list of { key, name, count }
    local childrenByGroup = {}

    if sectionDef.childMap then
        local childMap = NS.CatalogData and NS.CatalogData[sectionDef.childMap] or {}
        local childNames = NS.CatalogData and NS.CatalogData[sectionDef.childNames] or {}
        local childCountsMap = NS.CatalogData and NS.CatalogData[sectionDef.childCounts] or {}

        for _, groupKey in ipairs(groupOrder) do
            local children = childMap[groupKey]
            if children then
                local list = {}
                for _, childKey in ipairs(children) do
                    local cCount = 0
                    if childCountsMap[childKey] then
                        if type(childCountsMap[childKey]) == "table" then
                            cCount = #childCountsMap[childKey]
                        else
                            cCount = childCountsMap[childKey]
                        end
                    end
                    if cCount > 0 then
                        list[#list + 1] = {
                            key   = childKey,
                            name  = childNames[childKey] or tostring(childKey),
                            count = cCount,
                        }
                    end
                end
                if #list > 0 then
                    table.sort(list, function(a, b) return a.name < b.name end)
                    childrenByGroup[groupKey] = list
                end
            end
        end
    elseif sectionDef.childSource then
        local reverseMap = NS.CatalogData and NS.CatalogData[sectionDef.childSource] or {}
        local childCountsMap = NS.CatalogData and NS.CatalogData[sectionDef.childCounts] or {}

        local grouped = {}
        for childKey, parentKey in pairs(reverseMap) do
            if childCountsMap[childKey] then
                if not grouped[parentKey] then
                    grouped[parentKey] = {}
                end
                local raw = childCountsMap[childKey]
                local cCount = type(raw) == "table" and #raw or raw
                if cCount > 0 then
                    table.insert(grouped[parentKey], {
                        key   = childKey,
                        name  = childKey,
                        count = cCount,
                    })
                end
            end
        end
        for childKey, ids in pairs(childCountsMap) do
            if not reverseMap[childKey] then
                if not grouped["Unknown"] then
                    grouped["Unknown"] = {}
                end
                local cCount = type(ids) == "table" and #ids or ids
                if cCount > 0 then
                    table.insert(grouped["Unknown"], { key = childKey, name = childKey, count = cCount })
                end
            end
        end
        for _, list in pairs(grouped) do
            table.sort(list, function(a, b) return a.name < b.name end)
        end
        childrenByGroup = grouped
    end

    -- Build full group order (append "Unknown" if needed)
    local fullGroupOrder = {}
    for _, gKey in ipairs(groupOrder) do
        fullGroupOrder[#fullGroupOrder + 1] = gKey
    end
    if childrenByGroup["Unknown"] and #childrenByGroup["Unknown"] > 0 then
        local found = false
        for _, gKey in ipairs(fullGroupOrder) do
            if gKey == "Unknown" then found = true; break end
        end
        if not found then
            fullGroupOrder[#fullGroupOrder + 1] = "Unknown"
        end
    end

    -- Create groups
    local prevGroup = nil
    local totalContentH = 0
    for _, groupKey in ipairs(fullGroupOrder) do
        local childList = childrenByGroup[groupKey]
        if childList and #childList > 0 then
            local groupDisplayName = (groupNamesTable and groupNamesTable[groupKey])
                or (type(groupKey) == "string" and groupKey or tostring(groupKey))

            local groupColor = groupColorsTable and groupColorsTable[groupDisplayName] or
                (groupColorsTable and groupColorsTable[groupKey]) or uniformHex or "888888"

            local group, groupCheck, groupLabel, childFrame = CreateFilterGroup(
                content, groupDisplayName, prevGroup, groupColor, childList,
                panel, groupsList, filterWidgets[cwTable], filterWidgets[wTable],
                toggleGroupFn, groupKey)

            local childKeys = {}
            filterWidgets[wTable][groupKey] = {
                check      = groupCheck,
                label      = groupLabel,
                expanded   = false,
                childKeys  = childKeys,
                namePrefix = "|cff" .. groupColor .. groupDisplayName .. "|r",
            }
            if groupDisplayName ~= groupKey then
                filterWidgets[wTable][groupDisplayName] = filterWidgets[wTable][groupKey]
            end

            local childYOff = 0
            for _, cInfo in ipairs(childList) do
                local childColor = groupColor
                if childColorOverrides[cInfo.name] then
                    childColor = childColorOverrides[cInfo.name]
                end

                local cLabelText = "|cff" .. childColor .. cInfo.name .. "|r  |cff888888(" .. cInfo.count .. ")|r"

                local cChk, newCY = CreateFilterCheckbox(childFrame, cLabelText, childYOff, nil,
                    function(checked)
                        if toggleChildFn then toggleChildFn(cInfo.key, checked) end
                        UpdateParentCheckState(
                            filterWidgets[wTable][groupKey],
                            filterWidgets[wTable][groupKey] and filterWidgets[wTable][groupKey].childKeys or {},
                            filterWidgets[cwTable]
                        )
                    end)
                cChk:ClearAllPoints()
                cChk:SetPoint("TOPLEFT", childFrame, "TOPLEFT", 28, childYOff)

                filterWidgets[cwTable][cInfo.key] = {
                    check      = cChk,
                    label      = cChk._label,
                    namePrefix = "|cff" .. childColor .. cInfo.name .. "|r",
                }
                childKeys[#childKeys + 1] = cInfo.key
                childYOff = newCY
            end

            prevGroup = group
            totalContentH = totalContentH + group:GetHeight()
        end
    end

    content:SetHeight(totalContentH)
end

--- theme_group: flat list of theme checkboxes for a single theme group
--- (Culture or Aesthetic). Reads theme metadata from CatalogData.
function SectionBuilders.theme_group(content, sectionDef)
    local groupID = sectionDef.groupID
    local themeGroupThemes = NS.CatalogData and NS.CatalogData.ThemeGroupThemes
    local themeNames = NS.CatalogData and NS.CatalogData.ThemeNames
    local byTheme = NS.CatalogData and NS.CatalogData.ByTheme

    if not themeGroupThemes or not themeNames then return end

    local themeIDs = themeGroupThemes[groupID]
    if not themeIDs or #themeIDs == 0 then return end

    local wTable = sectionDef.widgetTable  -- "themes"

    -- Color helpers: per-theme colors or uniform fallback
    local perThemeColors = sectionDef.themeColors
    local uniformHex = "888888"
    if sectionDef.uniformColor then
        local uc = sectionDef.uniformColor
        uniformHex = string.format("%02X%02X%02X",
            math.floor(uc[1] * 255 + 0.5),
            math.floor(uc[2] * 255 + 0.5),
            math.floor(uc[3] * 255 + 0.5))
    end

    local function getThemeHex(themeName)
        if perThemeColors and perThemeColors[themeName] then
            local tc = perThemeColors[themeName]
            return string.format("%02X%02X%02X",
                math.floor(tc[1] * 255 + 0.5),
                math.floor(tc[2] * 255 + 0.5),
                math.floor(tc[3] * 255 + 0.5))
        end
        return uniformHex
    end

    local function getThemeTagColor(themeName)
        if perThemeColors and perThemeColors[themeName] then
            return perThemeColors[themeName]
        end
        return sectionDef.uniformColor
    end

    -- Build sorted theme list
    local themeList = {}
    for _, tid in ipairs(themeIDs) do
        local name = themeNames[tid]
        local count = byTheme and byTheme[tid] and #byTheme[tid] or 0
        if name and count > 0 then
            themeList[#themeList + 1] = { id = tid, name = name, count = count }
        end
    end
    table.sort(themeList, function(a, b) return a.name < b.name end)

    if #themeList == 0 then return end

    -- Resolve toggle function
    local toggleFnName = sectionDef.toggle
    local toggleFn = toggleFnName and function(themeID, checked)
        local fn = NS.UI[toggleFnName]
        if fn then fn(themeID, checked) end
    end or nil

    -- Create checkboxes
    local yOff = -2
    for _, tInfo in ipairs(themeList) do
        local hex = getThemeHex(tInfo.name)
        local labelText = "|cff" .. hex .. tInfo.name .. "|r  |cff888888(" .. tInfo.count .. ")|r"
        local chk, newY = CreateFilterCheckbox(content, labelText, yOff, nil,
            function(checked)
                if toggleFn then toggleFn(tInfo.id, checked) end
            end)

        filterWidgets[wTable][tInfo.id] = {
            check      = chk,
            label      = chk._label,
            namePrefix = "|cff" .. hex .. tInfo.name .. "|r",
            tagColor   = getThemeTagColor(tInfo.name),
        }
        yOff = newY
    end

    content:SetHeight(math.abs(yOff) + 2)
end

-------------------------------------------------------------------------------
-- Filter bar button mapping: which FILTER_SECTIONS go in which dropdown
-------------------------------------------------------------------------------
local FILTER_BAR_BUTTONS = {
    { key = "favorites",  label = "Collections", sectionIDs = { "favorites" }, width = 200 },
    { key = "sources",    label = "Source",      sectionIDs = { "sources" },    width = 200 },
    { key = "categories", label = "Category",    sectionIDs = { "categories" }, width = 280 },
    { key = "expansions", label = "Zone",        sectionIDs = { "expansions" }, width = 260 },
    { key = "qualities",  label = "Rarity",      sectionIDs = { "qualities" },  width = 200 },
    { key = "factions",   label = "Faction",     sectionIDs = { "factions" },   width = 200 },
    { key = "themes_aesthetic", label = "Aesthetic", sectionIDs = { "themes_aesthetic" }, width = 200 },
    { key = "themes_culture",   label = "Culture",   sectionIDs = { "themes_culture" },   width = 200 },
    { key = "collection", label = "My Decor",      sectionIDs = { "collection" }, width = 200 },
}

--- Lookup: sectionDef.id -> FILTER_SECTIONS entry
local function FindSectionDef(sectionID)
    for _, secDef in ipairs(FILTER_SECTIONS) do
        if secDef.id == sectionID then return secDef end
    end
    return nil
end

-------------------------------------------------------------------------------
-- Build/rebuild the user-collection checkboxes inside the favorites
-- section's secContent frame. Called once during InitFilterBar setup
-- and again whenever NS.Collections changes (create/rename/delete).
-- Old widgets are hidden in place, not destroyed — Lua/WoW frames can't
-- be released cleanly, so reuse-by-recreation is acceptable for the
-- 20-collection cap.
-------------------------------------------------------------------------------
local function rebuildFavoritesUserCollections(secContent)
    secContent._userCollWidgets = secContent._userCollWidgets or {}
    -- Hide previously-built widgets and unregister them from filterWidgets.
    -- Ownership note: this cleanup only touches keys from OUR OWN previous
    -- build (regular collections). The Blueprints dropdown registers its
    -- checkboxes under the same filterWidgets.favorites table (tagged
    -- _isBlueprint = true; see PopulateBlueprintsDropdown) — never wipe an
    -- entry the blueprints panel currently owns, even if a stale record of
    -- ours shares the key (e.g. a collection converted to a blueprint
    -- between rebuilds).
    for _, w in ipairs(secContent._userCollWidgets) do
        w.check:Hide()
        if w.label then w.label:Hide() end
        if w.key and filterWidgets.favorites then
            local cur = filterWidgets.favorites[w.key]
            if cur and not cur._isBlueprint then
                filterWidgets.favorites[w.key] = nil
            end
        end
    end
    secContent._userCollWidgets = {}

    -- Static items (Only Favorites + Recently Added) define the height
    -- baseline; each user collection adds another 22-pixel row below.
    local staticHeight = secContent._staticHeight or 0
    local yOff = -staticHeight

    -- Blueprint-imported collections get their own "Blueprints" filter-bar
    -- dropdown (see PopulateBlueprintsDropdown below) and are excluded
    -- here so they don't show up twice.
    local userColls = {}
    if NS.Collections and NS.Collections.List then
        for _, name in ipairs(NS.Collections.List()) do
            if not (NS.Collections.IsBlueprint and NS.Collections.IsBlueprint(name)) then
                userColls[#userColls + 1] = name
            end
        end
    end

    -- Visual separator between the static items and the user-defined
    -- collection block. Only shown when at least one user collection
    -- exists — without it, the section title and the static items live
    -- adjacent to the user list with no break, which makes the divide
    -- between built-in toggles and custom ones hard to scan.
    if not secContent._userCollSep then
        local sep = secContent:CreateTexture(nil, "ARTWORK")
        sep:SetHeight(1)
        sep:SetColorTexture(0.4, 0.35, 0.2, 0.7)
        secContent._userCollSep = sep
    end
    if #userColls > 0 then
        secContent._userCollSep:ClearAllPoints()
        secContent._userCollSep:SetPoint("TOPLEFT",  secContent, "TOPLEFT",  10, yOff - 4)
        secContent._userCollSep:SetPoint("TOPRIGHT", secContent, "TOPRIGHT", -10, yOff - 4)
        secContent._userCollSep:Show()
        yOff = yOff - 9   -- 4px above sep + 1px sep + 4px below
    else
        secContent._userCollSep:Hide()
    end

    if NS.Collections and NS.Collections.List then
        for _, name in ipairs(userColls) do
            local key = "userCol_" .. name
            local count = NS.Collections.Count(name)
            local labelText = name .. "  |cff888888(" .. count .. ")|r"
            local r, g, b = NS.Collections.GetColor(name)
            local check, newY = CreateFilterCheckbox(secContent, labelText, yOff,
                { r, g, b },
                function(checked)
                    local fn = NS.UI.CatalogGrid_ToggleCollections
                    if fn then fn(key, checked) end
                end)

            -- Restore checked state from persisted filters when relevant.
            local saved = NS.db and NS.db.savedFilters
            if saved and saved[key] then
                check:SetChecked(true)
            else
                check:SetChecked(false)
            end

            filterWidgets.favorites = filterWidgets.favorites or {}
            filterWidgets.favorites[key] = {
                check       = check,
                label       = check._label,
                namePrefix  = name,
                countKey    = key,
                countColor  = "888888",
            }
            secContent._userCollWidgets[#secContent._userCollWidgets + 1] = {
                check = check, label = check._label, key = key,
            }
            yOff = newY
        end
    end

    secContent:SetHeight(math.abs(yOff))
end

-- Public surface used by the InitFilterBar loop and the refresh entry
-- point below. Exposed so other modules can also trigger a rebuild
-- without reaching into file-locals.
NS.UI.RebuildFavoritesUserCollections = rebuildFavoritesUserCollections

-------------------------------------------------------------------------------
-- Refresh entry point: called by the Collections Manager (and any
-- other code that mutates NS.Collections) to update the Collections
-- filter dropdown. Rebuilds checkboxes, recomputes heights, and
-- re-applies grid filters so the count badges reflect the new state.
-------------------------------------------------------------------------------
-- Drop blueprint-owned entries (tagged _isBlueprint by
-- PopulateBlueprintsDropdown) from the shared favorites registry when
-- their collection was deleted, renamed (old key orphaned), or is no
-- longer a blueprint. Called on every blueprints-dropdown populate AND
-- from RefreshCollectionsDropdown, so manager-side delete/rename cleans
-- the registry immediately — without this, a checked-then-deleted
-- blueprint would keep its footer pill alive via the stale entry.
local function PruneBlueprintRegistry()
    local reg = filterWidgets.favorites
    if not reg then return end
    for key, w in pairs(reg) do
        if w._isBlueprint then
            local name = key:sub(9)  -- strip "userCol_" prefix
            local stillBlueprint = NS.Collections
                and NS.Collections.Exists and NS.Collections.Exists(name)
                and NS.Collections.IsBlueprint and NS.Collections.IsBlueprint(name)
            if not stillBlueprint then
                if w.check then w.check:Hide() end
                if w.label then w.label:Hide() end
                reg[key] = nil
            end
        end
    end
end

function NS.UI.RefreshCollectionsDropdown()
    PruneBlueprintRegistry()
    local panel = dropdownPanels and dropdownPanels["favorites"]
    if not panel or not panel._favoritesSecContent then return end
    rebuildFavoritesUserCollections(panel._favoritesSecContent)
    if panel._recalcScrollHeight then panel._recalcScrollHeight() end
    if NS.UI.CatalogGrid_ApplyFilters then
        NS.UI.CatalogGrid_ApplyFilters()
    end
end

-------------------------------------------------------------------------------
-- Blueprints filter dropdown: mirrors the Alert Filters custom-button
-- pattern (not FILTER_SECTIONS-driven). One checkbox per blueprint
-- collection (NS.Collections.IsBlueprint) — kept separate from the regular
-- Collections dropdown, which excludes them (see rebuildFavoritesUserCollections
-- above). Rebuilt on every OnShow so create/rename/delete/import via the
-- Collections Manager are always reflected without needing an explicit
-- refresh hook.
-------------------------------------------------------------------------------
local function PopulateBlueprintsDropdown(panel)
    local sc = panel._scrollChild
    if not sc then return end

    -- Clear stale registry entries first (deleted/renamed/demoted
    -- blueprints); surviving keys are re-registered below with fresh
    -- widget references, which the consumers (RefreshFooterBar pills,
    -- ResetAllFilters, UpdateFilterCounts) pick up automatically since
    -- they read the registry at run time.
    PruneBlueprintRegistry()

    panel._bpWidgets = panel._bpWidgets or {}
    for _, w in ipairs(panel._bpWidgets) do
        w.check:Hide()
        if w.label then w.label:Hide() end
    end
    panel._bpWidgets = {}

    local blueprints = {}
    if NS.Collections and NS.Collections.List then
        for _, name in ipairs(NS.Collections.List()) do
            if NS.Collections.IsBlueprint and NS.Collections.IsBlueprint(name) then
                blueprints[#blueprints + 1] = name
            end
        end
    end

    local fs = NS.UI.CatalogGrid_GetFilterState and NS.UI.CatalogGrid_GetFilterState() or {}
    local y = -6

    if not panel._bpEmptyText then
        local t = sc:CreateFontString(nil, "OVERLAY", "HearthAndSeek_NormalSmall")
        t:SetPoint("TOPLEFT", sc, "TOPLEFT", 6, 0)
        t:SetWidth(200)
        t:SetJustifyH("LEFT")
        t:SetWordWrap(true)
        t:SetTextColor(0.55, 0.55, 0.55, 1)
        t:SetText("No blueprints yet — use Import Blueprint in Manage Blueprints.")
        panel._bpEmptyText = t
    end

    if #blueprints == 0 then
        panel._bpEmptyText:ClearAllPoints()
        panel._bpEmptyText:SetPoint("TOPLEFT", sc, "TOPLEFT", 6, y)
        panel._bpEmptyText:Show()
        y = y - (panel._bpEmptyText:GetStringHeight() or 28) - 10
    else
        panel._bpEmptyText:Hide()
        for _, name in ipairs(blueprints) do
            local key = "userCol_" .. name
            local count = NS.Collections.Count(name)
            local labelText = name .. "  |cff888888(" .. count .. ")|r"
            local r, g, b = NS.Collections.GetColor(name)
            local check, newY = CreateFilterCheckbox(sc, labelText, y, { r, g, b },
                function(checked)
                    local fn = NS.UI.CatalogGrid_ToggleCollections
                    if fn then fn(key, checked) end
                end)
            -- Checked state: live filterState wins once the key exists
            -- there; before that (init-time populate, filters not yet
            -- restored) fall back to savedFilters like the regular
            -- userCol_ checkboxes in rebuildFavoritesUserCollections do.
            if fs[key] ~= nil then
                check:SetChecked(fs[key] == true)
            else
                local saved = NS.db and NS.db.savedFilters
                check:SetChecked((saved and saved[key]) == true)
            end
            -- Register in the shared favorites registry with the exact
            -- shape rebuildFavoritesUserCollections uses for regular
            -- userCol_ widgets, so the footer pills (RefreshFooterBar),
            -- Reset All Filters, and dynamic counts (UpdateFilterCounts)
            -- treat blueprint filters identically. _isBlueprint marks
            -- ownership: exempt from the regular rebuild's cleanup,
            -- pruned by PruneBlueprintRegistry instead. Re-registering
            -- on each populate replaces any previous widget reference.
            filterWidgets.favorites = filterWidgets.favorites or {}
            filterWidgets.favorites[key] = {
                check        = check,
                label        = check._label,
                namePrefix   = name,
                countKey     = key,
                countColor   = "888888",
                _isBlueprint = true,
            }
            panel._bpWidgets[#panel._bpWidgets + 1] = { check = check, label = check._label }
            y = newY
        end
    end

    -- The "Manage Blueprints" footer is NOT part of this scrollable
    -- content — it's a pinned strip on the panel itself, attached once at
    -- button-creation time (see CreateBlueprintsFilterButton), so it stays
    -- visible however far the checkbox list scrolls.
    sc:SetHeight(math.abs(y))
    FitDropdownToContent(panel, sc)
    if panel._updateScrollThumb then panel._updateScrollThumb() end
end

-------------------------------------------------------------------------------
-- InitFilterBar: creates filter bar, dropdown panels, and populates them
-- Called once from InitCatalog.
-------------------------------------------------------------------------------
local function InitFilterBar(parentFrame)
    -- Reset widget tables
    for key in pairs(filterWidgets) do
        filterWidgets[key] = {}
    end

    -- Click-catcher: closes dropdowns on click-outside.
    -- HIGH strata (below DIALOG-strata dropdown panels).
    -- Forwards clicks to filter buttons to enable dropdown switching.
    clickCatcher = CreateFrame("Frame", nil, UIParent)
    clickCatcher:SetAllPoints()
    clickCatcher:SetFrameStrata("HIGH")
    clickCatcher:SetFrameLevel(100)
    clickCatcher:EnableMouse(true)
    clickCatcher:SetScript("OnMouseDown", function()
        -- If mouse is over a filter bar button, forward the click
        for _, btn in ipairs(filterBarButtons) do
            if btn:IsVisible() and btn:IsMouseOver() then
                if btn._panel then
                    -- Toggle: if this button's dropdown is already open, just close
                    if activeDropdown == btn._panel then
                        CloseActiveDropdown()
                    else
                        CloseActiveDropdown()
                        OpenDropdown(btn._panel, btn)
                    end
                else
                    -- Direct toggle (favorites)
                    CloseActiveDropdown()
                    btn:Click()
                end
                return
            end
        end
        CloseActiveDropdown()
    end)
    clickCatcher:Hide()

    -- Filter bar frame
    filterBar = CreateFrame("Frame", nil, parentFrame)
    filterBar:SetHeight(CatSizing.FilterBarHeight)
    filterBar:SetPoint("TOPLEFT", parentFrame, "TOPLEFT", 1, -43)
    filterBar:SetPoint("TOPRIGHT", parentFrame, "TOPRIGHT", -1, -43)

    -- Filter bar background — stone pattern extracted from asset1 center
    local barBg = filterBar:CreateTexture(nil, "BACKGROUND")
    barBg:SetAllPoints()
    barBg:SetTexture("Interface\\AddOns\\HearthAndSeek\\Media\\Textures\\FilterBarStone", "REPEAT", "CLAMP")
    barBg:SetVertexColor(1, 1, 1, 1)
    local function UpdateBarBgCoords(_, w)
        if not w or w <= 0 then w = filterBar:GetWidth() end
        if w > 0 then
            barBg:SetTexCoord(0, w / 512, 0, 1)
        end
    end
    filterBar:HookScript("OnSizeChanged", UpdateBarBgCoords)
    filterBar:HookScript("OnShow", UpdateBarBgCoords)

    -- Separator below filter bar
    local barSep = filterBar:CreateTexture(nil, "ARTWORK")
    barSep:SetHeight(1)
    barSep:SetPoint("BOTTOMLEFT", filterBar, "BOTTOMLEFT", 0, 0)
    barSep:SetPoint("BOTTOMRIGHT", filterBar, "BOTTOMRIGHT", 0, 0)
    barSep:SetColorTexture(0.25, 0.25, 0.28, 1)

    -- Blueprints button (custom dropdown, mirrors Alert Filters below;
    -- not FILTER_SECTIONS-driven). Created via this helper INSIDE the
    -- button loop so it sits IMMEDIATELY AFTER the Collections
    -- ("favorites") button in the anchor chain; it returns the button so
    -- the loop can thread prevBtn through it, keeping the chain intact
    -- for every button that follows. Blueprint-imported collections get
    -- their own filter-bar entry, separate from the regular Collections
    -- dropdown (which excludes them — see rebuildFavoritesUserCollections).
    local function CreateBlueprintsFilterButton(anchorBtn)
        local btn = CreateFrame("Button", nil, filterBar)
        btn:SetSize(92, CatSizing.FilterBarHeight - 8)
        if anchorBtn then
            btn:SetPoint("LEFT", anchorBtn, "RIGHT", 3, 0)
        else
            btn:SetPoint("LEFT", filterBar, "LEFT", 6, 0)
        end
        NS.UI.RegisterWhatsNewAnchor("blueprintsBtn", btn)
        local btnBg = btn:CreateTexture(nil, "BACKGROUND")
        btnBg:SetAllPoints()
        btnBg:SetTexture("Interface\\AddOns\\HearthAndSeek\\Media\\Textures\\FilterButtonNormal")
        btn._bg = btnBg
        local btnLabel = btn:CreateFontString(nil, "OVERLAY", "HearthAndSeek_Normal")
        btnLabel:SetPoint("CENTER", btn, "CENTER", 0, 0)
        btnLabel:SetText("Blueprints")
        btnLabel:SetTextColor(1, 0.82, 0, 1)
        btn._label = btnLabel
        btn._isDropdownOpen = false
        btn._btnDef = { key = "blueprints" }
        btn:SetScript("OnEnter", function(self)
            if not self._isDropdownOpen and not self._isActive then
                self._bg:SetTexture("Interface\\AddOns\\HearthAndSeek\\Media\\Textures\\FilterButtonActive")
            end
            self._label:SetTextColor(1, 0.95, 0.4, 1)
        end)
        btn:SetScript("OnLeave", function(self)
            if not self._isDropdownOpen and not self._isActive then
                self._bg:SetTexture("Interface\\AddOns\\HearthAndSeek\\Media\\Textures\\FilterButtonNormal")
            end
            self._label:SetTextColor(1, 0.82, 0, 1)
        end)

        local panel = CreateDropdownPanel(parentFrame, btn, 220)
        AddDropdownScroll(panel, 220)
        -- Footer pinned to the panel bottom, outside the scroll clip —
        -- always visible regardless of list scroll position.
        AttachPinnedFooter(panel, "Manage Blueprints", function()
            CloseActiveDropdown()
            if NS.UI.OpenBlueprintsManager then
                NS.UI.OpenBlueprintsManager()
            end
        end)
        panel:SetScript("OnShow", function() PopulateBlueprintsDropdown(panel) end)
        -- Populate once now (panel still hidden) so blueprint checkboxes
        -- are registered in filterWidgets.favorites from the start —
        -- matching regular collections, whose widgets are built during
        -- InitFilterBar. Without this, a blueprint filter restored from
        -- savedFilters wouldn't get its footer pill until the dropdown
        -- was opened once.
        PopulateBlueprintsDropdown(panel)
        btn._panel = panel
        btn:SetScript("OnClick", function(self) OpenDropdown(panel, self) end)
        filterBarButtons[#filterBarButtons + 1] = btn
        return btn
    end

    -- Create each filter bar button
    local prevBtn = nil
    for _, btnDef in ipairs(FILTER_BAR_BUTTONS) do
        local btn = CreateFrame("Button", nil, filterBar)
        btn:SetSize(86, CatSizing.FilterBarHeight - 8)

        if prevBtn then
            btn:SetPoint("LEFT", prevBtn, "RIGHT", 3, 0)
        else
            btn:SetPoint("LEFT", filterBar, "LEFT", 6, 0)
        end

        -- Normal state background texture
        local btnBg = btn:CreateTexture(nil, "BACKGROUND")
        btnBg:SetAllPoints()
        btnBg:SetTexture("Interface\\AddOns\\HearthAndSeek\\Media\\Textures\\FilterButtonNormal")
        btn._bg = btnBg

        -- Label (centered, no arrow)
        local btnLabel = btn:CreateFontString(nil, "OVERLAY", "HearthAndSeek_Normal")
        btnLabel:SetPoint("CENTER", btn, "CENTER", 0, 0)
        btnLabel:SetText(btnDef.label)
        btnLabel:SetTextColor(1, 0.82, 0, 1)
        btn._label = btnLabel

        -- Hover brightens the label only; the background is already "active"
        -- when filters are applied or the dropdown is open, so we only flip
        -- that when the idle button is hovered.
        btn:SetScript("OnEnter", function(self)
            if not self._isDropdownOpen and not self._isActive then
                self._bg:SetTexture("Interface\\AddOns\\HearthAndSeek\\Media\\Textures\\FilterButtonActive")
            end
            self._label:SetTextColor(1, 0.95, 0.4, 1)
        end)
        btn:SetScript("OnLeave", function(self)
            if not self._isDropdownOpen and not self._isActive then
                self._bg:SetTexture("Interface\\AddOns\\HearthAndSeek\\Media\\Textures\\FilterButtonNormal")
            end
            self._label:SetTextColor(1, 0.82, 0, 1)
        end)

        btn._isDropdownOpen = false
        btn._btnDef = btnDef

        -- Create dropdown panel (except for direct-toggle "favorites")
        if not btnDef.isDirect then
            local panel = CreateDropdownPanel(parentFrame, btn, btnDef.width)
            local _, scrollChild = AddDropdownScroll(panel, btnDef.width)

            -- Build section content inside the dropdown scrollChild
            scrollChild._secContents = {}
            scrollChild._headerOverhead = 0
            local contentYOff = 0
            local favoritesSecContent = nil
            for _, secID in ipairs(btnDef.sectionIDs) do
                local secDef = FindSectionDef(secID)
                if secDef then
                    local secContent = CreateFrame("Frame", nil, scrollChild)
                    secContent:SetPoint("TOPLEFT", scrollChild, "TOPLEFT", 0, contentYOff)
                    secContent:SetPoint("RIGHT", scrollChild, "RIGHT", 0, 0)
                    secContent:SetHeight(1)

                    local builder = SectionBuilders[secDef.type]
                    if builder then
                        builder(secContent, secDef, panel)
                    end

                    -- Inject user-collection checkboxes inside the
                    -- favorites section, after the static items. This
                    -- keeps them visually grouped with "Only Favorites"
                    -- and "Recently Added" and lets the footer auto-
                    -- follow via relative anchoring (see below).
                    if secDef.id == "favorites" then
                        favoritesSecContent = secContent
                        secContent._staticHeight = secContent:GetHeight()
                        secContent._userCollWidgets = {}
                        if NS.UI.RebuildFavoritesUserCollections then
                            NS.UI.RebuildFavoritesUserCollections(secContent)
                        end
                    end

                    scrollChild._secContents[#scrollChild._secContents + 1] = secContent
                    contentYOff = contentYOff - secContent:GetHeight()
                end
            end

            -- Collections dropdown footer: separator + "Manage Collections"
            -- button, pinned to the PANEL bottom outside the scroll clip
            -- (AttachPinnedFooter) so it stays visible however far the
            -- checkbox list scrolls. Its height is reserved via
            -- panel._pinnedFooterHeight, which FitDropdownToContent adds
            -- on top of the scrollable content height — it is NOT part of
            -- contentYOff / scrollChild height. Only the favorites button
            -- gets this footer.
            if btnDef.key == "favorites" and favoritesSecContent then
                panel._manageCollectionsBtn = AttachPinnedFooter(panel,
                    "Manage Collections", function()
                        CloseActiveDropdown()
                        if NS.UI.OpenCollectionsManager then
                            NS.UI.OpenCollectionsManager()
                        end
                    end)
                panel._favoritesSecContent = favoritesSecContent
            end

            scrollChild:SetHeight(math.abs(contentYOff))
            FitDropdownToContent(panel, scrollChild)

            -- Recalc helper: updates scrollChild height + panel size after
            -- group expand/collapse. The pinned footer lives outside the
            -- scrollable content, so it's deliberately absent here —
            -- FitDropdownToContent folds its reserved strip into the panel
            -- height on its own.
            panel._recalcScrollHeight = function()
                local sc = panel._scrollChild
                local total = (sc._headerOverhead or 0)
                for _, sec in ipairs(sc._secContents or {}) do
                    total = total + sec:GetHeight()
                end
                sc:SetHeight(total)
                FitDropdownToContent(panel, sc)
                -- Clamp scroll offset if content shrunk
                local clipH = panel._scroll:GetHeight()
                local maxScroll = math.max(0, total - clipH)
                if panel._scrollOffset > maxScroll then
                    panel._scrollOffset = maxScroll
                    sc:ClearAllPoints()
                    sc:SetPoint("TOPLEFT", panel._scroll, "TOPLEFT", 0, panel._scrollOffset)
                end
                if panel._updateScrollThumb then panel._updateScrollThumb() end
            end

            -- Store panel reference
            dropdownPanels[btnDef.key] = panel
            btn._panel = panel

            btn:SetScript("OnClick", function(self)
                OpenDropdown(panel, self)
            end)
        else
            -- Direct toggle: favorites star button
            btn:SetScript("OnClick", function(self)
                local favWidget = filterWidgets.favorites and filterWidgets.favorites.onlyFavorites
                if favWidget then
                    local newState = not favWidget.check:GetChecked()
                    favWidget.check:SetChecked(newState)
                    local fn = NS.UI.CatalogGrid_ToggleFavorites
                    if fn then fn(newState) end
                end
            end)

            -- Build the favorites widgets even though there's no dropdown panel
            -- (they are needed for filter state tracking and footer tags)
            local secDef = FindSectionDef("favorites")
            if secDef then
                -- Create a hidden content frame to hold the checkbox
                local hiddenContent = CreateFrame("Frame", nil, parentFrame)
                hiddenContent:SetSize(1, 1)
                hiddenContent:SetPoint("TOPLEFT", parentFrame, "TOPLEFT", 0, 0)
                hiddenContent:Hide()
                SectionBuilders.boolean(hiddenContent, secDef)
            end
        end

        -- Register the Collections button as a What's New anchor so callouts
        -- can point directly at it (e.g. "new items under Collections > Recently Added").
        if btnDef.key == "favorites" then
            NS.UI.RegisterWhatsNewAnchor("collectionsBtn", btn)
        end

        filterBarButtons[#filterBarButtons + 1] = btn
        prevBtn = btn

        -- The Blueprints button lives right after Collections in the bar
        -- order. Threading prevBtn through it keeps the anchor chain
        -- intact for every FILTER_BAR_BUTTONS entry that follows.
        if btnDef.key == "favorites" then
            prevBtn = CreateBlueprintsFilterButton(prevBtn)
        end
    end

    -- Alert Filters button (custom dropdown, not FILTER_SECTIONS-driven).
    do
        local btn = CreateFrame("Button", nil, filterBar)
        btn:SetSize(100, CatSizing.FilterBarHeight - 8)
        if prevBtn then
            btn:SetPoint("LEFT", prevBtn, "RIGHT", 3, 0)
        else
            btn:SetPoint("LEFT", filterBar, "LEFT", 6, 0)
        end
        local btnBg = btn:CreateTexture(nil, "BACKGROUND")
        btnBg:SetAllPoints()
        btnBg:SetTexture("Interface\\AddOns\\HearthAndSeek\\Media\\Textures\\FilterButtonNormal")
        btn._bg = btnBg
        local btnLabel = btn:CreateFontString(nil, "OVERLAY", "HearthAndSeek_Normal")
        btnLabel:SetPoint("CENTER", btn, "CENTER", 0, 0)
        btnLabel:SetText("Alert Filters")
        btnLabel:SetTextColor(1, 0.82, 0, 1)
        btn._label = btnLabel
        btn._isDropdownOpen = false
        btn._isAlertButton = true
        btn._btnDef = { key = "alertfilters" }
        NS.UI.RegisterWhatsNewAnchor("alertFiltersBtn", btn)
        btn:SetScript("OnEnter", function(self)
            if not self._isDropdownOpen and not self._isActive then
                self._bg:SetTexture("Interface\\AddOns\\HearthAndSeek\\Media\\Textures\\FilterButtonActive")
            end
            self._label:SetTextColor(1, 0.95, 0.4, 1)
        end)
        btn:SetScript("OnLeave", function(self)
            if not self._isDropdownOpen and not self._isActive then
                self._bg:SetTexture("Interface\\AddOns\\HearthAndSeek\\Media\\Textures\\FilterButtonNormal")
            end
            self._label:SetTextColor(1, 0.82, 0, 1)
        end)

        local panel = CreateDropdownPanel(parentFrame, btn, 220)
        AddDropdownScroll(panel, 220)
        panel:SetScript("OnShow", function() PopulateAlertDropdown(panel) end)
        btn._panel = panel
        btn:SetScript("OnClick", function(self) OpenDropdown(panel, self) end)
        filterBarButtons[#filterBarButtons + 1] = btn
        -- (last button in the bar — prevBtn isn't needed past this point)
    end

    -- Close dropdowns when main frame hides
    parentFrame:HookScript("OnHide", function()
        CloseActiveDropdown()
    end)

    -- Toggle just the filter-bar buttons (and dismiss any open dropdown)
    -- without touching the bar's stone-texture background or separator.
    -- Used by the Collections Manager view, which wants the bar's chrome
    -- to remain visible for visual continuity but doesn't expose any
    -- filter functionality of its own.
    function NS.UI.SetFilterBarButtonsShown(shown)
        for _, b in ipairs(filterBarButtons) do
            if shown then b:Show() else b:Hide() end
        end
        if not shown then CloseActiveDropdown() end
    end
end

--- Update filter bar button appearances based on active filters.
--- Called from UpdateFilterCounts.
local function UpdateFilterBarButtonStates()
    for _, btn in ipairs(filterBarButtons) do
        local btnDef = btn._btnDef
        local hasActive = false

        for _, secID in ipairs(btnDef.sectionIDs or {}) do
            local secDef = FindSectionDef(secID)
            if not secDef then
                -- skip
            elseif secDef.type == "boolean" then
                for _, itemDef in ipairs(secDef.items or {}) do
                    local w = filterWidgets[secDef.id][itemDef.key]
                    if w and w.check:GetChecked() then hasActive = true end
                end
            elseif secDef.type == "boolean_pair" then
                for _, itemDef in ipairs(secDef.items or {}) do
                    local w = filterWidgets[secDef.id][itemDef.key]
                    if w and w.check:GetChecked() then hasActive = true end
                end
            elseif secDef.type == "multiselect" then
                local wt = secDef.widgetTable
                for _, w in pairs(filterWidgets[wt]) do
                    if w.check and w.check:GetChecked() and not w._isProfMaster then
                        hasActive = true
                    end
                end
                if secDef.subGroup then
                    local swt = secDef.subGroup.widgetTable
                    for _, w in pairs(filterWidgets[swt]) do
                        if w.check and w.check:GetChecked() then hasActive = true end
                    end
                end
            elseif secDef.type == "hierarchical" then
                local cwt = secDef.childWidgetTable
                for _, w in pairs(filterWidgets[cwt]) do
                    if w.check and w.check:GetChecked() then hasActive = true end
                end
            elseif secDef.type == "theme_group" then
                local wt = secDef.widgetTable
                local groupThemes = NS.CatalogData and NS.CatalogData.ThemeGroupThemes
                    and NS.CatalogData.ThemeGroupThemes[secDef.groupID] or {}
                for _, tid in ipairs(groupThemes) do
                    local w = filterWidgets[wt][tid]
                    if w and w.check:GetChecked() then hasActive = true end
                end
            end
            if hasActive then break end
        end

        btn._isActive = hasActive
        if hasActive or btn._isDropdownOpen then
            btn._bg:SetTexture("Interface\\AddOns\\HearthAndSeek\\Media\\Textures\\FilterButtonActive")
        else
            btn._bg:SetTexture("Interface\\AddOns\\HearthAndSeek\\Media\\Textures\\FilterButtonNormal")
        end
    end
end

-------------------------------------------------------------------------------
-- Footer bar: shows active filter tags with X to clear each one
-------------------------------------------------------------------------------
local function RefreshFooterBar()
    if not footerFrame then return end

    -- Hide all existing tags
    for _, tag in ipairs(footerTags) do
        tag:Hide()
    end

    local tagIdx = 0
    local ROW_H = footerFrame._FOOTER_ROW_H or 20
    local TOP_PAD = footerFrame._FOOTER_TOP_PAD or 6
    local MAX_ROWS = footerFrame._FOOTER_MAX_ROWS or 4
    local SCROLL_W = footerFrame._FOOTER_SCROLL_W or 6
    local BOTTOM_PAD = footerFrame._FOOTER_BOTTOM_PAD or 12
    local scrollChild = footerFrame._filterScrollChild
    local hasScroll = scrollChild ~= nil
    local chipParent = hasScroll and scrollChild or footerFrame
    local footerW = footerFrame:GetWidth() or 800
    local labelW = footerFrame._filterLabel
        and (footerFrame._filterLabel:GetStringWidth() or 80) + 8 or 0
    local resetW = footerFrame._resetBtn
        and (footerFrame._resetBtn:GetWidth() + 10) or 0
    local xPos = 8 + labelW + resetW
    local yRow = 0

    local function AddTag(text, color, onRemove)
        tagIdx = tagIdx + 1
        local tag = footerTags[tagIdx]
        if not tag then
            tag = CreateFrame("Button", nil, chipParent)
            tag:SetHeight(18)

            local bg = tag:CreateTexture(nil, "BACKGROUND")
            bg:SetAllPoints()
            bg:SetTexture("Interface\\AddOns\\HearthAndSeek\\Media\\Textures\\FilterPillNormal")
            tag._bg = bg

            tag._label = tag:CreateFontString(nil, "OVERLAY", "HearthAndSeek_NormalSmall")
            tag._label:SetPoint("LEFT", tag, "LEFT", 6, 0)

            tag._xText = tag:CreateFontString(nil, "OVERLAY", "HearthAndSeek_NormalSmall")
            tag._xText:SetPoint("LEFT", tag._label, "RIGHT", 5, 0)
            tag._xText:SetText("|cffaa4444x|r")

            footerTags[tagIdx] = tag
        end

        -- Reparent to chipParent if needed (scroll child vs footer)
        if tag:GetParent() ~= chipParent then
            tag:SetParent(chipParent)
        end

        tag._label:SetText(text)
        if color then
            tag._label:SetTextColor(color[1], color[2], color[3], 1)
        else
            tag._label:SetTextColor(0.75, 0.75, 0.75, 1)
        end

        tag:SetScript("OnClick", function()
            if onRemove then onRemove() end
        end)
        tag:SetScript("OnEnter", function(self)
            if self._bg then
                self._bg:SetTexture("Interface\\AddOns\\HearthAndSeek\\Media\\Textures\\FilterPillHover")
            end
        end)
        tag:SetScript("OnLeave", function(self)
            if self._bg then
                self._bg:SetTexture("Interface\\AddOns\\HearthAndSeek\\Media\\Textures\\FilterPillNormal")
            end
        end)

        -- Size and position
        local tagLabelW = tag._label:GetStringWidth() or 30
        local xW = tag._xText:GetStringWidth() or 8
        local tagWidth = 6 + tagLabelW + 5 + xW + 6
        tag:SetWidth(math.max(tagWidth, 30))

        -- Wrap to next row if tag doesn't fit
        -- Reserve space for scrollbar on the right
        local wrapEdge = footerW - 8 - (hasScroll and (SCROLL_W + 2) or 0)
        if xPos + tagWidth > wrapEdge and tagIdx > 1 then
            yRow = yRow + 1
            xPos = 16
        end

        tag:ClearAllPoints()
        tag:SetPoint("TOPLEFT", chipParent, "TOPLEFT", xPos, -(yRow * ROW_H))
        xPos = xPos + tagWidth + 4

        tag:Show()
    end

    -- Data-driven footer tag generation: loop through FILTER_SECTIONS
    for _, secDef in ipairs(FILTER_SECTIONS) do

        if secDef.type == "boolean" then
            -- Single toggle checkbox (e.g. Favorites). Match the dispatch
            -- shape used by SectionBuilders.boolean: sections with >1 item
            -- (favorites has Only Favorites + Recently Added) take a (key,
            -- checked) signature; single-item sections just take (checked).
            -- Without this, clicking the pill clears the visible checkmark
            -- but never updates filterState — the filter stays applied.
            local items = secDef.items or {}
            local isMulti = #items > 1
            for _, itemDef in ipairs(items) do
                local widget = filterWidgets[secDef.id][itemDef.key]
                if widget and widget.check:GetChecked() then
                    local capturedKey = itemDef.key
                    AddTag(itemDef.label, itemDef.color, function()
                        widget.check:SetChecked(false)
                        local fn = NS.UI[secDef.toggle]
                        if fn then
                            if isMulti then fn(capturedKey, false) else fn(false) end
                        end
                    end)
                end
            end
            -- User-collection checkboxes (dynamically appended) need
            -- their own pills. Same dispatcher as the static ones —
            -- toggling unchecks the widget and routes through the
            -- section's toggle function with the userCol_<name> key.
            if secDef.id == "favorites" then
                for key, widget in pairs(filterWidgets[secDef.id] or {}) do
                    if type(key) == "string" and key:sub(1, 8) == "userCol_"
                            and widget.check:GetChecked() then
                        local capturedKey = key
                        local collName = key:sub(9)  -- strip "userCol_" prefix
                        local r, g, b = NS.Collections.GetColor(collName)
                        AddTag(widget.namePrefix or key,
                            { r, g, b },
                            function()
                                widget.check:SetChecked(false)
                                local fn = NS.UI[secDef.toggle]
                                if fn then fn(capturedKey, false) end
                            end)
                    end
                end
            end

        elseif secDef.type == "boolean_pair" then
            -- Inverted toggle pair (Collection)
            for _, itemDef in ipairs(secDef.items or {}) do
                local widget = filterWidgets[secDef.id][itemDef.key]
                if widget and widget.check:GetChecked() then
                    AddTag(itemDef.label, itemDef.color, function()
                        widget.check:SetChecked(false)
                        local fn = NS.UI[secDef.toggle]
                        if fn then fn(itemDef.key, true) end
                    end)
                end
            end

        elseif secDef.type == "multiselect" then
            local wTable = secDef.widgetTable
            local subDef = secDef.subGroup

            -- Resolve order list
            local orderList = (NS.CatalogData and NS.CatalogData[secDef.order])
                or NS[secDef.order]
            if not orderList then
                if wTable == "sources" then
                    orderList = { "Vendor", "Quest", "Achievement", "Prey", "Profession", "Drop", "Treasure", "Other" }
                elseif wTable == "qualities" then
                    orderList = { 1, 2, 3, 4, 5, 0 }
                else
                    orderList = {}
                end
            end

            -- Resolve colors table
            local colorsTable
            if secDef.colors then
                colorsTable = NS[secDef.colors] or (NS.CatalogData and NS.CatalogData[secDef.colors])
            end
            -- Resolve names table
            local namesTable
            if secDef.names then
                namesTable = NS[secDef.names] or (NS.CatalogData and NS.CatalogData[secDef.names])
            end

            local skipKey = subDef and subDef.parentKey or nil
            for _, key in ipairs(orderList) do
                local widget = filterWidgets[wTable][key]
                if widget and not widget._isProfMaster and widget.check:GetChecked() then
                    local tagColor = colorsTable and colorsTable[key] or nil
                    local tagName = (namesTable and namesTable[key])
                        or (type(key) == "string" and key or ("Quality " .. key))
                    AddTag(tagName, tagColor, function()
                        widget.check:SetChecked(false)
                        local fn = NS.UI[secDef.toggle]
                        if fn then fn(key, false) end
                    end)
                end
            end

            -- Sub-group children (e.g. Professions)
            if subDef then
                local subOrderList = NS.CatalogData and NS.CatalogData[subDef.order] or {}
                local subWTable = subDef.widgetTable
                for _, childKey in ipairs(subOrderList) do
                    local widget = filterWidgets[subWTable][childKey]
                    if widget and widget.check:GetChecked() then
                        AddTag(childKey, subDef.color, function()
                            widget.check:SetChecked(false)
                            local fn = NS.UI[subDef.toggleChild]
                            if fn then fn(childKey, false) end
                            -- Update parent check state
                            local parentWidget = filterWidgets[wTable][skipKey]
                            if parentWidget and parentWidget.childKeys then
                                UpdateParentCheckState(parentWidget, parentWidget.childKeys, filterWidgets[subWTable])
                            end
                        end)
                    end
                end
            end

        elseif secDef.type == "hierarchical" then
            local wTable = secDef.widgetTable
            local cwTable = secDef.childWidgetTable

            -- Resolve group order
            local groupOrder = NS.CatalogData and NS.CatalogData[secDef.groupOrder] or {}

            -- Resolve child names table (for numeric keys like subcategory IDs)
            local childNamesTable
            if secDef.childNames then
                childNamesTable = NS.CatalogData and NS.CatalogData[secDef.childNames]
            end

            -- Resolve group colors (hex string table)
            local groupColorsTable
            if secDef.groupColors then
                groupColorsTable = NS[secDef.groupColors]
                    or (NS.CatalogData and NS.CatalogData[secDef.groupColors])
            end

            for _, groupKey in ipairs(groupOrder) do
                local gData = filterWidgets[wTable][groupKey]
                if gData and gData.childKeys then
                    -- Convert hex color to RGB table for tags
                    local tagColor = secDef.uniformColor or nil
                    if not tagColor and groupColorsTable then
                        local hexColor = groupColorsTable[groupKey]
                        if hexColor and type(hexColor) == "string" and #hexColor >= 6 then
                            local r = tonumber(hexColor:sub(1, 2), 16) / 255
                            local g = tonumber(hexColor:sub(3, 4), 16) / 255
                            local b = tonumber(hexColor:sub(5, 6), 16) / 255
                            tagColor = { r, g, b }
                        end
                    end

                    for _, cKey in ipairs(gData.childKeys) do
                        local cWidget = filterWidgets[cwTable][cKey]
                        if cWidget and cWidget.check:GetChecked() then
                            -- Resolve display name: use childNames table for numeric keys
                            local tagLabel = (childNamesTable and childNamesTable[cKey])
                                or (type(cKey) == "string" and cKey or tostring(cKey))
                            AddTag(tagLabel, tagColor, function()
                                cWidget.check:SetChecked(false)
                                local fn = NS.UI[secDef.toggleChild]
                                if fn then fn(cKey, false) end
                                UpdateParentCheckState(gData, gData.childKeys, filterWidgets[cwTable])
                            end)
                        end
                    end
                end
            end

        elseif secDef.type == "theme_group" then
            local wTable = secDef.widgetTable  -- "themes"
            local themeNames = NS.CatalogData and NS.CatalogData.ThemeNames or {}
            -- Only iterate themes belonging to THIS group (avoid triplication)
            local groupThemes = NS.CatalogData and NS.CatalogData.ThemeGroupThemes
                and NS.CatalogData.ThemeGroupThemes[secDef.groupID] or {}
            for _, tid in ipairs(groupThemes) do
                local widget = filterWidgets[wTable][tid]
                if widget and widget.check:GetChecked() then
                    local tagLabel = themeNames[tid] or tostring(tid)
                    local tagColor = widget.tagColor or secDef.uniformColor or nil
                    AddTag(tagLabel, tagColor, function()
                        widget.check:SetChecked(false)
                        local fn = NS.UI[secDef.toggle]
                        if fn then fn(tid, false) end
                    end)
                end
            end
        end

    end  -- for FILTER_SECTIONS

    -- Top-level category filters (from the Alert Filters preset). These have no
    -- sidebar widget, so they live only in filterState.categories and get their
    -- own pills here; the X removes the category and re-applies.
    local fsCat = NS.UI.CatalogGrid_GetFilterState and NS.UI.CatalogGrid_GetFilterState()
    if fsCat and fsCat.categories then
        local catNames = (NS.CatalogData and NS.CatalogData.CategoryNames) or {}
        for catID in pairs(fsCat.categories) do
            local capturedCat = catID
            AddTag(catNames[catID] or ("Category " .. catID), nil, function()
                fsCat.categories[capturedCat] = nil
                if NS.UI.CatalogGrid_ApplyFilters then NS.UI.CatalogGrid_ApplyFilters() end
            end)
        end
    end

    -- "Current zone only" restriction (from the Alert Filters dropdown). Has no
    -- sidebar widget; lives in filterState._zoneItemSet with a display label.
    -- Coloured teal to match the zone name in the chat notification. The X clears
    -- just the zone restriction, leaving the rest of the filters intact.
    if fsCat and fsCat._zoneItemSet then
        AddTag(fsCat._zoneItemLabel or "Current zone", { 0.25, 0.80, 0.80 }, function()
            fsCat._zoneItemSet = nil
            fsCat._zoneItemLabel = nil
            if NS.UI.CatalogGrid_ApplyFilters then NS.UI.CatalogGrid_ApplyFilters() end
        end)
    end

    -- Update footer height: grow downward, capped at MAX_ROWS with scroll
    local numRows = tagIdx > 0 and (yRow + 1) or 1  -- always at least 1 row for label

    if hasScroll and footerFrame._filterScroll then
        local contentH = numRows * ROW_H
        scrollChild:SetHeight(math.max(1, contentH))

        local visibleRows = math.min(numRows, MAX_ROWS)
        local scrollH = visibleRows * ROW_H
        footerFrame._filterScroll:SetHeight(math.max(ROW_H, scrollH))

        local newH = TOP_PAD + scrollH + BOTTOM_PAD
        footerFrame:SetHeight(math.max(28, newH))

        -- Reset scroll position when filters change
        footerFrame._filterScroll:SetVerticalScroll(0)
        if footerFrame._updateScrollBar then
            footerFrame._updateScrollBar()
        end
    else
        local newH = TOP_PAD + numRows * ROW_H + BOTTOM_PAD
        footerFrame:SetHeight(math.max(28, newH))
    end
end

-- Expose for OnSizeChanged to re-wrap filter chips on resize
NS.UI._RefreshFooterBar = RefreshFooterBar

-------------------------------------------------------------------------------
-- ResetAllFilters: uncheck all filters and clear search text
-------------------------------------------------------------------------------
function NS.UI.ResetAllFilters()
    -- Data-driven: uncheck all widgets across all section types
    for _, secDef in ipairs(FILTER_SECTIONS) do

        if secDef.type == "boolean" or secDef.type == "boolean_pair" then
            for _, widget in pairs(filterWidgets[secDef.id]) do
                widget.check:SetChecked(false)
            end

        elseif secDef.type == "multiselect" then
            local wTable = secDef.widgetTable
            for _, widget in pairs(filterWidgets[wTable]) do
                widget.check:SetChecked(false)
            end
            -- Sub-group children
            if secDef.subGroup then
                local subWTable = secDef.subGroup.widgetTable
                for _, widget in pairs(filterWidgets[subWTable]) do
                    widget.check:SetChecked(false)
                end
                -- Update parent check state for the sub-group master
                local skipKey = secDef.subGroup.parentKey
                local parentWidget = filterWidgets[wTable][skipKey]
                if parentWidget and parentWidget.childKeys then
                    UpdateParentCheckState(parentWidget, parentWidget.childKeys, filterWidgets[subWTable])
                end
            end

        elseif secDef.type == "hierarchical" then
            local cwTable = secDef.childWidgetTable
            for _, widget in pairs(filterWidgets[cwTable]) do
                widget.check:SetChecked(false)
            end
            -- Update parent check states for all groups
            local wTable = secDef.widgetTable
            for _, gData in pairs(filterWidgets[wTable]) do
                if gData.childKeys then
                    UpdateParentCheckState(gData, gData.childKeys, filterWidgets[cwTable])
                end
            end

        elseif secDef.type == "theme_group" then
            local wTable = secDef.widgetTable
            -- Only iterate themes belonging to THIS group
            local groupThemes = NS.CatalogData and NS.CatalogData.ThemeGroupThemes
                and NS.CatalogData.ThemeGroupThemes[secDef.groupID] or {}
            for _, tid in ipairs(groupThemes) do
                local widget = filterWidgets[wTable][tid]
                if widget then
                    widget.check:SetChecked(false)
                end
            end
        end

    end

    -- Clear search box
    if NS.UI._catalogSearchBox then
        NS.UI._catalogSearchBox:SetText("")
        NS.UI._catalogSearchBox:ClearFocus()
    end

    -- No alert is "loaded" anymore (clears the Alert Filters dropdown radio).
    NS.UI._activeAlertFilter = nil

    -- Reset grid filter state and reapply
    if NS.UI.CatalogGrid_ResetFilters then
        NS.UI.CatalogGrid_ResetFilters()
    end
end

-------------------------------------------------------------------------------
-- ActivateOnlyFilter / AddToFilter: programmatic filter actions for the
-- detail-panel theme tags. Both sync grid state, the dropdown checkbox, footer
-- pills and counts. Extensible: add a dimension entry below — `value` is the
-- key the toggle/widget use (themeID, sourceType, subcatID, faction bucket…).
-------------------------------------------------------------------------------
local ACTIVATE_FILTER_DIMENSIONS = {
    theme       = { stateKey = "themes",        widgetTable = "themes",        toggle = "CatalogGrid_ToggleTheme" },
    source      = { stateKey = "sources",       widgetTable = "sources",       toggle = "CatalogGrid_ToggleSource" },
    zone        = { stateKey = "zones",         widgetTable = "zones",         toggle = "CatalogGrid_ToggleZone" },
    quality     = { stateKey = "qualities",     widgetTable = "qualities",     toggle = "CatalogGrid_ToggleQuality" },
    profession  = { stateKey = "professions",   widgetTable = "professions",   toggle = "CatalogGrid_ToggleProfession" },
    subcategory = { stateKey = "subcategories", widgetTable = "subcategories", toggle = "CatalogGrid_ToggleSubcategory" },
    faction     = { stateKey = "factions",      widgetTable = "factions",      toggle = "CatalogGrid_ToggleFaction" },
}

-- Check the dropdown widget for (dimension, value), if one exists.
local function SyncFilterWidget(cfg, value, checked)
    local wt = filterWidgets[cfg.widgetTable]
    local widget = wt and wt[value]
    if widget and widget.check then
        widget.check:SetChecked(checked)
    end
end

function NS.UI.ActivateOnlyFilter(dimension, value)
    local cfg = ACTIVATE_FILTER_DIMENSIONS[dimension]
    if not cfg or value == nil then return end

    -- Clear everything (state + all checkboxes + search), then activate one.
    -- (Tags are only clickable while the catalog/detail panel is open.)
    NS.UI.ResetAllFilters()
    SyncFilterWidget(cfg, value, true)

    local fn = NS.UI[cfg.toggle]
    if fn then fn(value, true) end   -- updates filterState, grid, counts, pills
end

-- Enable one filter value without clearing the others ("Add to current
-- filters"). Idempotent: no-op if the value is already active.
function NS.UI.AddToFilter(dimension, value)
    local cfg = ACTIVATE_FILTER_DIMENSIONS[dimension]
    if not cfg or value == nil then return end

    local fs = NS.UI.CatalogGrid_GetFilterState and NS.UI.CatalogGrid_GetFilterState()
    if fs and fs[cfg.stateKey] and fs[cfg.stateKey][value] then
        return  -- already an active filter; nothing to do
    end

    SyncFilterWidget(cfg, value, true)
    local fn = NS.UI[cfg.toggle]
    if fn then fn(value, true) end   -- adds one entry, then refreshes everything
end

-------------------------------------------------------------------------------
-- RestoreFiltersFromSaved: sync filter checkboxes to restored filter state.
-- Called once during init when rememberFilters is active.
-------------------------------------------------------------------------------
local function RestoreFiltersFromSaved()
    local fs = NS.UI.CatalogGrid_GetFilterState and NS.UI.CatalogGrid_GetFilterState()
    if not fs then return end

    for _, secDef in ipairs(FILTER_SECTIONS) do

        if secDef.type == "boolean" then
            -- Single toggle (Favorites)
            for _, itemDef in ipairs(secDef.items or {}) do
                local widget = filterWidgets[secDef.id][itemDef.key]
                if widget then
                    widget.check:SetChecked(fs[itemDef.key] == true)
                end
            end

        elseif secDef.type == "boolean_pair" then
            -- Inverted pair (Collection): checked = "hide" → invert filterState
            for _, itemDef in ipairs(secDef.items or {}) do
                local widget = filterWidgets[secDef.id][itemDef.key]
                if widget then
                    widget.check:SetChecked(not fs[itemDef.key])
                end
            end

        elseif secDef.type == "multiselect" then
            local wTable = secDef.widgetTable
            local fsDim = fs[wTable]
            if fsDim then
                for key, widget in pairs(filterWidgets[wTable]) do
                    if widget.check then
                        widget.check:SetChecked(fsDim[key] == true)
                    end
                end
            end
            -- Sub-group children (e.g. Professions)
            if secDef.subGroup then
                local subWTable = secDef.subGroup.widgetTable
                local fsSub = fs[subWTable]
                if fsSub then
                    for key, widget in pairs(filterWidgets[subWTable]) do
                        if widget.check then
                            widget.check:SetChecked(fsSub[key] == true)
                        end
                    end
                end
                -- Update parent check state
                local skipKey = secDef.subGroup.parentKey
                local parentWidget = filterWidgets[wTable][skipKey]
                if parentWidget and parentWidget.childKeys then
                    UpdateParentCheckState(parentWidget, parentWidget.childKeys, filterWidgets[subWTable])
                end
            end

        elseif secDef.type == "hierarchical" then
            local cwTable = secDef.childWidgetTable
            local fsDim = fs[cwTable]
            if fsDim then
                for key, widget in pairs(filterWidgets[cwTable]) do
                    if widget.check then
                        widget.check:SetChecked(fsDim[key] == true)
                    end
                end
            end
            -- Update parent check states
            local wTable = secDef.widgetTable
            for _, gData in pairs(filterWidgets[wTable]) do
                if gData.childKeys then
                    UpdateParentCheckState(gData, gData.childKeys, filterWidgets[cwTable])
                end
            end

        elseif secDef.type == "theme_group" then
            local wTable = secDef.widgetTable
            local fsDim = fs[wTable]
            if fsDim then
                local groupThemes = NS.CatalogData and NS.CatalogData.ThemeGroupThemes
                    and NS.CatalogData.ThemeGroupThemes[secDef.groupID] or {}
                for _, tid in ipairs(groupThemes) do
                    local widget = filterWidgets[wTable][tid]
                    if widget then
                        widget.check:SetChecked(fsDim[tid] == true)
                    end
                end
            end
        end

    end
end

-------------------------------------------------------------------------------
-- Load an alert's saved filter-set as the active catalog filters: clear
-- everything, copy the set into filter state, sync the sidebar widgets, then
-- apply. It then shows as normal Active Filters pills (cleared via Reset).
-------------------------------------------------------------------------------
-- `zoneItemSet` (optional): when the "current zone only" option is on, the set
-- of decorIDs obtainable in the player's current zone (from AlertsNotifier), so
-- the view mirrors the chat notification. `zoneItemLabel` names the footer pill.
-- Alert filters always hide collected.
function NS.UI.ApplyAlertFilterSet(fs, name, zoneItemSet, zoneItemLabel)
    if type(fs) ~= "table" then return end
    NS.UI.ResetAllFilters()                    -- clean slate (also clears the marker)
    if NS.UI.CatalogGrid_ApplyFilterSet then
        NS.UI.CatalogGrid_ApplyFilterSet(fs, {  -- copy set into filter state (no apply)
            hideCollected = true,
            zoneItemSet   = zoneItemSet,
            zoneItemLabel = zoneItemLabel,
        })
    end
    RestoreFiltersFromSaved()                  -- sync sidebar checkboxes to it
    if NS.UI.CatalogGrid_ApplyFilters then
        NS.UI.CatalogGrid_ApplyFilters()       -- grid + counts + footer pills
    end
    -- Mark which alert is loaded so the dropdown radio reflects it. Set AFTER the
    -- reset above (which nils it); cleared again by any manual Reset.
    NS.UI._activeAlertFilter = name
end

-------------------------------------------------------------------------------
-- Load an explicit item-ID allowlist as the active catalog filters — the same
-- clean-slate + item-set + footer-label plumbing as ApplyAlertFilterSet above,
-- minus the alert-specific bits (it doesn't force "uncollected only", and it
-- doesn't set the alert-dropdown radio marker). Used by the world-map vendor
-- pins' left-click ("show these items in Hearth & Seek"), which wants to show
-- a vendor's exact decor list — collected items included — labelled with the
-- vendor's name rather than a zone.
-------------------------------------------------------------------------------
function NS.UI.ApplyItemSetFilter(itemSet, label)
    NS.UI.ResetAllFilters()                    -- clean slate (also clears the alert marker)
    if NS.UI.CatalogGrid_ApplyFilterSet then
        NS.UI.CatalogGrid_ApplyFilterSet({}, {  -- no dimension filters, just the set
            zoneItemSet   = itemSet,
            zoneItemLabel = label,
        })
    end
    RestoreFiltersFromSaved()                  -- sync sidebar checkboxes to it
    if NS.UI.CatalogGrid_ApplyFilters then
        NS.UI.CatalogGrid_ApplyFilters()       -- grid + counts + footer pills
    end
end

-------------------------------------------------------------------------------
-- UpdateFilterCounts: refresh all filter labels with dynamic counts
-- Called from CatalogGrid after every filter application.
-- counts = { sources={}, zones={}, qualities={}, professions={},
--            subcategories={}, collection={ collected=N, notCollected=N },
--            favorites=N }
-------------------------------------------------------------------------------
function NS.UI.UpdateFilterCounts(counts)
    if not counts then return end

    -- Data-driven count updates across all section types
    for _, secDef in ipairs(FILTER_SECTIONS) do

        if secDef.type == "boolean" then
            -- Single value count (e.g. favorites). Count color is
            -- stored on the widget (defaults to teal).
            for _, itemDef in ipairs(secDef.items or {}) do
                local widget = filterWidgets[secDef.id][itemDef.key]
                if widget then
                    local c = 0
                    if itemDef.countKey then
                        c = counts[itemDef.countKey] or 0
                    end
                    local color = widget.countColor or "40c8c8"
                    widget.label:SetText(widget.namePrefix .. "  |cff" .. color .. "(" .. c .. ")|r")
                end
            end
            -- User-collection checkboxes are appended to the favorites
            -- section dynamically (see rebuildFavoritesUserCollections),
            -- so they aren't in `secDef.items`. Update their counts the
            -- same way using the widget's stored countKey.
            if secDef.id == "favorites" then
                for key, widget in pairs(filterWidgets[secDef.id] or {}) do
                    if type(key) == "string" and key:sub(1, 8) == "userCol_" then
                        local c = counts[widget.countKey or key] or 0
                        widget.label:SetText(widget.namePrefix
                            .. "  |cff" .. (widget.countColor or "888888")
                            .. "(" .. c .. ")|r")
                    end
                end
            end

        elseif secDef.type == "boolean_pair" then
            -- Keyed counts from a sub-table (e.g. collection.collected)
            for key, widget in pairs(filterWidgets[secDef.id]) do
                local c = counts.collection and counts.collection[widget.countKey or key] or 0
                widget.label:SetText(widget.namePrefix .. "  |cff888888(" .. c .. ")|r")
            end

        elseif secDef.type == "multiselect" then
            local wTable = secDef.widgetTable
            -- Main items: look up counts from the dimension table
            local countsDim = counts[wTable]  -- e.g. counts.sources, counts.qualities
            for key, widget in pairs(filterWidgets[wTable]) do
                local c = countsDim and countsDim[key] or 0
                widget.label:SetText(widget.namePrefix .. "  |cff888888(" .. c .. ")|r")
            end
            -- Sub-group children (e.g. professions)
            if secDef.subGroup then
                local subWTable = secDef.subGroup.widgetTable
                local subCountsDim = counts[subWTable]
                for childKey, widget in pairs(filterWidgets[subWTable]) do
                    local c = subCountsDim and subCountsDim[childKey] or 0
                    widget.label:SetText(widget.namePrefix .. "  |cff888888(" .. c .. ")|r")
                end
            end

        elseif secDef.type == "hierarchical" then
            local wTable = secDef.widgetTable
            local cwTable = secDef.childWidgetTable
            local childCountsDim = counts[cwTable]  -- e.g. counts.zones, counts.subcategories

            -- Update child labels.
            for cKey, widget in pairs(filterWidgets[cwTable]) do
                local c = childCountsDim and childCountsDim[cKey] or 0
                widget.label:SetText(widget.namePrefix .. "  |cff888888(" .. c .. ")|r")
            end

            -- Update group labels: always sum visible children. The dyn
            -- counter applies group-level self-exclusion (categories) or
            -- the standard self-exclusion (zones), so summing the children
            -- always equals what the user sees in the expanded list — no
            -- "parent says 4 but children sum to 7" surprise. Items with
            -- multiple subcats in the same group inflate the sum slightly,
            -- but that matches the over-counting already visible in the
            -- children themselves, so the totals stay internally consistent.
            -- `seen[gData]` skips the dual-keyed (numeric + display-name)
            -- aliases that filterWidgets stores for the same widget.
            local seen = {}
            for _, gData in pairs(filterWidgets[wTable]) do
                if gData.childKeys and not seen[gData] then
                    seen[gData] = true
                    local total = 0
                    for _, cKey in ipairs(gData.childKeys) do
                        total = total + (childCountsDim and childCountsDim[cKey] or 0)
                    end
                    gData.label:SetText(gData.namePrefix .. "  |cff888888(" .. total .. ")|r")
                end
            end

        elseif secDef.type == "theme_group" then
            -- Theme checkboxes: counts come from dynCounts.themes
            local themeCounts = counts.themes
            local wTable = secDef.widgetTable  -- "themes"
            -- Only iterate themes belonging to THIS group
            local groupThemes = NS.CatalogData and NS.CatalogData.ThemeGroupThemes
                and NS.CatalogData.ThemeGroupThemes[secDef.groupID] or {}
            for _, tid in ipairs(groupThemes) do
                local widget = filterWidgets[wTable][tid]
                if widget then
                    local c = themeCounts and themeCounts[tid] or 0
                    widget.label:SetText(widget.namePrefix .. "  |cff888888(" .. c .. ")|r")
                end
            end
        end

    end

    -- Update filter bar button highlight states (before progress bar so we can check _isActive)
    UpdateFilterBarButtonStates()

    -- Update progress bar with collection totals from the filtered set
    local collected = counts.progressCollected or 0
    local total = counts.progressTotal or 0
    NS.UI.UpdateProgressBar(collected, total)

    -- Refresh footer bar active filter tags
    RefreshFooterBar()
end

-------------------------------------------------------------------------------
-- Progress bar update
-------------------------------------------------------------------------------
function NS.UI.UpdateProgressBar(collected, total)
    if not progressBar then return end
    local pct = total > 0 and (collected / total) or 0
    progressBar._lastPct = pct
    local barWidth = math.max(1, (progressBar:GetWidth() - 2) * pct)
    progressFill:SetWidth(barWidth)
    -- Show "Filters:" prefix only when filters are active
    local hasFilters = false
    for _, btn in ipairs(filterBarButtons) do
        if btn._isActive then hasFilters = true; break end
    end
    local prefix = hasFilters and "Filters: " or ""
    progressLabel:SetText(string.format("%s%d / %d Collected (%.1f%%)", prefix, collected, total, pct * 100))
end

-------------------------------------------------------------------------------
-- InitCatalog: Creates the main catalog frame
-------------------------------------------------------------------------------
function NS.UI.InitCatalog()
    if catalogFrame then return end

    CatSizing = NS.CatalogSizing

    -- Main frame — solid dark background
    catalogFrame = CreateFrame("Frame", "HearthAndSeekCatalogFrame", UIParent,
                               "BackdropTemplate")
    catalogFrame:SetSize(CatSizing.FrameWidth, CatSizing.FrameHeight)
    catalogFrame:SetPoint("CENTER", UIParent, "CENTER", 0, 30)
    catalogFrame:SetBackdrop(BACKDROP_SOLID)
    catalogFrame:SetBackdropColor(0.06, 0.06, 0.08, 0.95)
    catalogFrame:SetBackdropBorderColor(0.20, 0.20, 0.22, 1)
    catalogFrame:SetFrameStrata("MEDIUM")
    catalogFrame:SetToplevel(true)      -- click brings to front
    catalogFrame:SetMovable(true)
    catalogFrame:EnableMouse(true)
    catalogFrame:SetResizable(true)
    if catalogFrame.SetResizeBounds then
        catalogFrame:SetResizeBounds(CatSizing.FrameWidth, CatSizing.FrameHeight)
    end

    local function SaveFramePosition()
        catalogFrame:StopMovingOrSizing()
        local point, _, relativePoint, x, y = catalogFrame:GetPoint()
        if NS.db then
            NS.db.catalogPosition = { point, nil, relativePoint, x, y }
        end
    end

    local function SaveFrameSize()
        catalogFrame:StopMovingOrSizing()
        if NS.db then
            NS.db.catalogSize = {
                catalogFrame:GetWidth(),
                catalogFrame:GetHeight(),
            }
        end
        SaveFramePosition()
    end
    catalogFrame:SetScript("OnMouseDown", function(self, button)
        if button == "LeftButton" then self:StartMoving() end
    end)
    catalogFrame:SetScript("OnMouseUp", function(self, button)
        if button == "LeftButton" then SaveFramePosition() end
    end)

    -- ESC closes frame
    tinsert(UISpecialFrames, "HearthAndSeekCatalogFrame")

    -- Title bar (draggable)
    local titleBar = CreateFrame("Frame", nil, catalogFrame)
    titleBar:SetHeight(42)
    titleBar:SetPoint("TOPLEFT", 1, -1)
    titleBar:SetPoint("TOPRIGHT", -1, -1)
    titleBar:EnableMouse(true)
    titleBar:SetScript("OnMouseDown", function(_, button)
        if button == "LeftButton" then catalogFrame:StartMoving() end
    end)
    titleBar:SetScript("OnMouseUp", function(_, button)
        if button == "LeftButton" then SaveFramePosition() end
    end)

    -- Title bar background — uses the metallic strip texture
    local titleBg = titleBar:CreateTexture(nil, "BACKGROUND")
    titleBg:SetAllPoints()
    titleBg:SetTexture("Interface\\AddOns\\HearthAndSeek\\Media\\Textures\\FilterBarBackground", "REPEAT", "CLAMP")
    local function UpdateTitleBgCoords(_, w)
        if not w or w <= 0 then w = titleBar:GetWidth() end
        if w > 0 then
            titleBg:SetTexCoord(0, w / 512, 0, 1)
        end
    end
    titleBar:HookScript("OnSizeChanged", UpdateTitleBgCoords)
    titleBar:HookScript("OnShow", UpdateTitleBgCoords)

    -- Title bar bottom separator
    local titleSep = titleBar:CreateTexture(nil, "ARTWORK")
    titleSep:SetHeight(1)
    titleSep:SetPoint("BOTTOMLEFT", titleBar, "BOTTOMLEFT", 0, 0)
    titleSep:SetPoint("BOTTOMRIGHT", titleBar, "BOTTOMRIGHT", 0, 0)
    titleSep:SetColorTexture(0.25, 0.25, 0.28, 1)

    -- Title text (Morpheus = WoW quest title font, ornate medieval style)
    local titleText = titleBar:CreateFontString(nil, "OVERLAY")
    titleText:SetFont("Fonts\\MORPHEUS.TTF", 24)
    titleText:SetPoint("CENTER", titleBar, "CENTER", 0, 0)
    titleText:SetText("Hearth & Seek")
    titleText:SetTextColor(1, 0.82, 0, 1)
    titleText:SetShadowOffset(1, -1)
    titleText:SetShadowColor(0, 0, 0, 0.7)

    -- DEV MODE indicator — only shown when NS.DEV_MODE is enabled. A small
    -- badge pinned to the top-left of the title bar so it's immediately
    -- obvious the addon is running in developer mode (dump/debug commands
    -- active, etc.) and not a shipped build. Uses the
    -- filter-bar Reset button's texture, with a bright-green label so it
    -- stands out from the red title-bar chrome (close/settings buttons).
    if NS.DEV_MODE then
        local devBadge = CreateFrame("Frame", nil, titleBar)
        devBadge:SetHeight(16)
        devBadge:SetPoint("LEFT", titleBar, "LEFT", 10, 0)
        local devBg = devBadge:CreateTexture(nil, "BACKGROUND")
        devBg:SetAllPoints()
        devBg:SetTexture("Interface\\AddOns\\HearthAndSeek\\Media\\Textures\\ResetButtonNormal")
        local devText = devBadge:CreateFontString(nil, "OVERLAY", "HearthAndSeek_NormalSmall")
        devText:SetPoint("CENTER", devBadge, "CENTER", 0, 0)
        devText:SetText("|cff40ff40DEV|r")
        devBadge:SetWidth(devText:GetStringWidth() + 18)
        catalogFrame._devBadge = devBadge
    end

    -- Close button (centered vertically on title bar)
    local closeBtn = CreateFrame("Button", nil, titleBar, "UIPanelCloseButton")
    closeBtn:SetPoint("RIGHT", titleBar, "RIGHT", -2, 0)
    closeBtn:SetScript("OnClick", function() catalogFrame:Hide() end)

    -- Settings button (gear icon with red highlight matching close button)
    local settingsBtn = CreateFrame("Button", nil, titleBar)
    settingsBtn:SetSize(32, 32)
    settingsBtn:SetPoint("RIGHT", closeBtn, "LEFT", -2, 0)
    -- Gear icon
    local settingsIcon = settingsBtn:CreateTexture(nil, "ARTWORK")
    settingsIcon:SetSize(18, 18)
    settingsIcon:SetPoint("CENTER", 0, 0)
    settingsIcon:SetAtlas("QuestLog-Icon-Setting")
    settingsIcon:SetVertexColor(1, 0.9, 0.45, 1)
    -- Red highlight on hover (same texture as close button)
    local settingsHL = settingsBtn:CreateTexture(nil, "HIGHLIGHT")
    settingsHL:SetAllPoints()
    settingsHL:SetTexture("Interface\\Buttons\\UI-Panel-MinimizeButton-Highlight")
    settingsHL:SetBlendMode("ADD")
    settingsBtn:SetScript("OnEnter", function()
        settingsIcon:SetVertexColor(1, 0.85, 0.2, 1)
        GameTooltip:SetOwner(settingsBtn, "ANCHOR_BOTTOMLEFT")
        GameTooltip:SetText("Settings")
        GameTooltip:AddLine("Display, filters, vendor overlays, collections, and more.",
            0.8, 0.8, 0.8, true)
        GameTooltip:Show()
    end)
    settingsBtn:SetScript("OnLeave", function()
        if not catalogFrame._settingsPanel:IsShown() then
            settingsIcon:SetVertexColor(1, 0.9, 0.45, 1)
        end
        GameTooltip:Hide()
    end)
    catalogFrame._settingsBtn = settingsBtn
    catalogFrame._settingsIcon = settingsIcon
    NS.UI.RegisterWhatsNewAnchor("settingsBtn", settingsBtn)

    -- (No title-bar Alerts bell: zone alerts are managed via the filter bar's
    -- Alert Filters dropdown → Manage Alerts.)

    -- Settings panel (opens to the right of the main window)
    local settingsPanel = CreateFrame("Frame", nil, catalogFrame, "BackdropTemplate")
    settingsPanel:SetWidth(216)
    settingsPanel:SetHeight(788)  -- placeholder; ResizeSettingsPanel fits it to content
    settingsPanel:SetPoint("TOPLEFT", catalogFrame, "TOPRIGHT", 2, 0)
    settingsPanel:SetBackdrop({
        bgFile   = "Interface\\Buttons\\WHITE8X8",
        edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
        edgeSize = 12,
        insets   = { left = 3, right = 3, top = 3, bottom = 3 },
    })
    settingsPanel:SetBackdropColor(0.06, 0.06, 0.08, 0.97)
    settingsPanel:SetBackdropBorderColor(0.20, 0.20, 0.22, 1)
    settingsPanel:EnableMouse(true)
    settingsPanel:Hide()
    catalogFrame._settingsPanel = settingsPanel

    -- Separator helper (reusable for section dividers)
    -- Build a section separator. Vertical position follows the previous
    -- widget; horizontal extent always spans (panel.left + 12) to
    -- (panel.right - 12). Pass `offsetX` to compensate for an indented
    -- anchor frame so the separator's LEFT edge lands on the panel's
    -- standard inset rather than inheriting the anchor's indent. e.g.
    -- a button anchored at +8 from its header passes offsetX = -8.
    local function CreateSettingsSep(parent, anchorFrame, offsetY, offsetX)
        local sep = parent:CreateTexture(nil, "ARTWORK")
        sep:SetHeight(1)
        sep:SetPoint("TOPLEFT", anchorFrame, "BOTTOMLEFT", offsetX or 0, offsetY or -10)
        sep:SetPoint("RIGHT", parent, "RIGHT", -12, 0)
        sep:SetColorTexture(0.25, 0.25, 0.28, 0.6)
        return sep
    end

    -- Settings header
    local settingsHeader = settingsPanel:CreateFontString(nil, "OVERLAY", "HearthAndSeek_Normal")
    settingsHeader:SetPoint("TOPLEFT", 12, -10)
    settingsHeader:SetText("|cffffd200Settings|r")

    -- === DISPLAY section ===
    local displaySep = CreateSettingsSep(settingsPanel, settingsHeader, -10)

    local displayHeader = settingsPanel:CreateFontString(nil, "OVERLAY", "HearthAndSeek_NormalSmall")
    displayHeader:SetPoint("TOPLEFT", displaySep, "BOTTOMLEFT", 0, -8)
    displayHeader:SetText("DISPLAY")
    displayHeader:SetTextColor(1, 0.82, 0, 0.8)

    -- Icon Size slider
    local sliderLabel = settingsPanel:CreateFontString(nil, "OVERLAY", "HearthAndSeek_NormalSmall")
    sliderLabel:SetPoint("TOPLEFT", displayHeader, "BOTTOMLEFT", 0, -8)
    sliderLabel:SetText("Icon Size")
    sliderLabel:SetTextColor(0.9, 0.9, 0.9, 1)

    local sliderValue = settingsPanel:CreateFontString(nil, "OVERLAY", "HearthAndSeek_NormalSmall")
    sliderValue:SetPoint("RIGHT", settingsPanel, "RIGHT", -12, 0)
    sliderValue:SetPoint("TOP", sliderLabel, "TOP", 0, 0)
    sliderValue:SetTextColor(0.7, 0.7, 0.7, 1)

    local DEFAULT_ICON_SIZE = 110
    local iconSlider = CreateFrame("Slider", nil, settingsPanel, "OptionsSliderTemplate")
    iconSlider:SetSize(180, 16)
    iconSlider:SetPoint("TOPLEFT", sliderLabel, "BOTTOMLEFT", 8, -10)
    iconSlider:SetMinMaxValues(0.5, 1.5)
    iconSlider:SetValueStep(0.05)
    iconSlider:SetObeyStepOnDrag(true)
    iconSlider.Low:SetText("Small")
    iconSlider.High:SetText("Large")
    -- The slider template's Low/High inherit Blizzard's GameFont* objects, which
    -- we never touch (the UI uses our separate HearthAndSeek_* objects); route
    -- them through ours so they track the custom font (Highlight = light color).
    iconSlider.Low:SetFontObject("HearthAndSeek_HighlightSmall")
    iconSlider.High:SetFontObject("HearthAndSeek_HighlightSmall")

    local currentMult = (NS.db and NS.db.settings and NS.db.settings.iconSizeMultiplier)
        or 1.0
    iconSlider:SetValue(currentMult)
    sliderValue:SetText(math.floor(DEFAULT_ICON_SIZE * currentMult) .. "px")

    iconSlider:SetScript("OnValueChanged", function(_, value)
        local mult = math.floor(value * 20 + 0.5) / 20  -- snap to 0.05 steps
        local newSize = math.floor(DEFAULT_ICON_SIZE * mult)
        sliderValue:SetText(newSize .. "px")
        CatSizing.GridItemSize = newSize
        if NS.db and NS.db.settings then
            NS.db.settings.iconSizeMultiplier = mult
        end
        if NS.UI.CatalogGrid_Reflow then
            NS.UI.CatalogGrid_Reflow()
        end
    end)

    -- Font picker -- part of the DISPLAY section (sits under Icon Size). Choices
    -- come from LibSharedMedia (shared with the user's other addons). "Default"
    -- restores Blizzard's locale-correct font. Changes apply live via NS.Fonts
    -- because every addon FontString inherits one of the HearthAndSeek_*
    -- FontObjects. Uses the game's standard WowStyle1 dropdown; each row
    -- previews its own font.
    local fontLabel = settingsPanel:CreateFontString(nil, "OVERLAY", "HearthAndSeek_NormalSmall")
    fontLabel:SetPoint("TOPLEFT", iconSlider, "BOTTOMLEFT", -8, -20)
    fontLabel:SetText("Font")
    fontLabel:SetTextColor(0.9, 0.9, 0.9, 1)

    local DEFAULT_FONT_KEY = "Default"  -- pseudo-entry that restores the Blizzard font

    -- Saved font name, or DEFAULT_FONT_KEY when unset.
    local function CurrentFontKey()
        local f = NS.db and NS.db.settings and NS.db.settings.font
        return (f and f ~= "") and f or DEFAULT_FONT_KEY
    end

    local function ApplyFontChoice(key)
        if NS.db and NS.db.settings then
            NS.db.settings.font = (key ~= DEFAULT_FONT_KEY) and key or nil
        end
        if NS.Fonts and NS.Fonts.ApplySaved then NS.Fonts.ApplySaved() end
        -- Re-fit the visible frames that size themselves to text so they pick up
        -- the new font's metrics: the footer filter pills and the detail panel's
        -- theme-tag boxes / vendor lines. Both no-op when nothing is shown.
        if NS.UI._RefreshFooterBar then NS.UI._RefreshFooterBar() end
        if NS.UI.RefreshDetailPanel then NS.UI.RefreshDetailPanel() end
        if NS.UI._ResizeSettingsPanel then NS.UI._ResizeSettingsPanel() end
    end

    local fontDropdown = CreateFrame("DropdownButton", nil, settingsPanel, "WowStyle1DropdownTemplate")
    fontDropdown:SetPoint("TOPLEFT", fontLabel, "BOTTOMLEFT", 8, -8)
    fontDropdown:SetPoint("RIGHT", settingsPanel, "RIGHT", -12, 0)
    fontDropdown:SetupMenu(function(_, root)
        local keys = { DEFAULT_FONT_KEY }
        for _, name in ipairs((NS.Fonts and NS.Fonts.List()) or {}) do
            keys[#keys + 1] = name
        end
        for _, key in ipairs(keys) do
            local radio = root:CreateRadio(
                key,
                function() return CurrentFontKey() == key end,
                function() ApplyFontChoice(key) end)
            -- Preview each entry in its own font (Default keeps the menu font).
            local path = (key ~= DEFAULT_FONT_KEY) and NS.Fonts.Fetch(key) or nil
            if path then
                radio:AddInitializer(function(button)
                    local fs = button:GetFontString()
                    if fs then
                        local _, size, flags = fs:GetFont()
                        fs:SetFont(path, size or 12, flags)
                    end
                end)
            end
        end
    end)

    -- === GENERAL section ===
    local generalSep = CreateSettingsSep(settingsPanel, fontDropdown, -14, -8)

    local generalHeader = settingsPanel:CreateFontString(nil, "OVERLAY", "HearthAndSeek_NormalSmall")
    generalHeader:SetPoint("TOPLEFT", generalSep, "BOTTOMLEFT", 0, -8)
    generalHeader:SetText("GENERAL")
    generalHeader:SetTextColor(1, 0.82, 0, 0.8)

    -- "Show minimap icon" checkbox
    local LDBIcon = LibStub("LibDBIcon-1.0", true)

    local minimapCheck = CreateFrame("CheckButton", nil, settingsPanel, "UICheckButtonTemplate")
    minimapCheck:SetSize(22, 22)
    minimapCheck:SetPoint("TOPLEFT", generalHeader, "BOTTOMLEFT", -2, -6)
    minimapCheck:SetChecked(not (NS.db and NS.db.minimapIcon and NS.db.minimapIcon.hide))
    minimapCheck:SetScript("OnClick", function(self)
        local hide = not self:GetChecked()
        if NS.db and NS.db.minimapIcon then
            NS.db.minimapIcon.hide = hide
        end
        if LDBIcon then
            if hide then
                LDBIcon:Hide("HearthAndSeek")
            else
                LDBIcon:Show("HearthAndSeek")
            end
        end
    end)
    local minimapLabel = settingsPanel:CreateFontString(nil, "OVERLAY", "HearthAndSeek_NormalSmall")
    minimapLabel:SetPoint("LEFT", minimapCheck, "RIGHT", 2, 0)
    minimapLabel:SetText("Show minimap icon")
    minimapLabel:SetTextColor(0.9, 0.9, 0.9, 1)

    -- "Show new feature tips" checkbox
    local whatsNewCheck = CreateFrame("CheckButton", nil, settingsPanel, "UICheckButtonTemplate")
    whatsNewCheck:SetSize(22, 22)
    whatsNewCheck:SetPoint("TOPLEFT", minimapCheck, "BOTTOMLEFT", 0, -4)
    whatsNewCheck:SetChecked(not (NS.db and NS.db.settings and NS.db.settings.showWhatsNew == false))
    whatsNewCheck:SetScript("OnClick", function(self)
        if NS.db and NS.db.settings then
            NS.db.settings.showWhatsNew = self:GetChecked()
        end
    end)
    local whatsNewLabel = settingsPanel:CreateFontString(nil, "OVERLAY", "HearthAndSeek_NormalSmall")
    whatsNewLabel:SetPoint("LEFT", whatsNewCheck, "RIGHT", 2, 0)
    whatsNewLabel:SetText("Show new feature tips")
    whatsNewLabel:SetTextColor(0.9, 0.9, 0.9, 1)

    -- "Remember filter selections" checkbox
    local rememberCheck = CreateFrame("CheckButton", nil, settingsPanel, "UICheckButtonTemplate")
    rememberCheck:SetSize(22, 22)
    rememberCheck:SetPoint("TOPLEFT", whatsNewCheck, "BOTTOMLEFT", 0, -4)
    rememberCheck:SetChecked(not (NS.db and NS.db.settings and NS.db.settings.rememberFilters == false))
    rememberCheck:SetScript("OnClick", function(self)
        if NS.db and NS.db.settings then
            NS.db.settings.rememberFilters = self:GetChecked()
            if not self:GetChecked() then
                NS.db.savedFilters = nil
            end
        end
    end)
    local rememberLabel = settingsPanel:CreateFontString(nil, "OVERLAY", "HearthAndSeek_NormalSmall")
    rememberLabel:SetPoint("LEFT", rememberCheck, "RIGHT", 2, 0)
    rememberLabel:SetText("Remember filter selections")
    rememberLabel:SetTextColor(0.9, 0.9, 0.9, 1)

    -- === VENDOR OVERLAYS section ===
    local vendorSep = CreateSettingsSep(settingsPanel, rememberCheck, -10, 2)

    local vendorHeader = settingsPanel:CreateFontString(nil, "OVERLAY", "HearthAndSeek_NormalSmall")
    vendorHeader:SetPoint("TOPLEFT", vendorSep, "BOTTOMLEFT", 0, -8)
    vendorHeader:SetText("VENDOR & CRAFTING OVERLAYS")
    vendorHeader:SetTextColor(1, 0.82, 0, 0.8)

    -- "Show collected checkmark" checkbox
    local vendorOwnedCheck = CreateFrame("CheckButton", nil, settingsPanel, "UICheckButtonTemplate")
    vendorOwnedCheck:SetSize(22, 22)
    vendorOwnedCheck:SetPoint("TOPLEFT", vendorHeader, "BOTTOMLEFT", -2, -6)
    vendorOwnedCheck:SetChecked(not (NS.db and NS.db.settings and NS.db.settings.showVendorOwned == false))
    vendorOwnedCheck:SetScript("OnClick", function(self)
        if NS.db and NS.db.settings then
            NS.db.settings.showVendorOwned = self:GetChecked()
        end
        if NS.VendorOverlay and NS.VendorOverlay.Refresh then
            NS.VendorOverlay.Refresh()
        end
        if NS.CraftingOrderOverlay and NS.CraftingOrderOverlay.Refresh then
            NS.CraftingOrderOverlay.Refresh()
        end
    end)
    local vendorOwnedLabel = settingsPanel:CreateFontString(nil, "OVERLAY", "HearthAndSeek_NormalSmall")
    vendorOwnedLabel:SetPoint("LEFT", vendorOwnedCheck, "RIGHT", 2, 0)
    vendorOwnedLabel:SetText("|TInterface\\RaidFrame\\ReadyCheck-Ready:14|t  Collected")
    vendorOwnedLabel:SetTextColor(0.9, 0.9, 0.9, 1)

    -- "Show uncollected with bonus (blue exclamation)" checkbox
    local vendorBonusCheck = CreateFrame("CheckButton", nil, settingsPanel, "UICheckButtonTemplate")
    vendorBonusCheck:SetSize(22, 22)
    vendorBonusCheck:SetPoint("TOPLEFT", vendorOwnedCheck, "BOTTOMLEFT", 0, -4)
    vendorBonusCheck:SetChecked(not (NS.db and NS.db.settings and NS.db.settings.showVendorBonus == false))
    vendorBonusCheck:SetScript("OnClick", function(self)
        if NS.db and NS.db.settings then
            NS.db.settings.showVendorBonus = self:GetChecked()
        end
        if NS.VendorOverlay and NS.VendorOverlay.Refresh then
            NS.VendorOverlay.Refresh()
        end
        if NS.CraftingOrderOverlay and NS.CraftingOrderOverlay.Refresh then
            NS.CraftingOrderOverlay.Refresh()
        end
    end)
    local vendorBonusLabel = settingsPanel:CreateFontString(nil, "OVERLAY", "HearthAndSeek_NormalSmall")
    vendorBonusLabel:SetPoint("LEFT", vendorBonusCheck, "RIGHT", 2, 0)
    vendorBonusLabel:SetText("|TInterface\\GossipFrame\\DailyQuestIcon:14|t  Not collected (bonus)")
    vendorBonusLabel:SetTextColor(0.9, 0.9, 0.9, 1)

    -- "Show uncollected without bonus (yellow exclamation)" checkbox
    local vendorUncollCheck = CreateFrame("CheckButton", nil, settingsPanel, "UICheckButtonTemplate")
    vendorUncollCheck:SetSize(22, 22)
    vendorUncollCheck:SetPoint("TOPLEFT", vendorBonusCheck, "BOTTOMLEFT", 0, -4)
    vendorUncollCheck:SetChecked(not (NS.db and NS.db.settings and NS.db.settings.showVendorUncollected == false))
    vendorUncollCheck:SetScript("OnClick", function(self)
        if NS.db and NS.db.settings then
            NS.db.settings.showVendorUncollected = self:GetChecked()
        end
        if NS.VendorOverlay and NS.VendorOverlay.Refresh then
            NS.VendorOverlay.Refresh()
        end
        if NS.CraftingOrderOverlay and NS.CraftingOrderOverlay.Refresh then
            NS.CraftingOrderOverlay.Refresh()
        end
    end)
    local vendorUncollLabel = settingsPanel:CreateFontString(nil, "OVERLAY", "HearthAndSeek_NormalSmall")
    vendorUncollLabel:SetPoint("LEFT", vendorUncollCheck, "RIGHT", 2, 0)
    vendorUncollLabel:SetText("|TInterface\\GossipFrame\\AvailableQuestIcon:14|t  Not collected (no bonus)")
    vendorUncollLabel:SetTextColor(0.9, 0.9, 0.9, 1)

    -- === TOOLTIP section ===
    local tooltipSep = CreateSettingsSep(settingsPanel, vendorUncollCheck, -10, 2)

    local tooltipHeader = settingsPanel:CreateFontString(nil, "OVERLAY", "HearthAndSeek_NormalSmall")
    tooltipHeader:SetPoint("TOPLEFT", tooltipSep, "BOTTOMLEFT", 0, -8)
    tooltipHeader:SetText("TOOLTIP")
    tooltipHeader:SetTextColor(1, 0.82, 0, 0.8)

    local tooltipModelCheck = CreateFrame("CheckButton", nil, settingsPanel, "UICheckButtonTemplate")
    tooltipModelCheck:SetSize(22, 22)
    tooltipModelCheck:SetPoint("TOPLEFT", tooltipHeader, "BOTTOMLEFT", -2, -6)
    tooltipModelCheck:SetChecked(not (NS.db and NS.db.settings and NS.db.settings.showTooltipModel == false))
    tooltipModelCheck:SetScript("OnClick", function(self)
        if NS.db and NS.db.settings then
            NS.db.settings.showTooltipModel = self:GetChecked()
        end
        if NS.TooltipModelPreview and NS.TooltipModelPreview.Refresh then
            NS.TooltipModelPreview.Refresh()
        end
    end)
    local tooltipModelLabel = settingsPanel:CreateFontString(nil, "OVERLAY", "HearthAndSeek_NormalSmall")
    tooltipModelLabel:SetPoint("LEFT", tooltipModelCheck, "RIGHT", 2, 0)
    tooltipModelLabel:SetText("Show 3D model on tooltip")
    tooltipModelLabel:SetTextColor(0.9, 0.9, 0.9, 1)

    -- === WORLD MAP section ===
    -- Same two toggles as the world map's own filter menu; MapVendorPins owns
    -- the settings and calls _SyncMapPinSettings when either side changes.
    local mapSep = CreateSettingsSep(settingsPanel, tooltipModelCheck, -10, 2)

    local mapHeader = settingsPanel:CreateFontString(nil, "OVERLAY", "HearthAndSeek_NormalSmall")
    mapHeader:SetPoint("TOPLEFT", mapSep, "BOTTOMLEFT", 0, -8)
    mapHeader:SetText("WORLD MAP")
    mapHeader:SetTextColor(1, 0.82, 0, 0.8)

    local mapPinsCheck = CreateFrame("CheckButton", nil, settingsPanel, "UICheckButtonTemplate")
    mapPinsCheck:SetSize(22, 22)
    mapPinsCheck:SetPoint("TOPLEFT", mapHeader, "BOTTOMLEFT", -2, -6)
    mapPinsCheck:SetScript("OnClick", function(self)
        if NS.MapVendorPins then NS.MapVendorPins.SetEnabled(self:GetChecked()) end
    end)
    local mapPinsLabel = settingsPanel:CreateFontString(nil, "OVERLAY", "HearthAndSeek_NormalSmall")
    mapPinsLabel:SetPoint("LEFT", mapPinsCheck, "RIGHT", 2, 0)
    mapPinsLabel:SetText("Show decor vendors on the map")
    mapPinsLabel:SetTextColor(0.9, 0.9, 0.9, 1)

    local mapMissingCheck = CreateFrame("CheckButton", nil, settingsPanel, "UICheckButtonTemplate")
    mapMissingCheck:SetSize(22, 22)
    mapMissingCheck:SetPoint("TOPLEFT", mapPinsCheck, "BOTTOMLEFT", 0, 2)
    -- Ticked = show everything (default); unticked = missing-only: hides
    -- fully-collected vendors' pins and trims the hover card to missing items.
    mapMissingCheck:SetScript("OnClick", function(self)
        if NS.MapVendorPins then NS.MapVendorPins.SetMissingOnly(not self:GetChecked()) end
    end)
    local mapMissingLabel = settingsPanel:CreateFontString(nil, "OVERLAY", "HearthAndSeek_NormalSmall")
    -- Long label: wraps to two lines within the panel (see the separator
    -- below, which anchors under the label rather than the checkbox).
    mapMissingLabel:SetPoint("TOPLEFT", mapMissingCheck, "TOPRIGHT", 2, -4)
    mapMissingLabel:SetPoint("RIGHT", settingsPanel, "RIGHT", -12, 0)
    mapMissingLabel:SetJustifyH("LEFT")
    mapMissingLabel:SetWordWrap(true)
    mapMissingLabel:SetText("Show already collected items")
    mapMissingLabel:SetTextColor(0.9, 0.9, 0.9, 1)

    local function SyncMapPinSettings()
        local mvp = NS.MapVendorPins
        if not mvp then return end
        local on = mvp.IsEnabled()
        mapPinsCheck:SetChecked(on)
        mapMissingCheck:SetChecked(not mvp.IsMissingOnly())
        mapMissingCheck:SetEnabled(on)
        mapMissingLabel:SetTextColor(on and 0.9 or 0.5, on and 0.9 or 0.5, on and 0.9 or 0.5, 1)
    end
    SyncMapPinSettings()
    NS.UI._SyncMapPinSettings = SyncMapPinSettings

    -- === COLLECTIONS section ===
    -- Under the (two-line) label, re-aligned to the checkbox column.
    local collectionsSep = CreateSettingsSep(settingsPanel, mapMissingLabel, -8, -22)

    local collectionsHeader = settingsPanel:CreateFontString(nil, "OVERLAY", "HearthAndSeek_NormalSmall")
    collectionsHeader:SetPoint("TOPLEFT", collectionsSep, "BOTTOMLEFT", 0, -8)
    collectionsHeader:SetText("COLLECTIONS")
    collectionsHeader:SetTextColor(1, 0.82, 0, 0.8)

    local manageCollectionsBtn = CreateFrame("Button", nil, settingsPanel, "UIPanelButtonTemplate")
    manageCollectionsBtn:SetSize(180, 22)
    manageCollectionsBtn:SetPoint("TOPLEFT", collectionsHeader, "BOTTOMLEFT", 8, -8)
    manageCollectionsBtn:SetText("Manage Collections")
    manageCollectionsBtn:SetScript("OnClick", function()
        if NS.UI.OpenCollectionsManager then
            NS.UI.OpenCollectionsManager()
        end
    end)

    -- === RESTORE DEFAULTS section ===
    local restoreSep = CreateSettingsSep(settingsPanel, manageCollectionsBtn, -10, -8)

    local restoreHeader = settingsPanel:CreateFontString(nil, "OVERLAY", "HearthAndSeek_NormalSmall")
    restoreHeader:SetPoint("TOPLEFT", restoreSep, "BOTTOMLEFT", 0, -8)
    restoreHeader:SetText("RESTORE DEFAULTS")
    restoreHeader:SetTextColor(1, 0.82, 0, 0.8)

    -- Restore Default Icon Size button
    local resetIconBtn = CreateFrame("Button", nil, settingsPanel, "UIPanelButtonTemplate")
    resetIconBtn:SetSize(180, 22)
    resetIconBtn:SetPoint("TOPLEFT", restoreHeader, "BOTTOMLEFT", 8, -8)
    resetIconBtn:SetText("Icon Size")
    resetIconBtn:SetScript("OnClick", function()
        iconSlider:SetValue(1.0)
    end)

    -- Restore Default Window Size button
    local resetWindowBtn = CreateFrame("Button", nil, settingsPanel, "UIPanelButtonTemplate")
    resetWindowBtn:SetSize(180, 22)
    resetWindowBtn:SetPoint("TOPLEFT", resetIconBtn, "BOTTOMLEFT", 0, -4)
    resetWindowBtn:SetText("Window Size")
    resetWindowBtn:SetScript("OnClick", function()
        catalogFrame:SetSize(CatSizing.FrameWidth, CatSizing.FrameHeight)
        if NS.db then
            NS.db.catalogSize = nil
        end
    end)

    -- Restore Default Font button
    local resetFontBtn = CreateFrame("Button", nil, settingsPanel, "UIPanelButtonTemplate")
    resetFontBtn:SetSize(180, 22)
    resetFontBtn:SetPoint("TOPLEFT", resetWindowBtn, "BOTTOMLEFT", 0, -4)
    resetFontBtn:SetText("Font")
    resetFontBtn:SetScript("OnClick", function()
        ApplyFontChoice(DEFAULT_FONT_KEY)
        fontDropdown:GenerateMenu()  -- sync the dropdown's shown selection
    end)

    -- Restore Default Filters button (resets active filter selections)
    local resetFiltersBtn = CreateFrame("Button", nil, settingsPanel, "UIPanelButtonTemplate")
    resetFiltersBtn:SetSize(180, 22)
    resetFiltersBtn:SetPoint("TOPLEFT", resetFontBtn, "BOTTOMLEFT", 0, -4)
    resetFiltersBtn:SetText("Reset Filters")
    resetFiltersBtn:SetScript("OnClick", function()
        if NS.UI.ResetAllFilters then
            NS.UI.ResetAllFilters()
        end
    end)

    -- Clear Favorites button
    local clearFavBtn = CreateFrame("Button", nil, settingsPanel, "UIPanelButtonTemplate")
    clearFavBtn:SetSize(180, 22)
    clearFavBtn:SetPoint("TOPLEFT", resetFiltersBtn, "BOTTOMLEFT", 0, -4)
    clearFavBtn:SetText("Clear All Favorites")
    clearFavBtn:SetScript("OnClick", function()
        if NS.favorites then
            wipe(NS.favorites)
        end
        if NS.UI.CatalogGrid_ApplyFilters then
            NS.UI.CatalogGrid_ApplyFilters()
        end
    end)

    -- === THANK YOU section ===
    local feedbackSep = CreateSettingsSep(settingsPanel, clearFavBtn, -10, -8)

    local feedbackHeader = settingsPanel:CreateFontString(nil, "OVERLAY", "HearthAndSeek_NormalSmall")
    feedbackHeader:SetPoint("TOPLEFT", feedbackSep, "BOTTOMLEFT", 0, -8)
    feedbackHeader:SetText("THANK YOU")
    feedbackHeader:SetTextColor(1, 0.82, 0, 0.8)

    local feedbackText = settingsPanel:CreateFontString(nil, "OVERLAY", "HearthAndSeek_NormalSmall")
    feedbackText:SetPoint("TOPLEFT", feedbackHeader, "BOTTOMLEFT", 0, -6)
    -- Use RIGHT (not TOPRIGHT) so we constrain only the X right-edge.
    -- TOPRIGHT would re-fix the top-Y to panel-top, which over-constrains
    -- the wrapped text once it spans multiple lines.
    feedbackText:SetPoint("RIGHT", settingsPanel, "RIGHT", -12, 0)
    feedbackText:SetJustifyH("LEFT")
    feedbackText:SetJustifyV("TOP")
    feedbackText:SetWordWrap(true)
    feedbackText:SetTextColor(0.85, 0.85, 0.85, 1)
    feedbackText:SetText("Thanks for trying Hearth & Seek! If you have suggestions or bugs to report, please use the link below.")

    local feedbackBtn = CreateFrame("Button", nil, settingsPanel, "UIPanelButtonTemplate")
    feedbackBtn:SetSize(180, 22)
    feedbackBtn:SetPoint("TOPLEFT", feedbackText, "BOTTOMLEFT", 8, -8)
    feedbackBtn:SetText("Copy Feedback Link")
    feedbackBtn:SetScript("OnClick", function()
        StaticPopup_Show("HEARTHANDSEEK_FEEDBACK_URL")
    end)

    -- The panel's content height varies with the chosen font (larger faces wrap
    -- and grow), so size the panel to its content rather than a fixed height:
    -- measure from the panel top to the last element's bottom, on show and after
    -- a font change. Keeps the placeholder height if positions aren't resolved.
    local function ResizeSettingsPanel()
        local top, bottom = settingsPanel:GetTop(), feedbackBtn:GetBottom()
        if top and bottom then
            settingsPanel:SetHeight(top - bottom + 14)
        end
        -- A word-wrapped FontString (the THANK YOU blurb) can recompute its
        -- height one frame after its font changes, so the synchronous read above
        -- may be a font behind on a live switch. Re-measure next frame to settle.
        C_Timer.After(0, function()
            if not settingsPanel:IsShown() then return end
            local t, b = settingsPanel:GetTop(), feedbackBtn:GetBottom()
            if t and b then settingsPanel:SetHeight(t - b + 14) end
        end)
    end
    settingsPanel:SetScript("OnShow", function()
        SyncMapPinSettings()
        ResizeSettingsPanel()
    end)
    NS.UI._ResizeSettingsPanel = ResizeSettingsPanel

    -- Toggle settings panel on button click
    settingsBtn:SetScript("OnClick", function()
        if settingsPanel:IsShown() then
            settingsPanel:Hide()
            settingsIcon:SetVertexColor(1, 0.9, 0.45, 1)
        else
            settingsPanel:Show()
            settingsIcon:SetVertexColor(1, 0.85, 0.2, 1)
        end
    end)

    -- Hide settings panel when main frame hides
    catalogFrame:HookScript("OnHide", function()
        settingsPanel:Hide()
        settingsIcon:SetVertexColor(1, 0.9, 0.45, 1)
        -- Dismiss any active What's New callouts
        if NS.UI.DismissWhatsNew then
            NS.UI.DismissWhatsNew()
        end
    end)

    -- Search box
    local searchBox = CreateFrame("EditBox", "HearthAndSeekCatalogSearch", titleBar,
                                   "SearchBoxTemplate")
    searchBox:SetSize(CatSizing.SearchBoxWidth, 26)
    searchBox:SetPoint("RIGHT", settingsBtn, "LEFT", -8, 0)
    searchBox:SetAutoFocus(false)
    searchBox:SetScript("OnTextChanged", function(self)
        SearchBoxTemplate_OnTextChanged(self)
        if NS.UI._catalogSearchTimer then
            NS.UI._catalogSearchTimer:Cancel()
        end
        NS.UI._catalogSearchTimer = C_Timer.NewTimer(0.2, function()
            if NS.UI.CatalogGrid_ApplyFilters then
                NS.UI.CatalogGrid_ApplyFilters()
            end
        end)
    end)
    searchBox:SetScript("OnEscapePressed", function(self)
        self:ClearFocus()
    end)
    searchBox.Instructions:SetText("Search name, keyword, vendor, zone...")
    NS.UI._catalogSearchBox = searchBox
    NS.UI.RegisterWhatsNewAnchor("searchBox", searchBox)

    -- Build the filter bar, dropdown panels, and populate all filter widgets
    InitFilterBar(catalogFrame)
    NS.UI.RegisterWhatsNewAnchor("filterBar", filterBar)

    -- Progress bar (bottom of main frame)
    progressBar = CreateFrame("Frame", nil, catalogFrame, "BackdropTemplate")
    progressBar:SetHeight(CatSizing.ProgressBarHeight)
    progressBar:SetPoint("BOTTOMLEFT", catalogFrame, "BOTTOMLEFT", 1, 1)
    progressBar:SetPoint("BOTTOMRIGHT", catalogFrame, "BOTTOMRIGHT", -1, 1)
    progressBar:SetBackdrop(BACKDROP_SOLID)
    progressBar:SetBackdropColor(0.03, 0.03, 0.05, 0.9)
    progressBar:SetBackdropBorderColor(0.15, 0.15, 0.18, 1)

    -- Progress fill texture
    progressFill = progressBar:CreateTexture(nil, "ARTWORK")
    progressFill:SetTexture("Interface\\AddOns\\HearthAndSeek\\Media\\Textures\\ProgressBarFill")
    progressFill:SetPoint("TOPLEFT", 1, -1)
    progressFill:SetPoint("BOTTOMLEFT", 1, 1)
    progressFill:SetWidth(1)

    -- Progress label
    progressLabel = progressBar:CreateFontString(nil, "OVERLAY", "HearthAndSeek_HighlightExtraSmall")
    progressLabel:SetPoint("CENTER")
    progressLabel:SetTextColor(0.95, 0.90, 0.70, 1)

    -- Re-render fill width when frame resizes
    progressBar:SetScript("OnSizeChanged", function(self)
        local pct = self._lastPct or 0
        local barWidth = math.max(1, (self:GetWidth() - 2) * pct)
        progressFill:SetWidth(barWidth)
    end)

    -- Detail panel (right) — anchored above progress bar
    local detail = CreateFrame("Frame", nil, catalogFrame, "BackdropTemplate")
    detail:SetWidth(CatSizing.DetailPanelWidth)
    detail:SetPoint("TOPRIGHT", catalogFrame, "TOPRIGHT", -1, -(43 + CatSizing.FilterBarHeight))
    detail:SetPoint("BOTTOMRIGHT", catalogFrame, "BOTTOMRIGHT", -1, CatSizing.ProgressBarHeight + 1)
    detail:SetBackdrop({ bgFile = "Interface\\Buttons\\WHITE8X8" })
    detail:SetBackdropColor(0.05, 0.05, 0.07, 1)

    -- Vertical separator: grid | detail
    local sepRight = catalogFrame:CreateTexture(nil, "ARTWORK")
    sepRight:SetWidth(1)
    sepRight:SetPoint("TOPRIGHT", detail, "TOPLEFT", 0, 0)
    sepRight:SetPoint("BOTTOMRIGHT", detail, "BOTTOMLEFT", 0, 0)
    sepRight:SetColorTexture(0.25, 0.25, 0.28, 1)

    -- Grid area (center) — below filter bar, above count text, left of detail
    -- Clips descendants so scrolled items don't bleed past the grid bounds
    local grid = CreateFrame("Frame", nil, catalogFrame)
    grid:SetPoint("TOPLEFT", catalogFrame, "TOPLEFT", 1, -(43 + CatSizing.FilterBarHeight))
    grid:SetPoint("BOTTOMRIGHT", detail, "BOTTOMLEFT", -1, 18)
    grid:SetClipsChildren(true)

    -- "Showing X items" text — below the clipped grid, above the progress bar
    local countText = catalogFrame:CreateFontString(nil, "OVERLAY", "HearthAndSeek_NormalSmall")
    countText:SetPoint("TOP", grid, "BOTTOM", 0, -2)
    countText:SetTextColor(0.45, 0.45, 0.45, 1)
    grid._countText = countText

    -- Expose the main content frames so view-switching code (e.g.
    -- Collections Manager overlay) can hide/show them as a unit.
    catalogFrame._grid       = grid
    catalogFrame._detail     = detail
    catalogFrame._gridDetailSep = sepRight
    catalogFrame._countText  = countText
    catalogFrame._filterBar  = filterBar
    catalogFrame._progressBar = progressBar

    -- Initialize sub-components
    if NS.UI.InitCatalogGrid then
        NS.UI.InitCatalogGrid(grid)
    end
    if NS.UI.InitCatalogDetail then
        NS.UI.InitCatalogDetail(detail)
    end

    -- Restore filter checks from saved filter state
    if NS.db and NS.db.settings and NS.db.settings.rememberFilters and NS.db.savedFilters then
        RestoreFiltersFromSaved()
    end

    -- Footer bar (active filter tags — always visible, below the main window)
    local footer = CreateFrame("Frame", nil, catalogFrame, "BackdropTemplate")
    footer:SetHeight(44)
    footer:SetPoint("TOPLEFT", catalogFrame, "BOTTOMLEFT", 0, 0)
    footer:SetPoint("TOPRIGHT", catalogFrame, "BOTTOMRIGHT", 0, 0)
    footer:SetBackdrop(BACKDROP_SOLID)
    footer:SetBackdropColor(0.06, 0.06, 0.08, 0.95)
    footer:SetBackdropBorderColor(0.20, 0.20, 0.22, 1)

    local footerSep = footer:CreateTexture(nil, "ARTWORK")
    footerSep:SetHeight(1)
    footerSep:SetPoint("TOPLEFT", footer, "TOPLEFT", 1, 0)
    footerSep:SetPoint("TOPRIGHT", footer, "TOPRIGHT", -1, 0)
    footerSep:SetColorTexture(0.25, 0.25, 0.28, 1)

    -- Metallic border strip at bottom of footer
    local footerBorder = footer:CreateTexture(nil, "ARTWORK")
    footerBorder:SetHeight(8)
    footerBorder:SetPoint("BOTTOMLEFT", footer, "BOTTOMLEFT", 0, 0)
    footerBorder:SetPoint("BOTTOMRIGHT", footer, "BOTTOMRIGHT", 0, 0)
    footerBorder:SetTexture("Interface\\AddOns\\HearthAndSeek\\Media\\Textures\\MetallicBorderStrip", "REPEAT", "CLAMP")
    local function UpdateFooterBorderCoords(_, w)
        if not w or w <= 0 then w = footer:GetWidth() end
        if w > 0 then
            footerBorder:SetTexCoord(0, w / 512, 0, 1)
        end
    end
    footer:HookScript("OnSizeChanged", UpdateFooterBorderCoords)
    footer:HookScript("OnShow", UpdateFooterBorderCoords)

    footerFrame = footer

    local filterLabel = footer:CreateFontString(nil, "OVERLAY", "HearthAndSeek_NormalSmall")
    filterLabel:SetPoint("TOPLEFT", footer, "TOPLEFT", 8, -4)
    filterLabel:SetText("|cff888888Active Filters:|r")
    footer._filterLabel = filterLabel

    -- Reset Filters button (after "Active Filters:" label)
    local resetBtn = CreateFrame("Button", nil, footer)
    resetBtn:SetSize(50, 16)
    resetBtn:SetPoint("LEFT", filterLabel, "RIGHT", 6, 0)
    local resetBg = resetBtn:CreateTexture(nil, "BACKGROUND")
    resetBg:SetAllPoints()
    resetBg:SetTexture("Interface\\AddOns\\HearthAndSeek\\Media\\Textures\\ResetButtonNormal")
    local resetLabel = resetBtn:CreateFontString(nil, "OVERLAY", "HearthAndSeek_NormalSmall")
    resetLabel:SetPoint("CENTER", resetBtn, "CENTER", 0, 0)
    resetLabel:SetText("|cffcc8888Reset|r")
    resetBtn:SetScript("OnEnter", function()
        resetBg:SetTexture("Interface\\AddOns\\HearthAndSeek\\Media\\Textures\\ResetButtonHover")
        resetLabel:SetText("|cffeeaaaaReset|r")
    end)
    resetBtn:SetScript("OnLeave", function()
        resetBg:SetTexture("Interface\\AddOns\\HearthAndSeek\\Media\\Textures\\ResetButtonNormal")
        resetLabel:SetText("|cffcc8888Reset|r")
    end)
    resetBtn:SetScript("OnClick", function()
        if NS.UI.ResetAllFilters then
            NS.UI.ResetAllFilters()
        end
    end)
    footer._resetBtn = resetBtn

    -- Scrollable filter chip area (capped at 4 visible rows)
    local FOOTER_SCROLL_W = 6
    local FOOTER_MAX_ROWS = 4
    local FOOTER_ROW_H = 20
    local FOOTER_TOP_PAD = 6
    -- Reserved band below the filter chips: holds the right-aligned credits
    -- line (~+10 to ~+24 above the footer bottom) plus the 8px metallic border
    -- strip. Sized so a full row of chips clears the credits text.
    local FOOTER_BOTTOM_PAD = 20

    local filterScroll = CreateFrame("ScrollFrame", nil, footer)
    filterScroll:SetPoint("TOPLEFT", footer, "TOPLEFT", 0, -FOOTER_TOP_PAD)
    filterScroll:SetPoint("RIGHT", footer, "RIGHT", -(FOOTER_SCROLL_W + 2), 0)
    filterScroll:SetHeight(FOOTER_ROW_H) -- updated in RefreshFooterBar
    filterScroll:EnableMouseWheel(true)

    local filterScrollChild = CreateFrame("Frame", nil, filterScroll)
    filterScrollChild:SetWidth(1) -- updated on resize
    filterScrollChild:SetHeight(1)
    filterScroll:SetScrollChild(filterScrollChild)

    -- Reparent label and reset button into scroll child so they scroll with content
    filterLabel:SetParent(filterScrollChild)
    filterLabel:ClearAllPoints()
    filterLabel:SetPoint("TOPLEFT", filterScrollChild, "TOPLEFT", 8, -3)
    resetBtn:SetParent(filterScrollChild)
    resetBtn:ClearAllPoints()
    resetBtn:SetPoint("LEFT", filterLabel, "RIGHT", 6, 0)

    filterScroll:SetScript("OnSizeChanged", function(self, width)
        filterScrollChild:SetWidth(width)
    end)

    -- Scrollbar track
    local fScrollTrack = CreateFrame("Frame", nil, footer)
    fScrollTrack:SetPoint("TOPLEFT", filterScroll, "TOPRIGHT", 1, 0)
    fScrollTrack:SetPoint("BOTTOMLEFT", filterScroll, "BOTTOMRIGHT", 1, 0)
    fScrollTrack:SetWidth(FOOTER_SCROLL_W)
    local fTrackBg = fScrollTrack:CreateTexture(nil, "BACKGROUND")
    fTrackBg:SetAllPoints()
    fTrackBg:SetColorTexture(0.12, 0.12, 0.14, 0.4)
    fScrollTrack:Hide()

    -- Scrollbar thumb
    local fScrollThumb = CreateFrame("Frame", nil, fScrollTrack)
    fScrollThumb:SetWidth(FOOTER_SCROLL_W)
    fScrollThumb:SetHeight(16)
    fScrollThumb:SetPoint("TOP", fScrollTrack, "TOP", 0, 0)
    local fThumbTex = fScrollThumb:CreateTexture(nil, "OVERLAY")
    fThumbTex:SetAllPoints()
    fThumbTex:SetColorTexture(0.55, 0.48, 0.28, 0.7)
    fScrollThumb:EnableMouse(true)

    -- Scrollbar update function (defined first so scripts below can reference it)
    local function UpdateFooterScrollBar()
        local contentH = filterScrollChild:GetHeight()
        local viewH = filterScroll:GetHeight()
        local maxScroll = math.max(0, contentH - viewH)
        if maxScroll <= 0 then
            fScrollTrack:Hide()
            filterScroll:SetVerticalScroll(0)
        else
            fScrollTrack:Show()
            local trackH = fScrollTrack:GetHeight()
            local thumbH = math.max(12, trackH * (viewH / contentH))
            fScrollThumb:SetHeight(thumbH)
            local scrollPos = filterScroll:GetVerticalScroll()
            local ratio = scrollPos / maxScroll
            local travel = trackH - thumbH
            fScrollThumb:ClearAllPoints()
            fScrollThumb:SetPoint("TOP", fScrollTrack, "TOP", 0, -(ratio * travel))
        end
    end

    -- Thumb drag support
    local fThumbDragging = false
    local fThumbDragStartY = 0
    local fThumbDragStartScroll = 0

    fScrollThumb:SetScript("OnMouseDown", function(self, button)
        if button ~= "LeftButton" then return end
        fThumbDragging = true
        fThumbDragStartY = select(2, GetCursorPosition()) / (self:GetEffectiveScale() or 1)
        fThumbDragStartScroll = filterScroll:GetVerticalScroll()
    end)
    fScrollThumb:SetScript("OnMouseUp", function() fThumbDragging = false end)
    fScrollThumb:SetScript("OnUpdate", function(self)
        if not fThumbDragging then return end
        local curY = select(2, GetCursorPosition()) / (self:GetEffectiveScale() or 1)
        local deltaY = fThumbDragStartY - curY
        local trackH = fScrollTrack:GetHeight() - self:GetHeight()
        if trackH <= 0 then return end
        local maxScroll = math.max(0, filterScrollChild:GetHeight() - filterScroll:GetHeight())
        local scrollDelta = (deltaY / trackH) * maxScroll
        local newScroll = math.max(0, math.min(maxScroll, fThumbDragStartScroll + scrollDelta))
        filterScroll:SetVerticalScroll(newScroll)
        UpdateFooterScrollBar()
    end)

    -- Track click: jump to click position
    fScrollTrack:EnableMouse(true)
    fScrollTrack:SetScript("OnMouseDown", function(self, button)
        if button ~= "LeftButton" then return end
        local scale = self:GetEffectiveScale() or 1
        local curY = select(2, GetCursorPosition()) / scale
        local trackTop = select(2, self:GetCenter()) + self:GetHeight() / 2
        local clickRatio = (trackTop - curY) / self:GetHeight()
        clickRatio = math.max(0, math.min(1, clickRatio))
        local maxScroll = math.max(0, filterScrollChild:GetHeight() - filterScroll:GetHeight())
        filterScroll:SetVerticalScroll(clickRatio * maxScroll)
        UpdateFooterScrollBar()
    end)

    -- Mouse wheel on scroll frame and track
    filterScroll:SetScript("OnMouseWheel", function(self, delta)
        local maxScroll = math.max(0, filterScrollChild:GetHeight() - self:GetHeight())
        local current = self:GetVerticalScroll()
        local newScroll = math.max(0, math.min(maxScroll, current - delta * FOOTER_ROW_H))
        self:SetVerticalScroll(newScroll)
        UpdateFooterScrollBar()
    end)
    filterScroll:SetScript("OnScrollRangeChanged", function() UpdateFooterScrollBar() end)

    fScrollTrack:EnableMouseWheel(true)
    fScrollTrack:SetScript("OnMouseWheel", function(self, delta)
        local maxScroll = math.max(0, filterScrollChild:GetHeight() - filterScroll:GetHeight())
        local current = filterScroll:GetVerticalScroll()
        local newScroll = math.max(0, math.min(maxScroll, current - delta * FOOTER_ROW_H))
        filterScroll:SetVerticalScroll(newScroll)
        UpdateFooterScrollBar()
    end)

    footer._filterScroll = filterScroll
    footer._filterScrollChild = filterScrollChild
    footer._filterScrollTrack = fScrollTrack
    footer._updateScrollBar = UpdateFooterScrollBar
    footer._FOOTER_MAX_ROWS = FOOTER_MAX_ROWS
    footer._FOOTER_ROW_H = FOOTER_ROW_H
    footer._FOOTER_TOP_PAD = FOOTER_TOP_PAD
    footer._FOOTER_SCROLL_W = FOOTER_SCROLL_W
    footer._FOOTER_BOTTOM_PAD = FOOTER_BOTTOM_PAD

    -- Credits (subtle, right-aligned in footer)
    -- "Hearth & Seek" in Morpheus font, rest in HearthAndSeek_NormalSmall
    local creditsInfo = footer:CreateFontString(nil, "ARTWORK", "HearthAndSeek_NormalSmall")
    creditsInfo:SetPoint("BOTTOMRIGHT", footer, "BOTTOMRIGHT", -8, 10)
    creditsInfo:SetText("|cff888888v" .. NS.ADDON_VERSION
        .. "|r |cff888888|||r "
        .. "|cff888888Author:|r |cff888888ImpalerV|r "
        .. "|cff888888(|r|cff40c8c8Vaelthos|r |cff888888@ Illidan)|r")
    creditsInfo:SetAlpha(0.45)

    local creditsName = footer:CreateFontString(nil, "ARTWORK")
    creditsName:SetFont("Fonts\\MORPHEUS.TTF", 12)
    creditsName:SetPoint("RIGHT", creditsInfo, "LEFT", -2, 0)
    creditsName:SetText("|cffffd200Hearth & Seek|r")
    creditsName:SetAlpha(0.45)

    -- Resize grip (bottom-right of main frame, above the footer)
    local resizeGrip = CreateFrame("Button", nil, catalogFrame)
    resizeGrip:SetFrameLevel(catalogFrame:GetFrameLevel() + 10)
    resizeGrip:SetSize(16, 16)
    resizeGrip:SetPoint("BOTTOMRIGHT", catalogFrame, "BOTTOMRIGHT", -4, 9)
    resizeGrip:SetNormalTexture("Interface\\ChatFrame\\UI-ChatIM-SizeGrabber-Up")
    resizeGrip:SetHighlightTexture("Interface\\ChatFrame\\UI-ChatIM-SizeGrabber-Highlight")
    resizeGrip:SetPushedTexture("Interface\\ChatFrame\\UI-ChatIM-SizeGrabber-Down")
    local resizeTimer = nil
    local isResizing = false

    local function DoReflow()
        if NS.UI.CatalogGrid_Reflow then
            NS.UI.CatalogGrid_Reflow()
        end
        if NS.UI._RefreshFooterBar then
            NS.UI._RefreshFooterBar()
        end
    end

    resizeGrip:SetScript("OnMouseDown", function()
        isResizing = true
        catalogFrame:StartSizing("BOTTOMRIGHT")
    end)
    resizeGrip:SetScript("OnMouseUp", function()
        isResizing = false
        if resizeTimer then
            resizeTimer:Cancel()
            resizeTimer = nil
        end
        SaveFrameSize()
        DoReflow()
    end)

    -- Throttle reflow during drag; immediate when not dragging (e.g. SetSize)
    catalogFrame:SetScript("OnSizeChanged", function()
        if not isResizing then
            DoReflow()
            return
        end
        if resizeTimer then return end
        resizeTimer = C_Timer.NewTimer(0.1, function()
            resizeTimer = nil
            DoReflow()
        end)
    end)

    -- Recompute the grid layout once the frame is actually shown. At build time
    -- the grid is hidden and its anchor-derived width can resolve as 0, which
    -- collapses the column count to 1; showing the frame doesn't change its size,
    -- so OnSizeChanged never fires to fix it. Defer one frame so the layout is
    -- resolved, then reflow (a no-op if the column count is already correct).
    catalogFrame:HookScript("OnShow", function()
        C_Timer.After(0, function()
            if catalogFrame:IsShown() and NS.UI.CatalogGrid_Reflow then
                NS.UI.CatalogGrid_Reflow()
            end
        end)
    end)

    -- Clean up resize state if frame is hidden during drag (e.g. ESC key)
    catalogFrame:HookScript("OnHide", function()
        isResizing = false
        if resizeTimer then
            resizeTimer:Cancel()
            resizeTimer = nil
        end
    end)

    -- Restore saved position and size
    if NS.db and NS.db.catalogPosition then
        local pos = NS.db.catalogPosition
        catalogFrame:ClearAllPoints()
        catalogFrame:SetPoint(pos[1], UIParent, pos[3], pos[4], pos[5])
    end
    if NS.db and NS.db.catalogSize then
        local sz = NS.db.catalogSize
        catalogFrame:SetSize(sz[1], sz[2])
    end

    catalogFrame:Hide()
end

-------------------------------------------------------------------------------
-- ToggleCatalog
-------------------------------------------------------------------------------
--- The steps taken whenever the catalog goes from hidden to shown: fresh
--- collection data, the grid/detail refreshed to match, and the one-time
--- "What's New" callout. skipFilters/skipDetail let OpenCatalog (below) opt
--- out of the grid-filter and detail-panel refresh when it's about to
--- immediately redo that work itself (an item-set filter / a focus item),
--- so neither runs twice.
local function ShowCatalogFrame(skipFilters, skipDetail)
    catalogFrame:Show()
    -- Force fresh collection data on every open
    if NS.UI.RefreshOwnershipCache then
        NS.UI.RefreshOwnershipCache()
    end
    if not skipFilters and NS.UI.CatalogGrid_ApplyFilters then
        NS.UI.CatalogGrid_ApplyFilters()
    end
    -- Re-render detail panel (quest chain, collected banner, etc.)
    if not skipDetail and NS.UI.RefreshDetailPanel then
        NS.UI.RefreshDetailPanel()
    end
    -- Show "What's New" callouts on first open after install/update
    if not NS.UI._whatsNewChecked then
        NS.UI._whatsNewChecked = true
        if NS.UI.TryShowWhatsNew then
            NS.UI.TryShowWhatsNew()
        end
    end
end

function NS.UI.ToggleCatalog()
    if not catalogFrame then return end
    if catalogFrame:IsShown() then
        catalogFrame:Hide()
    else
        ShowCatalogFrame()
    end
end

-------------------------------------------------------------------------------
-- OpenCatalog: the one "show the catalog, pointed at this content" entry
-- point, shared by every caller that used to hand-roll the same open
-- sequence (world-map vendor pins, the Housing Dashboard link, ...).
--   opts = {
--     itemSet   = { [decorID] = true, ... },  -- restrict the grid to exactly
--                                                 these (NS.UI.ApplyItemSetFilter)
--     label     = "Vendor",                    -- footer label for itemSet
--     focusItem = item,                        -- shown in the detail panel
--     overFrame = WorldMapFrame,                -- raise the catalog above this
--                                                 frame instead of covering it
--   }
-------------------------------------------------------------------------------
local STRATA_RANK = {
    BACKGROUND = 1, LOW = 2, MEDIUM = 3, HIGH = 4,
    DIALOG = 5, FULLSCREEN = 6, FULLSCREEN_DIALOG = 7, TOOLTIP = 8,
}

-- Put the catalog on top of overFrame (e.g. the open world map) so the
-- player can keep looking at it. The catalog normally lives in MEDIUM,
-- below most panels; it's moved into overFrame's strata (and raised within
-- it) and moved back when either window closes. Only when overFrame's
-- strata is HIGH or below: above that, the catalog's own DIALOG popups/
-- flyouts would end up hidden behind it, so the caller closes overFrame
-- instead (the old behavior; moved here from MapVendorPins.lua's
-- ShowCatalogOverMap, now frame-agnostic).
local function ShowCatalogOverFrame(cf, overFrame)
    local rank = STRATA_RANK[overFrame:GetFrameStrata()]
    if not rank or rank > STRATA_RANK.HIGH then return false end
    if (STRATA_RANK[cf:GetFrameStrata()] or 0) < rank then
        cf._strataBeforeOverFrame = cf._strataBeforeOverFrame or cf:GetFrameStrata()
        cf:SetFrameStrata(overFrame:GetFrameStrata())
    end
    cf:Raise()
    -- The dropdown click-catcher (HIGH strata, level 100 -- see
    -- InitFilterBar) normally sits above the whole catalog by strata alone
    -- (the catalog is usually MEDIUM). Once the catalog is raised into HIGH,
    -- a level just above the catalog frame isn't enough (its grid, detail
    -- widgets and resize grip sit on higher levels), so move the catcher up
    -- a strata: DIALOG at level 1, still below the DIALOG dropdown panels.
    if clickCatcher and not cf._clickCatcherBefore then
        cf._clickCatcherBefore = {
            strata = clickCatcher:GetFrameStrata(),
            level = clickCatcher:GetFrameLevel(),
        }
        clickCatcher:SetFrameStrata("DIALOG")
        clickCatcher:SetFrameLevel(1)
    end
    if not cf._overFrameStrataHooked then
        cf._overFrameStrataHooked = true
        local function restore()
            if cf._strataBeforeOverFrame then
                cf:SetFrameStrata(cf._strataBeforeOverFrame)
                cf._strataBeforeOverFrame = nil
            end
            if clickCatcher and cf._clickCatcherBefore then
                clickCatcher:SetFrameStrata(cf._clickCatcherBefore.strata)
                clickCatcher:SetFrameLevel(cf._clickCatcherBefore.level)
                cf._clickCatcherBefore = nil
            end
        end
        cf:HookScript("OnHide", restore)
        overFrame:HookScript("OnHide", restore)
    end
    return true
end

function NS.UI.OpenCatalog(opts)
    opts = opts or {}
    if not catalogFrame then return end
    if not catalogFrame:IsShown() then
        ShowCatalogFrame(opts.itemSet ~= nil, opts.focusItem ~= nil)
    end
    if opts.overFrame and opts.overFrame:IsShown() then
        if not ShowCatalogOverFrame(catalogFrame, opts.overFrame) then
            -- overFrame sits above any strata the catalog can safely use:
            -- close it (as Blizzard does when you open a quest from the
            -- map), or the catalog would be hidden behind it.
            HideUIPanel(opts.overFrame)
        end
    end
    if NS.UI.CloseAlertsManager then NS.UI.CloseAlertsManager() end
    if NS.UI.CloseCollectionsManager then NS.UI.CloseCollectionsManager() end
    if opts.itemSet and NS.UI.ApplyItemSetFilter then
        NS.UI.ApplyItemSetFilter(opts.itemSet, opts.label or "Vendor")
    end
    if opts.focusItem and NS.UI.CatalogDetail_ShowItem then
        NS.UI.CatalogDetail_ShowItem(opts.focusItem)
    end
end

-------------------------------------------------------------------------------
-- OpenCatalogForZone: open catalog pre-filtered to a specific zone
-------------------------------------------------------------------------------
function NS.UI.OpenCatalogForZone(zoneName)
    if not catalogFrame then return end
    -- Add the zone to existing filters (only if it exists in the filter bar)
    if zoneName and filterWidgets.zones[zoneName] then
        filterWidgets.zones[zoneName].check:SetChecked(true)
        -- Update the expansion parent check state
        for _, gData in pairs(filterWidgets.expansions) do
            if gData.childKeys then
                for _, cKey in ipairs(gData.childKeys) do
                    if cKey == zoneName then
                        UpdateParentCheckState(gData, gData.childKeys, filterWidgets.zones)
                        break
                    end
                end
            end
        end
        -- Show the catalog
        if not catalogFrame:IsShown() then
            catalogFrame:Show()
        end
        -- Refresh ownership before applying filters so data is fresh
        if NS.UI.RefreshOwnershipCache then
            NS.UI.RefreshOwnershipCache()
        end
        -- Set the zone filter (additive — calls ApplyFilters internally)
        NS.UI.CatalogGrid_ToggleZone(zoneName, true)
    else
        -- Zone not in catalog — just open normally
        if not catalogFrame:IsShown() then
            catalogFrame:Show()
        end
        if NS.UI.RefreshOwnershipCache then
            NS.UI.RefreshOwnershipCache()
        end
        if NS.UI.CatalogGrid_ApplyFilters then
            NS.UI.CatalogGrid_ApplyFilters()
        end
    end
    if NS.UI.RefreshDetailPanel then
        NS.UI.RefreshDetailPanel()
    end
end
