-------------------------------------------------------------------------------
-- HearthAndSeek: QuestChainSteps.lua
--
-- Builds and evaluates the quest chains shown in the catalog detail panel
-- from NS.QuestChains (Data/QuestChains.lua). Kept free of UI code so it can
-- be unit-tested under plain Lua with a stubbed C_QuestLog.
--
-- Variant steps: some chain steps exist in several mutually exclusive
-- versions (per faction / race / class / breadcrumb). The pipeline gives each
-- version the same `variants = { primary, ... }` list and the same prereqs,
-- and points every later quest at the primary, so a prereq walk meets ONE
-- quest per step. A variant step is complete when ANY version is completed,
-- and is shown as the version that matters most right now (see
-- ResolveStepQuestID).
--
-- Chain entry shape: { questID = int|nil, name = str, isDecorQuest = bool,
--                      variants = { int, ... } | nil }
-- entry.questID is the resolved version; any version identifies the step.
--
-- All functions run once per detail-panel refresh, never per frame.
-------------------------------------------------------------------------------
local addonName, NS = ...

NS.QuestChainSteps = {}
local Steps = NS.QuestChainSteps

local function IsFlaggedCompleted(questID)
    return C_QuestLog.IsQuestFlaggedCompleted(questID) and true or false
end

local function IsOnQuest(questID)
    return C_QuestLog.IsOnQuest and C_QuestLog.IsOnQuest(questID) or false
end

local function QuestName(questID, entry, fallbackName)
    return (entry and entry.name) or fallbackName
        or C_QuestLog.GetTitleForQuestID(questID)
        or ("Quest " .. questID)
end

--- Versions of the step questID belongs to (primary first), or nil for an
-- ordinary single-version step. With decorOnly (checking an item's OWN reward
-- quest), a decor quest only counts versions that are themselves decor
-- quests: the game may tie the decor unlock to one version, so completing
-- another must not mark the decor as unlocked. As an earlier step in some
-- other item's chain, any version counts.
function Steps.GetVariants(questID, decorOnly)
    local qc = NS.QuestChains
    local entry = qc and questID and qc[questID]
    local variants = entry and entry.variants
    if not (decorOnly and variants and entry.isDecorQuest) then return variants end
    local counted = {}
    for _, vid in ipairs(variants) do
        local ve = qc[vid]
        if vid == questID or (ve and ve.isDecorQuest) then
            counted[#counted + 1] = vid
        end
    end
    return #counted > 1 and counted or nil
end

--- True when questID, or any other version of its step, is completed.
-- decorOnly: questID is the item's own reward quest (see GetVariants).
function Steps.IsStepComplete(questID, decorOnly)
    if not questID then return false end
    if IsFlaggedCompleted(questID) then return true end
    local variants = Steps.GetVariants(questID, decorOnly)
    if variants then
        for _, vid in ipairs(variants) do
            if vid ~= questID and IsFlaggedCompleted(vid) then return true end
        end
    end
    return false
end

--- The version of questID's step to display / navigate to:
--   1. a completed version (what the player actually did),
--   2. a version currently in the quest log (the one they picked up),
--   3. the first version with quest-giver coords (pipeline lists the
--      primary first, so this is normally variants[1]),
--   4. otherwise questID itself.
function Steps.ResolveStepQuestID(questID)
    local variants = Steps.GetVariants(questID)
    if not variants then return questID end
    for _, vid in ipairs(variants) do
        if IsFlaggedCompleted(vid) then return vid end
    end
    for _, vid in ipairs(variants) do
        if IsOnQuest(vid) then return vid end
    end
    local qc = NS.QuestChains
    for _, vid in ipairs(variants) do
        local e = qc[vid]
        if e and e.giverX and e.giverY then return vid end
    end
    return questID
end

local function MakeEntry(questID, isTarget, fallbackName)
    local qc = NS.QuestChains
    -- The chain's own target quest (the decor reward / unlock quest) keeps
    -- its ID so "this is the reward" checks still match; earlier steps show
    -- their best version.
    local shownID = isTarget and questID or Steps.ResolveStepQuestID(questID)
    local stepEntry = qc and qc[questID]
    local entry = qc and qc[shownID] or stepEntry
    return {
        questID = shownID,
        name = QuestName(shownID, entry, isTarget and fallbackName or nil),
        -- A decor reward anchors its group as primary; keep the flag even
        -- when another version is the one shown.
        isDecorQuest = (entry and entry.isDecorQuest)
            or (stepEntry and stepEntry.isDecorQuest) or false,
        variants = Steps.GetVariants(shownID, isTarget),
        -- The chain's own reward step only counts decor versions
        decorOnly = isTarget or nil,
    }
end

--- Walk prereqs from a quest back to the chain root, return ordered list
-- (root first, questID last). Follows the first prereq (primary chain).
-- Returns nil only if questID is nil; quests missing from QuestChains get a
-- synthetic single-entry chain so completion status still shows.
function Steps.BuildChain(questID, fallbackName)
    if not questID then return nil end
    local qc = NS.QuestChains
    if not (qc and qc[questID]) then
        return {{
            questID = questID,
            name = QuestName(questID, nil, fallbackName),
            isDecorQuest = false,
        }}
    end

    local chain = {}
    local current = questID
    local seen = {}
    while current and qc[current] and not seen[current] do
        seen[current] = true
        table.insert(chain, 1, MakeEntry(current, current == questID, fallbackName))
        local prereqs = qc[current].prereqs
        current = prereqs and prereqs[1] or nil
    end
    return chain
end

--- Build a chain from the quest's seriesChain field (short alternative to
-- the full storyline). Returns nil if the quest has no seriesChain.
function Steps.BuildSeriesChain(questID, fallbackName)
    local qc = NS.QuestChains
    if not questID or not qc then return nil end
    local target = qc[questID]
    if not target or not target.seriesChain then return nil end
    local chain = {}
    for _, sid in ipairs(target.seriesChain) do
        chain[#chain + 1] = MakeEntry(sid, false)
    end
    -- Append the quest itself as the final entry
    local last = MakeEntry(questID, true, fallbackName)
    last.isDecorQuest = true
    chain[#chain + 1] = last
    return chain
end

--- Count completed steps. Returns completed, firstIncompleteIdx (nil when
-- every step with a questID is complete).
function Steps.CountCompleted(chain)
    local completed, firstIdx = 0, nil
    if not chain then return completed, firstIdx end
    for idx, entry in ipairs(chain) do
        if entry.questID and Steps.IsStepComplete(entry.questID, entry.decorOnly) then
            completed = completed + 1
        elseif not firstIdx then
            firstIdx = idx
        end
    end
    return completed, firstIdx
end

--- questID of the first incomplete step (its resolved version), or nil.
function Steps.FirstIncomplete(chain)
    if not chain then return nil end
    for _, entry in ipairs(chain) do
        if entry.questID and not Steps.IsStepComplete(entry.questID, entry.decorOnly) then
            return entry.questID
        end
    end
    return nil
end
