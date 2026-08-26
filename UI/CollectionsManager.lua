-------------------------------------------------------------------------------
-- HearthAndSeek: CollectionsManager.lua
--
-- Full-area overlay for creating, renaming, and deleting user collections.
-- Replaces the catalog's grid + detail panel while open; restores them on
-- close. Title bar, filter bar, and footer stay visible.
--
-- Public API:
--   NS.UI.OpenCollectionsManager()   -- "collections" page
--   NS.UI.OpenBlueprintsManager()    -- "blueprints" page (same shared frame)
--   NS.UI.CloseCollectionsManager()  -- hides the shared frame, either mode
--
-- The manager is built lazily on first open. State (selected collection,
-- inline edit) does not persist across opens. The frame is shared between
-- two mode-based pages — "collections" (regular collections) and
-- "blueprints" (Blueprint-imported collections, IsBlueprint) — with
-- per-mode title, button row, and row list (see buildRenderList).
-------------------------------------------------------------------------------
local _, NS = ...
NS.UI = NS.UI or {}

local managerFrame = nil  -- top-level frame, parented to catalogFrame
local detailFiller = nil  -- texture covering the strip below the detail panel
                          -- while the manager is open (progress bar is hidden,
                          -- which would otherwise expose the catalog frame's
                          -- lighter backdrop in that strip)
