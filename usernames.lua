-- Username rules
-- ==============
--
-- Cleaning usernames before they are stored, and spotting usernames that
-- imitate a reserved name.
--
-- A cloud backend for Snap!
-- Written by Bernat Romagosa and Michael Ball
--
-- Copyright (C) 2026 by Bernat Romagosa and Michael Ball
--
-- This file is part of Snap Cloud.
--
-- Snap Cloud is free software: you can redistribute it and/or modify
-- it under the terms of the GNU Affero General Public License as
-- published by the Free Software Foundation, either version 3 of
-- the License, or (at your option) any later version.
--
-- This program is distributed in the hope that it will be useful,
-- but WITHOUT ANY WARRANTY; without even the implied warranty of
-- MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
-- GNU Affero General Public License for more details.
--
-- You should have received a copy of the GNU Affero General Public License
-- along with this program.  If not, see <http://www.gnu.org/licenses/>.-

-- Two separate jobs, deliberately kept apart:
--
--   clean(name)     What gets stored. Removes only what nobody can see:
--                   surrounding whitespace, control characters and invisible
--                   formatting characters. Letters are never changed, so
--                   emoji, CJK, accented and right-to-left names survive
--                   exactly as typed.
--
--   skeleton(name)  Never stored. A plain a-z0-9 rendering of how the name
--                   *looks*, used only to compare it with the reserved
--                   names, so "аdmin" (Cyrillic а), "ａｄｍｉｎ", "𝐚𝐝𝐦𝐢𝐧",
--                   "a.d.m.i.n" and "ádmin" all read as "admin". Characters
--                   with no Latin look-alike (emoji, CJK, ...) are kept as
--                   they are, so they can never match a reserved name.

local reserved_usernames = require('models.reserved_usernames')

local usernames = {}

-- UTF-8 ----------------------------------------------------------------------

-- Calls fn(codepoint, bytes) for each character. A byte that is not valid
-- UTF-8 is passed as (nil, byte) so nothing is ever silently dropped.
local function each_char (str, fn)
    local i, len = 1, #str
    while i <= len do
        local b = str:byte(i)
        local size, cp
        if b < 0x80 then size, cp = 1, b
        elseif b >= 0xC2 and b <= 0xDF then size, cp = 2, b - 0xC0
        elseif b >= 0xE0 and b <= 0xEF then size, cp = 3, b - 0xE0
        elseif b >= 0xF0 and b <= 0xF4 then size, cp = 4, b - 0xF0
        end
        if size and i + size - 1 <= len then
            for j = i + 1, i + size - 1 do
                local c = str:byte(j)
                if c < 0x80 or c > 0xBF then size = nil break end
                cp = cp * 64 + (c - 0x80)
            end
        else
            size = nil
        end
        if size then
            fn(cp, str:sub(i, i + size - 1))
            i = i + size
        else
            fn(nil, str:sub(i, i))
            i = i + 1
        end
    end
end

local function in_ranges (cp, ranges)
    for i = 1, #ranges, 2 do
        if cp >= ranges[i] and cp <= ranges[i + 1] then return true end
    end
    return false
end

-- What clean() removes --------------------------------------------------------

-- Removed wherever they appear: these are never visible, and a name with one
-- inside looks identical to the name without it.
local invisible = {
    0x0000, 0x001F,     -- control characters (tab, newline, ...)
    0x007F, 0x009F,     -- delete and C1 controls
    0x00AD, 0x00AD,     -- soft hyphen
    0x061C, 0x061C,     -- Arabic letter mark
    0x180E, 0x180E,     -- Mongolian vowel separator
    0x200B, 0x200B,     -- zero width space
    0x200E, 0x200F,     -- left-to-right / right-to-left marks
    0x2028, 0x202E,     -- line/paragraph separators, bidi embeddings+overrides
    0x2060, 0x2064,     -- word joiner, invisible operators
    0x2066, 0x2069,     -- bidi isolates
    0xFEFF, 0xFEFF,     -- byte order mark / zero width no-break space
    0xFFF9, 0xFFFB,     -- interlinear annotation
}

-- Removed only at the start and end. Inside a name these are either visible
-- (a space) or needed: the zero width joiner builds emoji like 👩‍🚀, and the
-- zero width non-joiner is ordinary spelling in Persian and several Indic
-- languages.
local edge_only = {
    0x0020, 0x0020,     -- space
    0x00A0, 0x00A0,     -- no-break space
    0x1680, 0x1680,     -- Ogham space
    0x2000, 0x200A,     -- en/em/thin/hair spaces
    0x200C, 0x200D,     -- zero width non-joiner / joiner
    0x202F, 0x202F,     -- narrow no-break space
    0x205F, 0x205F,     -- medium mathematical space
    0x3000, 0x3000,     -- ideographic (CJK) space
}

