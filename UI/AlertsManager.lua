-------------------------------------------------------------------------------
-- HearthAndSeek: AlertsManager.lua
--
-- Full-area overlay for creating, renaming, enabling, and deleting zone alerts
-- (Core/Alerts.lua). Opened by the bell icon in the title bar. Mirrors the
-- Collections manager's overlay / row-pool / manual-scroll pattern.
--
-- Each row: an enable checkbox, the alert name (inline rename), a short summary
-- of its filter combination, and Rename / Delete. Clicking a row expands its
-- filter editor (added in a later step). An empty filter set means "all items",
-- so a freshly-created alert already notifies for every uncollected item in a
-- zone until narrowed.
--
-- Public API:
--   NS.UI.OpenAlertsManager()
--   NS.UI.CloseAlertsManager()
--   NS.UI.RefreshAlertsManager()
-------------------------------------------------------------------------------
local _, NS = ...
NS.UI = NS.UI or {}

local managerFrame = nil
local detailFiller = nil
local rowPool      = {}
local emptyText    = nil
local capText      = nil
local listFrame    = nil
local scrollChild  = nil
local scrollBar    = nil
local scrollBarUpdating = false
local scrollOffset = 0
local newBtn       = nil

-- Filter editor (covers the list area while editing one alert's filters)
local editorFrame        = nil
local editorListFrame    = nil
local editorScrollChild  = nil
local editorScrollBar    = nil
local editorScrollOffset = 0
local editorScrollUpdating = false
local editorTitle        = nil
local cellPool           = {}   -- pooled { check, label } checkbox cells
local sectionTitlePool   = {}
local sectionsCache      = nil
local currentEditAlert   = nil

-------------------------------------------------------------------------------
-- Layout / theme
-------------------------------------------------------------------------------
local ROW_H        = 34
local ROW_GAP      = 3
local LIST_PAD_TOP = 12
local SIDE_PAD     = 16

local COL_CHECK_X    = 12
local COL_NAME_X     = 74    -- leaves room for the "Enabled" column header
local COL_NAME_W     = 190
local COL_SUMMARY_X  = 274
local COL_EDIT_W     = 70
local COL_DELETE_W   = 82
local RIGHT_PAD      = 10

local COL_HEADER  = { 1.00, 0.82, 0.00 }
local COL_NAME    = { 1.00, 0.95, 0.85 }
local COL_SUMMARY = { 0.55, 0.60, 0.68 }
local COL_HINT    = { 0.45, 0.45, 0.50 }
local COL_DANGER  = { 0.95, 0.35, 0.35 }

-------------------------------------------------------------------------------
-- Helpers
-------------------------------------------------------------------------------
local function findCatalogFrame()
    return _G["HearthAndSeekCatalogFrame"]
end

-- Hide the catalog grid/count/progress while the manager is open (mirrors the
-- Collections manager); the detail panel + separator stay visible.
local function showCatalogContent(show)
    local cf = findCatalogFrame()
    if not cf then return end
    local f = show and "Show" or "Hide"
    if cf._grid        then cf._grid[f](cf._grid)               end
    if cf._countText   then cf._countText[f](cf._countText)     end
    if cf._progressBar then cf._progressBar[f](cf._progressBar) end
    if NS.UI.SetFilterBarButtonsShown then
        NS.UI.SetFilterBarButtonsShown(show)
    end
    if detailFiller then
        if show then detailFiller:Hide() else detailFiller:Show() end
    end
end

local function countSet(t)
    local n = 0
    if type(t) == "table" then for _ in pairs(t) do n = n + 1 end end
    return n
end

-- Summary of an alert's filter combination: total number of individually
-- selected filter values across every dimension (not which ones).
local function filterSummary(filters)
    if type(filters) ~= "table" then return "All items" end
    local n = countSet(filters.sources) + countSet(filters.professions)
        + countSet(filters.categories) + countSet(filters.themes)
        + countSet(filters.qualities) + countSet(filters.factions)
    if filters.onlyFavorites then n = n + 1 end
    if filters.recentlyAdded then n = n + 1 end
    for k, v in pairs(filters) do
        if v and type(k) == "string" and k:sub(1, 8) == "userCol_" then n = n + 1 end
    end
    if n == 0 then
        -- No filters selected: an alert like this can't be enabled or fire.
        -- (WoW fonts don't render the ⚠ emoji, so use the warning-icon atlas.)
        return "|A:services-icon-warning:14:14|a |cffff9020No filters selected|r"
    end
    return (n == 1) and "1 filter" or (n .. " filters")
end

local function failureMessage(reason)
    local A = NS.Alerts
    if reason == A.ERR_EMPTY then
        return "Name can't be empty."
    elseif reason == A.ERR_RESERVED then
        return "Names can't start with '_'."
    elseif reason == A.ERR_BAD_CHAR then
        return "Names can't contain '|'."
    elseif reason == A.ERR_TOO_LONG then
        return "Name is too long (max " .. A.MAX_NAME_LEN .. ")."
    elseif reason == A.ERR_DUPLICATE then
        return "An alert with that name already exists."
    elseif reason == A.ERR_AT_CAP then
        return "You've reached the limit of " .. A.MAX_COUNT .. " alerts."
    end
    return "Couldn't update alert."
end

local function flashError(text)
    if NS.Utils and NS.Utils.PrintMessage then
        NS.Utils.PrintMessage("|cffff5555" .. text .. "|r")
    end
end

local Refresh        -- forward
local relayoutRows   -- forward
local openEditor     -- forward (defined with the filter editor below)

-------------------------------------------------------------------------------
-- Row inline rename
-------------------------------------------------------------------------------
local function startEdit(row)
    if row._isEditing then return end
    row._isEditing = true
    row.editBox:SetText(row._name)
    row.editBox:Show()
    row.editBox:SetFocus()
    row.editBox:HighlightText()
    row.okBtn:Show()
    row.cancelBtn:Show()
    row.nameLabel:Hide()
    row.summaryLabel:Hide()
    row.filtersBtn:Hide()
    row.editBtn:Hide()
    row.deleteBtn:Hide()
end

local function cancelEdit(row)
    row._isEditing = false
    row.editBox:Hide()
    row.editBox:ClearFocus()
    row.okBtn:Hide()
    row.cancelBtn:Hide()
    row.nameLabel:Show()
    row.summaryLabel:Show()
    row.filtersBtn:Show()
    row.editBtn:Show()
    row.deleteBtn:Show()
    -- Cancelling the initial rename of a just-created alert means "don't create
    -- it" — remove the throwaway alert entirely.
    if row._isNew then
        row._isNew = false
        local name = row._name
        if name and NS.Alerts.Exists(name) then NS.Alerts.Delete(name) end
        Refresh()
    end
end

local function commitEdit(row)
    local newName = row.editBox:GetText() or ""
    row._isNew = false          -- confirmed; no longer a throwaway new alert
    cancelEdit(row)
    if newName == row._name then return end
    local ok, reason = NS.Alerts.Rename(row._name, newName)
    if not ok then
        flashError(failureMessage(reason))
    end
    Refresh()
end

local function disarmDelete(row)
    row._deleteArmed = false
    row.deleteBtn:SetText("Delete")
end

local function armDelete(row)
    row._deleteArmed = true
    row.deleteBtn:SetText("Confirm?")
    C_Timer.After(3, function()
        if row and row._deleteArmed then disarmDelete(row) end
    end)
end

-------------------------------------------------------------------------------
-- Row construction
-------------------------------------------------------------------------------
local function buildRow(parent)
    local row = CreateFrame("Frame", nil, parent, "BackdropTemplate")
    row:SetHeight(ROW_H)
    row:SetBackdrop({ bgFile = "Interface\\Buttons\\WHITE8X8" })
    row:SetBackdropColor(0.10, 0.10, 0.12, 0.6)
    row:EnableMouse(true)
    row:SetScript("OnEnter", function() row:SetBackdropColor(0.14, 0.14, 0.18, 0.7) end)
    row:SetScript("OnLeave", function() row:SetBackdropColor(0.10, 0.10, 0.12, 0.6) end)
    -- Click anywhere on the row (except the child buttons) to edit its filters.
    row:SetScript("OnMouseUp", function(_, mouseBtn)
        if mouseBtn ~= "LeftButton" or row._isEditing then return end
        if openEditor and row._name then openEditor(row._name) end
    end)

    -- Enable checkbox
    row.enableCheck = CreateFrame("CheckButton", nil, row, "UICheckButtonTemplate")
    row.enableCheck:SetSize(24, 24)
    row.enableCheck:SetPoint("LEFT", row, "LEFT", COL_CHECK_X, 0)
    local NO_FILTERS_TIP = "At least 1 filter must be enabled for this alert."
    local function showEnableTooltip(self)
        GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
        if not row._hasFilters then
            GameTooltip:SetText(NO_FILTERS_TIP, 1, 0.82, 0, 1, true)
        else
            GameTooltip:SetText(self:GetChecked() and "Disable this alert"
                                                   or "Enable this alert")
        end
        GameTooltip:Show()
    end
    row.enableCheck:SetScript("OnClick", function(self)
        local name = row._name
        -- Guard: a filter-less alert can't be enabled (the box is also disabled,
        -- so this is belt-and-suspenders).
        if not row._hasFilters then
            self:SetChecked(false)
            if GameTooltip:IsOwned(self) then showEnableTooltip(self) end
            return
        end
        if name and NS.Alerts.Exists(name) then
            NS.Alerts.SetEnabled(name, self:GetChecked() and true or false)
        end
        if GameTooltip:IsOwned(self) then showEnableTooltip(self) end
    end)
    row.enableCheck:SetScript("OnEnter", showEnableTooltip)
    row.enableCheck:SetScript("OnLeave", function() GameTooltip:Hide() end)

    -- Name label + inline rename widgets
    row.nameLabel = row:CreateFontString(nil, "OVERLAY", "HearthAndSeek_Normal")
    row.nameLabel:SetPoint("LEFT", row, "LEFT", COL_NAME_X, 0)
    row.nameLabel:SetWidth(COL_NAME_W)
    row.nameLabel:SetJustifyH("LEFT")
    row.nameLabel:SetWordWrap(false)
    row.nameLabel:SetTextColor(unpack(COL_NAME))

    row.editBox = CreateFrame("EditBox", nil, row, "InputBoxTemplate")
    row.editBox:SetPoint("LEFT", row, "LEFT", COL_NAME_X + 6, 0)
    row.editBox:SetWidth(COL_NAME_W)
    row.editBox:SetHeight(20)
    row.editBox:SetAutoFocus(false)
    row.editBox:SetMaxLetters(NS.Alerts.MAX_NAME_LEN)
    row.editBox:SetFontObject("HearthAndSeek_Highlight")
    row.editBox:Hide()
    row.editBox:SetScript("OnEnterPressed", function() commitEdit(row) end)
    row.editBox:SetScript("OnEscapePressed", function() cancelEdit(row) end)

    -- Filter summary
    row.summaryLabel = row:CreateFontString(nil, "OVERLAY", "HearthAndSeek_NormalSmall")
    row.summaryLabel:SetPoint("LEFT", row, "LEFT", COL_SUMMARY_X, 0)
    row.summaryLabel:SetJustifyH("LEFT")
    row.summaryLabel:SetTextColor(unpack(COL_SUMMARY))

    -- Delete + Rename anchored right
    row.deleteBtn = CreateFrame("Button", nil, row, "UIPanelButtonTemplate")
    row.deleteBtn:SetSize(COL_DELETE_W, 22)
    row.deleteBtn:SetPoint("RIGHT", row, "RIGHT", -RIGHT_PAD, 0)
    row.deleteBtn:SetText("Delete")
    row.deleteBtn:SetScript("OnClick", function()
        if not row._deleteArmed then
            armDelete(row)
            return
        end
        local name = row._name
        disarmDelete(row)
        local ok, reason = NS.Alerts.Delete(name)
        if not ok then flashError(failureMessage(reason)) end
        Refresh()
    end)

    row.editBtn = CreateFrame("Button", nil, row, "UIPanelButtonTemplate")
    row.editBtn:SetSize(COL_DELETE_W, 22)
    row.editBtn:SetPoint("RIGHT", row.deleteBtn, "LEFT", -6, 0)
    row.editBtn:SetText("Rename")
    row.editBtn:SetScript("OnClick", function() startEdit(row) end)

    -- Edit (filters): same as clicking the row — opens this alert's editor.
    -- Uniform width with Rename / Delete.
    row.filtersBtn = CreateFrame("Button", nil, row, "UIPanelButtonTemplate")
    row.filtersBtn:SetSize(COL_DELETE_W, 22)
    row.filtersBtn:SetPoint("RIGHT", row.editBtn, "LEFT", -6, 0)
    row.filtersBtn:SetText("Edit")
    row.filtersBtn:SetScript("OnClick", function()
        if openEditor and row._name then openEditor(row._name) end
    end)

    row.cancelBtn = CreateFrame("Button", nil, row, "UIPanelButtonTemplate")
    row.cancelBtn:SetSize(COL_DELETE_W, 22)
    row.cancelBtn:SetPoint("RIGHT", row, "RIGHT", -RIGHT_PAD, 0)
    row.cancelBtn:SetText("Cancel")
    row.cancelBtn:Hide()
    row.cancelBtn:SetScript("OnClick", function() cancelEdit(row) end)

    row.okBtn = CreateFrame("Button", nil, row, "UIPanelButtonTemplate")
    row.okBtn:SetSize(COL_EDIT_W, 22)
    row.okBtn:SetPoint("RIGHT", row.cancelBtn, "LEFT", -6, 0)
    row.okBtn:SetText("OK")
    row.okBtn:Hide()
    row.okBtn:SetScript("OnClick", function() commitEdit(row) end)

    return row
end

local function getRow(idx, parent)
    local row = rowPool[idx]
    if not row then
        row = buildRow(parent)
        rowPool[idx] = row
    end
    return row
end

relayoutRows = function()
    local total = NS.Alerts.List and #NS.Alerts.List() or 0
    local yOffset = -LIST_PAD_TOP
    for i = 1, total do
        local row = rowPool[i]
        if row then
            row:ClearAllPoints()
            row:SetPoint("TOPLEFT",  scrollChild, "TOPLEFT",  0, yOffset)
            row:SetPoint("TOPRIGHT", scrollChild, "TOPRIGHT", 0, yOffset)
            yOffset = yOffset - ROW_H - ROW_GAP
        end
    end
    return yOffset
end

-------------------------------------------------------------------------------
-- Refresh
-------------------------------------------------------------------------------
Refresh = function()
    if not managerFrame then return end
    local names = NS.Alerts.List()
    local total = #names
    local cap   = NS.Alerts.MAX_COUNT

    for i = 1, math.max(total, #rowPool) do
        local row = rowPool[i]
        if i <= total then
            row = row or getRow(i, scrollChild)
            local name = names[i]
            row._name = name
            row._isEditing = false
            row._deleteArmed = false
            row._isNew = false
            row.editBox:Hide()
            row.okBtn:Hide()
            row.cancelBtn:Hide()
            row.nameLabel:SetText(name)
            row.nameLabel:Show()
            row.summaryLabel:SetText(filterSummary(NS.Alerts.GetFilters(name)))
            row.summaryLabel:Show()
            row.filtersBtn:Show()
            row.editBtn:Show()
            row.deleteBtn:Show()
            row.deleteBtn:SetText("Delete")
            -- A filter-less alert can't be enabled. Keep the box mouse-enabled
            -- (a SetEnabled(false) checkbox doesn't reliably fire OnEnter, so its
            -- explainer tooltip would never show); instead grey it via alpha and
            -- refuse the toggle in the OnClick guard.
            local hasF = NS.Alerts.HasFilters(name)
            row._hasFilters = hasF
            row.enableCheck:SetAlpha(hasF and 1 or 0.45)
            row.enableCheck:SetChecked(hasF and NS.Alerts.IsEnabled(name))
            row:ClearAllPoints()
            row:Show()
        elseif row then
            -- Clear edit state on pooled rows scrolled out of the list too, so a
            -- hidden row can never retain a stale _isNew (which cancelEdit would
            -- act on) or keep editbox focus.
            row._isNew = false
            row._isEditing = false
            row.editBox:ClearFocus()
            row:Hide()
        end
    end

    local lastYOffset = relayoutRows()
    local contentH = math.max(1, math.abs(lastYOffset) + LIST_PAD_TOP)
    scrollChild:SetHeight(contentH)
    local viewportH = listFrame:GetHeight()
    local maxScroll = math.max(0, contentH - viewportH)
    if scrollOffset > maxScroll then scrollOffset = maxScroll end
    if listFrame._applyScroll then listFrame._applyScroll() end
    if scrollBar then
        scrollBarUpdating = true
        scrollBar:SetMinMaxValues(0, maxScroll)
        scrollBar:SetValue(scrollOffset)
        scrollBarUpdating = false
        if maxScroll > 0 then scrollBar:Show() else scrollBar:Hide() end
    end

    if total == 0 then emptyText:Show() else emptyText:Hide() end

    capText:SetText(total .. " / " .. cap .. " alerts")
    if total >= cap then
        capText:SetTextColor(unpack(COL_DANGER))
        newBtn:Disable()
    else
        capText:SetTextColor(unpack(COL_HINT))
        newBtn:Enable()
    end
end

-------------------------------------------------------------------------------
-- New Alert
-------------------------------------------------------------------------------
local function createNewAlert()
    local i = 1
    local base = "Alert "
    while NS.Alerts.Exists(base .. i) do i = i + 1 end
    local name = base .. i
    local ok, reason = NS.Alerts.Create(name)
    if not ok then
        flashError(failureMessage(reason))
        return
    end
    Refresh()
    local list = NS.Alerts.List()
    for idx, n in ipairs(list) do
        if n == name then
            local row = rowPool[idx]
            if row then
                startEdit(row)
                row._isNew = true   -- Cancel/Escape now removes this alert
            end
            return
        end
    end
end

-------------------------------------------------------------------------------
-- Build (lazy, once)
-------------------------------------------------------------------------------
local function build()
    local cf = findCatalogFrame()
    if not cf then return end
    local CatSizing = NS.CatalogSizing or { FilterBarHeight = 32 }

    managerFrame = CreateFrame("Frame", nil, cf, "BackdropTemplate")
    managerFrame:SetPoint("TOPLEFT", cf, "TOPLEFT", 1, -(43 + CatSizing.FilterBarHeight))
    if cf._detail then
        managerFrame:SetPoint("RIGHT", cf._detail, "LEFT", -1, 0)
    else
        managerFrame:SetPoint("RIGHT", cf, "RIGHT", -1, 0)
    end
    managerFrame:SetPoint("BOTTOM", cf, "BOTTOM", 0, 1)
    managerFrame:SetBackdrop({ bgFile = "Interface\\Buttons\\WHITE8X8" })
    managerFrame:SetBackdropColor(0.05, 0.05, 0.07, 1)
    managerFrame:Hide()

    if cf._detail then
        detailFiller = cf:CreateTexture(nil, "ARTWORK")
        detailFiller:SetColorTexture(0.05, 0.05, 0.07, 1)
        detailFiller:SetPoint("TOPLEFT",     cf._detail, "BOTTOMLEFT",  0, 0)
        detailFiller:SetPoint("BOTTOMRIGHT", cf,         "BOTTOMRIGHT", -1, 1)
        detailFiller:Hide()
    end

    -- Header
    local header = CreateFrame("Frame", nil, managerFrame)
    header:SetHeight(40)
    header:SetPoint("TOPLEFT", managerFrame, "TOPLEFT", 0, 0)
    header:SetPoint("TOPRIGHT", managerFrame, "TOPRIGHT", 0, 0)

    local title = header:CreateFontString(nil, "OVERLAY", "HearthAndSeek_NormalLarge")
    title:SetPoint("LEFT", header, "LEFT", SIDE_PAD, 0)
    title:SetText("Manage Alerts")
    title:SetTextColor(unpack(COL_HEADER))

    local doneBtn = CreateFrame("Button", nil, header, "UIPanelButtonTemplate")
    doneBtn:SetSize(80, 24)
    doneBtn:SetPoint("RIGHT", header, "RIGHT", -SIDE_PAD, 0)
    doneBtn:SetText("Done")
    doneBtn:SetScript("OnClick", NS.UI.CloseAlertsManager)

    local sep = managerFrame:CreateTexture(nil, "ARTWORK")
    sep:SetHeight(1)
    sep:SetPoint("TOPLEFT", header, "BOTTOMLEFT", SIDE_PAD, -2)
    sep:SetPoint("TOPRIGHT", header, "BOTTOMRIGHT", -SIDE_PAD, -2)
    sep:SetColorTexture(0.25, 0.20, 0.10, 0.9)

    -- Intro hint (larger + brighter than a dim footnote — it explains the feature)
    local hint = managerFrame:CreateFontString(nil, "OVERLAY", "HearthAndSeek_Normal")
    hint:SetPoint("TOPLEFT", header, "BOTTOMLEFT", SIDE_PAD, -12)
    hint:SetPoint("TOPRIGHT", header, "BOTTOMRIGHT", -SIDE_PAD, -12)
    hint:SetJustifyH("LEFT")
    hint:SetWordWrap(true)
    hint:SetText("Get a chat notification when you enter a zone with uncollected items matching an alert. Click an alert to choose which items it watches for.")
    hint:SetTextColor(0.82, 0.85, 0.92)

    -- New Alert
    newBtn = CreateFrame("Button", nil, managerFrame, "UIPanelButtonTemplate")
    newBtn:SetSize(120, 24)
    newBtn:SetPoint("TOPLEFT", hint, "BOTTOMLEFT", 0, -14)
    newBtn:SetText("New Alert")
    newBtn:SetScript("OnClick", createNewAlert)

    -- Column headers (sit in the gap above the list)
    local function columnHeader(x, text)
        local fs = managerFrame:CreateFontString(nil, "OVERLAY", "HearthAndSeek_NormalSmall")
        fs:SetPoint("TOPLEFT", newBtn, "BOTTOMLEFT", x, -16)
        fs:SetText("|cff888888" .. text .. "|r")
        return fs
    end
    columnHeader(COL_CHECK_X - 2, "Enabled")
    columnHeader(COL_NAME_X, "Alert")
    columnHeader(COL_SUMMARY_X, "Filters")

    -- List viewport
    listFrame = CreateFrame("Frame", nil, managerFrame)
    listFrame:SetPoint("TOPLEFT", newBtn, "BOTTOMLEFT", 0, -40)
    listFrame:SetPoint("RIGHT", managerFrame, "RIGHT", -SIDE_PAD - 10, 0)
    listFrame:SetPoint("BOTTOM", managerFrame, "BOTTOM", 0, 36)
    listFrame:SetClipsChildren(true)

    scrollChild = CreateFrame("Frame", nil, listFrame)
    scrollChild:SetPoint("TOPLEFT", listFrame, "TOPLEFT", 0, 0)
    scrollChild:SetPoint("RIGHT", listFrame, "RIGHT", 0, 0)
    scrollChild:SetHeight(1)

    local function applyScroll()
        scrollChild:ClearAllPoints()
        scrollChild:SetPoint("TOPLEFT", listFrame, "TOPLEFT", 0, scrollOffset)
        scrollChild:SetPoint("RIGHT", listFrame, "RIGHT", 0, 0)
    end
    listFrame._applyScroll = applyScroll

    scrollBar = CreateFrame("Slider", nil, managerFrame)
    scrollBar:SetWidth(6)
    scrollBar:SetPoint("TOPRIGHT", listFrame, "TOPRIGHT", 8, 0)
    scrollBar:SetPoint("BOTTOMRIGHT", listFrame, "BOTTOMRIGHT", 8, 0)
    scrollBar:SetOrientation("VERTICAL")
    scrollBar:SetMinMaxValues(0, 0)
    scrollBar:SetValue(0)
    scrollBar:SetValueStep(0.001)
    scrollBar:SetObeyStepOnDrag(false)
    local trackBg = scrollBar:CreateTexture(nil, "BACKGROUND")
    trackBg:SetAllPoints()
    trackBg:SetColorTexture(0.15, 0.15, 0.15, 0.5)
    scrollBar:SetThumbTexture("Interface\\Buttons\\WHITE8X8")
    local thumb = scrollBar:GetThumbTexture()
    thumb:SetAtlas("minimal-scrollbar-small-thumb-middle")
    thumb:SetSize(6, 40)
    scrollBar:SetScript("OnValueChanged", function(_, value)
        if scrollBarUpdating then return end
        scrollOffset = value
        applyScroll()
    end)
    scrollBar:Hide()

    listFrame:EnableMouseWheel(true)
    listFrame:SetScript("OnMouseWheel", function(_, delta)
        local maxScroll = math.max(0, scrollChild:GetHeight() - listFrame:GetHeight())
        scrollOffset = math.max(0, math.min(maxScroll, scrollOffset - delta * 30))
        applyScroll()
        if scrollBar:IsShown() then
            scrollBarUpdating = true
            scrollBar:SetValue(scrollOffset)
            scrollBarUpdating = false
        end
    end)

    emptyText = managerFrame:CreateFontString(nil, "OVERLAY", "HearthAndSeek_Normal")
    emptyText:SetPoint("CENTER", listFrame, "CENTER", 0, 0)
    emptyText:SetText("No alerts yet. Click \"New Alert\" to create one.")
    emptyText:SetTextColor(unpack(COL_HINT))
    emptyText:Hide()

    capText = managerFrame:CreateFontString(nil, "OVERLAY", "HearthAndSeek_NormalSmall")
    capText:SetPoint("BOTTOM", managerFrame, "BOTTOM", 0, 12)
    capText:SetTextColor(unpack(COL_HINT))
end

-------------------------------------------------------------------------------
-- Filter editor: a full-parity, data-driven checklist bound to one alert's
-- filters table. Mirrors the catalog sidebar's dimensions (Source, Rarity,
-- Faction, Profession, Aesthetic/Culture themes, and per-category subcategories).
-- Leaving a section's boxes all unchecked = "include everything in it".
-------------------------------------------------------------------------------
local EDITOR_CELL_W = 210
local EDITOR_CELL_H = 24

-- Build the section config once from the catalog lookup tables. Each section
-- has a `store` key (which filters sub-table it writes) and a list of values
-- { id, label, color }. Multiple sections may share a store (themes span two
-- groups; subcategories span one section per category).
local function buildSections()
    if sectionsCache then return sectionsCache end
    local CD = NS.CatalogData or {}
    local S = {}

    local function section(store, title, values)
        S[#S + 1] = { store = store, title = title, values = values }
    end

    -- Source
    local srcVals = {}
    for _, s in ipairs({ "Vendor", "Quest", "Drop", "Treasure", "Profession",
                         "Achievement", "Shop", "Prey", "Other" }) do
        local c = NS.SourceColors and NS.SourceColors[s]
        srcVals[#srcVals + 1] = { id = s, label = s, color = c }
    end
    section("sources", "Source", srcVals)

    -- Category (aggregated to top level, like Source — not per-subcategory).
    if CD.CategoryOrder and CD.CategoryNames then
        local catVals = {}
        for _, cat in ipairs(CD.CategoryOrder) do
            catVals[#catVals + 1] = { id = cat, label = CD.CategoryNames[cat] or ("Category " .. cat) }
        end
        section("categories", "Category", catVals)
    end

    -- Rarity
    local qNames = { [1] = "Common", [2] = "Uncommon", [3] = "Rare", [4] = "Epic" }
    local qVals = {}
    for q = 1, 4 do
        local c = ITEM_QUALITY_COLORS and ITEM_QUALITY_COLORS[q]
        qVals[#qVals + 1] = { id = q, label = qNames[q], color = c and { c.r, c.g, c.b } }
    end
    section("qualities", "Rarity", qVals)

    -- Faction
    section("factions", "Faction", {
        { id = "alliance", label = "Alliance", color = { 0.35, 0.55, 0.95 } },
        { id = "horde",    label = "Horde",    color = { 0.90, 0.35, 0.35 } },
        { id = "neutral",  label = "Neutral",  color = { 0.95, 0.82, 0.35 } },
    })

    -- Profession
    local profVals = {}
    for _, p in ipairs({ "Alchemy", "Blacksmithing", "Cooking", "Enchanting",
                         "Engineering", "Inscription", "Jewelcrafting",
                         "Leatherworking", "Tailoring" }) do
        profVals[#profVals + 1] = { id = p, label = p }
    end
    section("professions", "Profession", profVals)

    -- Themes: Aesthetic (group 2) + Culture (group 1)
    local function themeVals(groupID)
        local out = {}
        local ids = CD.ThemeGroupThemes and CD.ThemeGroupThemes[groupID]
        if ids then
            for _, tid in ipairs(ids) do
                -- GetThemeColor already returns a {r,g,b} table — don't re-wrap.
                local color = NS.GetThemeColor and NS.GetThemeColor(tid) or nil
                out[#out + 1] = {
                    id = tid,
                    label = (CD.ThemeNames and CD.ThemeNames[tid]) or ("Theme " .. tid),
                    color = color,
                }
            end
        end
        return out
    end
    if CD.ThemeGroupThemes then
        section("themes", "Aesthetic", themeVals(2))
        section("themes", "Culture", themeVals(1))
    end

    sectionsCache = S
    return S
end

-- Pooled checkbox cell (a check + a label). The OnClick reads the currently-
-- edited alert's live filters table and toggles this cell's store/id.
local function getCell(idx)
    local cell = cellPool[idx]
    if cell then return cell end
    cell = {}
    cell.check = CreateFrame("CheckButton", nil, editorScrollChild, "UICheckButtonTemplate")
    cell.check:SetSize(22, 22)
    cell.label = editorScrollChild:CreateFontString(nil, "OVERLAY", "HearthAndSeek_NormalSmall")
    cell.label:SetPoint("LEFT", cell.check, "RIGHT", 1, 0)
    cell.label:SetWidth(EDITOR_CELL_W - 30)
    cell.label:SetJustifyH("LEFT")
    cell.label:SetWordWrap(false)
    cell.check:SetScript("OnClick", function(self)
        local filters = currentEditAlert and NS.Alerts.GetFilters(currentEditAlert)
        if not filters or not cell._store then return end
        filters[cell._store] = filters[cell._store] or {}
        if self:GetChecked() then
            filters[cell._store][cell._id] = true
        else
            filters[cell._store][cell._id] = nil
        end
    end)
    cellPool[idx] = cell
    return cell
end

local function getSectionTitle(idx)
    local t = sectionTitlePool[idx]
    if t then return t end
    t = editorScrollChild:CreateFontString(nil, "OVERLAY", "HearthAndSeek_Normal")
    t:SetTextColor(unpack(COL_HEADER))
    sectionTitlePool[idx] = t
    return t
end

local function populateEditor()
    if not (editorScrollChild and currentEditAlert) then return end
    local filters = NS.Alerts.GetFilters(currentEditAlert) or {}
    local sections = buildSections()

    local width = editorScrollChild:GetWidth()
    if width <= 0 then width = 620 end
    local cols = math.max(1, math.floor(width / EDITOR_CELL_W))

    local cellIdx, titleIdx = 0, 0
    local y = -8
    for _, sec in ipairs(sections) do
        titleIdx = titleIdx + 1
        local title = getSectionTitle(titleIdx)
        title:ClearAllPoints()
        title:SetPoint("TOPLEFT", editorScrollChild, "TOPLEFT", 8, y)
        title:SetText(sec.title)
        title:Show()
        y = y - 22

        local store = filters[sec.store]
        for i, v in ipairs(sec.values) do
            cellIdx = cellIdx + 1
            local cell = getCell(cellIdx)
            cell._store = sec.store
            cell._id = v.id
            cell.check:SetChecked(store and store[v.id] == true)
            cell.label:SetText(v.label or tostring(v.id))
            if v.color then
                cell.label:SetTextColor(v.color[1], v.color[2], v.color[3])
            else
                cell.label:SetTextColor(0.88, 0.88, 0.90)
            end
            local col = (i - 1) % cols
            local rw  = math.floor((i - 1) / cols)
            cell.check:ClearAllPoints()
            cell.check:SetPoint("TOPLEFT", editorScrollChild, "TOPLEFT",
                12 + col * EDITOR_CELL_W, y - rw * EDITOR_CELL_H)
            cell.check:Show()
            cell.label:Show()
        end
        local rows = math.ceil(#sec.values / cols)
        y = y - rows * EDITOR_CELL_H - 12
    end

    for i = cellIdx + 1, #cellPool do
        cellPool[i].check:Hide(); cellPool[i].label:Hide()
    end
    for i = titleIdx + 1, #sectionTitlePool do
        sectionTitlePool[i]:Hide()
    end

    local contentH = math.max(1, -y + 8)
    editorScrollChild:SetHeight(contentH)
    local viewportH = editorListFrame:GetHeight()
    local maxScroll = math.max(0, contentH - viewportH)
    if editorScrollOffset > maxScroll then editorScrollOffset = maxScroll end
    if editorListFrame._applyScroll then editorListFrame._applyScroll() end
    if editorScrollBar then
        editorScrollUpdating = true
        editorScrollBar:SetMinMaxValues(0, maxScroll)
        editorScrollBar:SetValue(editorScrollOffset)
        editorScrollUpdating = false
        if maxScroll > 0 then editorScrollBar:Show() else editorScrollBar:Hide() end
    end
end

local function closeEditor()
    if editorFrame then editorFrame:Hide() end
    currentEditAlert = nil
    if Refresh then Refresh() end   -- summaries may have changed
end

local function buildEditor()
    editorFrame = CreateFrame("Frame", nil, managerFrame, "BackdropTemplate")
    -- Cover the list area (below the manager header) opaquely.
    editorFrame:SetPoint("TOPLEFT", managerFrame, "TOPLEFT", 1, -42)
    editorFrame:SetPoint("BOTTOMRIGHT", managerFrame, "BOTTOMRIGHT", -1, 1)
    editorFrame:SetFrameLevel(managerFrame:GetFrameLevel() + 10)
    editorFrame:EnableMouse(true)
    editorFrame:SetBackdrop({ bgFile = "Interface\\Buttons\\WHITE8X8" })
    editorFrame:SetBackdropColor(0.05, 0.05, 0.07, 1)
    editorFrame:Hide()

    local backBtn = CreateFrame("Button", nil, editorFrame, "UIPanelButtonTemplate")
    backBtn:SetSize(140, 24)
    backBtn:SetPoint("TOPLEFT", editorFrame, "TOPLEFT", SIDE_PAD, -10)
    backBtn:SetText("< Back to Alerts")
    backBtn:SetScript("OnClick", closeEditor)

    editorTitle = editorFrame:CreateFontString(nil, "OVERLAY", "HearthAndSeek_NormalLarge")
    editorTitle:SetPoint("LEFT", backBtn, "RIGHT", 16, 0)
    editorTitle:SetTextColor(unpack(COL_HEADER))

    local instr = editorFrame:CreateFontString(nil, "OVERLAY", "HearthAndSeek_NormalSmall")
    instr:SetPoint("TOPLEFT", backBtn, "BOTTOMLEFT", 0, -10)
    instr:SetPoint("RIGHT", editorFrame, "RIGHT", -SIDE_PAD, 0)
    instr:SetJustifyH("LEFT")
    instr:SetText("Check the items this alert should watch for. An untouched section includes everything in it.")
    instr:SetTextColor(0.62, 0.64, 0.70)

    editorListFrame = CreateFrame("Frame", nil, editorFrame)
    editorListFrame:SetPoint("TOPLEFT", instr, "BOTTOMLEFT", 0, -10)
    editorListFrame:SetPoint("RIGHT", editorFrame, "RIGHT", -SIDE_PAD - 10, 0)
    editorListFrame:SetPoint("BOTTOM", editorFrame, "BOTTOM", 0, 12)
    editorListFrame:SetClipsChildren(true)

    editorScrollChild = CreateFrame("Frame", nil, editorListFrame)
    editorScrollChild:SetPoint("TOPLEFT", editorListFrame, "TOPLEFT", 0, 0)
    editorScrollChild:SetPoint("RIGHT", editorListFrame, "RIGHT", 0, 0)
    editorScrollChild:SetHeight(1)

    local function applyEditorScroll()
        editorScrollChild:ClearAllPoints()
        editorScrollChild:SetPoint("TOPLEFT", editorListFrame, "TOPLEFT", 0, editorScrollOffset)
        editorScrollChild:SetPoint("RIGHT", editorListFrame, "RIGHT", 0, 0)
    end
    editorListFrame._applyScroll = applyEditorScroll

    editorScrollBar = CreateFrame("Slider", nil, editorFrame)
    editorScrollBar:SetWidth(6)
    editorScrollBar:SetPoint("TOPRIGHT", editorListFrame, "TOPRIGHT", 8, 0)
    editorScrollBar:SetPoint("BOTTOMRIGHT", editorListFrame, "BOTTOMRIGHT", 8, 0)
    editorScrollBar:SetOrientation("VERTICAL")
    editorScrollBar:SetMinMaxValues(0, 0)
    editorScrollBar:SetValue(0)
    editorScrollBar:SetValueStep(0.001)
    editorScrollBar:SetObeyStepOnDrag(false)
    local trackBg = editorScrollBar:CreateTexture(nil, "BACKGROUND")
    trackBg:SetAllPoints()
    trackBg:SetColorTexture(0.15, 0.15, 0.15, 0.5)
    editorScrollBar:SetThumbTexture("Interface\\Buttons\\WHITE8X8")
    local thumb = editorScrollBar:GetThumbTexture()
    thumb:SetAtlas("minimal-scrollbar-small-thumb-middle")
    thumb:SetSize(6, 40)
    editorScrollBar:SetScript("OnValueChanged", function(_, value)
        if editorScrollUpdating then return end
        editorScrollOffset = value
        applyEditorScroll()
    end)
    editorScrollBar:Hide()

    editorListFrame:EnableMouseWheel(true)
    editorListFrame:SetScript("OnMouseWheel", function(_, delta)
        local maxScroll = math.max(0, editorScrollChild:GetHeight() - editorListFrame:GetHeight())
        editorScrollOffset = math.max(0, math.min(maxScroll, editorScrollOffset - delta * 30))
        applyEditorScroll()
        if editorScrollBar:IsShown() then
            editorScrollUpdating = true
            editorScrollBar:SetValue(editorScrollOffset)
            editorScrollUpdating = false
        end
    end)
end

openEditor = function(name)
    if not (name and NS.Alerts.Exists(name)) then return end
    if not managerFrame then return end
    if not editorFrame then buildEditor() end
    currentEditAlert = name
    editorScrollOffset = 0
    editorTitle:SetText(name)
    editorFrame:Show()
    populateEditor()
end

-------------------------------------------------------------------------------
-- Public API
-------------------------------------------------------------------------------
function NS.UI.OpenAlertsManager()
    if not managerFrame then build() end
    if not managerFrame then return end
    -- Close the Collections manager if it's open (they share the overlay area).
    if NS.UI.CloseCollectionsManager then NS.UI.CloseCollectionsManager() end
    -- Always open on the list view, not a stale editor.
    if editorFrame then editorFrame:Hide() end
    currentEditAlert = nil
    showCatalogContent(false)
    managerFrame:Show()
    Refresh()
end

function NS.UI.RefreshAlertsManager()
    if managerFrame and managerFrame:IsShown() then Refresh() end
end

function NS.UI.CloseAlertsManager()
    if managerFrame then managerFrame:Hide() end
    showCatalogContent(true)
end

-- Bell click: open if closed, close if already showing.
function NS.UI.ToggleAlertsManager()
    if managerFrame and managerFrame:IsShown() then
        NS.UI.CloseAlertsManager()
    else
        NS.UI.OpenAlertsManager()
    end
end

-- Safety net: reset to the catalog view if the addon frame hides while open.
local function attachCatalogOnHide()
    local cf = findCatalogFrame()
    if not cf or cf._alertsManagerHooked then return end
    cf._alertsManagerHooked = true
    cf:HookScript("OnHide", function()
        if managerFrame and managerFrame:IsShown() then
            managerFrame:Hide()
            showCatalogContent(true)
        end
    end)
end

local f = CreateFrame("Frame")
f:RegisterEvent("PLAYER_LOGIN")
f:SetScript("OnEvent", function(self)
    attachCatalogOnHide()
    self:UnregisterAllEvents()
end)
