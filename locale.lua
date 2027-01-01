-- Strings and localization
-- ========================
--
-- Written by Bernat Romagosa and Michael Ball
--
-- Copyright (C) 2021 by Bernat Romagosa and Michael Ball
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
-- along with this program.  If not, see <http://www.gnu.org/licenses/>.

local yield_error = package.loaded.yield_error

local lfs = require('lfs')
local escape_html = require('lib.util').escape_html
local localizer = { locales = {} }

localizer.read_locales = function ()
    -- Read all locales from files under the "locales" directory
    for file in lfs.dir('locales') do
        if file:sub(-#'.lua') == '.lua' then
            local lang_code = file:gsub('.lua','')
            local locale = require('locales/' .. lang_code)
            localizer.locales[lang_code] = locale
        end
    end
    localizer.sort_languages()
end

-- The languages for the language menu, in alphabetical order of the name
-- each language calls itself: { { lang_code = 'ca', lang_name = 'Català' },
-- ... }. Built once, when the locales are read at startup, so pages don't
-- sort on every request. Names in other scripts follow the Latin ones.
localizer.sort_languages = function ()
    local languages = {}
    for lang_code, locale in pairs(localizer.locales) do
        table.insert(languages, {
            lang_code = locale.lang_code or lang_code,
            lang_name = locale.lang_name or lang_code
        })
    end
    table.sort(languages, function (a, b)
        local name_a, name_b = a.lang_name:lower(), b.lang_name:lower()
        if name_a == name_b then return a.lang_code < b.lang_code end
        return name_a < name_b
    end)
    localizer.languages = languages
end

localizer.apply_params = function (string, ...)
    -- Substitutes params of the type @1, @2 in strings.
    -- Params are HTML-escaped, since they're often user data. To pass markup
    -- (or to get plain text for a <title>, prompt() etc.), add an options
    -- table as the last argument:
    --   locale.get('welcome', '<em>!</em>', { escape = false })
    -- Missing strings return nil, so templates can fall back with `or`.
    if not string then return nil end
    local params = { ... }
    local count = select('#', ...)
    local escape = true
    local last = params[count]
    if type(last) == 'table' and last.escape ~= nil then
        escape = last.escape
        params[count] = nil
    end

    -- Replace every placeholder in a single pass, so a param that itself
    -- contains "@2" isn't substituted again.
    return (string:gsub('@(%d+)', function (index)
        local value = params[tonumber(index)]
        if value == nil then return nil end -- leave the placeholder as is
        if escape then return escape_html(value) end
        return tostring(value)
    end))
end

localizer.localize = function (selector, lang_code, ...)
    -- Fetches a locale string and substitutes its params, if any
    local string = localizer.locales[lang_code][selector]
    if string and (string ~= '') then
        return localizer.apply_params(
            localizer.locales[lang_code][selector],
            ...
        )
    else
        -- This string is not localized. Let's return the English one
        string = localizer.locales.en[selector]
        if not string then yield_error('Missing string for ' .. selector) end
        return localizer.apply_params(string, ...)
    end
end

localizer.get = function (selector, ...)
    -- Fetches a locale string in the current localizer language
    return localizer.localize(selector, localizer.language, ...)
end

localizer.at = function (selector)
    -- Fetches the raw string, placeholders and all, for the current language
    return localizer.locales[localizer.language][selector]
end

-- Localization tools

localizer.sorted_keys = function ()
    local keys = {}
    local input_file =
        io.open('locales/en.lua', 'r')
    for line in input_file:lines() do
        local key = line:match('^%s*%a.*=')
        if key and line:match('",') then
            local comment = line:match('", %-%-.*')
            table.insert(
                keys,
                {
                    key = key:sub(1, -3):match('%a.*'),
                    comment = comment and comment:sub(6) or nil
                }
            )
        else
            if line:match('^%s*%-') then
                -- we found a single-line comment
                table.insert(
                    keys,
                    {
                        key = nil,
                        comment = line:match('%-%-.*'):sub(4)
                    }
                )
            end
        end
    end
    return keys
end

localizer.update = function ()
    -- Takes the EN locale file and rebuilds the currently selected locale, line
    -- by line.

    -- just in case we mess it up
    os.execute('cp locales/' .. localizer.language .. '.lua /tmp')

    local input_file = io.open('locales/en.lua', 'r')
    local output_file =
        io.open('locales/' .. localizer.language .. '.lua', 'w+')

    for line in input_file:lines() do
        -- try to extract the key
        local key = line:match('^%s*%a.*=')
        if key and line:match('",') then
            key = key:sub(1, -3):match('%a.*')
            local new_line = line:match('^.*=') -- copy up to the equals sign
            new_line = new_line .. ' "' .. (localizer.at(key) or '') ..'",'

            -- if the line has comments after the value, copy them too
            local comment = line:match('", --.*')
            if comment then new_line = new_line .. comment:sub(3) end

            output_file:write(new_line .. '\n')
        else
            -- copy other stuff (comments, blank lines, returns, locals, etc)
            output_file:write(line .. '\n')
        end
    end

    input_file:close()
    output_file:close()
end

localizer.language = 'en'

localizer.read_locales()

return localizer
