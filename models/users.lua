-- Snap!Cloud User Model
-- =====================
--
-- A cloud backend for Snap!
-- Written by Bernat Romagosa and Michael Ball
--
-- Copyright (C) 2024 by Bernat Romagosa and Michael Ball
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

local Model = package.loaded.Model
local util = require('lapis.util')
local escape = util.escape
local username_rules = require('usernames')

-- Generated schema dump: (do not edit)
--
-- CREATE VIEW active_users AS
--  SELECT users.id,
--   users.created,
--   users.username,
--   users.email,
--   users.salt,
--   users.password,
--   users.about,
--   users.location,
--   users.verified,
--   users.role,
--   users.deleted,
--   users.unique_email,
--   users.bad_flags,
--   users.is_teacher,
--   users.creator_id,
--   users.remember_token
--    FROM public.users
--   WHERE (users.deleted IS NULL);
--

-- API path for actions on a user, with the username URL-encoded, e.g.
--   user:api_path('set_role') -> '/users/some%2Fname/set_role'
-- Deleted users live under /zombies. Use this instead of building paths from
-- usernames in templates:
--   cloud.post(<%- util.js_string(item:api_path('verify')) %>)
local function api_path (self, action)
    local base = (self.deleted and '/zombies/' or '/users/') ..
        escape(self.username)
    return action and (base .. '/' .. action) or base
end

