-- Response utils
-- ==============
--
-- Written by Bernat Romagosa and Michael Ball
--
-- Copyright (C) 2019 by Bernat Romagosa and Michael Ball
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


-- Responses

jsonResponse = function (json)
    return {
        layout = false,
        status = 200,
        readyState = 4,
        json = json or {}
    }
end

-- XML bodies are stored project files, which users write. A browser that
-- navigates to one renders it as a document and runs any XHTML <script> in
-- it, so tell browsers to download it instead and, failing that, to render
-- it in a sandbox with no scripts and no access to this origin. Requests
-- from the editor (XHR / fetch) are not affected by either header.
xmlResponse = function (xml)
    return {
        layout = false,
        status = 200,
        readyState = 4,
        content_type = "application/xml",
        headers = {
            ['Content-Disposition'] = 'attachment; filename="project.xml"',
            ['Content-Security-Policy'] = "default-src 'none'; sandbox",
            ['X-Content-Type-Options'] = 'nosniff'
        },
        xml
    }
end

okResponse = function (message)
    return jsonResponse({ message = message })
end

-- Plain text. Without an explicit content type Lapis sends text/html, and
-- these bodies can hold user-supplied data (a project's thumbnail), which a
-- browser must never render as a page.
local rawResponse = function (contents)
    return {
        layout = false,
        status = 200,
        readyState = 4,
        content_type = 'text/plain',
        contents
    }
end

-- Error messages are plain text. Many of them echo request data (usernames,
-- project names, raw paths), so they are HTML-escaped here before reaching
-- the `message` view, which prints `contents` raw. Pages that intentionally
-- carry markup go through html_message_page with literal strings instead.
local text_to_html = require('lib.util').text_to_html

local html_error = function (self, error, status)
    status = status or 500
    self.locale = package.loaded.locale
    self.locale.language = self.session.locale or 'en'
    self.title = status .. ' Error'
    local message = tostring(error)
    if status > 404 then
        message = 'An unexpected error occurred. ' ..
            'Reach out to contact@snap.berkeley.edu if you continue to ' ..
            'experience trouble. ' ..
            'Please include the details of the following message:\n' ..
            message
    end
    self.contents = text_to_html(message)

    return { render = 'message', status = status }
end

errorResponse = function (self, err, status)
    local headers = self.req and self.req.headers
    local accept = headers and headers['accept'] or ''
    if type(accept) == 'table' then accept = table.concat(accept, ',') end
    local is_html_page = accept:match('text/html')
    if is_html_page then
        return html_error(self, err, status)
    else
        return {
            layout = false,
            status = status or 500,
            readyState = 4,
            json = { errors = { err } }
        }
    end
end

html_message_page = function (self, title, contents, status)
    -- Error requests skip the before filters, so the layout needs a locale.
    if not self.locale then
        self.locale = package.loaded.locale
        self.locale.language = self.session.locale or 'en'
    end
    self.title = title
    self.contents = contents
    return { render = 'message', status = status or 200 }
end

-- Functions above that are assigned without `local` are still globals. New
-- code should take what it needs from this table instead.
return {
    rawResponse = rawResponse,
}