-- The username as it should be stored. Returns nil for anything that is not
-- a string or number.
function usernames.clean (name)
    if type(name) == 'number' then name = tostring(name) end
    if type(name) ~= 'string' then return nil end

    local chars, edge = {}, {}
    each_char(name, function (cp, bytes)
        if cp and in_ranges(cp, invisible) then return end
        table.insert(chars, bytes)
        table.insert(edge, cp ~= nil and in_ranges(cp, edge_only))
    end)

    local first, last = 1, #chars
    while first <= last and edge[first] do first = first + 1 end
    while last >= first and edge[last] do last = last - 1 end
    return table.concat(chars, '', first, last)
end

-- Look-alikes -----------------------------------------------------------------

-- Dropped from the skeleton: accents and other marks that stack on a letter,
-- and characters that only change how a neighbour is drawn.
local skeleton_ignored = {
    0x0300, 0x036F,     -- combining diacritical marks
    0x0483, 0x0489,     -- Cyrillic combining marks
    0x1AB0, 0x1AFF,     -- combining diacritical marks extended
    0x1DC0, 0x1DFF,     -- combining diacritical marks supplement
    0x200C, 0x200D,     -- zero width non-joiner / joiner
    0x20D0, 0x20FF,     -- combining marks for symbols (keycaps, ...)
    0xFE00, 0xFE0F,     -- variation selectors
    0xFE20, 0xFE2F,     -- combining half marks
    0xE0100, 0xE01EF,   -- variation selectors supplement
}

-- Dropped from the skeleton so "a.d.m.i.n", "_admin_" and "ad min" read as
-- "admin". (ASCII punctuation and spaces are handled by a pattern below.)
local skeleton_separators = {
    0x00A0, 0x00A0, 0x00B7, 0x00B7, 0x1680, 0x1680, 0x2000, 0x200A,
    0x2010, 0x2027, 0x202F, 0x202F, 0x205F, 0x205F, 0x2219, 0x2219,
    0x22C5, 0x22C5, 0x30FB, 0x30FB, 0x3000, 0x3000, 0xFF65, 0xFF65,
}

-- Single characters that look like a Latin letter.
local look_alikes = {}

