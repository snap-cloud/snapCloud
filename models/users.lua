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
        -- TODO: add conatrains for usernames, etc.
        -- username = function(self, value) end,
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
    -- May this user act on target's account: change the email or username it
    -- is known by, and whatever else amounts to controlling the account?
    -- Answers true or false and never raises, whatever target is.
    --   * Admins may manage every account, other admins and their own included
    --     (they can already become and set the role of any user).
    --   * Moderators may manage their own account and accounts whose role
    --     ranks strictly below moderator. Not other moderators, not admins.
    --   * Teachers may manage the learner accounts they created, for as long
    --     as the learner's role ranks strictly below the teacher's.
    --   * Nobody else may manage anyone through this rule. What every user
    --     can do to their own account (with their password) is not decided
    --     here.
    -- Controllers should not call this directly to protect an action; use the
    -- assert_can_manage_user guard in validation.lua.
    can_manage = function (self, target)
        local roles = package.loaded.Users.roles
        if type(target) ~= 'table' or not target.id then return false end
        local own_rank, target_rank = roles[self.role], roles[target.role]
        if not own_rank then return false end
        if self.role == 'admin' then return true end
        if own_rank >= roles.moderator and target.id == self.id then
            return true
        end
        if not target_rank or own_rank <= target_rank then return false end
        if own_rank >= roles.moderator then return true end
        return (self.is_teacher and self.id ~= nil
            and target.creator_id == self.id) or false
    end,
    -- Which roles may this user give to target through the site?
    -- Returns a set ({ role = true }); empty when nothing is allowed. Never
    -- raises. Controllers use the assert_can_set_role guard in validation.lua;
    -- the profile view uses this to list only the roles that will work.
    --   * The admin role is console-only: nobody is made an admin, and no
    --     admin's role is changed, through the site (see docs/ROLES.md).
    --   * Only admins appoint (or demote) moderators.
    --   * Moderators set reviewer, standard and banned on accounts ranking
    --     below moderator.
    --   * A learner account (one a teacher created) is only ever a student
    --     or banned, so unbanning it cannot hand it a wider role.
    settable_roles_for = function (self, target)
        local roles = package.loaded.Users.roles
        if type(target) ~= 'table' or not target.id then return {} end
        local own_rank, target_rank = roles[self.role], roles[target.role]
        if not own_rank or not target_rank then return {} end
        if own_rank < roles.moderator then return {} end
        if target.role == 'admin' or target.id == self.id then return {} end
        if target.role == 'moderator' and self.role ~= 'admin' then
            return {}
        end
        if target.role == 'student' or
                (target.role == 'banned' and target.creator_id) then
            return { student = true, banned = true }
        end
        local allowed = { reviewer = true, standard = true, banned = true }
        if self.role == 'admin' then allowed.moderator = true end
        return allowed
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
    { 'username', exists = true, min_length = 4, max_length = 200 },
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
