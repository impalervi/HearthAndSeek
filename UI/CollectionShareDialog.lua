-------------------------------------------------------------------------------
-- HearthAndSeek: CollectionShareDialog.lua
--
-- The copy/paste popups used by the Collections manager to share collections.
-- Both are standard Blizzard StaticPopups (same look/feel as the addon's
-- "Copy Feedback Link" dialog):
--   • Export — a pre-filled, always-selected code the user copies with Ctrl+C,
--     then Close. WoW gives addons no OS-clipboard write API (still true on
--     12.0.7), so the field is kept fully selected and Ctrl+C does the copy.
--   • Import — a paste field + "Import" button that validates and creates a
--     new collection; invalid codes show an inline error and keep the popup
--     open so the user can fix it.
--
-- Public API:
--   NS.UI.ShowExportDialog(name, code)
--   NS.UI.ShowImportDialog(onImported)   -- onImported(result) called on success
--   NS.UI.ShowBlueprintImportDialog(onImported)  -- onImported(decorIDs, stats)
--   NS.UI.HideShareDialog()
-------------------------------------------------------------------------------
local _, NS = ...
NS.UI = NS.UI or {}

local IMPORT_POPUP    = "HEARTHANDSEEK_IMPORT_COLLECTION"
local BLUEPRINT_POPUP = "HEARTHANDSEEK_IMPORT_BLUEPRINT"

-------------------------------------------------------------------------------
-- Friendly, user-facing text for a CollectionShare ERR_* reason.
-------------------------------------------------------------------------------
local function importErrorText(reason)
    local S = NS.CollectionShare
    if reason == S.ERR_NOT_SHARE then
        return "That doesn't look like a collection code."
    elseif reason == S.ERR_VERSION then
        return "This code was made by a newer version of the addon."
    elseif reason == S.ERR_CORRUPT then
        return "This code is damaged or was edited. Ask for a fresh copy."
    elseif reason == S.ERR_MALFORMED then
        return "Couldn't read that code — it may be incomplete."
    elseif reason == S.ERR_AT_CAP then
        return "You've reached the limit of " .. (NS.Collections.MAX_COUNT or 20)
            .. " collections."
    elseif reason == "duplicate" then
        return "Couldn't find a free name for the imported collection."
    end
    return "Couldn't import that code."
end

-- Field casing varies across WoW versions; fall through to the global name so
-- this stays robust (same guard the feedback popup uses).
local function popupEditBox(self)
    return self.editBox or self.EditBox
        or (self.GetName and _G[self:GetName() .. "EditBox"])
end
local function popupText(self)
    return (self.GetName and _G[self:GetName() .. "Text"]) or self.text
end
local function popupButton1(self)
    return self.button1 or (self.GetName and _G[self:GetName() .. "Button1"])
end

-------------------------------------------------------------------------------
-- Export popup
-------------------------------------------------------------------------------
-------------------------------------------------------------------------------
-- Import popup
-------------------------------------------------------------------------------
StaticPopupDialogs[IMPORT_POPUP] = {
    text         = "Paste a collection code, then click Import:",
    button1      = "Import",
    button2      = "Cancel",
    hasEditBox   = true,
    editBoxWidth = 320,
    timeout      = 0,
    whileDead    = true,
    hideOnEscape = true,
    OnShow = function(self)
        local eb = popupEditBox(self)
        if not eb then return end
        eb:SetMaxLetters(0)
        eb:SetText("")
        eb:SetFocus()
        eb:SetScript("OnEscapePressed", function() self:Hide() end)
        eb:SetScript("OnEnterPressed", function()
            local b = popupButton1(self)
            if b then b:Click() end
        end)
        -- Defensive: ensure no other dialog's read-only scripts linger on this
        -- pooled frame so typing + paste work here (export also clears its own
        -- on hide; this guards the frame regardless of what ran before).
        eb:SetScript("OnEditFocusGained", nil)
        eb:SetScript("OnMouseUp", nil)
        eb:SetScript("OnTextChanged", nil)
    end,
    OnAccept = function(self, data)
        local eb = popupEditBox(self)
        local code = eb and eb:GetText() or ""
        local ok, result = NS.CollectionShare.ImportString(code)
        if not ok then
            -- Inline error (colour via escape code so it resets on next open);
            -- keep the popup open so the user can correct the code.
            local t = popupText(self)
            if t then t:SetText("|cffff6666" .. importErrorText(result) .. "|r") end
            return true
        end
        if NS.Utils and NS.Utils.PrintMessage then
            local msg = "Imported \"" .. result.name .. "\" — "
                .. result.added .. (result.added == 1 and " item" or " items")
            if result.unknown and result.unknown > 0 then
                msg = msg .. " |cff888888(" .. result.unknown
                    .. " not in your catalog yet)|r"
            end
            NS.Utils.PrintMessage(msg)
        end
        if type(data) == "function" then data(result) end
        -- returning nil -> StaticPopup closes the dialog
    end,
}