local function map (letters, codepoints)
    assert(#letters == #codepoints, 'look-alike table is misaligned')
    for i, cp in ipairs(codepoints) do
        local letter = letters:sub(i, i)
        if letter ~= '?' then look_alikes[cp] = letter end
    end
end

local function range (from, to)
    local list = {}
    for cp = from, to do table.insert(list, cp) end
    return list
end

-- Latin-1 letters, U+00C0-U+00FF ("?" has no single-letter look-alike).
map('aaaaaa?ceeeeiiiidnooooo?ouuuuy??' .. 'aaaaaa?ceeeeiiiidnooooo?ouuuuy?y',
    range(0x00C0, 0x00FF))
-- Latin Extended-A, U+0100-U+017F.
map(('a'):rep(6) .. ('c'):rep(8) .. ('d'):rep(4) .. ('e'):rep(10) ..
    ('g'):rep(8) .. ('h'):rep(4) .. ('i'):rep(10) .. '??' .. 'jj' .. 'kkk' ..
    ('l'):rep(10) .. ('n'):rep(9) .. ('o'):rep(6) .. '??' .. ('r'):rep(6) ..
    ('s'):rep(8) .. ('t'):rep(6) .. ('u'):rep(12) .. 'ww' .. 'yyy' ..
    ('z'):rep(6) .. 's',
    range(0x0100, 0x017F))
-- Cyrillic: А В Е К М Н О Р С Т У Х, а в г е к м н о п р с т у х,
-- and ё ѕ і ј Ѕ І Ј Ӏ ӏ һ ԁ ԛ ԝ.
map('abekmhopctyx' .. 'abrekmhonpctyx' .. 'esijsijllhdqw', {
    0x0410, 0x0412, 0x0415, 0x041A, 0x041C, 0x041D, 0x041E, 0x0420, 0x0421,
    0x0422, 0x0423, 0x0425,
    0x0430, 0x0432, 0x0433, 0x0435, 0x043A, 0x043C, 0x043D, 0x043E, 0x043F,
    0x0440, 0x0441, 0x0442, 0x0443, 0x0445,
    0x0451, 0x0455, 0x0456, 0x0458, 0x0405, 0x0406, 0x0408, 0x04C0, 0x04CF,
    0x04BB, 0x0501, 0x051B, 0x051D,
})
-- Greek: Α Β Ε Ζ Η Ι Κ Μ Ν Ο Ρ Τ Υ Χ, α β ε η ι κ ν ο ρ τ υ χ ω, ϲ ϳ.
map('abezhikmnoptyx' .. 'abenikvoptuxw' .. 'cj', {
    0x0391, 0x0392, 0x0395, 0x0396, 0x0397, 0x0399, 0x039A, 0x039C, 0x039D,
    0x039F, 0x03A1, 0x03A4, 0x03A5, 0x03A7,
    0x03B1, 0x03B2, 0x03B5, 0x03B7, 0x03B9, 0x03BA, 0x03BD, 0x03BF, 0x03C1,
    0x03C4, 0x03C5, 0x03C7, 0x03C9,
    0x03F2, 0x03F3,
})
-- Small capitals and IPA letters: ᴀ ʙ ᴄ ᴅ ᴇ ɢ ʜ ɪ ᴊ ᴋ ʟ ᴍ ɴ ᴏ ᴘ ʀ ꜱ ᴛ ᴜ ᴠ ᴡ ʏ ᴢ,
-- and ɑ ɡ ɩ.
map('abcdeghijklmnoprstuvwyz' .. 'agi', {
    0x1D00, 0x0299, 0x1D04, 0x1D05, 0x1D07, 0x0262, 0x029C, 0x026A, 0x1D0A,
    0x1D0B, 0x029F, 0x1D0D, 0x0274, 0x1D0F, 0x1D18, 0x0280, 0xA731, 0x1D1B,
    0x1D1C, 0x1D20, 0x1D21, 0x028F, 0x1D22,
    0x0251, 0x0261, 0x0269,
})

local A, a, zero = ('A'):byte(), ('a'):byte(), ('0'):byte()

-- Whole blocks that are a styled copy of the alphabet or the digits.
local function styled_ascii (cp)
    -- Fullwidth forms: ！ to ～ are ASCII ! to ~, shifted.
    if cp >= 0xFF01 and cp <= 0xFF5E then return cp - 0xFEE0 end
    -- Mathematical bold, italic, script, fraktur, double-struck, sans-serif
    -- and monospace letters: 13 alphabets of A-Z then a-z.
    if cp >= 0x1D400 and cp <= 0x1D6A3 then
        local offset = (cp - 0x1D400) % 52
        return offset < 26 and (A + offset) or (a + offset - 26)
    end
    -- Mathematical digits: 5 sets of 0-9.
    if cp >= 0x1D7CE and cp <= 0x1D7FF then
        return zero + (cp - 0x1D7CE) % 10
    end
    -- Circled Ⓐ-Ⓩ and ⓐ-ⓩ.
    if cp >= 0x24B6 and cp <= 0x24CF then return A + cp - 0x24B6 end
    if cp >= 0x24D0 and cp <= 0x24E9 then return a + cp - 0x24D0 end
    -- Squared 🄰, negative circled 🅐 and negative squared 🅰 capitals.
    -- (Flag letters, U+1F1E6-U+1F1FF, are left alone: they draw as flags.)
    for _, start in ipairs({ 0x1F130, 0x1F150, 0x1F170 }) do
        if cp >= start and cp <= start + 25 then return A + cp - start end
    end
end

-- Digits commonly typed in place of a letter. "1" stands for either "i" or
-- "l", so skeletons() below tries both.
local digit_letters = {
    ['0'] = 'o', ['3'] = 'e', ['4'] = 'a', ['5'] = 's', ['7'] = 't'
}

-- A lowercase rendering of how a name looks. Returns two results: the
-- skeleton, and the same with digits read as the letters they resemble
-- except for "1", which the caller substitutes.
function usernames.skeleton (name)
    local out = {}
    each_char(tostring(name), function (cp, bytes)
        if not cp then table.insert(out, bytes) return end
        if in_ranges(cp, skeleton_ignored) or in_ranges(cp, invisible) or
                in_ranges(cp, skeleton_separators) then
            return
        end
        local ascii = styled_ascii(cp)
        if ascii then bytes = string.char(ascii) end
        if #bytes == 1 then
            -- ASCII: drop spaces and punctuation, lowercase the rest.
            if not bytes:match('[%s%p%c]') then
                table.insert(out, bytes:lower())
            end
        else
            table.insert(out, look_alikes[cp] or bytes)
        end
    end)
    return table.concat(out)
end

-- The longest username, in characters (not bytes, so a name in Chinese or
-- one with emoji gets the same room as one in English).
usernames.MAX_LENGTH = 64

function usernames.length (name)
    local count = 0
    each_char(tostring(name), function () count = count + 1 end)
    return count
end

-- True when a name contains "%" followed by two hex digits, which a URL
-- decoder would turn into a single byte ("%20" into a space).
function usernames.has_url_escape (name)
    return tostring(name):find('%%%x%x') ~= nil
end

-- Every reading of a name worth checking against the reserved list.
local function skeletons (name)
    local plain = usernames.skeleton(name)
    local letters = plain:gsub('[03457]', digit_letters)
    return {
        plain,
        (letters:gsub('1', 'i')),
        (letters:gsub('1', 'l')),
    }
end

-- Returns the reserved pattern a name imitates, or nil. Each entry in
-- models/reserved_usernames.lua is a Lua pattern that must match the whole
-- skeleton, so "mod" reserves "mod" and "M.O.D" but not "modern".
function usernames.reserved_match (name)
    for _, candidate in ipairs(skeletons(name)) do
        for pattern, _ in pairs(reserved_usernames) do
            if candidate:match('^' .. pattern .. '$') then return pattern end
        end
    end
    return nil
end

return usernames
