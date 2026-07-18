-------------------------------------------------------------------------------
-- HearthAndSeek: CollectionShare.lua
--
-- Encode / decode a user collection as a single, copy-pasteable share code so
-- players can trade collections in chat, Discord, etc. A code looks like:
--
--     HAS1kJ8f2-Xa9...        (magic "HAS" + format version "1" + base64 body)
--
-- The body carries the collection NAME, its display COLOR, and the full set of
-- decorIDs, delta-encoded and integrity-checked. Decode rejects anything that
-- isn't a valid, untampered HAS code.
--
-- Design notes:
--   • Pure Lua 5.1 (arithmetic only — no bit lib, no WoW globals) so the codec
--     is unit-testable outside the game and portable across clients.
--   • decorID is the addon's stable catalog key (same across users on the same
--     game build); it is exactly what Collections already store, so it is the
--     natural cross-player reference.
--   • The "encryption" is a deterministic obfuscation keystream, NOT security:
--     the payload is meant to be shared. Its job is to make the code opaque and,
--     together with the Adler-32 checksum, to make tampering / truncation fail
--     loudly rather than import a half-broken collection.
--
-- Public API:
--   NS.CollectionShare.Encode(name, ids, color) -> code
--   NS.CollectionShare.Decode(code)             -> { name, color, ids } | nil, ERR_*
--   NS.CollectionShare.ExportCollection(name)   -> code | nil, ERR_*
--   NS.CollectionShare.ImportString(code)       -> ok, resultTable | ERR_*
-------------------------------------------------------------------------------
local _, NS = ...

NS.CollectionShare = NS.CollectionShare or {}
local CollectionShare = NS.CollectionShare

-------------------------------------------------------------------------------
-- Format constants
-------------------------------------------------------------------------------
local MAGIC        = "HAS"   -- visible prefix; lets Import reject junk fast
local VERSION_CHAR = "1"     -- outer format version (bump if framing changes)
local BODY_VERSION = 1       -- inner body-layout version
local KEY_SEED     = 987654321  -- fixed obfuscation seed (see note above)

-- Public failure reasons (mirrors the ERR_* convention in Collections.lua).
CollectionShare.ERR_MALFORMED  = "malformed"       -- not decodable / truncated
CollectionShare.ERR_NOT_SHARE  = "not_share_code"  -- missing HAS magic
CollectionShare.ERR_VERSION    = "bad_version"     -- newer/unknown format
CollectionShare.ERR_CORRUPT    = "corrupt"         -- checksum mismatch
CollectionShare.ERR_NOT_FOUND  = "not_found"       -- collection doesn't exist
CollectionShare.ERR_NO_DB      = "no_db"           -- called before Init
CollectionShare.ERR_AT_CAP     = "at_cap"          -- collection limit reached

-------------------------------------------------------------------------------
-- Base64 (URL/chat-safe alphabet, no padding). Arithmetic-only so it needs no
-- bit library and stays well within Lua's 2^53 integer-safe range.
-------------------------------------------------------------------------------
local B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
local B64REV = {}
for i = 1, #B64 do B64REV[B64:sub(i, i)] = i - 1 end

--- Map a 6-bit value (0-63) to its base64 character.
local function b64char(x)
    return B64:sub(x + 1, x + 1)
end