local rowPool      = {}   -- recycled row frames
local emptyText    = nil
local capText      = nil
local listFrame    = nil  -- clip viewport (fixed bounds inside managerFrame)
local scrollChild  = nil  -- scrolls inside listFrame; rows live here
local scrollBar    = nil  -- Slider widget (matches main grid's scroll bar)
local scrollBarUpdating = false  -- guard against OnValueChanged feedback
local scrollOffset = 0
local newBtn       = nil  -- "New Collection" (collections mode only)
local importBtn    = nil  -- "Import H&S Collection" (collections mode only)
local blueprintBtn = nil  -- "Import Blueprint" (blueprints mode only)
local titleText    = nil  -- page title FontString, swapped per mode

-- Page mode: "collections" | "blueprints". The shared frame renders only
-- the active mode's collections (buildRenderList filters on IsBlueprint);
-- applyModeChrome swaps the title + button row when the mode changes.
local managerMode  = "collections"

-------------------------------------------------------------------------------
-- Layout constants
-------------------------------------------------------------------------------
local ROW_H        = 30
local ROW_GAP      = 2
local LIST_PAD_TOP = 12
local SIDE_PAD     = 16

-- Row layout — expand indicator + name + count + expand hint packed on the
-- LEFT; the action cluster (reset · swatch · Rename · Export · Delete)
-- anchored to the RIGHT edge of the row. At the minimum frame width
-- (1100px frame − 330px detail panel − paddings) rows are ~725px wide and
-- the action cluster occupies the rightmost ~322px, i.e. starts at ~403px
-- from the row's left edge — the fixed columns below all end before that,
-- and the expand hint is right-anchored to the cluster so it can never
-- overlap it (it clips instead; see buildRow).
local COL_ICON_X      = 10    -- plus/minus expand indicator (16x16)
local COL_NAME_X      = 34    -- shifted right to clear the indicator
local COL_NAME_W      = 150
local COL_COUNT_X     = 192
local COL_COUNT_W     = 200   -- room for "107 items · 107 missing" untruncated
                              -- (the old "click to Expand" hint span is free now)
local COL_EDIT_W      = 70    -- OK button width (rename mode)
local COL_SWATCH_W    = 22
local COL_ACTION_W    = 82    -- shared width for Rename / Export / Delete / Cancel (fits "Confirm?")
local RIGHT_PAD       = 10

-- Sub-grid uses the same item-button template as the main catalog
-- grid (HearthAndSeekCatalogItemTemplate) so rendering — atlas card,
-- hover overlay, collected check, favorite star, model preview, 3D
-- ModelScene fallback — matches exactly. Buttons are smaller so more
-- items fit per row in the manager view.
-- Sub-grid icon sizing. SUBGRID_BASE_BTN is the default (1x multiplier);
-- the live size is read from NS.db.settings.managerIconSizeMultiplier on
-- each populate so the manager-page slider can update it on the fly.
-- 110 matches the main catalog grid's GridItemSize (CatalogSizing) so
-- overlay scale ratios (Collected check, FavoriteStar) stay correct.
local SUBGRID_BASE_BTN = 64
local SUBGRID_GAP      = 4
local SUBGRID_REF_SIZE = 110
local function getSubGridBtnSize()
    local mult = (NS.db and NS.db.settings and NS.db.settings.managerIconSizeMultiplier) or 1.0
    return math.floor(SUBGRID_BASE_BTN * mult)
end

-- Color palette (matches the rest of the addon's dark theme)
local COL_HEADER   = { 1.00, 0.82, 0.00 }    -- gold (titles)
local COL_NAME     = { 1.00, 0.95, 0.85 }    -- ivory (collection names)
local COL_COUNT    = { 0.55, 0.55, 0.55 }    -- gray (item counts)
local COL_HINT     = { 0.45, 0.45, 0.50 }    -- dim gray (hints)
local COL_DANGER   = { 0.95, 0.35, 0.35 }    -- red (delete hint text)
local COL_MISSING  = "ffff9060"              -- soft orange (missing-item fragment, |c markup incl. alpha)

-------------------------------------------------------------------------------
-- Helpers
-------------------------------------------------------------------------------

local function findCatalogFrame()
    return _G["HearthAndSeekCatalogFrame"]
end

-- The detail panel and grid|detail separator stay visible while the
-- manager is open, so clicking an item in a collection's sub-grid
-- shows its info on the right just like in the catalog. The main
-- grid + count text + top filter bar + bottom progress bar are
-- hidden — the filter bar and progress bar don't apply to the
-- manager view, and showing them would clutter what is otherwise
-- a focused list of named collections.
local function showCatalogContent(show)
    local cf = findCatalogFrame()
    if not cf then return end
    local f = show and "Show" or "Hide"
    if cf._grid        then cf._grid[f](cf._grid)               end
    if cf._countText   then cf._countText[f](cf._countText)     end
    if cf._progressBar then cf._progressBar[f](cf._progressBar) end
    -- Filter bar: keep the stone-textured background visible at all
    -- times for visual continuity; only the buttons go away.
    if NS.UI.SetFilterBarButtonsShown then
        NS.UI.SetFilterBarButtonsShown(show)
    end
    -- detailFiller's visibility is the inverse of the catalog's: shown
    -- when the catalog chrome is hidden (manager view), hidden otherwise.
    if detailFiller then
        if show then detailFiller:Hide() else detailFiller:Show() end
    end
end

-- True iff this row's collection currently has at least one item. Used
-- to gate the "click to show items" hint, the row's expand-on-click
-- behaviour, and a couple of display fall-throughs. Centralised so the
-- "is the row interactive?" rule lives in one place.
local function rowHasItems(row)
    return row and row._name and NS.Collections.Count(row._name) > 0
end

local function failureMessage(reason)
    if reason == NS.Collections.ERR_EMPTY then
        return "Name can't be empty."
    elseif reason == NS.Collections.ERR_RESERVED then
        return "Names can't start with '_'."
    elseif reason == NS.Collections.ERR_TOO_LONG then
        return "Name is too long (max " .. NS.Collections.MAX_NAME_LEN .. ")."
    elseif reason == NS.Collections.ERR_DUPLICATE then
        return "A collection with that name already exists."
    elseif reason == NS.Collections.ERR_AT_CAP then
        return "You've reached the limit of " .. NS.Collections.MAX_COUNT
            .. " collections."
    end
    return "Couldn't update collection."
end

-------------------------------------------------------------------------------
-- Row construction
--
-- Each row holds:
--   • Name label (inline edit via Rename)
--   • Item count + "click to show items" expand hint
--   • Reset-color button + color swatch
--   • Rename button (inline edit)
--   • Export button (share code; hidden when the collection is empty)
--   • Delete button — two-step (arm → confirm) within 3 seconds
-------------------------------------------------------------------------------
local function flashError(text)
    if NS.Utils and NS.Utils.PrintMessage then
        NS.Utils.PrintMessage("|cffff5555" .. text .. "|r")
    end
end

local Refresh        -- forward declare
local relayoutRows   -- forward declare

-- Notify the Collections filter dropdown that the user-collection set
-- changed so it rebuilds checkboxes + recomputes counts. Defensive nil
-- check since the dropdown is built lazily and may not exist yet.
local function notifyDropdown()
    if NS.UI and NS.UI.RefreshCollectionsDropdown then
        NS.UI.RefreshCollectionsDropdown()
    end
end

-- Forward declaration so buildSubGridButton can hook the template
-- click without ordering issues.
local applySubGridSelection

-- Build a single decor item button using the same template as the
-- main grid. The template's OnLoad wires tooltip, click, hover,
-- model-preview, etc. — all we do is set size and rescale the
-- overlays (Collected check + Favorite star use main-grid metrics
-- by default and end up oversized on a smaller button).
-- Resize a sub-grid button + its overlays to the given pixel size.
-- Called once at build time and again from populateSubGrid every time
-- the size changes via the slider.
local function resizeSubGridButton(btn, btnSize)
    btn:SetSize(btnSize, btnSize)
    local scale = btnSize / SUBGRID_REF_SIZE  -- ratio vs main grid
    if btn.Collected then
        btn.Collected:SetSize(20 * scale, 20 * scale)
        btn.Collected:ClearAllPoints()
        btn.Collected:SetPoint("BOTTOMRIGHT", -3, 3)
    end
    if btn.FavoriteStar then
        btn.FavoriteStar:SetSize(16 * scale, 16 * scale)
        btn.FavoriteStar:ClearAllPoints()
        btn.FavoriteStar:SetPoint("TOPLEFT", 4, -4)
    end
    if btn.Icon then
        btn.Icon:ClearAllPoints()
        btn.Icon:SetPoint("TOPLEFT", 4, -4)
        btn.Icon:SetPoint("BOTTOMRIGHT", -4, 4)
    end
end

local function buildSubGridButton(parent)
    local btn = CreateFrame("Button", nil, parent, "HearthAndSeekCatalogItemTemplate")
    -- After the template's OnClick fires (which calls
    -- CatalogDetail_ShowItem and updates NS.UI._currentDetailItem),
    -- repaint every sub-grid button so the new selection highlight
    -- (golden tinted SlotBg) shows on the clicked item just like in
    -- the main catalog grid.
    btn:HookScript("OnClick", function(_, mouseBtn)
        if mouseBtn == "LeftButton" and not IsControlKeyDown()
                and not IsShiftKeyDown() then
            if applySubGridSelection then applySubGridSelection() end
        end
    end)
    resizeSubGridButton(btn, getSubGridBtnSize())
    return btn
end

local function populateSubGrid(row, name)
    if not row.subGrid then return end
    -- Hide previously-bound item buttons
    for _, b in ipairs(row.subGrid._buttons) do
        b.itemData = nil
        b:Hide()
    end

    local set = NS.Collections._db and NS.Collections._db[name]
    local ids = {}
    if set then
        for id in pairs(set) do
            if type(id) == "number" then ids[#ids + 1] = id end
        end
        table.sort(ids)
    end

    -- Compute current pixel size + how many cols fit. Sub-grid width
    -- comes from its anchors (parent row width minus 24); recomputing
    -- per-call lets the slider grow icons without overflowing.
    local btnSize = getSubGridBtnSize()
    local subGridWidth = row.subGrid:GetWidth()
    if subGridWidth <= 0 then subGridWidth = 540 end
    local cols = math.max(1, math.floor((subGridWidth + SUBGRID_GAP) / (btnSize + SUBGRID_GAP)))

    local items = NS.CatalogData and NS.CatalogData.Items or {}
    for i, id in ipairs(ids) do
        local b = row.subGrid._buttons[i]
        if not b then
            b = buildSubGridButton(row.subGrid)
            row.subGrid._buttons[i] = b
        end
        -- Resize on every populate — slider drags can change btnSize
        -- between renders, and pooled buttons may have been created at
        -- a different size on a previous open.
        resizeSubGridButton(b, btnSize)
        local item = items[id]
        if item then
            b.itemData = item
            -- Use the shared catalog renderer so paintings (3D model
            -- only) and other special-case items show correctly.
            if NS.UI.RenderCatalogItemIcon then
                NS.UI.RenderCatalogItemIcon(b, item)
            elseif b.Icon and item.iconTexture then
                b.Icon:SetTexture(item.iconTexture)
            end
            local col = (i - 1) % cols
            local r   = math.floor((i - 1) / cols)
            b:ClearAllPoints()
            b:SetPoint("TOPLEFT", row.subGrid, "TOPLEFT",
                col * (btnSize + SUBGRID_GAP),
                -r * (btnSize + SUBGRID_GAP))
            b:Show()
        end
    end

    local rows = math.max(1, math.ceil(#ids / cols))
    row.subGrid:SetHeight(rows * btnSize + (rows - 1) * SUBGRID_GAP + 6)

    -- After binding items, paint the selection highlight to match
    -- the main grid's behaviour (golden tinted card on the currently
    -- selected detail item).
    if applySubGridSelection then applySubGridSelection() end
end

-- Mirror the main grid's selection styling onto every visible sub-
-- grid item button. Called from populateSubGrid (after binding) and
-- from each button's OnClick hook (after the template fires).
applySubGridSelection = function()
    local sel = NS.UI._currentDetailItem
    for _, row in pairs(rowPool) do
        if row and row.subGrid and row.subGrid:IsShown() then
            for _, b in ipairs(row.subGrid._buttons or {}) do
                if b:IsShown() and b.SlotBg and b.itemData then
                    if sel and sel.decorID == b.itemData.decorID then
                        b.SlotBg:SetAtlas("house-chest-list-Item-active")
                        b.SlotBg:SetDesaturated(true)
                        b.SlotBg:SetVertexColor(1.0, 0.82, 0.2, 1)
                    else
                        b.SlotBg:SetAtlas("house-chest-list-Item-default")
                        b.SlotBg:SetDesaturated(false)
                        b.SlotBg:SetVertexColor(1, 1, 1, 1)
                    end
                end
            end
        end
    end
end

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
    row.countLabel:Hide()
    row.editBtn:Hide()
    row.deleteBtn:Hide()
    if row.colorSwatch then row.colorSwatch:Hide() end
    if row.resetBtn then row.resetBtn:Hide() end
    if row.exportBtn then row.exportBtn:Hide() end
    if row.expandIcon then row.expandIcon:Hide() end
end

local function cancelEdit(row)
    row._isEditing = false
    row.editBox:Hide()
    row.editBox:ClearFocus()
    row.okBtn:Hide()
    row.cancelBtn:Hide()
    row.nameLabel:Show()
    row.countLabel:Show()
    row.editBtn:Show()
    row.deleteBtn:Show()
    if row.colorSwatch then row.colorSwatch:Show() end
    if row.resetBtn then row.resetBtn:Show() end
    -- Only restore the expand indicator if the collection actually has
    -- items — clicking is a no-op for a 0-item collection.
    if rowHasItems(row) then
        if row.expandIcon then row.expandIcon:Show() end
    end
    if row.exportBtn and rowHasItems(row) then
        row.exportBtn:Show()
    end
end

local function commitEdit(row)
    local newName = row.editBox:GetText() or ""
    cancelEdit(row)
    if newName == row._name then return end
    local oldName = row._name
    local ok, reason = NS.Collections.Rename(oldName, newName)
    if not ok then
        flashError(failureMessage(reason))
    elseif NS.UI.CatalogGrid_ForgetCollectionKey then
        -- Drop the orphaned `userCol_<oldname>` key from filter state
        -- so it doesn't accumulate. The new key gets registered on the
        -- next dropdown rebuild.
        NS.UI.CatalogGrid_ForgetCollectionKey("userCol_" .. oldName)
    end
    Refresh()
    notifyDropdown()
end

local function disarmDelete(row)
    row._deleteArmed = false
    row.deleteBtn:SetText("Delete")
end

local function armDelete(row)
    row._deleteArmed = true
    row.deleteBtn:SetText("Confirm?")
    -- Auto-disarm after 3 seconds
    C_Timer.After(3, function()
        if row and row._deleteArmed then
            disarmDelete(row)
        end
    end)
end

local function buildRow(parent)
    local row = CreateFrame("Frame", nil, parent, "BackdropTemplate")
    row:SetHeight(ROW_H)
    row:SetBackdrop({ bgFile = "Interface\\Buttons\\WHITE8X8" })
    row:SetBackdropColor(0.10, 0.10, 0.12, 0.6)

    -- Click anywhere on the row to toggle expand. Child buttons
    -- (Rename / Delete) consume their own clicks, so OnMouseUp fires
    -- only for the rest of the row.
    row:EnableMouse(true)
    row:SetScript("OnMouseUp", function(self, mouseBtn)
        if mouseBtn ~= "LeftButton" then return end
        if row._isEditing then return end
        if not rowHasItems(row) then return end
        row._expanded = not row._expanded
        if row._expanded then
            populateSubGrid(row, row._name)
            row.subGrid:Show()
        else
            row.subGrid:Hide()
        end
        if Refresh then Refresh() end
    end)
    -- Subtle hover tint so users discover the row is clickable.
    row:SetScript("OnEnter", function() row:SetBackdropColor(0.14, 0.14, 0.18, 0.7) end)
    row:SetScript("OnLeave", function() row:SetBackdropColor(0.10, 0.10, 0.12, 0.6) end)

    -- Expand indicator — Blizzard's standard plus/minus, LEFT of the name.
    -- Only visible when the collection has items (see Refresh); texture is
    -- swapped between Plus (collapsed) and Minus (expanded) there too.
    row.expandIcon = row:CreateTexture(nil, "ARTWORK")
    row.expandIcon:SetSize(16, 16)
    row.expandIcon:SetPoint("LEFT", row, "LEFT", COL_ICON_X, 0)
    row.expandIcon:SetTexture("Interface\\Buttons\\UI-PlusButton-Up")
    row.expandIcon:Hide()

    -- Name label (read-only display) — fixed width on the LEFT.
    row.nameLabel = row:CreateFontString(nil, "OVERLAY", "HearthAndSeek_Normal")
    row.nameLabel:SetPoint("LEFT", row, "LEFT", COL_NAME_X, 0)
    row.nameLabel:SetWidth(COL_NAME_W)
    row.nameLabel:SetJustifyH("LEFT")
    row.nameLabel:SetWordWrap(false)
    row.nameLabel:SetTextColor(unpack(COL_NAME))

    -- EditBox + OK + Cancel (hidden until Rename clicked). The
    -- editbox sits where the name label is; OK/Cancel anchor to the
    -- row's RIGHT edge (where Rename/Delete sit when not editing).
    row.editBox = CreateFrame("EditBox", nil, row, "InputBoxTemplate")
    row.editBox:SetPoint("LEFT", row, "LEFT", COL_NAME_X + 6, 0)
    row.editBox:SetWidth(COL_NAME_W + COL_COUNT_W - 8)
    row.editBox:SetHeight(20)
    row.editBox:SetAutoFocus(false)
    row.editBox:SetMaxLetters(NS.Collections.MAX_NAME_LEN)
    row.editBox:SetFontObject("HearthAndSeek_Highlight")
    row.editBox:Hide()
    row.editBox:SetScript("OnEnterPressed", function() commitEdit(row) end)
    row.editBox:SetScript("OnEscapePressed", function() cancelEdit(row) end)

    row.cancelBtn = CreateFrame("Button", nil, row, "UIPanelButtonTemplate")
    row.cancelBtn:SetSize(COL_ACTION_W, 22)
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

    -- Item count, immediately right of the name. Text is "N items" or
    -- "N items · M missing" (see Refresh) — the "missing" fragment carries
    -- its own inline color code, so this FontString's own color only
    -- applies to the "N items" portion.
    row.countLabel = row:CreateFontString(nil, "OVERLAY", "HearthAndSeek_NormalSmall")
    row.countLabel:SetPoint("LEFT", row, "LEFT", COL_COUNT_X, 0)
    row.countLabel:SetWidth(COL_COUNT_W)
    row.countLabel:SetJustifyH("LEFT")
    row.countLabel:SetWordWrap(false)
    row.countLabel:SetTextColor(unpack(COL_COUNT))

    -- Whole row is the click target for expand/collapse (see OnMouseUp
    -- above); the left-side plus/minus indicator is the affordance.
    row._expanded = false

    -- Sub-grid container (children: pooled item buttons). Anchored
    -- below the row. Height grows with item count when populated.
    row.subGrid = CreateFrame("Frame", nil, row)
    row.subGrid:SetPoint("TOPLEFT", row, "BOTTOMLEFT", 12, -4)
    row.subGrid:SetPoint("TOPRIGHT", row, "BOTTOMRIGHT", -12, -4)
    row.subGrid:SetHeight(1)
    row.subGrid._buttons = {}
    row.subGrid:Hide()

    -- Right-edge button cluster, packed right -> left:
    --   Delete | Export | Rename | colorSwatch | resetBtn
    -- Anchored to the row's RIGHT edge so they stay put regardless of width.
    row.deleteBtn = CreateFrame("Button", nil, row, "UIPanelButtonTemplate")
    row.deleteBtn:SetSize(COL_ACTION_W, 22)
    row.deleteBtn:SetPoint("RIGHT", row, "RIGHT", -RIGHT_PAD, 0)
    row.deleteBtn:SetText("Delete")

    -- Export sits between Delete and Rename. Generates the share code for
    -- this collection and opens the copy popup. Only shown for non-empty
    -- collections (see Refresh); nothing to share otherwise.
    row.exportBtn = CreateFrame("Button", nil, row, "UIPanelButtonTemplate")
    row.exportBtn:SetSize(COL_ACTION_W, 22)
    row.exportBtn:SetPoint("RIGHT", row.deleteBtn, "LEFT", -6, 0)
    row.exportBtn:SetText("Export")
    row.exportBtn:SetScript("OnClick", function()
        local name = row._name
        if not name or not NS.Collections.Exists(name) then return end
        -- Blueprint-imported collections carry TWO shareable codes; show
        -- both at once (Blueprint code first) in the dual-field dialog.
        if NS.Collections.IsBlueprint and NS.Collections.IsBlueprint(name) then
            local hsCode = NS.CollectionShare.ExportCollection(name)
            local bpCode = NS.Collections.GetBlueprintCode(name)
            if not hsCode and not bpCode then
                flashError("Couldn't export this collection.")
                return
            end
            if NS.UI.ShowBlueprintExportDialog then
                NS.UI.ShowBlueprintExportDialog(name, bpCode, hsCode)
            end
            return
        end
        local code = NS.CollectionShare.ExportCollection(name)
        if not code then
            flashError("Couldn't export this collection.")
            return
        end
        if NS.UI.ShowExportDialog then
            NS.UI.ShowExportDialog(name, code)
        end
    end)

    row.editBtn = CreateFrame("Button", nil, row, "UIPanelButtonTemplate")
    row.editBtn:SetSize(COL_ACTION_W, 22)
    row.editBtn:SetPoint("RIGHT", row.exportBtn, "LEFT", -6, 0)
    row.editBtn:SetText("Rename")
    row.editBtn:SetScript("OnClick", function() startEdit(row) end)

    -- Color swatch sits LEFT of Rename. Clicking opens the standard
    -- WoW colour picker; the chosen RGB is persisted on the collection
    -- and immediately reapplied to the dropdown checkbox + footer pill
    -- via notifyDropdown(). Refresh() keeps the swatch tint in sync
    -- with the current collection on each rebuild.
    row.colorSwatch = CreateFrame("Button", nil, row, "BackdropTemplate")
    row.colorSwatch:SetSize(COL_SWATCH_W, COL_SWATCH_W)
    row.colorSwatch:SetPoint("RIGHT", row.editBtn, "LEFT", -6, 0)
    row.colorSwatch:SetBackdrop({
        bgFile   = "Interface\\Buttons\\WHITE8x8",
        edgeFile = "Interface\\Buttons\\WHITE8x8",
        edgeSize = 1,
        insets   = { left = 1, right = 1, top = 1, bottom = 1 },
    })
    row.colorSwatch:SetBackdropBorderColor(0.55, 0.45, 0.20, 1)
    row.colorSwatch:SetScript("OnEnter", function(self)
        self:SetBackdropBorderColor(1.00, 0.82, 0.00, 1)
    end)
    row.colorSwatch:SetScript("OnLeave", function(self)
        self:SetBackdropBorderColor(0.55, 0.45, 0.20, 1)
    end)
    -- Reset-to-default button. Sits LEFT of the swatch, smaller and
    -- icon-only so it doesn't compete visually with Rename/Delete.
    -- Tooltip explains the action; click clears any custom color and
    -- reverts the collection to DEFAULT_COLOR everywhere it shows up.
    row.resetBtn = CreateFrame("Button", nil, row, "BackdropTemplate")
    row.resetBtn:SetSize(COL_SWATCH_W, COL_SWATCH_W)
    row.resetBtn:SetPoint("RIGHT", row.colorSwatch, "LEFT", -4, 0)
    row.resetBtn:SetBackdrop({
        bgFile   = "Interface\\Buttons\\WHITE8x8",
        edgeFile = "Interface\\Buttons\\WHITE8x8",
        edgeSize = 1,
        insets   = { left = 1, right = 1, top = 1, bottom = 1 },
    })
    row.resetBtn:SetBackdropColor(0.10, 0.10, 0.12, 1)
    row.resetBtn:SetBackdropBorderColor(0.55, 0.45, 0.20, 1)
    local resetIcon = row.resetBtn:CreateTexture(nil, "ARTWORK")
    resetIcon:SetTexture("Interface\\Buttons\\UI-RefreshButton")
    resetIcon:SetPoint("CENTER", row.resetBtn, "CENTER", 0, 0)
    resetIcon:SetSize(14, 14)
    resetIcon:SetVertexColor(0.85, 0.80, 0.60, 1)
    row.resetBtn:SetScript("OnEnter", function(self)
        self:SetBackdropBorderColor(1.00, 0.82, 0.00, 1)
        resetIcon:SetVertexColor(1.00, 0.95, 0.50, 1)
        GameTooltip:SetOwner(self, "ANCHOR_TOP")
        GameTooltip:SetText("Reset color to default")
        GameTooltip:Show()
    end)
    row.resetBtn:SetScript("OnLeave", function(self)
        self:SetBackdropBorderColor(0.55, 0.45, 0.20, 1)
        resetIcon:SetVertexColor(0.85, 0.80, 0.60, 1)
        GameTooltip:Hide()
    end)
    row.resetBtn:SetScript("OnClick", function()
        local name = row._name
        if not name or not NS.Collections.Exists(name) then return end
        NS.Collections.ResetColor(name)
        local r, g, b = NS.Collections.GetColor(name)
        row.colorSwatch:SetBackdropColor(r, g, b, 1)
        row.nameLabel:SetTextColor(r, g, b, 1)
        notifyDropdown()
    end)

    row.colorSwatch:SetScript("OnClick", function()
        local name = row._name
        if not name or not NS.Collections.Exists(name) then return end
        local startR, startG, startB = NS.Collections.GetColor(name)
        local function apply()
            local r, g, b = ColorPickerFrame:GetColorRGB()
            NS.Collections.SetColor(name, r, g, b)
            row.colorSwatch:SetBackdropColor(r, g, b, 1)
            row.nameLabel:SetTextColor(r, g, b, 1)
            notifyDropdown()
        end
        local function cancel(prev)
            if prev then
                NS.Collections.SetColor(name, prev.r, prev.g, prev.b)
                row.colorSwatch:SetBackdropColor(prev.r, prev.g, prev.b, 1)
                row.nameLabel:SetTextColor(prev.r, prev.g, prev.b, 1)
                notifyDropdown()
            end
        end
        if ColorPickerFrame.SetupColorPickerAndShow then
            ColorPickerFrame:SetupColorPickerAndShow({
                r = startR, g = startG, b = startB,
                hasOpacity  = false,
                swatchFunc  = apply,
                cancelFunc  = cancel,
            })
        else
            -- Pre-Dragonflight legacy API fallback. Same effect.
            ColorPickerFrame.previousValues = { r = startR, g = startG, b = startB }
            ColorPickerFrame.hasOpacity     = false
            ColorPickerFrame.func           = apply
            ColorPickerFrame.cancelFunc     = cancel
            ColorPickerFrame:SetColorRGB(startR, startG, startB)
            ColorPickerFrame:Hide()  -- re-show fires OnShow, which reads previousValues
            ColorPickerFrame:Show()
        end
    end)
    row.deleteBtn:SetScript("OnClick", function(self)
        if not row._deleteArmed then
            armDelete(row)
            return
        end
        local name = row._name
        disarmDelete(row)
        local ok, reason = NS.Collections.Delete(name)
        if not ok then
            flashError(failureMessage(reason))
        elseif NS.UI.CatalogGrid_ForgetCollectionKey then
            NS.UI.CatalogGrid_ForgetCollectionKey("userCol_" .. name)
        end
        Refresh()
        notifyDropdown()
    end)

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

-- Render list for the ACTIVE mode only: regular collections on the
-- "collections" page, IsBlueprint collections on the "blueprints" page.
-- This is the single source of truth for "row index N corresponds to
-- which collection name" used by Refresh, relayoutRows,
-- createNewCollection, and the Import-Blueprint callback — rowPool[idx]
-- always matches this list's idx-th entry. Order within a mode follows
-- NS.Collections.List() (creation order).
local function buildRenderList()
    local all = (NS.Collections.List and NS.Collections.List()) or {}
    local wantBlueprints = (managerMode == "blueprints")
    local out = {}
    for _, name in ipairs(all) do
        local isBp = (NS.Collections.IsBlueprint
            and NS.Collections.IsBlueprint(name)) and true or false
        if isBp == wantBlueprints then
            out[#out + 1] = name
        end
    end
    return out
end

-- Anchor each visible row inside scrollChild, accumulating y-offset so
-- expanded rows (with sub-grid below) push subsequent rows down. Called
-- from Refresh after row state is rebuilt, and from the icon-size slider
-- after sub-grids are resized — without re-running this, growing a
-- sub-grid would let it overlap the row that follows. Returns the final
-- y-offset so callers can compute content height.
relayoutRows = function()
    local total = #buildRenderList()
    local yOffset = -LIST_PAD_TOP
    for i = 1, total do
        local row = rowPool[i]
        if row then
            row:ClearAllPoints()
            row:SetPoint("TOPLEFT",  scrollChild, "TOPLEFT",  0, yOffset)
            row:SetPoint("TOPRIGHT", scrollChild, "TOPRIGHT", 0, yOffset)
            yOffset = yOffset - ROW_H - ROW_GAP
            if row._expanded and row.subGrid then
                yOffset = yOffset - row.subGrid:GetHeight() - 4
            end
        end
    end
    return yOffset
end

-- Count how many of a collection's items are NOT collected, per
-- NS.UI.CatalogGrid_IsCollected. Used by the row summary ("N items · M
-- missing"). Mirrors populateSubGrid's own read of NS.Collections._db.
local function countMissing(name)
    if not NS.UI.CatalogGrid_IsCollected then return 0 end
    local set = NS.Collections._db and NS.Collections._db[name]
    if not set then return 0 end
    local missing = 0
    for id in pairs(set) do
        if type(id) == "number" and not NS.UI.CatalogGrid_IsCollected(id) then
            missing = missing + 1
        end
    end
    return missing
end

-------------------------------------------------------------------------------
-- Refresh: rebuild the list from NS.Collections
-------------------------------------------------------------------------------
Refresh = function()
    if not managerFrame then return end
    local names = buildRenderList()
    local total = #names

    -- Show/hide rows
    for i = 1, math.max(total, #rowPool) do
        local row = rowPool[i]
        if i <= total then
            row = row or getRow(i, scrollChild)
            row._name = names[i]
            row._isEditing = false
            row._deleteArmed = false
            row.editBox:Hide()
            -- Release keyboard focus too: with the shared two-mode frame a
            -- mid-rename Refresh (e.g. mode switch) can otherwise leave a
            -- hidden EditBox still capturing keystrokes.
            row.editBox:ClearFocus()
            row.okBtn:Hide()
            row.cancelBtn:Hide()
            row.nameLabel:SetText(names[i])
            row.nameLabel:Show()
            local n = NS.Collections.Count(names[i])
            local missing = n > 0 and countMissing(names[i]) or 0
            local summary = n .. " items"
            if missing > 0 then
                summary = summary .. " |c" .. COL_MISSING .. "· " .. missing .. " missing|r"
            end
            row.countLabel:SetText(summary)
            row.countLabel:Show()
            row.editBtn:Show()
            row.deleteBtn:Show()
            row.deleteBtn:SetText("Delete")
            local cr, cg, cb = NS.Collections.GetColor(names[i])
            row.colorSwatch:SetBackdropColor(cr, cg, cb, 1)
            row.colorSwatch:Show()
            row.resetBtn:Show()
            row.nameLabel:SetTextColor(cr, cg, cb, 1)

            -- Auto-collapse if all items were removed since the row
            -- was last expanded (e.g. user unchecked the collection
            -- in the right-click submenu).
            if row._expanded and n == 0 then
                row._expanded = false
                row.subGrid:Hide()
            end

            -- Expand affordances reflect current state. Hidden entirely
            -- when the collection is empty (clicks are no-ops there). The
            -- Export button follows the same rule — nothing to share from
            -- an empty collection. The plus/minus indicator tracks the
            -- expanded state.
            if n == 0 then
                row.expandIcon:Hide()
                row.exportBtn:Hide()
            else
                row.exportBtn:Show()
                row.expandIcon:SetTexture(row._expanded
                    and "Interface\\Buttons\\UI-MinusButton-Up"
                    or  "Interface\\Buttons\\UI-PlusButton-Up")
                row.expandIcon:Show()
            end

            -- Refresh the sub-grid contents if currently expanded so
            -- thumbnails reflect any items added/removed since the
            -- row was last rendered (e.g. via right-click submenu).
            if row._expanded then
                populateSubGrid(row, names[i])
                row.subGrid:Show()
            else
                row.subGrid:Hide()
            end

            row:ClearAllPoints()
            row:Show()
        elseif row then
            row:Hide()
            if row.subGrid then row.subGrid:Hide() end
        end
    end

    local lastYOffset = relayoutRows()

    -- Resize the scroll content to match what we just laid out and
    -- clamp scroll position when content shrinks (e.g. after a
    -- collapse / delete). Sync the Slider's value range too.
    local contentH = math.max(1, math.abs(lastYOffset) + LIST_PAD_TOP)
    scrollChild:SetHeight(contentH)
    local viewportH = listFrame:GetHeight()
    local maxScroll = math.max(0, contentH - viewportH)
    if scrollOffset > maxScroll then
        scrollOffset = maxScroll
    end
    if listFrame._applyScroll then listFrame._applyScroll() end
    if scrollBar then
        scrollBarUpdating = true
        scrollBar:SetMinMaxValues(0, maxScroll)
        scrollBar:SetValue(scrollOffset)
        scrollBarUpdating = false
        if maxScroll > 0 then
            scrollBar:Show()
        else
            scrollBar:Hide()
        end
    end

    -- Empty-state hint (per-mode text is set by applyModeChrome)
    if total == 0 then
        emptyText:Show()
    else
        emptyText:Hide()
    end

    -- Cap counter at bottom — each page has its OWN cap (regular collections
    -- vs blueprints are independent thresholds). `total` is already the
    -- current mode's count (buildRenderList is mode-filtered).
    local isBP = managerMode == "blueprints"
    local modeCap = isBP and (NS.Collections.MAX_BLUEPRINTS or 40)
        or (NS.Collections.MAX_COUNT or 40)
    capText:SetText(total .. " / " .. modeCap
        .. (isBP and " blueprints" or " collections"))
    if total >= modeCap then
        capText:SetTextColor(unpack(COL_DANGER))
        newBtn:Disable()
        if blueprintBtn then blueprintBtn:Disable() end
    else
        capText:SetTextColor(unpack(COL_HINT))
        newBtn:Enable()
        if blueprintBtn then blueprintBtn:Enable() end
    end
end

-------------------------------------------------------------------------------
-- "+ New Collection" handler — generate a unique default name then start
-- an inline rename on the new row.
-------------------------------------------------------------------------------
local function createNewCollection()
    -- Find the next free "Collection N" name
    local i = 1
    local base = "Collection "
    while NS.Collections.Exists(base .. i) do
        i = i + 1
    end
    local name = base .. i
    local ok, reason = NS.Collections.Create(name)
    if not ok then
        flashError(failureMessage(reason))
        return
    end
    Refresh()
    notifyDropdown()
    -- Find the row we just created and start editing it. Uses the same
    -- combined (regulars-then-blueprints) order Refresh rendered with, so
    -- rowPool[idx] is guaranteed to match.
    local list = buildRenderList()
    for idx, n in ipairs(list) do
        if n == name then
            local row = rowPool[idx]
            if row then startEdit(row) end
            return
        end
    end
end

-------------------------------------------------------------------------------
-- applyModeChrome: swap title, button row, and empty-state text to match
-- the active managerMode. Called at the end of build() and on every
-- open/mode switch (see openManager).
-------------------------------------------------------------------------------
local function applyModeChrome()
    if not managerFrame then return end
    local isBp = (managerMode == "blueprints")
    if titleText then
        titleText:SetText(isBp and "Manage Blueprints" or "Manage Collections")
    end
    if newBtn       then newBtn:SetShown(not isBp)       end
    if importBtn    then importBtn:SetShown(not isBp)    end
    if blueprintBtn then blueprintBtn:SetShown(isBp)     end
    if emptyText then
        emptyText:SetText(isBp
            and "No blueprints yet. Click \"Import Blueprint\" to add one."
            or  "No collections yet. Click \"New Collection\" to create one.")
    end
end

-------------------------------------------------------------------------------
-- Build the manager frame (lazy, once)
-------------------------------------------------------------------------------
local function build()
    local cf = findCatalogFrame()
    if not cf then return end

    local CatSizing = NS.CatalogSizing or { FilterBarHeight = 32, ProgressBarHeight = 10 }

    managerFrame = CreateFrame("Frame", nil, cf, "BackdropTemplate")
    managerFrame:SetPoint("TOPLEFT", cf, "TOPLEFT", 1, -(43 + CatSizing.FilterBarHeight))
    -- Right edge anchors to the detail panel's left edge (so the detail
    -- panel stays visible). Bottom edge anchors to the catalog frame
    -- itself rather than to the detail panel — when the manager is open
    -- the progress bar is hidden, so the manager is free to fill the
    -- bottom strip that would otherwise reveal a different shade.
    if cf._detail then
        managerFrame:SetPoint("RIGHT",  cf._detail, "LEFT",   -1, 0)
    else
        managerFrame:SetPoint("RIGHT",  cf,         "RIGHT",  -1, 0)
    end
    managerFrame:SetPoint("BOTTOM", cf, "BOTTOM", 0, 1)
    managerFrame:SetBackdrop({ bgFile = "Interface\\Buttons\\WHITE8X8" })
    managerFrame:SetBackdropColor(0.05, 0.05, 0.07, 1)
    managerFrame:Hide()

    -- Strip under the detail panel: while the manager is open the progress
    -- bar is hidden, which exposes the catalog frame's lighter backdrop
    -- in the small horizontal band below the detail panel. Cover it with
    -- the same dark tone the manager + detail panel use so the bottom
    -- edge of the view reads as one continuous surface.
    if cf._detail then
        -- ARTWORK (not BACKGROUND) so we draw on top of the catalog frame's
        -- own backdrop, which also lives at the BACKGROUND layer and would
        -- otherwise occlude this filler depending on creation order.
        detailFiller = cf:CreateTexture(nil, "ARTWORK")
        detailFiller:SetColorTexture(0.05, 0.05, 0.07, 1)
        detailFiller:SetPoint("TOPLEFT",     cf._detail, "BOTTOMLEFT",  0, 0)
        detailFiller:SetPoint("BOTTOMRIGHT", cf,         "BOTTOMRIGHT", -1, 1)
        detailFiller:Hide()
    end

    -- Header row: title + Done button
    local header = CreateFrame("Frame", nil, managerFrame)
    header:SetHeight(40)
    header:SetPoint("TOPLEFT", managerFrame, "TOPLEFT", 0, 0)
    header:SetPoint("TOPRIGHT", managerFrame, "TOPRIGHT", 0, 0)

    -- Title text is per-mode ("Manage Collections" / "Manage Blueprints")
    -- and set by applyModeChrome, called at the end of build() and on
    -- every open/mode switch.
    titleText = header:CreateFontString(nil, "OVERLAY", "HearthAndSeek_NormalLarge")
    titleText:SetPoint("LEFT", header, "LEFT", SIDE_PAD, 0)
    titleText:SetTextColor(unpack(COL_HEADER))

    local doneBtn = CreateFrame("Button", nil, header, "UIPanelButtonTemplate")
    doneBtn:SetSize(80, 24)
    doneBtn:SetPoint("RIGHT", header, "RIGHT", -SIDE_PAD, 0)
    doneBtn:SetText("Done")
    doneBtn:SetScript("OnClick", NS.UI.CloseCollectionsManager)

    -- Header bottom separator
    local sep = managerFrame:CreateTexture(nil, "ARTWORK")
    sep:SetHeight(1)
    sep:SetPoint("TOPLEFT", header, "BOTTOMLEFT", SIDE_PAD, -2)
    sep:SetPoint("TOPRIGHT", header, "BOTTOMRIGHT", -SIDE_PAD, -2)
    sep:SetColorTexture(0.25, 0.20, 0.10, 0.9)

    -- "New Collection" button (collections mode only)
    newBtn = CreateFrame("Button", nil, managerFrame, "UIPanelButtonTemplate")
    newBtn:SetSize(120, 24)
    newBtn:SetPoint("TOPLEFT", header, "BOTTOMLEFT", SIDE_PAD, -16)
    newBtn:SetText("New Collection")
    newBtn:SetScript("OnClick", createNewCollection)

    -- Import H&S Collection — sits right of New Collection (collections
    -- mode only). Opens the paste popup; on success the manager refreshes
    -- to show the new collection.
    importBtn = CreateFrame("Button", nil, managerFrame, "UIPanelButtonTemplate")
    importBtn:SetSize(160, 24)
    importBtn:SetPoint("LEFT", newBtn, "RIGHT", 10, 0)
    importBtn:SetText("Import H&S Collection")
    importBtn:SetScript("OnClick", function()
        if NS.UI.ShowImportDialog then
            NS.UI.ShowImportDialog(function()
                Refresh()
                notifyDropdown()
            end)
        end
    end)

    -- Import Blueprint — turns a WoW housing Blueprint share code into a new
    -- collection holding the blueprint's unique decor items (async server
    -- fetch; the dialog owns the requesting/error states). Blueprints mode
    -- only — occupies the same slot as New Collection, which is hidden then
    -- (applyModeChrome swaps the two button sets).
    blueprintBtn = CreateFrame("Button", nil, managerFrame, "UIPanelButtonTemplate")
    blueprintBtn:SetSize(140, 24)
    blueprintBtn:SetPoint("TOPLEFT", header, "BOTTOMLEFT", SIDE_PAD, -16)
    blueprintBtn:SetText("Import Blueprint")
    blueprintBtn:SetScript("OnClick", function()
        if not NS.UI.ShowBlueprintImportDialog then return end
        NS.UI.ShowBlueprintImportDialog(function(ids, stats, code)
            -- Next free "Blueprint N" name; user lands in inline rename.
            local i = 1
            while NS.Collections.Exists("Blueprint " .. i) do i = i + 1 end
            local name = "Blueprint " .. i
            -- Atomic create+tag: counts against the BLUEPRINT cap (separate
            -- from the regular-collections cap) and stores the origin code
            -- so it can be re-shared. Falls back to a regular create only in
            -- the degenerate no-code case.
            local ok, reason
            if code and NS.Collections.CreateBlueprint then
                ok, reason = NS.Collections.CreateBlueprint(name, code)
            else
                ok, reason = NS.Collections.Create(name)
            end
            if not ok then
                if reason == NS.Collections.ERR_AT_CAP then
                    flashError("You've reached the limit of "
                        .. (NS.Collections.MAX_BLUEPRINTS or 40) .. " blueprints.")
                else
                    flashError(failureMessage(reason))
                end
                return
            end
            for _, id in ipairs(ids) do
                NS.Collections.AddItem(name, id)
            end
            if NS.Utils and NS.Utils.PrintMessage then
                local msg = "Blueprint imported as \"" .. name .. "\" — " .. #ids
                    .. (#ids == 1 and " unique decor item" or " unique decor items")
                if stats and stats.unknown and stats.unknown > 0 then
                    msg = msg .. " |cff888888(" .. stats.unknown
                        .. " not in your catalog)|r"
                end
                NS.Utils.PrintMessage(msg)
            end
            notifyDropdown()
            -- The reply is ASYNC (up to 30s): the user may have closed the
            -- manager meanwhile. Only refresh rows and enter inline rename
            -- when the page is actually visible — startEdit on a hidden row
            -- would silently steal keyboard focus into an invisible EditBox.
            if not (managerFrame and managerFrame:IsShown()) then return end
            Refresh()
            -- CreateBlueprint makes IsBlueprint(name) true, and this button
            -- only exists on the blueprints page, so the mode-filtered
            -- buildRenderList() includes the new collection — matching the
            -- row order Refresh just rendered.
            local list = buildRenderList()
            for idx, n in ipairs(list) do
                if n == name then
                    local row = rowPool[idx]
                    if row then startEdit(row) end
                    break
                end
            end
        end)
    end)

    -- Icon-size slider, anchored to the right edge of the manager
    -- frame at a fixed width — keeps the cluster small and away from
    -- the New Collection button. Adjusting the slider re-populates
    -- expanded sub-grids in place AND re-lays out the row stack so the
    -- larger sub-grid doesn't overlap the row that follows.
    local sliderRow = CreateFrame("Frame", nil, managerFrame)
    sliderRow:SetSize(220, 24)
    sliderRow:SetPoint("RIGHT", managerFrame, "RIGHT", -SIDE_PAD - 10, 0)
    sliderRow:SetPoint("TOP", newBtn, "TOP", 0, 0)

    local sliderLabel = sliderRow:CreateFontString(nil, "OVERLAY", "HearthAndSeek_NormalSmall")
    sliderLabel:SetPoint("LEFT", sliderRow, "LEFT", 0, 0)
    sliderLabel:SetText("Icon size:")
    sliderLabel:SetTextColor(0.85, 0.85, 0.85, 1)

    local sliderValue = sliderRow:CreateFontString(nil, "OVERLAY", "HearthAndSeek_NormalSmall")
    sliderValue:SetPoint("RIGHT", sliderRow, "RIGHT", -4, 0)
    sliderValue:SetTextColor(0.7, 0.7, 0.7, 1)

    local iconSlider = CreateFrame("Slider", nil, sliderRow, "OptionsSliderTemplate")
    iconSlider:SetHeight(16)
    iconSlider:SetPoint("LEFT",  sliderLabel, "RIGHT", 8, 0)
    iconSlider:SetPoint("RIGHT", sliderValue, "LEFT",  -8, 0)
    iconSlider:SetMinMaxValues(0.5, 1.5)
    iconSlider:SetValueStep(0.05)
    iconSlider:SetObeyStepOnDrag(true)
    -- Hide the template's Low/High labels — we use a compact horizontal
    -- layout with our own label + value text on either side.
    if iconSlider.Low  then iconSlider.Low:SetText("")  end
    if iconSlider.High then iconSlider.High:SetText("") end

    local function refreshSubGrids()
        for _, r in pairs(rowPool) do
            if r._expanded and r._name then
                populateSubGrid(r, r._name)
            end
        end
        -- Sub-grid height changes shift every row below an expanded
        -- one. Without re-laying out, the bigger icons overlap the
        -- next row's content.
        relayoutRows()
    end

    local currentMult = (NS.db and NS.db.settings and NS.db.settings.managerIconSizeMultiplier)
        or 1.0
    iconSlider:SetValue(currentMult)
    sliderValue:SetText(math.floor(SUBGRID_BASE_BTN * currentMult) .. "px")

    iconSlider:SetScript("OnValueChanged", function(_, value)
        local m = math.floor(value * 20 + 0.5) / 20  -- snap to 0.05 steps
        sliderValue:SetText(math.floor(SUBGRID_BASE_BTN * m) .. "px")
        if NS.db and NS.db.settings then
            NS.db.settings.managerIconSizeMultiplier = m
        end
        refreshSubGrids()
    end)

    -- List container — fixed bounds inside the manager frame; clips
    -- its children so the row list scrolls instead of overflowing.
    listFrame = CreateFrame("Frame", nil, managerFrame)
    listFrame:SetPoint("TOPLEFT", newBtn, "BOTTOMLEFT", 0, -10)
    listFrame:SetPoint("RIGHT", managerFrame, "RIGHT", -SIDE_PAD - 10, 0)
    listFrame:SetPoint("BOTTOM", managerFrame, "BOTTOM", 0, 36)
    listFrame:SetClipsChildren(true)

    -- Scroll content — rows are parented here. We translate this
    -- frame upward inside listFrame to scroll. Following the dropdown
    -- panel pattern (manual scroll, no Blizzard ScrollFrame) for
    -- consistency with the rest of the addon.
    scrollChild = CreateFrame("Frame", nil, listFrame)
    scrollChild:SetPoint("TOPLEFT", listFrame, "TOPLEFT", 0, 0)
    scrollChild:SetPoint("RIGHT", listFrame, "RIGHT", 0, 0)
    scrollChild:SetHeight(1)

    -- Apply current scrollOffset to scrollChild's vertical anchor.
    local function applyScroll()
        scrollChild:ClearAllPoints()
        scrollChild:SetPoint("TOPLEFT", listFrame, "TOPLEFT", 0, scrollOffset)
        scrollChild:SetPoint("RIGHT", listFrame, "RIGHT", 0, 0)
    end

    -- Scroll bar — Slider with the same minimal Blizzard atlas thumb
    -- the main grid uses, so the catalog and the manager have a
    -- consistent scroll feel.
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
    scrollBar:Hide()  -- shown after Refresh computes content height

    listFrame:EnableMouseWheel(true)
    listFrame:SetScript("OnMouseWheel", function(_, delta)
        local maxScroll = math.max(0,
            scrollChild:GetHeight() - listFrame:GetHeight())
        scrollOffset = math.max(0, math.min(maxScroll,
            scrollOffset - delta * 30))
        applyScroll()
        if scrollBar:IsShown() then
            scrollBarUpdating = true
            scrollBar:SetValue(scrollOffset)
            scrollBarUpdating = false
        end
    end)

    listFrame._applyScroll = applyScroll

    -- Empty-state hint (text is per-mode, set by applyModeChrome)
    emptyText = managerFrame:CreateFontString(nil, "OVERLAY", "HearthAndSeek_Normal")
    emptyText:SetPoint("CENTER", listFrame, "CENTER", 0, 0)
    emptyText:SetTextColor(unpack(COL_HINT))
    emptyText:Hide()

    -- Cap counter at the bottom
    capText = managerFrame:CreateFontString(nil, "OVERLAY", "HearthAndSeek_NormalSmall")
    capText:SetPoint("BOTTOM", managerFrame, "BOTTOM", 0, 12)
    capText:SetTextColor(unpack(COL_HINT))

    -- Stamp the initial mode's title/buttons/empty text.
    applyModeChrome()
end

-------------------------------------------------------------------------------
-- Public API
-------------------------------------------------------------------------------
local function openManager(mode)
    if not managerFrame then build() end
    if not managerFrame then return end
    -- Close the Alerts manager if open (they share the overlay area).
    if NS.UI.CloseAlertsManager then NS.UI.CloseAlertsManager() end
    if managerMode ~= mode then
        managerMode = mode
        -- Row expansion state lives on the pooled row frames (per slot,
        -- not per collection) — collapse everything so a row expanded on
        -- one page doesn't come up expanded showing a different
        -- collection's sub-grid on the other. Reset scroll for the same
        -- reason: the two pages have independent content heights.
        for _, r in pairs(rowPool) do
            r._expanded = false
            if r.subGrid then r.subGrid:Hide() end
        end
        scrollOffset = 0
    end
    applyModeChrome()
    showCatalogContent(false)
    managerFrame:Show()
    Refresh()
end

--- Open (or switch to) the regular-collections page.
function NS.UI.OpenCollectionsManager()
    openManager("collections")
end

--- Open (or switch to) the blueprints page. Same shared frame — opening
--- one page while the other is visible just switches mode + refreshes.
function NS.UI.OpenBlueprintsManager()
    openManager("blueprints")
end

-- External refresh hook for code that mutates collections from
-- elsewhere (e.g. right-click Collections submenu) so any open
-- sub-grids re-render with the latest state.
function NS.UI.RefreshCollectionsManager()
    if managerFrame and managerFrame:IsShown() then
        Refresh()
    end
end

function NS.UI.CloseCollectionsManager()
    if managerFrame then managerFrame:Hide() end
    showCatalogContent(true)
    -- Don't leave an Export/Import popup floating after the manager closes.
    if NS.UI.HideShareDialog then NS.UI.HideShareDialog() end
end

-- Safety net: when the catalog frame hides (user closes the addon),
-- ensure the next time it opens it shows the catalog view, not the
-- last-used manager view.
local function attachCatalogOnHide()
    local cf = findCatalogFrame()
    if not cf or cf._collectionsManagerHooked then return end
    cf._collectionsManagerHooked = true
    cf:HookScript("OnHide", function()
        if managerFrame and managerFrame:IsShown() then
            managerFrame:Hide()
            showCatalogContent(true)
            if NS.UI.HideShareDialog then NS.UI.HideShareDialog() end
        end
    end)
end

-- Defer hooking until after InitCatalog runs. PLAYER_LOGIN fires after
-- ADDON_LOADED, by which point the catalog frame exists.
local f = CreateFrame("Frame")
f:RegisterEvent("PLAYER_LOGIN")
f:SetScript("OnEvent", function(self)
    attachCatalogOnHide()
    self:UnregisterAllEvents()
end)
