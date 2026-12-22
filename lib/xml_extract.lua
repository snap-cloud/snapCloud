-- Pull a piece of text out of a project's XML without parsing the XML
-- ====================================================================
--
-- The server only ever needs two things from a project file: its <notes>
-- and its <thumbnail>. Building a tree of the whole document for that is
-- slow for big projects and unsafe for hostile ones: the XML library we
-- used recursed once per nesting level, so a deeply nested file overflowed
-- the stack and killed the nginx worker (a crash pcall cannot catch).
--
-- A plain search for the opening and closing tag is enough, because Snap!
-- writes `<`, `>` and `&` in text and attribute values as entities, so the
-- literal text `<notes>` cannot appear anywhere but at the real element.
-- Plain searches take time proportional to the file size, never more.

local xml_extract = {}

local named_entities = {
    lt = '<', gt = '>', amp = '&', quot = '"', apos = "'"
}

local function utf8_char (code)
    if not code or code < 0 or code > 0x10FFFF then return '' end
    if code < 0x80 then
        return string.char(code)
    elseif code < 0x800 then
        return string.char(
            0xC0 + math.floor(code / 0x40),
            0x80 + code % 0x40)
    elseif code < 0x10000 then
        return string.char(
            0xE0 + math.floor(code / 0x1000),
            0x80 + math.floor(code / 0x40) % 0x40,
            0x80 + code % 0x40)
    end
    return string.char(
        0xF0 + math.floor(code / 0x40000),
        0x80 + math.floor(code / 0x1000) % 0x40,
        0x80 + math.floor(code / 0x40) % 0x40,
        0x80 + code % 0x40)
end

-- Turn the five XML entities and numeric references back into characters.
-- Anything else that looks like an entity is left as it was written.
function xml_extract.unescape (text)
    return (text:gsub('&(#?)(%w+);', function (hash, name)
        if hash == '' then return named_entities[name] end
        local code = name:match('^[xX](%x+)$')
        if code then return utf8_char(tonumber(code, 16)) end
        if name:match('^%d+$') then return utf8_char(tonumber(name)) end
    end))
end

-- The raw text between the first <tag> and the </tag> that follows it, or
-- nil when the document has no such element (or it is empty or unclosed).
function xml_extract.raw_text (document, tag)
    if type(document) ~= 'string' then return nil end
    local _, open_end = document:find('<' .. tag .. '>', 1, true)
    if not open_end then return nil end
    local close_start = document:find('</' .. tag .. '>', open_end + 1, true)
    if not close_start or close_start == open_end + 1 then return nil end
    return document:sub(open_end + 1, close_start - 1)
end

-- Same, with entities decoded: what a parser would report as the text.
function xml_extract.text (document, tag)
    local raw = xml_extract.raw_text(document, tag)
    return raw and xml_extract.unescape(raw)
end

return xml_extract