--- Encode an array of byte values (0-255) to a base64 string. Each 3-byte
--- group becomes 4 chars; a 1- or 2-byte tail becomes 2 or 3 chars (no pad).
local function base64Encode(bytes)
    local out, n = {}, #bytes
    local i = 1
    while i <= n do
        local b0 = bytes[i]
        local b1 = bytes[i + 1]  -- may be nil
        local b2 = bytes[i + 2]  -- may be nil
        local v = b0 * 65536 + (b1 or 0) * 256 + (b2 or 0)
        out[#out + 1] = b64char(math.floor(v / 262144) % 64)
        out[#out + 1] = b64char(math.floor(v / 4096) % 64)
        if b1 ~= nil then out[#out + 1] = b64char(math.floor(v / 64) % 64) end
        if b2 ~= nil then out[#out + 1] = b64char(v % 64) end
        i = i + 3
    end
    return table.concat(out)
end

--- Decode a base64 string back to an array of byte values, or nil on any
--- invalid character / impossible length.
local function base64Decode(str)
    local bytes, n = {}, #str
    local i = 1
    while i <= n do
        local c0 = B64REV[str:sub(i, i)]
        local c1 = B64REV[str:sub(i + 1, i + 1)]
        local c2s, c3s = str:sub(i + 2, i + 2), str:sub(i + 3, i + 3)
        local c2 = c2s ~= "" and B64REV[c2s] or nil
        local c3 = c3s ~= "" and B64REV[c3s] or nil
        -- A group must have at least 2 chars; a lone trailing char is invalid.
        if c0 == nil or c1 == nil then return nil end
        if c2s ~= "" and c2 == nil then return nil end
        if c3s ~= "" and c3 == nil then return nil end
        local v = c0 * 262144 + c1 * 4096 + (c2 or 0) * 64 + (c3 or 0)
        bytes[#bytes + 1] = math.floor(v / 65536) % 256
        if c2 ~= nil then bytes[#bytes + 1] = math.floor(v / 256) % 256 end
        if c3 ~= nil then bytes[#bytes + 1] = v % 256 end
        i = i + 4
    end
    return bytes
end

-------------------------------------------------------------------------------
-- Adler-32 checksum (addition-only; overflow-safe in double precision).
-------------------------------------------------------------------------------
local function adler32(bytes)
    local MOD = 65521
    local a, b = 1, 0
    for i = 1, #bytes do
        a = (a + bytes[i]) % MOD
        b = (b + a) % MOD
    end
    return b * 65536 + a
end

-------------------------------------------------------------------------------
-- Obfuscation keystream — Park-Miller minstd LCG. Deterministic and reversible;
-- makes the code opaque and tamper-evident (paired with the checksum). Product
-- state*16807 peaks near 3.6e13, safely under 2^53.
-------------------------------------------------------------------------------
local function newKeystream()
    local state = KEY_SEED
    return function()
        state = (state * 16807) % 2147483647
        return math.floor(state / 8) % 256
    end
end

local function obfuscate(bytes)
    local ks, out = newKeystream(), {}
    for i = 1, #bytes do out[i] = (bytes[i] + ks()) % 256 end
    return out
end

local function deobfuscate(bytes)
    local ks, out = newKeystream(), {}
    for i = 1, #bytes do out[i] = (bytes[i] - ks()) % 256 end
    return out
end

-------------------------------------------------------------------------------
-- LEB128 unsigned varints for the delta-encoded id stream.
-------------------------------------------------------------------------------
local function writeVarint(out, v)
    while v >= 128 do
        out[#out + 1] = (v % 128) + 128
        v = math.floor(v / 128)
    end
    out[#out + 1] = v
end

--- Read a varint from `bytes` starting at `pos`. Returns (value, nextPos) or
--- nil if the stream is truncated.
local function readVarint(bytes, pos)
    local result, shift = 0, 1
    while true do
        local b = bytes[pos]
        if b == nil then return nil end
        pos = pos + 1
        result = result + (b % 128) * shift
        if b < 128 then break end
        shift = shift * 128
    end
    return result, pos
end

-------------------------------------------------------------------------------
-- Small helpers
-------------------------------------------------------------------------------
local function clampColorByte(c)
    local v = math.floor((c or 0) * 255 + 0.5)
    if v < 0 then return 0 elseif v > 255 then return 255 end
    return v
end

--- Return a new array of the unique numeric ids in `ids`, sorted ascending.
local function uniqueSortedIds(ids)
    local seen, out = {}, {}
    for _, id in ipairs(ids or {}) do
        if type(id) == "number" and id >= 0 and not seen[id] then
            seen[id] = true
            out[#out + 1] = math.floor(id)
        end
    end
    table.sort(out)
    return out
end

-------------------------------------------------------------------------------
-- Encode: (name, ids[, color]) -> share code string
--
-- Body layout (before checksum + obfuscation + base64):
--   [1] body version
--   [1] flags   (bit0 = has color)
--   [1] name length L (bytes, 0-255)
--   [L] name bytes (UTF-8)
--   [3] color r,g,b (only if flags bit0)
--   [2] id count (big-endian)
--   [.] delta-encoded ids as varints
-- Then: [4] Adler-32 of the body (big-endian), whole thing obfuscated + base64.
-------------------------------------------------------------------------------
function CollectionShare.Encode(name, ids, color)
    name = type(name) == "string" and name or ""
    local body = {}
    body[#body + 1] = BODY_VERSION

    local hasColor = type(color) == "table" and color[1] ~= nil
    body[#body + 1] = hasColor and 1 or 0

    local nameBytes = { string.byte(name, 1, #name) }
    local nlen = math.min(#nameBytes, 255)
    body[#body + 1] = nlen
    for i = 1, nlen do body[#body + 1] = nameBytes[i] end

    if hasColor then
        body[#body + 1] = clampColorByte(color[1])
        body[#body + 1] = clampColorByte(color[2])
        body[#body + 1] = clampColorByte(color[3])
    end

    local sorted = uniqueSortedIds(ids)
    local cnt = #sorted
    body[#body + 1] = math.floor(cnt / 256) % 256
    body[#body + 1] = cnt % 256
    local prev = 0
    for _, id in ipairs(sorted) do
        writeVarint(body, id - prev)
        prev = id
    end

    -- Frame body with its checksum, then obfuscate + base64 the lot.
    local ck = adler32(body)
    local framed = {}
    for i = 1, #body do framed[i] = body[i] end
    framed[#framed + 1] = math.floor(ck / 16777216) % 256
    framed[#framed + 1] = math.floor(ck / 65536) % 256
    framed[#framed + 1] = math.floor(ck / 256) % 256
    framed[#framed + 1] = ck % 256

    return MAGIC .. VERSION_CHAR .. base64Encode(obfuscate(framed))
end

-------------------------------------------------------------------------------
-- Decode: share code string -> { name, color, ids } | nil, ERR_*
-------------------------------------------------------------------------------
function CollectionShare.Decode(code)
    if type(code) ~= "string" then return nil, CollectionShare.ERR_MALFORMED end
    code = code:gsub("%s+", "")  -- tolerate wrapped / padded paste
    if #code < 4 or code:sub(1, 3) ~= MAGIC then
        return nil, CollectionShare.ERR_NOT_SHARE
    end
    if code:sub(4, 4) ~= VERSION_CHAR then
        return nil, CollectionShare.ERR_VERSION
    end

    local obf = base64Decode(code:sub(5))
    if not obf or #obf < 6 then return nil, CollectionShare.ERR_MALFORMED end

    local framed = deobfuscate(obf)
    local bodyLen = #framed - 4
    if bodyLen < 4 then return nil, CollectionShare.ERR_MALFORMED end

    local body = {}
    for i = 1, bodyLen do body[i] = framed[i] end
    local got = framed[bodyLen + 1] * 16777216 + framed[bodyLen + 2] * 65536
              + framed[bodyLen + 3] * 256 + framed[bodyLen + 4]
    if adler32(body) ~= got then return nil, CollectionShare.ERR_CORRUPT end

    -- Parse the verified body.
    local pos = 1
    if body[pos] ~= BODY_VERSION then return nil, CollectionShare.ERR_VERSION end
    pos = pos + 1
    local flags = body[pos]; pos = pos + 1
    local hasColor = (flags % 2) == 1

    local nlen = body[pos]; pos = pos + 1
    if nlen == nil or pos + nlen - 1 > bodyLen then return nil, CollectionShare.ERR_MALFORMED end
    local nameChars = {}
    for i = 1, nlen do nameChars[i] = string.char(body[pos]); pos = pos + 1 end
    local name = table.concat(nameChars)

    local color
    if hasColor then
        if pos + 2 > bodyLen then return nil, CollectionShare.ERR_MALFORMED end
        color = { body[pos] / 255, body[pos + 1] / 255, body[pos + 2] / 255 }
        pos = pos + 3
    end

    if pos + 1 > bodyLen then return nil, CollectionShare.ERR_MALFORMED end
    local cnt = body[pos] * 256 + body[pos + 1]; pos = pos + 2

    local ids, prev = {}, 0
    for i = 1, cnt do
        local d, np = readVarint(body, pos)
        if d == nil then return nil, CollectionShare.ERR_MALFORMED end
        pos = np
        prev = prev + d
        ids[i] = prev
    end

    return { name = name, color = color, ids = ids }
end

-------------------------------------------------------------------------------
-- Bridge: Collections <-> share codes. These touch NS.Collections /
-- NS.CatalogData (the codec above does not), so they live here rather than in
-- the pure section.
-------------------------------------------------------------------------------

--- Build a share code for an existing collection. Returns code, or nil + ERR_*.
function CollectionShare.ExportCollection(name)
    local C = NS.Collections
    if not C or not C._db then return nil, CollectionShare.ERR_NO_DB end
    if not C.Exists(name) then return nil, CollectionShare.ERR_NOT_FOUND end

    local set = C._db[name]
    local ids = {}
    if set then
        for id in pairs(set) do
            if type(id) == "number" then ids[#ids + 1] = id end
        end
    end
    local r, g, b = C.GetColor(name)
    return CollectionShare.Encode(name, ids, { r, g, b })
end

local function trim(s)
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

--- Pick a unique, length-valid collection name derived from `desired`,
--- appending " (2)", " (3)", ... on conflict. Returns nil if it can't.
---
--- Every truncation is re-trimmed: a byte-cut that lands on a space would
--- otherwise leave a trailing space. Collections.Create() strips that space
--- when storing, which would desync the name we return (and hand to SetColor /
--- AddItem) from the name actually stored — silently dropping the imported
--- items. Trimming here keeps this function's output stable through Create().
local function uniqueName(desired)
    local C = NS.Collections
    local maxLen = C.MAX_NAME_LEN or 20
    desired = type(desired) == "string" and trim(desired) or ""
    if desired == "" or desired:sub(1, 1) == "_" then desired = "Imported Collection" end
    if #desired > maxLen then desired = trim(desired:sub(1, maxLen)) end
    if not C.Exists(desired) then return desired end
    for i = 2, 999 do
        local suffix = " (" .. i .. ")"
        local base = desired
        if #base + #suffix > maxLen then base = trim(desired:sub(1, maxLen - #suffix)) end
        local cand = base .. suffix
        if not C.Exists(cand) then return cand end
    end
    return nil
end

--- Decode `code` and create a brand-new collection from it (never overwrites
--- an existing one — auto-renames on conflict). Returns:
---   true,  { name, total, added, unknown }   on success
---   false, ERR_*                             on failure
--- where `unknown` counts imported ids not present in the current catalog
--- (still added, so nothing is lost if the recipient later updates).
function CollectionShare.ImportString(code)
    local decoded, err = CollectionShare.Decode(code)
    if not decoded then return false, err end

    local C = NS.Collections
    if not C or not C._db then return false, CollectionShare.ERR_NO_DB end
    if C.Total() >= (C.MAX_COUNT or 20) then return false, CollectionShare.ERR_AT_CAP end

    local name = uniqueName(decoded.name)
    if not name then return false, "duplicate" end

    local ok, reason = C.Create(name)
    if not ok then return false, reason end

    if decoded.color then
        C.SetColor(name, decoded.color[1], decoded.color[2], decoded.color[3])
    end

    local items = (NS.CatalogData and NS.CatalogData.Items) or {}
    local added, unknown = 0, 0
    for _, id in ipairs(decoded.ids) do
        local okAdd, newlyAdded = C.AddItem(name, id)
        if okAdd and newlyAdded then
            added = added + 1
            if items[id] == nil then unknown = unknown + 1 end
        end
    end

    return true, { name = name, total = #decoded.ids, added = added, unknown = unknown }
end
