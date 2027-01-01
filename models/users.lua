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
    -- The roles this user may give `target` from the user admin UI, in
    -- display order. An empty list means the role can't be changed at all.
    -- This is the single source of truth for both the role menu and the
    -- set_role API (see assert_can_set_role).
    --   * Only moderators and admins can change roles.
    --   * Nobody can be made an admin here; that requires database access.
    --   * A student can only become a standard account. (The account stays
    --     linked to the teacher who created it, but that teacher's rights
    --     over it end: see is_teacher_of.)
    --   * Moderators can't change the role of admins, nor their own.
    --   * 'student' is never in this list: a student needs a teacher, so
    --     that goes through make_student instead (see can_make_student).
    assignable_roles = function (self, target)
        if not target or not self:has_min_role('moderator') then
            return {}
        end
        if target.role == 'student' then
            return { 'standard' }
        end
        if not self:isadmin()
                and (target:isadmin() or target.id == self.id) then
            return {}
        end
        return { 'standard', 'reviewer', 'moderator', 'banned' }
    end,
    -- Whether this user is the teacher in charge of `target`: they created
    -- the account and it is still a student account. Once an account is no
    -- longer a student, its former teacher has no say over it, even though
    -- creator_id still names them.
    is_teacher_of = function (self, target)
        return (self.is_teacher and target ~= nil
            and target.creator_id == self.id
            and target.role == 'student') or false
    end,
    -- Whether this user may change the username and email of `target`,
    -- which is enough to take the account over: anybody whose role they
    -- could change (so not a moderator for an admin, nor for themselves),
    -- and a teacher for their own students.
    can_manage_account = function (self, target)
        if not target then return false end
        return #self:assignable_roles(target) > 0
            or self:is_teacher_of(target)
    end,
    -- Whether this user may end all of `target`'s sessions: their own, and
    -- those of any account they can manage.
    can_force_logout = function (self, target)
        if not target then return false end
        return target.id == self.id or self:can_manage_account(target)
    end,
    -- Whether this user may be handed a password reset link for `target`,
    -- in place of it being emailed: admins, and teachers for their own
    -- students, who often have no email address of their own.
    can_get_reset_link = function (self, target)
        if not target then return false end
        return self:isadmin() or self:is_teacher_of(target)
    end,
    -- Whether this user can be made the teacher of `student`: a teacher in
    -- good standing, who is not a student themselves, and not the very
    -- account that would become their student.
    can_teach = function (self, student)
        return (self.is_teacher
            and not self:is_student()
            and not self:isbanned()
            and student ~= nil
            and self.id ~= student.id) or false
    end,
    -- Whether this user may turn `target` into a student account (the
    -- make_student API, which also needs the teacher who'll own it).
    -- Anyone whose role this user can change qualifies, except themselves,
    -- existing students, and teachers, who'd leave their own students
    -- orphaned.
    can_make_student = function (self, target)
        return #self:assignable_roles(target) > 0
            and target.id ~= self.id
            and not target:is_student()
            and not target.is_teacher
    end,
    can_assign_role = function (self, target, role)
        for _, assignable in ipairs(self:assignable_roles(target)) do
            if assignable == role then
                return true
            end
        end
        return false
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

-- The exact name first: some older accounts have capitals or spaces at
-- the ends of their usernames, and would never be found if the name were
-- tidied up before looking.
function ActiveUsers:find_by_username(username)
    if type(username) ~= 'string' or username == '' then return nil end
    local user = self:find({ username = username })
    if user then return user end
    local tidy = util.trim(username):lower()
    if tidy == '' or tidy == username then return nil end
    return self:find({ username = tidy })
end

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