local ActiveUsers = Model:extend('active_users', {
    api_path = api_path,
    type = 'user',
    constraints = {
        username = function (self, value)
            local username = username_rules.clean(value)
            if not username or username == '' then
                return 'The username cannot be empty.'
            end
            -- Stored names carry no surrounding whitespace or invisible
            -- characters. Callers clean the name first; this catches any
            -- that forget.
            if username ~= value then
                return 'The username cannot start or end with a space, ' ..
                    'or contain invisible characters.'
            end
            if #username < 4 then
                return 'The username must be at least 4 characters long.'
            end
            if username_rules.length(username) > username_rules.MAX_LENGTH then
                return 'The username must be at most ' ..
                    username_rules.MAX_LENGTH .. ' characters long.'
            end
            -- A "%" followed by two hex digits reads as a URL escape. The
            -- before filter in app.lua decodes request values that are
            -- already decoded, so "100%dave" would be looked up as "100"
            -- plus the byte 0xDA and never found (or rejected by Postgres
            -- as invalid UTF-8, a 500). A lone "%" is harmless.
            if username_rules.has_url_escape(username) then
                return 'The username cannot contain a "%" followed by ' ..
                    'two letters or digits that form a URL escape, ' ..
                    'like "%20".'
            end
            -- Reserved names, including look-alike spellings of them.
            if username_rules.reserved_match(username) then
                return 'The username "' .. username .. '" is reserved.'
            end
        end,
        email = function (self, value)
            if not value or value == '' then
                return 'email must be present'
            end
            value = util.trim(tostring(value))
            if #value < 6 then
                return 'email must be at least 6 characters'
            elseif not string.find(value, "@") then
                return 'email must contain an "@"'
            end
        end
    },
    relations = {
        {'collections', has_many = 'Collections'},
        {'editable_collections',
            fetch = function (self)
                return package.loaded.Collections:select(
                    [[WHERE (collections.creator_id = ? OR editor_ids @> array[?]) OR
                        collections.free_for_all]],
                    self.id,
                    self.id,
                    { fields = 'name, collections.id' }
                )
            end
        },
        {'ffa_collections',
            fetch = function (self)
                return package.loaded.Collections:select(
                    [[WHERE collections.creator_id = ? AND collections.free_for_all]],
                    self.id,
                    { fields = 'name, collections.id' }
                )
            end
        },
        {'public_collections',
            fetch = function (self)
                return package.loaded.Collections:select(
                    [[WHERE collections.creator_id = ? AND published ]],
                    self.id,
                    { fields = 'name, collections.id' }
                )
            end
        },
        {'project_count',
            fetch = function (self)
                return package.loaded.Projects:select(
                    'WHERE username = ?',
                    self.username,
                    { fields = 'count(*) as count' }
                )[1].count
            end
        },
    },
    follows = function (self, a_user)
        return package.loaded.Followers:find({
            follower_id = self.id,
            followed_id = a_user.id
        }) ~= nil
    end,
    isadmin = function (self)
        return self.role == 'admin'
    end,
    ismoderator = function (self)
        return self.role == 'moderator'
    end,
    isbanned = function (self)
        return self.role == 'banned'
    end,
    -- SQL fragment for public user listings (/users, search). Students,
    -- banned, and never-verified accounts are hidden from everyone below
    -- reviewer; reviewers and above see all accounts.
    public_visibility_clause = function (_self, viewer)
        if viewer and viewer:has_min_role('reviewer') then
            return ''
        end
        return " AND role NOT IN ('student', 'banned') AND verified = true"
    end,
    is_student = function (self)
        return self.role == 'student'
    end,
    has_min_role = function (self, expected_role)
        return package.loaded.Users.roles[self.role] >=
            package.loaded.Users.roles[expected_role]
    end,
    has_one_of_roles = function (self, roles)
        for _, role in pairs(roles) do
            if self.role == role then
                return true
            end
        end
        return false
    end,
    url_for = function (self, purpose)
        local urls = {
            site = '/user?username=' .. escape(self.username),
            projects = '/user_projects/' .. escape(self.username),
            collections = '/user_collections/' .. escape(self.username)
        }
        return urls[purpose]
    end,
    logging_params = function (self)
        -- Identifying info, excluding email (PII)
        return { id = self.id, username = self.username }
    end,
    discourse_email = function (self)
        if self.unique_email ~= nil and self.unique_email ~= '' then
            return self.unique_email
        end
        return self:ensure_unique_email()
    end,
    ensure_unique_email = function (self)
        -- If a user is new, then their "unique email" is an unmodified email
        -- address.
        -- When emails are not unique, we will create a new unique email.
        -- Unique emails take the form:
        --                      original-address+snap-id-01234@original.domain
        local unique_email = self.email
        if self:shares_email_with_others() then
            unique_email =
                string.gsub(self.email, '@', '+snap-id-' .. self.id .. '@')
        end
        self:update({ unique_email = unique_email })
        return unique_email
    end,
    shares_email_with_others = function (self)
        local count = package.loaded.AllUsers:count("unique_email ilike ?", self.email)
        return count > 0
    end,
    cannot_access_forum = function (self)
        return self:is_student() or self:isbanned() or self.validated == false
    end,
    -- Generate and persist a fresh remember_token, invalidating every
    -- existing session cookie for this user. Returns the new token so the
    -- caller can refresh the current session if it wants to stay logged in.
    rotate_remember_token = function (self)
        local new_token = secure_token()
        self:update({ remember_token = new_token })
        return new_token
    end,
    -- Lazy issue: ensure the user has a remember_token, returning the
    -- current value (or a freshly generated one). Used at login time so
    -- accounts created before this column existed get a token on first use.
    ensure_remember_token = function (self)
        if self.remember_token and self.remember_token ~= '' then
            return self.remember_token
        end
        return self:rotate_remember_token()
    end
})


ActiveUsers.MIN_PASSWORD_LENGTH = 8

ActiveUsers.validations = {
    -- The model's username check above enforces the maximum length.
    { 'username', exists = true, min_length = 4 },
    { 'password', exists = true, min_length = ActiveUsers.MIN_PASSWORD_LENGTH },
    { 'email', exists = true, min_length = 5 }
}

ActiveUsers.roles = {
    admin = 5,
    moderator = 4,
    reviewer = 3,
    standard = 2,
    student = 1,
    banned = 0
}

package.loaded.DeletedUsers = Model:extend('deleted_users', {
    api_path = api_path
})

-- Used for queries across the entire users table.
package.loaded.AllUsers = Model:extend('users')

return ActiveUsers
