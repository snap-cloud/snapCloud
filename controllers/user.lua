-- User controller
-- ===============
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

local util = package.loaded.util
local validate = package.loaded.validate
local db = package.loaded.db
local yield_error = package.loaded.yield_error
local assert_error = package.loaded.app_helpers.assert_error
local capture_errors = package.loaded.capture_errors
local socket = require('socket')
local app = package.loaded.app
local respond_to = package.loaded.respond_to
local csrf = require("lapis.csrf")
local resty_sha512 = package.loaded.resty_sha512
local resty_string = package.loaded.resty_string

local Users = package.loaded.Users
local DeletedUsers = package.loaded.DeletedUsers
local AllUsers = package.loaded.AllUsers
local Collections = package.loaded.Collections
local Projects = package.loaded.Projects
local Tokens = package.loaded.Tokens
local Followers = package.loaded.Followers

require 'responses'
require 'passwords'
local validations = require('validation')
local assert_current_user_logged_in = validations.assert_current_user_logged_in
local assert_exists = validations.assert_exists
local validate_token = validations.validate_token
local order_by_clause = validations.order_by_clause
local filter_clause = validations.filter_clause

-- Columns that requests may sort or filter users by. Anything else is
-- rejected, as these names end up spliced straight into SQL.
local sortable_columns = { created = true, username = true }
-- Keep in sync with the sort dropdown in views/admin/user_admin.etlua
local admin_sortable_columns = {
    created = true, username = true, email = true,
    session_count = true, last_login_at = true
}
-- Keep in sync with the filter dropdowns in views/admin/user_admin.etlua
local filterable_columns = { verified = true, is_teacher = true, role = true }
-- Local Snap!Cloud functions
local utils = require('lib.util')
local escape_html = utils.escape_html

-- Rotate the target user's remember_token (kicking every other session
-- for that account) and, if the target IS the requestor, slide the new
-- token into the current cookie so the requestor stays logged in.
local function rotate_token_and_sync_session(self, user)
    if not user then return end
    local new_token = user:rotate_remember_token()
    if self.current_user and user.id == self.current_user.id then
        self.session.remember_token = new_token
    end
end