-------------------------------------------------------------------------------
-- Blueprint import popup — like the collection import, but the contents come
-- from the SERVER asynchronously (Core/BlueprintImport.lua): clicking Import
-- keeps the popup open in a "Requesting…" state until the reply/timeout.
-------------------------------------------------------------------------------
local function blueprintErrorText(why, reason)
    if why == "unsupported" then
        return "Your game client doesn't support housing blueprints."
    elseif why == "invalid" then
        return "That doesn't look like a blueprint share code."
    elseif why == "pending" then
        return "Already requesting that code — give it a moment."
    elseif why == "failure" then
        return "The server rejected that code"
            .. (reason ~= nil and (" (reason " .. tostring(reason) .. ")") or "") .. "."
    elseif why == "timeout" then
        return "No reply from the server — the code may be revoked or mistyped."
    elseif why == "empty" then
        return "That blueprint contains no decor our catalog knows."
    elseif why == "at_cap" then
        return "You've reached the limit of "
            .. (NS.Collections.MAX_BLUEPRINTS or 40) .. " blueprints."
    end
    return "Couldn't import that blueprint."
end

local bpRequesting = false

StaticPopupDialogs[BLUEPRINT_POPUP] = {
    text         = "Paste a Blueprint share code, then click Import:",
    button1      = "Import",
    button2      = "Cancel",
    hasEditBox   = true,
    editBoxWidth = 320,
    timeout      = 0,
    whileDead    = true,
    hideOnEscape = true,
    OnShow = function(self)
        bpRequesting = false
        self.bpActiveCode = nil
        local b1 = popupButton1(self)
        if b1 then b1:Enable() end
        local eb = popupEditBox(self)
        if not eb then return end
        eb:SetMaxLetters(0)
        eb:SetText("")
        eb:SetFocus()
        eb:SetScript("OnEscapePressed", function() self:Hide() end)
        eb:SetScript("OnEnterPressed", function()
            local b = popupButton1(self)
            if b then b:Click() end
        end)
        -- Defensive vs the pooled export popup's read-only scripts.
        eb:SetScript("OnEditFocusGained", nil)
        eb:SetScript("OnMouseUp", nil)
        eb:SetScript("OnTextChanged", nil)
    end,
    OnHide = function() bpRequesting = false end,
    OnAccept = function(self, data)
        if bpRequesting then return true end
        -- Cap pre-check (blueprint cap, separate from regular collections):
        -- don't hit the server if creation would fail anyway.
        if (NS.Collections.CountBlueprints and NS.Collections.CountBlueprints() or 0)
            >= (NS.Collections.MAX_BLUEPRINTS or 40) then
            local t = popupText(self)
            if t then t:SetText("|cffff6666" .. blueprintErrorText("at_cap") .. "|r") end
            return true
        end
        local eb = popupEditBox(self)
        -- Trim here (same normalization Request applies) so the code we later
        -- hand to the success callback matches what the server was asked for.
        local code = (eb and eb:GetText() or ""):gsub("^%s+", ""):gsub("%s+$", "")
        -- Tag the dialog with THIS request's code: a stale reply from an
        -- earlier request (user escaped and re-imported another code) must
        -- not hide/alter the dialog now serving a different request.
        self.bpActiveCode = code
        bpRequesting = true
        local b1 = popupButton1(self)
        if b1 then b1:Disable() end
        local t = popupText(self)
        if t then t:SetText("|cffffd200Requesting blueprint contents...|r") end
        NS.BlueprintImport.Request(code, function(ok, a, b)
            bpRequesting = false
            -- The popup may have been closed (Escape) while in flight; on
            -- success we still hand off the result so nothing is lost. The
            -- bpActiveCode tag guards against a STALE reply touching a dialog
            -- that has since been reused for a different code's request.
            local shown = self:IsShown() and self.which == BLUEPRINT_POPUP
                and self.bpActiveCode == code
            if ok and #a == 0 then
                ok, a, b = false, "empty", nil
            end
            if ok then
                if shown then self:Hide() end
                -- Hand the origin share code along so the caller can store it
                -- on the created collection (enables re-sharing it later).
                if type(data) == "function" then data(a, b, code) end
            elseif shown then
                local tt = popupText(self)
                if tt then tt:SetText("|cffff6666" .. blueprintErrorText(a, b) .. "|r") end
                local bb = popupButton1(self)
                if bb then bb:Enable() end
            elseif NS.Utils and NS.Utils.PrintMessage then
                NS.Utils.PrintMessage(
                    "|cffff6666Blueprint import: " .. blueprintErrorText(a, b) .. "|r")
            end
        end)
        return true   -- keep the popup open while the request is in flight
    end,
}

-------------------------------------------------------------------------------
-- Blueprint export dialog — a Blueprint collection carries TWO shareable
-- codes, shown together in one custom frame (a StaticPopup can't host two
-- edit boxes). Each field is read-only and always-fully-selected so a single
-- Ctrl+C copies it; Tab hops between the fields; Escape/Close dismisses.
-------------------------------------------------------------------------------
local bpExportFrame

