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
--   NS.UI.HideShareDialog()
-------------------------------------------------------------------------------
local _, NS = ...
NS.UI = NS.UI or {}

local EXPORT_POPUP = "HEARTHANDSEEK_EXPORT_COLLECTION"
local IMPORT_POPUP = "HEARTHANDSEEK_IMPORT_COLLECTION"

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
StaticPopupDialogs[EXPORT_POPUP] = {
    text         = "Press Ctrl+C to copy the code for \"%s\", then share it:",
    button1      = "Close",
    hasEditBox   = true,
    editBoxWidth = 320,
    timeout      = 0,
    whileDead    = true,
    hideOnEscape = true,
    OnShow = function(self, data)
        local eb = popupEditBox(self)
        if not eb then return end
        eb:SetMaxLetters(0)            -- codes can be long; never truncate
        eb:SetText(data or "")
        eb:HighlightText()
        eb:SetFocus()
        eb:SetScript("OnEscapePressed", function() self:Hide() end)
        eb:SetScript("OnEnterPressed",  function() self:Hide() end)
        -- Always fully selected + effectively read-only: re-select on focus /
        -- click, and snap back if the user tries to edit, so a single Ctrl+C
        -- always grabs the real code.
        eb:SetScript("OnEditFocusGained", function(s) s:HighlightText() end)
        eb:SetScript("OnMouseUp",         function(s) s:HighlightText() end)
        eb:SetScript("OnTextChanged", function(s, userInput)
            if userInput and s:GetText() ~= (self.data or "") then
                s:SetText(self.data or "")
                s:HighlightText()
            end
        end)
    end,
    OnHide = function(self)
        -- StaticPopup pools this frame across ALL dialogs — including the
        -- feedback-link popup, which doesn't manage these scripts. Clear the
        -- read-only / always-select handlers we installed so they can't fire
        -- in whatever dialog reuses this frame next.
        local eb = popupEditBox(self)
        if eb then
            eb:SetScript("OnEditFocusGained", nil)
            eb:SetScript("OnMouseUp", nil)
            eb:SetScript("OnTextChanged", nil)
        end
    end,
}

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
-- Public API
-------------------------------------------------------------------------------
function NS.UI.ShowExportDialog(name, code)
    StaticPopup_Show(EXPORT_POPUP, tostring(name), nil, code or "")
end

function NS.UI.ShowImportDialog(onImported)
    StaticPopup_Show(IMPORT_POPUP, nil, nil, onImported)
end

function NS.UI.HideShareDialog()
    StaticPopup_Hide(EXPORT_POPUP)
    StaticPopup_Hide(IMPORT_POPUP)
end