UserController = {
    run_query = function (self, query)
        -- page_number is printed into the paginator's <script>, so it must be
        -- a number, never the raw request string.
        self.params.page_number = tonumber(self.params.page_number) or 1
        if not self.table then self.table = Users end

        -- Apply filters from params. They look like filter_verified=true or
        -- filter_role=reviewer, and only whitelisted fields are accepted.
        -- Only /user_admin sets apply_filters; every other listing built on
        -- this query, including the public /users page, ignores them.
        local filters = ''
        local sortable = sortable_columns
        if self.apply_filters then
            filters = filter_clause(self.params, filterable_columns)
            sortable = admin_sortable_columns
            if self.params.filter_order_by and
                    self.params.filter_order_by ~= '' then
                self.params.order = self.params.filter_order_by
            end
        end

        -- Only those who can already see email addresses search by them:
        -- moderators and above, and teachers over their own learners.
        local search_clause = ''
        if self.params.search_term then
            local pattern = '%' .. tostring(self.params.search_term) .. '%'
            if self.search_email or (self.current_user and
                    self.current_user:has_min_role('moderator')) then
                search_clause = db.interpolate_query(
                    ' AND (username ILIKE ? OR email ILIKE ?)',
                    pattern, pattern)
            else
                search_clause =
                    db.interpolate_query(' AND username ILIKE ?', pattern)
            end
        end

        local paginator = self.table:paginated(
            query ..
                search_clause ..
                filters ..
                ' ORDER BY ' .. order_by_clause(
                    self.params.order, sortable, 'created') ..
                ' NULLS LAST',
            {
                per_page = self.items_per_page or 15,
                fields = self.fields or '*'
            }
        )

        if not self.ignore_page_count then
            self.num_pages = paginator:num_pages()
        end

        return paginator:get_page(self.params.page_number)
    end,
    fetch = capture_errors(function (self)
        -- just to be able to reuse the existing run_query structure:
        if not self.params.order then self.params.order = 'username' end
        -- Moderators pass the reviewer check, so /user_admin stays unfiltered.
        return UserController.run_query(
            self,
            'WHERE true' .. Users:public_visibility_clause(self.current_user)
        )
    end),
    zombies = capture_errors(function (self)
        self.table = DeletedUsers
        return UserController.fetch(self)
    end),
    current = capture_errors(function (self)
        if self.current_user then
            self.session.verified = self.current_user.verified
            self.session.user_id = self.current_user.id
        elseif self.session.username == '' then
            self.session.role = nil
            self.session.verified = false
            self.session.user_id = nil
        end

        if (self.session.first_access == nil) then
            self.session.first_access = os.time()
        end

        if (self.session.access_id == nil) then
            -- just to uniquely identify the session
            self.session.access_id =
                socket.gettime() .. '-' .. math.random()
        end

        return jsonResponse({
            username = self.session.username,
            role = self.session.role,
            verified = self.session.verified,
            id = self.session.user_id
        })
    end),
    login = capture_errors(function (self)
        rate_limit(self)
        -- Do not reveal whether the user exists or not
        assert_queried_user_exists(self, err.wrong_password)
        local password = self.params.password
        if not password then yield_error(err.wrong_password) end
        -- Read-only maintenance: let people sign in (to export their work) but
        -- skip every DB write below, which would fail on the read-only DB.
        local in_maintenance =
            package.loaded.maintenance and package.loaded.maintenance.mode
        if verify_password(
                password,
                self.queried_user.password,
                self.queried_user.salt) then
            -- JIT-upgrade: transparently migrate legacy/wrapped hashes to
            -- native bcrypt on successful login.
            if not in_maintenance then
                upgrade_password_to_bcrypt(self.queried_user, password)
            end
            -- Check whether user has a verification token
            local token = Tokens:find({
                username = self.queried_user.username,
                purpose = 'verify_user'
            })

            -- A student's first login is a null last_login_at, not the
            -- verification flag: students are already verified.
            local student_first_login =
                self.queried_user:is_student()
                    and self.queried_user.last_login_at == nil

            if not self.queried_user.verified then
                -- Different message depending on where the login is coming
                -- from (editor vs. site)
                local message =
                    self.req and (self.req.source == 'snap')
                        and err.nonvalidated_user_plaintext
                        or err.nonvalidated_user_html
                if token then
                    local query =
                        db.select("date_part('day', now() - ?::timestamp)",
                            token.created)[1]
                    if query.date_part > 3 then
                        token:delete()
                        yield_error(message)
                    else
                        self.queried_user.days_left = 3 - query.date_part
                    end
                else
                    yield_error(message)
                end
            elseif token and not in_maintenance then
                -- User is verified but the token is still there
                token:delete()
            end

            self.session.username = self.queried_user.username
            -- Under maintenance, reuse any existing token (don't mint one -- a
            -- write); a username-only session is accepted by resolve_current_user
            -- when the user has no token yet. Explicit if/else, not an
            -- `a and b or c` ternary, which would wrongly call
            -- ensure_remember_token() when the token is nil.
            if in_maintenance then
                self.session.remember_token = self.queried_user.remember_token
            else
                self.session.remember_token =
                    self.queried_user:ensure_remember_token()
            end
            self.session.persist_session = tostring(self.params.persist)
            if not in_maintenance then
                self.queried_user:update({
                    last_login_at = db.format_date()
                })
            end

            if student_first_login then
                return jsonResponse({
                    title = 'Welcome to Snap!',
                    message = package.loaded.locale.get(
                        'learner_first_login_meesage',
                        self.queried_user.username,
                        self:build_url('/profile'),
                        -- Plain text: the site escapes it for display
                        { escape = false }
                    ),
                    redirect = self:build_url('/')
                })
            end

            if self.queried_user.verified then
                return okResponse('User ' .. self.queried_user.username
                        .. ' logged in')
            else
                return jsonResponse({
                    title = 'Verify your account',
                    message = 'Please verify your account within\n' ..
                        'the next ' .. self.queried_user.days_left ..
                        ' days.\n' ..
                        'Alternatively, saving a project to the cloud\n' ..
                        'will also mark your account as verified.',
                    redirect = self:build_url('/')
                })
            end
        else
            -- Admins can log in as other people
            assert_admin(self, err.wrong_password)
            self.session.username = self.queried_user.username
            if in_maintenance then
                self.session.remember_token = self.queried_user.remember_token
            else
                self.session.remember_token =
                    self.queried_user:ensure_remember_token()
            end
            return jsonResponse({ redirect = self:build_url('/') })
        end
    end),
    -- POST /logout
    -- Optional param: all_sessions=true rotates the user's remember_token
    -- before clearing the cookie, which invalidates every other session
    -- that was authenticated with the previous token.
    logout = capture_errors(function (self)
        if self.params.all_sessions == true
                or tostring(self.params.all_sessions) == 'true' then
            local user = self.current_user
                or (self.session.remember_token and self.session.remember_token ~= ''
                    and Users:find({ remember_token = self.session.remember_token }))
            -- Skip the token rotation (a write) under read-only maintenance;
            -- the cookie is still cleared below so this session logs out.
            if user and not (package.loaded.maintenance
                    and package.loaded.maintenance.mode) then
                user:rotate_remember_token()
            end
        end
        self.session.username = ''
        self.session.user_id = nil
        self.session.remember_token = nil
        self.session.impersonator = nil
        self.session.impersonator_token = nil
        self.session.persist_session = 'false'
        return jsonResponse({
            redirect = (self.params.redirect or self:build_url('/'))
        })
    end),
    change_email = capture_errors(function (self)
        assert_current_user_logged_in(self)

        local user = self.queried_user or self.current_user

        if self.queried_user then
            -- we're trying to change someone else's email
            if not self.current_user:is_teacher_of(self.queried_user) then
                -- that someone is not that someone else's teacher, only mods
                -- or above can do that
                assert_min_role(self, 'moderator')
            end
        elseif user:is_student() then
            yield_error(err.student_cannot_change_email)
        elseif not verify_password(
                self.params.password,
                user.password,
                user.salt) then
            yield_error(err.wrong_password)
        end

        -- TODO: Ideally we should do these two within a transaction...
        -- TODO: provide a better error message if setting a unique email fails?
        local update_success, update_message = user:update({ email = self.params.email })
        if not update_success then
            return errorResponse(self,
                'Could not update email address to: "' .. tostring(self.params.email) .. '"' ..
                '\nError: ' .. (update_message or 'unknown error'),
                400
            )
        end
        -- After we update the user's email, sync their unique-ified email for external logins.
        local update_success, update_message = user:ensure_unique_email()
        if not update_success then
            return errorResponse(self,
                'Updated email to: "' .. tostring(self.params.email) .. '"' ..
                'However, your forum email address was not updated. (' .. (update_message or 'unknown error') .. ')' ,
                400
            )
        end

        -- Email is the recovery channel — if it changed under an attacker,
        -- every existing session for this account must die.
        rotate_token_and_sync_session(self, user)

        return jsonResponse({
            title = 'Email changed',
            message = 'Email has been updated.',
            redirect =
                self.params.username and
                    user:url_for('site') or
                    self:build_url('profile')
        })
    end),
    change_username = capture_errors(function (self)
        assert_current_user_logged_in(self)

        local user = self.queried_user

        if self.queried_user then
            -- we're trying to change someone else's username
            if not self.current_user:is_teacher_of(self.queried_user) then
                -- that someone is not that someone else's teacher, only mods
                -- or above can do that
                assert_min_role(self, 'moderator')
            end
        else
            return errorResponse(self,
                'You cannot currently change your own username. Sorry.',
                400
            )
        end

        local existing_user = Users:find_by_username(self.params.new_username)
        local existing_zombie = DeletedUsers:find({ username = self.params.new_username })

        if existing_user or existing_zombie then
            return errorResponse(self,
                'A user with username ' .. tostring(self.params.new_username) .. ' already exists.',
                400
            )
        end

        local update_success, update_message = user:update({ username = self.params.new_username })
        if not update_success then
            return errorResponse(self,
                'Could not update username address to: "' .. tostring(self.params.new_username) .. '"' ..
                '\nError: ' .. (update_message or 'unknown error'),
                400
            )
        end

        -- A username change is a strong account-takeover signal; rotate
        -- the token so any other live session for this account is dropped.
        rotate_token_and_sync_session(self, user)

        return jsonResponse({
            title = 'Username changed',
            message = 'Username has been updated.',
            redirect =
            self.params.new_username and
            user:url_for('site') or
            self:build_url('profile')
        })
    end),

    change_password = capture_errors(function (self)
        assert_current_user_logged_in(self)
        if not verify_password(
                self.params.old_password,
                self.current_user.password,
                self.current_user.salt) then
            yield_error(err.wrong_password)
        end
        -- Always store the new password as native bcrypt (empty salt = v2).
        self.current_user:update({
            password = bcrypt_hash(self.params.new_password),
            salt = '',
            password_changed_at = db.raw('now()'),
            updated_at = db.raw('now()')
        })
        -- Rotate the remember_token so every other device gets logged out.
        -- Refresh the current session's token so the caller stays logged in.
        self.session.remember_token =
            self.current_user:rotate_remember_token()
        return jsonResponse({
            title = 'Password changed',
            message = 'Your password has been changed.',
            redirect = self:build_url('profile')
        })
    end),
    reset_password = capture_errors(function (self)
        local token =
            find_token(tostring(self.params.username), 'password_reset')
        if token then
            local minutes = db.select(
                'extract(minutes from (now()::timestamp - ?::timestamp))',
                token.created)[1].date_part
            if minutes and minutes < 15 then
                yield_error(err.too_many_password_resets)
            end
        end

        -- The link itself, not an email: see Users >> can_get_reset_link.
        if self.params.do_not_email then
            assert_current_user_logged_in(self)
            if not self.current_user:can_get_reset_link(self.queried_user) then
                yield_error(err.auth)
            end
        end

        local token_url = create_token(
            self,
            'password_reset',
            self.queried_user,
            self.params.do_not_email
        )
        -- Admins get the link itself, as markup. The page escapes any other
        -- message, so that one has to say it's HTML.
        local message
        if self.params.do_not_email then
            message = package.loaded.dialog(
                'reset_password_link', { url = token_url })
        else
            message = 'A link to reset your password has been sent to your ' ..
                'email address for your account.'
        end

        return jsonResponse({
            title = 'Password reset',
            message = message,
            html = not not self.params.do_not_email,
            redirect = self:build_url('/')
        })
    end),
    remind_username = capture_errors(function (self)
        rate_limit(self)

        local users = assert_users_have_email(self)
        local body = '<ul>'

        for _, user in pairs(users) do
            body = body .. '<li>' .. escape_html(user.username) .. '</li>'
        end

        body = body .. '</ul>'

        send_mail(
            self.params.email,
            mail_subjects.users_for_email,
            mail_bodies.users_for_email .. body)

        return jsonResponse({
            title = 'Username list sent',
            message = 'Email with username list sent to ' .. tostring(self.params.email),
            redirect = self:build_url('login')
        })
    end),
    delete = capture_errors(function (self)
        assert_current_user_logged_in(self)
        local user = self.queried_user or self.current_user

        if self.queried_user then
            -- we're trying to delete someone else
            assert_admin(self)
        elseif not verify_password(
                self.params.password,
                self.current_user.password,
                self.current_user.salt) then
            yield_error(err.wrong_password)
        end
        -- Do not actually delete the user; flag it as deleted.
        local deleted_at = db.format_date()
        if not (user:update({ deleted = deleted_at })) then
            yield_error('Could not delete user ' .. user.username)
        else
            -- Their projects go with them, stamped with the same time so
            -- `revive` can restore exactly this set.
            Projects:trash_for_user(user.username, deleted_at)
            if not self.queried_user then
                -- we've deleted ourselves, let's log out
                self.session.username = ''
                self.session.user_id = nil
                self.session.remember_token = nil
                self.session.persist_session = 'false'
            end
            return jsonResponse({
                title = 'User deleted',
                message = 'User ' .. user.username .. ' has been removed.',
                redirect = self:build_url('/')
            })
        end
    end),
    perma_delete = capture_errors(function (self)
        assert_admin(self)
        local zombie =
            DeletedUsers:find({ username = tostring(self.params.username) })
        if zombie then
            -- Delete all follows
            db.delete(
                'followers',
                'follower_id = ? OR followed_id = ?',
                zombie.id,
                zombie.id
            )

            -- Remove user from all collections where they're editor
            db.update(
                'collections',
                { editor_ids = db.raw(db.interpolate_query(
                    'array_remove(editor_ids, ?)',
                    zombie.id))
                },
                'editor_ids @> array[?]',
                zombie.id
            )

            -- Delete all collection memberships on collections by this user
            db.delete(
                'collection_memberships',
                'collection_id IN ' ..
                    '(SELECT id FROM collections WHERE creator_id = ?)',
                zombie.id
            )

            -- Delete all collections owned by user
            db.delete('collections', { creator_id = zombie.id })

            -- Delete all flags by this user or of projects by them
            db.delete(
                'flagged_projects',
                'flagger_id = ? OR project_id IN ' ..
                    '(SELECT id FROM projects WHERE username = ?)',
                zombie.id,
                zombie.username
            )

            -- Delete all remix information involving projects by this user
            db.delete(
                'remixes',
                'original_project_id IN ' ..
                    '(SELECT id FROM projects WHERE username = ?) OR ' ..
                'remixed_project_id IN ' ..
                    '(SELECT id FROM projects WHERE username = ?)',
                zombie.username,
                zombie.username
            )

            -- Delete all tokens for this user
            db.delete('tokens', { username = zombie.username })

            -- Delete all projects by this user
            db.delete('projects', { username = zombie.username })

            -- Delete the user
            zombie:delete()

            return jsonResponse({
                title = 'User deleted',
                message = 'User ' .. tostring(self.params.username) ..
                    ' has been permanently deleted from our records.'
            })
        else
            yield_error()
        end
    end),
    revive = capture_errors(function (self)
        assert_admin(self)
        local zombie =
            DeletedUsers:find({ username = tostring(self.params.username) })
        if zombie then
            -- Bring back the projects trashed together with the account;
            -- anything trashed earlier stays trashed.
            Projects:restore_for_user(zombie.username, zombie.deleted)
            zombie:update({ deleted = db.NULL })
            local user =
                Users:find_by_username(self.params.username)
            if user then
                return jsonResponse({
                    title = 'User revived',
                    message = 'User ' .. tostring(self.params.username) ..
                        ' has been brought back from limbo.',
                    redirect = user:url_for('site')
                })
            else
                yield_error('Could not revive user')
            end
        else
            yield_error()
        end
    end),
    create = capture_errors(function (self)
        rate_limit(self)
        prevent_tor_access(self)

        -- strip whitespace *only* on create users.
        self.params.username = util.trim(tostring(self.params.username))
        -- app.lua looked up queried_user with the untrimmed name, so look
        -- it up again or " foo" would slip past the check for "foo".
        self.queried_user = Users:find_by_username(self.params.username)
        validate.assert_valid(self.params, {
            { 'username', exists = true, min_length = 4,
                max_length = 200 },
            { 'password', exists = true,
                min_length = Users.MIN_PASSWORD_LENGTH },
            { 'email', exists = true, min_length = 5 }
        })

        local deleted_user =
            DeletedUsers:find({ username = self.params.username })
        if self.queried_user or deleted_user then
            yield_error('User ' .. tostring(self.params.username) .. ' already exists');
        end

        local user = Users:create({
            created = db.format_date(),
            username = self.params.username,
            salt = '',
            password = bcrypt_hash(self.params.password),
            email = self.params.email,
            verified = false,
            role = 'standard'
        })

        -- Create a verify_user-type token and send an email to the user
        -- asking to verify the account.
        -- We check these on login.
        create_token(self, 'verify_user', user)

        return jsonResponse({
            message = 'User "' .. escape_html(self.params.username) ..
                '" created.\nPlease check your email and validate your\n' ..
                'account within the next 3 days.\nYou can now log in.',
            title = 'Account Created',
            redirect = self:build_url('login')
        })
    end),
    create_learners = capture_errors(function (self)
        -- For consistency, all users will be created or NONE will be created.
        assert_user_can_create_accounts(self)
        local collection = nil
        local users = self.params.users
        if not users then
            yield_error('Malformed JSON Provided.')
        end

        if #users > 50 then
            yield_error('Please limit bulk creation to 50 users.')
        end

        local usernames = {}
        for _, user in pairs(users) do
            -- Ensure necessary columns are present. (partial User validation.)
            validate.assert_valid(user, {
                { 'username', exists = true, min_length = 4, max_length = 200 },
                { 'password', exists = true,
                    min_length = Users.MIN_PASSWORD_LENGTH }
            })
            table.insert(usernames, util.trim(tostring(user.username):lower()))
        end

        -- Assert no users exist.
        local existing_users =
            AllUsers:find_all(usernames, 'username', { fields = 'username' })
        if #existing_users > 0 then
            usernames = {}
            local msg =
                'No user accounts created! ' ..
                #existing_users .. ' users already exist.\n' ..
                'Please provide new usernames for the following users:\n\n'
            for _, user in pairs(existing_users) do
                msg = msg .. user.username .. '\n'
            end
            return errorResponse(self, msg, 400)
        end

        -- wrap all user creations in a transaction. No partial completions.
        db.query('BEGIN;')
        if self.params.collection_name then
            collection =
                Collections:find(
                    self.current_user.id,
                    self.params.collection_name
                )
            if not collection then
                collection = assert_error(Collections:create({
                    name = self.params.collection_name,
                    creator_id = self.current_user.id
                }))
                if not collection then
                    db.query('ROLLBACK;')
                    return errorResponse(self,
                        'Could not create collection ' ..
                        tostring(self.params.collection_name) .. '.\n' ..
                        'Please make sure you do not already have a\n' ..
                        'collection with that name.'
                    )
                end
            end
        end
        local password, prehash, result
        for _, user in pairs(users) do
            password = util.trim(tostring(user.password))
            -- Learner passwords arrive as plaintext from the teacher's form.
            -- SHA-512 pre-hash them to match what the Snap! client would send
            -- at login time, then bcrypt that prehash.
            prehash = hash_password(password, '')
            user.created = db.format_date()
            user.username = util.trim(tostring(user.username):lower())
            user.salt = ''
            user.password = bcrypt_hash(prehash)
            user.email = (user.email or self.current_user.email)
            -- Students live under the teacher's verified email; verify at creation.
            user.verified = true
            user.role = 'student'
            user.creator_id = self.current_user.id
            result = Users:create(user)
            if not result then
                db.query('ROLLBACK;')
                return errorResponse(self,
                    'User ' .. user.username .. ' errored on creation.'
                )
            end
            if collection then
                collection:update({
                    editor_ids =
                        db.raw(db.interpolate_query(
                            'array_append(editor_ids, ?)',
                            result.id))
                })
            end
        end
        assert_error(db.query('COMMIT;'))
        return jsonResponse({
            message = #usernames .. ' users created.',
            title = 'Users created',
            redirect = self:build_url('learners')
        })
    end),
    learners = capture_errors(function (self)
        self.fields = 'username, created, email, creator_id, id, role, is_teacher, verified'
        self.search_email = true
        self.params.order = order_by_clause(
            self.params.filter_order_by, sortable_columns, 'created DESC')
        return UserController.run_query(
            self,
            db.interpolate_query(
                "WHERE creator_id = ? AND role = 'student'",
                self.current_user.id
            )
        )
    end),
    become = capture_errors(function (self)
        assert_min_role(self, 'moderator')
        if self.queried_user then
            -- you can't become someone with a higher role than yours
            if Users.roles[self.current_user.role] <
                    Users.roles[self.queried_user.role] then
                yield_error(err.auth)
            else
                -- Stash the admin's identity so unbecome can restore it.
                -- We save both username and remember_token so the admin's
                -- session keeps working even if we swap the cookie's token
                -- to the target user's.
                self.session.impersonator = self.current_user.username
                self.session.impersonator_token =
                    self.session.remember_token
                self.current_user = self.queried_user
                self.session.username = self.queried_user.username
                self.session.remember_token =
                    self.queried_user:ensure_remember_token()
            end
        end
        return jsonResponse({
            message = 'You are now ' .. self.queried_user.username,
            title = 'Impersonation',
            redirect = self:build_url('profile')
        })
    end),
    unbecome = capture_errors(function (self)
        if self.session.impersonator then
            self.session.username = self.session.impersonator
            self.session.remember_token = self.session.impersonator_token
            self.current_user =
                Users:find_by_username(self.session.impersonator)
            self.session.impersonator = nil
            self.session.impersonator_token = nil
            return jsonResponse({
                message = 'You are now ' .. self.session.username .. ' again',
                title = 'Unimpersonation',
                redirect = self:build_url('user_admin')
            })
        end
    end),
    verify = capture_errors(function (self)
        assert_min_role(self, 'moderator')
        if self.queried_user then
            self.queried_user:update({ verified = true })
            local token = find_token(self.queried_user.username, 'verification')
            if token then token:delete() end
        end
        return jsonResponse({
            message = 'User ' .. self.queried_user.username .. ' verified.',
            title = 'Verification',
            redirect = self.queried_user:url_for('site')
        })
    end),
    set_role = capture_errors(function (self)
        assert_min_role(self, 'moderator')
        if self.queried_user then
            assert_can_set_role(self, self.params.role)
            self.queried_user:update({ role = self.params.role })
            -- A banned user must lose every live session — otherwise an
            -- attacker who keeps an existing cookie keeps their access.
            if self.params.role == 'banned' then
                rotate_token_and_sync_session(self, self.queried_user)
            end
        end
        return jsonResponse({
            message =
                'User ' .. self.queried_user.username ..
                ' is now ' .. self.queried_user.role,
            title = 'Role set',
            redirect = self.queried_user:url_for('site')
        })
    end),
    -- POST /users/:username/make_student
    -- Admin/moderator action: turn an existing account into a student of
    -- the teacher named by the `creator` param. Students can't be made via
    -- set_role, since a student account needs a teacher to belong to.
    make_student = capture_errors(function (self)
        assert_current_user_logged_in(self)
        assert_queried_user_exists(self)
        if not self.current_user:can_make_student(self.queried_user) then
            yield_error(err.auth)
        end
        local creator = assert_exists(
            Users:find_by_username(self.params.creator),
            err.invalid_student_creator)
        if not creator:can_teach(self.queried_user) then
            yield_error(err.invalid_student_creator)
        end
        self.queried_user:update({
            role = 'student',
            creator_id = creator.id
        })
        return jsonResponse({
            message =
                'User ' .. self.queried_user.username ..
                ' is now a student of ' .. creator.username,
            title = 'Role set',
            redirect = self.queried_user:url_for('site')
        })
    end),
    -- Admin/moderator action: rotate a user's remember_token, which
    -- invalidates every active session for that account on every device.
    -- Use this for suspected account takeover or as a manual "kick" tool.
    force_logout = capture_errors(function (self)
        assert_current_user_logged_in(self)
        assert_queried_user_exists(self)
        if not self.current_user:can_force_logout(self.queried_user) then
            yield_error(err.auth)
        end
        rotate_token_and_sync_session(self, self.queried_user)
        return jsonResponse({
            title = 'Sessions terminated',
            message = 'All sessions for ' ..
                self.queried_user.username .. ' have been terminated.'
        })
    end),
    set_teacher = capture_errors(function (self)
        assert_min_role(self, 'moderator')
        if self.queried_user then
            self.queried_user:update({ is_teacher = self.params.is_teacher })
        end
        return jsonResponse({
            message =
                'User ' .. self.queried_user.username ..
                    (self.params.is_teacher and
                        ' is now a teacher' or
                        ' is not a teacher anymore.'),
            title = (self.params.is_teacher and
                        'New teacher' or
                        'Teacher revoked')
        })
    end),
    send_email = capture_errors(function (self)
        assert_admin(self)
        if (#self.params.contents > 0) then
            send_admin_mail(
                self.queried_user.email,
                self.params.subject,
                -- Typed into a plain textarea
                utils.text_to_html(self.params.contents)
            )
        else
            yield_error(err.mail_body_empty)
        end
        return jsonResponse({
            message = 'Message sent to user',
            title = 'Message sent'
        })
    end),
    resend_verification = capture_errors(function (self)
        rate_limit(self)
        assert_queried_user_exists(self)
        if self.queried_user.verified then
            return okResponse(
                'User ' .. self.queried_user.username ..
                ' is already verified.\n' ..
                'There is no need for you to do anything.\n')
        end
        create_token(self, 'verify_user', self.queried_user)
        return okResponse(
            'Verification email for ' .. self.queried_user.username ..
            ' sent.\nPlease check your email and validate your\n' ..
            'account within the next 3 days.')
    end),
    follow = capture_errors(function (self)
        assert_current_user_logged_in(self)
        assert_queried_user_exists(self)
        Followers:create({
            follower_id = self.current_user.id,
            followed_id = self.queried_user.id
        }, { on_conflict = 'do_nothing' })
        return jsonResponse({
            message = 'Now following user ' .. self.queried_user.username,
            title = 'Follow user'
        })
    end),
    unfollow = capture_errors(function (self)
        assert_queried_user_exists(self)
        local follow = Followers:find({
            follower_id = self.current_user.id,
            followed_id = self.queried_user.id
        })
        if follow and follow:delete() then
            return jsonResponse({
                message = 'You stopped following ' .. self.queried_user.username,
                title = 'Unfollow user'
            })
        else
            yield_error()
        end
    end),
    followed_users = capture_errors(function (self)
        self.fields = 'username'
        self.items_per_page = 45
        return UserController.run_query(
            self,
            db.interpolate_query(
                "WHERE id IN (" ..
                    "SELECT followed_id FROM followers WHERE " ..
                    "follower_id = ?)",
                self.current_user.id
            )
        )
    end),
    follower_users = capture_errors(function (self)
        self.fields = 'username'
        self.items_per_page = 45
        return UserController.run_query(
            self,
            db.interpolate_query(
                "WHERE id IN (" ..
                    "SELECT follower_id FROM followers WHERE " ..
                    "followed_id = ?)",
                self.current_user.id
            )
        )
    end),
}

app:match(
    'password_reset',
    '/password_reset/:token',
    respond_to({
        GET = capture_errors(
            function (self)
                -- Step 1: User clicks the reset password link in their email.
                -- Validate the token, but do not consume it yet.
                -- Show a confirmation page with a button to proceed.
                local token = Tokens:find({ value = tostring(self.params.token) })
                local valid, err_response = validate_token(
                    self, token, 'password_reset')
                if not valid then
                    return err_response
                end
                self.username = escape_html(token.username)
                self.csrf_token = csrf.generate_token(self)
                self.min_password_length = Users.MIN_PASSWORD_LENGTH
                utils.set_no_frame_headers(self)
                return { render = 'password_reset' }
            end
        ),
        POST = capture_errors(
            function (self)
                -- Step 2: User submitted the new password form.
                -- Validate CSRF token first, without consuming
                -- the reset token.
                utils.set_no_frame_headers(self)
                local valid, csrf_err = csrf.validate_token(self)
                if not valid then
                    return html_message_page(
                        self,
                        'Invalid request',
                        '<p>The form submission was invalid. ' ..
                        '<br> Error: <code>' .. escape_html(csrf_err) .. '</code><br>' ..
                        'Please try again.</p>',
                        422
                    )
                end

                local password = self.params.password
                local password_confirmation =
                    self.params.password_confirmation

                if not password
                        or #password < Users.MIN_PASSWORD_LENGTH then
                    yield_error(err.password_too_short)
                end
                if password ~= password_confirmation then
                    yield_error(err.passwords_do_not_match)
                end

                -- Prehash the plaintext password (matching the
                -- client-side SHA-512 prehash used elsewhere)
                local sha512 = resty_sha512:new()
                sha512:update(password)
                local prehash = resty_string.to_hex(sha512:final())

                local token = Tokens:find({ value = tostring(self.params.token) })
                return check_token(
                    self,
                    token,
                    'password_reset',
                    function (user)
                        -- Store as native bcrypt on reset (empty salt = using bcrypt).
                        user:update({
                            password = bcrypt_hash(prehash),
                            salt = '',
                            password_changed_at = db.raw('now()'),
                            updated_at = db.raw('now()'),
                            remember_token = secure_token()
                        })
                        -- Drop any session this browser still has so the
                        -- "log in" link below is not a no-op.
                        self.session.username = ''
                        self.session.remember_token = nil
                        self.session.user_id = nil
                        send_mail(
                            user.email,
                            mail_subjects.password_changed ..
                                user.username,
                            mail_bodies.password_changed
                        )

                        return html_message_page(
                            self,
                            'Password reset',
                            '<p>Your password has been successfully ' ..
                            'changed for account <strong>' ..
                            escape_html(user.username) .. '</strong>.</p>' ..
                            '<p>You may now log in with your ' ..
                            'new password.</p>'
                        )
                    end
                )
            end
        )
    })
)

-- TODO: We should have this route accept a user
-- If a token is invalid, but the user is present we can still give them a useful message.
app:match(
    'verify_user',
    '/verify_me/:token',
    capture_errors(
        function (self)
            local token = Tokens:find({ value = tostring(self.params.token) })
            local user_page = function (user)
                return html_message_page(
                    self,
                    'User verified | Welcome to Snap<em>!</em>',
                    '<p>Your account <strong>' .. escape_html(user.username) ..
                    '</strong> has been verified.</p>' ..
                    '<p>Thank you!</p>' ..
                    '<p><a href="https://snap.berkeley.edu/">' ..
                    'Take me to Snap<i>!</i></a></p>'
                )
            end

            if self.current_user and self.current_user.verified then
                return user_page(self.current_user)
            end

            if not token then yield_error(err.invalid_token) end
            local user = Users:find_by_username(token.username)
            if not user then yield_error(err.nonexistent_user) end

            -- Check whether user had already been verified
            if user.verified then
                return user_page(user)
            else
                return check_token(
                    self,
                    token,
                    'verify_user',
                    function ()
                        -- success callback
                        user:update({ verified = true })
                        self.session.verified = true
                        return user_page(user)
                    end
                )
            end
        end
    )
)