local function makeCodeField(parent, labelText)
    local label = parent:CreateFontString(nil, "OVERLAY", "HearthAndSeek_NormalSmall")
    label:SetText(labelText)
    label:SetTextColor(1, 0.82, 0)
    local box = CreateFrame("EditBox", nil, parent, "InputBoxTemplate")
    box:SetSize(340, 20)
    box:SetAutoFocus(false)
    box:SetMaxLetters(0)
    box._code = ""
    box:SetScript("OnEscapePressed", function() parent:Hide() end)
    box:SetScript("OnEnterPressed",  function() parent:Hide() end)
    -- Read-only + always selected (same trick as the export popup): snap
    -- back on edit attempts, re-select on focus/click.
    box:SetScript("OnEditFocusGained", function(s) s:HighlightText() end)
    box:SetScript("OnMouseUp",         function(s) s:HighlightText() end)
    box:SetScript("OnTextChanged", function(s, userInput)
        if userInput and s:GetText() ~= s._code then
            s:SetText(s._code)
            s:HighlightText()
        end
    end)
    return label, box
end

local function buildBlueprintExportFrame()
    local f = CreateFrame("Frame", "HearthAndSeekBlueprintExport", UIParent,
        "BackdropTemplate")
    f:SetSize(400, 196)
    f:SetPoint("CENTER")
    f:SetFrameStrata("DIALOG")
    f:SetBackdrop({
        bgFile   = "Interface\\DialogFrame\\UI-DialogBox-Background",
        edgeFile = "Interface\\DialogFrame\\UI-DialogBox-Border",
        tile = true, tileSize = 32, edgeSize = 32,
        insets = { left = 11, right = 12, top = 12, bottom = 11 },
    })
    f:EnableMouse(true)
    f:Hide()
    tinsert(UISpecialFrames, f:GetName())   -- Escape closes

    f._title = f:CreateFontString(nil, "OVERLAY", "HearthAndSeek_Normal")
    f._title:SetPoint("TOP", f, "TOP", 0, -18)
    f._title:SetTextColor(1, 0.95, 0.85)

    -- Two generic labeled fields in fixed slots; single-code dialogs use only
    -- slot 1 and shrink the frame (SetFields below).
    f._label1, f._box1 = makeCodeField(f, "")
    f._label1:SetPoint("TOPLEFT", f, "TOPLEFT", 24, -46)
    f._box1:SetPoint("TOPLEFT", f, "TOPLEFT", 30, -62)

    f._label2, f._box2 = makeCodeField(f, "")
    f._label2:SetPoint("TOPLEFT", f, "TOPLEFT", 24, -96)
    f._box2:SetPoint("TOPLEFT", f, "TOPLEFT", 30, -112)

    f._box1:SetScript("OnTabPressed", function()
        if f._box2:IsShown() then f._box2:SetFocus() end
    end)
    f._box2:SetScript("OnTabPressed", function() f._box1:SetFocus() end)

    local close = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
    close:SetSize(90, 22)
    close:SetPoint("BOTTOM", f, "BOTTOM", 0, 16)
    close:SetText("Close")
    close:SetScript("OnClick", function() f:Hide() end)
    return f
end

-------------------------------------------------------------------------------
-- Public API
-------------------------------------------------------------------------------
-- Shared renderer for the export overlay: one or two labeled, read-only,
-- always-selected code fields on the same custom frame — identical look for
-- Collections and Blueprints.
local function showExportFrame(name, fields)
    if not bpExportFrame then bpExportFrame = buildBlueprintExportFrame() end
    local f = bpExportFrame
    f._title:SetText("Share \"" .. tostring(name) .. "\"")
    local f1, f2 = fields[1], fields[2]
    f._label1:SetText(f1.label)
    f._box1._code = f1.code or ""
    f._box1:SetText(f1.code or "")
    if f2 then
        f._label2:SetText(f2.label)
        f._box2._code = f2.code or ""
        f._box2:SetText(f2.code or "")
        f._label2:Show()
        f._box2:Show()
        f:SetHeight(196)
    else
        f._label2:Hide()
        f._box2:Hide()
        f._box2._code = ""
        f:SetHeight(146)
    end
    f:Show()
    f._box1:SetFocus()
    f._box1:HighlightText()
end

function NS.UI.ShowExportDialog(name, code)
    showExportFrame(name, {
        { label = "Export as H&S Collection:", code = code },
    })
end

--- Blueprint rows: both codes in one dialog, Blueprint code first. Either
--- code may be nil (its field just shows empty).
function NS.UI.ShowBlueprintExportDialog(name, bpCode, hsCode)
    showExportFrame(name, {
        { label = "Export as Blueprint Code:", code = bpCode },
        { label = "Export as H&S Collection:", code = hsCode },
    })
end

function NS.UI.ShowImportDialog(onImported)
    StaticPopup_Show(IMPORT_POPUP, nil, nil, onImported)
end

function NS.UI.ShowBlueprintImportDialog(onImported)
    StaticPopup_Show(BLUEPRINT_POPUP, nil, nil, onImported)
end

function NS.UI.HideShareDialog()
    StaticPopup_Hide(IMPORT_POPUP)
    StaticPopup_Hide(BLUEPRINT_POPUP)
    if bpExportFrame then bpExportFrame:Hide() end
end
