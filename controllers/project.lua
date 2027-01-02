-- Project controller
-- ==================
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

local util = package.loaded.util
local trim = require('lapis.util').trim
local validate = package.loaded.validate
local db = package.loaded.db
local cached_query = package.loaded.cached_query
local uncache_category = package.loaded.uncache_category
local yield_error = package.loaded.yield_error
local capture_errors = package.loaded.capture_errors
local db = package.loaded.db
local disk = package.loaded.disk

local Projects = package.loaded.Projects
local Remixes = package.loaded.Remixes
local FlaggedProjects = package.loaded.FlaggedProjects
local DeletedProjects = package.loaded.DeletedProjects
local Bookmarks = package.loaded.Bookmarks
local Collections = package.loaded.Collections
local Users = package.loaded.Users
local validation = package.loaded.validation

local project_xml = require('lib.project_xml')

local is_likely_course_work = validation.is_likely_course_work
local assert_current_user_logged_in = validation.assert_current_user_logged_in
local order_by_clause = validation.order_by_clause
local search = require('lib.search')
local rawResponse = require('responses').rawResponse

-- Columns that requests may sort projects by. Anything else is rejected, as
-- these names end up spliced straight into SQL.
-- Keep in sync with the "Sort by" dropdown in views/explore.etlua
local sortable_columns = {
    firstpublished = true,
    lastupdated = true,
    created = true,
    flag_count = true,
    projectname = true
}
-- What anybody may sort one user's projects by: their public projects page
-- and My Projects. Keep in sync with views/partials/sort_menu.lua.
local owner_sortable_columns = {
    lastupdated = true,
    projectname = true,
    created = true
}
-- The order for a listing of one user's projects: the visitor's choice from
-- the sort menu, checked against the columns above, or last updated first.
local function owner_order(self)
    return order_by_clause(
        self.params.filter_order_by, owner_sortable_columns,
        'lastupdated DESC')
end

-- Frees a (username, projectname) still held by a soft-deleted project.
local function purge_deleted_project (username, projectname)
    local deleted_project = DeletedProjects:find(username, projectname)
    if not deleted_project then return end
    db.query(
        'DELETE FROM Remixes WHERE '..
            'original_project_id = ? OR remixed_project_id = ?',
        deleted_project.id,
        deleted_project.id)
    db.query(
        'DELETE FROM Collection_Memberships WHERE ' ..
            'project_id = ?',
        deleted_project.id)
    deleted_project:delete()
end

local function uncache_explore ()
    uncache_category('latest')
    uncache_category('latest#count')
end

-- Class work: Projects:is_class_work and Projects:set_class_work_tree
-- hold the flag logic; the controller only parses the request.

-- The id of the project a save request was remixed from, or nil. Snap! sends
-- the remixID attribute of the snapdata it last opened (see ProjectController
-- .xml) on every save, so it is also present when the owner re-saves their
-- own project, pointing back at that same project.
-- Snap! also writes it into the project files it exports and reads it back
-- from them, so it can be anything: only a whole, positive number counts.
local function remix_original_id(body)
    local id = type(body.remixID) == 'string' and body.remixID:match('^%d+$')
        or type(body.remixID) == 'number' and body.remixID
    id = tonumber(id)
    -- 2^31 - 1: projects.id is a Postgres integer
    if not id or id < 1 or id > 2147483647 or id ~= math.floor(id) then
        return nil
    end
    return id
end

ProjectController = {
    run_query = function (self, query)
        -- query can hold a paginator or an SQL query
        self.params.page_number = tonumber(self.params.page_number) or 1
        local filters = ''
        if self.current_user and self.current_user:isadmin() then
          if self.params.filter_bookmarked == 'true' then
            filters = ' AND id IN (SELECT project_id FROM bookmarks)'
          elseif (self.params.filter_bookmarked == 'false') then -- could be nil
            filters = ' AND NOT id IN (SELECT project_id FROM bookmarks)'
          end
          -- Explore's sort menu. Listings of one user's projects have set
          -- their order already: see owner_order.
          if self.params.filter_order_by and not self.params.order then
            self.params.order = self.params.filter_order_by
          end
        end

        -- An exact search that finds nothing is retried once fuzzily.
        local term = search.normalize(self.params.search_term)
        local search_clause, rank_clause = '', ''
        if term ~= '' then
            if self.fuzzy_search then
                search_clause = search.fuzzy_clause(term, 'projectname')
            else
                search_clause =
                    search.match_clause(term, { 'projectname', 'notes' })
            end
            if #term >= search.MIN_LENGTH then
                rank_clause = search.rank_clause(term, 'projectname')
            end
        end

        local paginator = Projects:paginated(
                 query ..
                    search_clause ..
                    filters ..
                    ' ORDER BY ' .. rank_clause .. order_by_clause(
                        self.params.order,
                        sortable_columns,
                        'firstpublished DESC'),
                {
                    per_page = self.params.items_per_page or 18,
                    fields = self.fields or '*'
                }
            )
        if self.req and (self.req.source == 'snap') then
            local projects = paginator:get_all()
            if #projects == 0 and search.can_retry_fuzzy(self, term) then
                self.fuzzy_search = true
                return ProjectController.run_query(self, query)
            end
            return jsonResponse({ projects = projects })
        else
            local items = {}
            if self.cached then
                items = cached_query(
                    { paginator._clause, self.params.page_number },
                    self.cache_category,
                    Projects,
                    function ()
                        local entries =
                            paginator:get_page(self.params.page_number)
                        disk:process_thumbnails(entries)
                        return entries
                    end
                )
            else
                items = paginator:get_page(self.params.page_number)
                disk:process_thumbnails(items)
            end
            if #items == 0 and search.can_retry_fuzzy(self, term) then
                self.fuzzy_search = true
                return ProjectController.run_query(self, query)
            end
            if not self.ignore_page_count then
                if self.cached then
                    self.num_pages = cached_query(
                        { paginator._clause, 'count' },
                        self.cache_category .. '#count',
                        nil,
                        function ()
                            return paginator:num_pages()
                        end
                    )
                else
                    self.num_pages = paginator:num_pages()
                end
            end

            return items
        end
    end,
    -- SQL fragment that keeps likely class work out of public listings.
    -- Explore always hides it (the homepage and explore queries are shared
    -- across users, so the clause must not depend on who is asking). A
    -- search is different: reviewers and above search everything, and any
    -- logged-in user can always find their own published projects.
    class_work_clause = function (self)
        if self.params.exclude_class_projects == 'false' then
            return ''
        end
        local searching = self.params.search_term
            and self.params.search_term ~= ''
        if searching and self.current_user then
            if self.current_user:has_min_role('reviewer') then
                return ''
            end
            return db.interpolate_query(
                ' AND (NOT likely_class_work OR username = ?)',
                self.current_user.username
            )
        end
        return ' AND NOT likely_class_work'
    end,
    fetch = capture_errors(function (self)
        -- Explore, the project search and the API latest-projects list all go
        -- through here. The page and its count come from the query cache
        -- (see cached_query in app.lua): the count alone scans ~400k rows
        -- (0.4 s on prod) and ran on every page view, and pages far down the
        -- listing cost up to 1.2 s each. The cache key includes the full
        -- WHERE clause, so reviewers, searches and admin filters never share
        -- entries; publishing or unpublishing a project invalidates 'latest'.
        self.cache_category = 'latest'
        self.cached = true
        -- Deleted users' projects are deleted too (see UserController.delete
        -- and migration 2026-10-30:1), so active_projects already excludes
        -- them and no anti-join against deleted_users is needed here.
        return ProjectController.run_query(
            self,
            [[WHERE ispublished]] ..
                ProjectController.class_work_clause(self) ..
                Projects:public_visibility_clause(self.current_user)
        )
    end),
    my_projects = capture_errors(function (self)
        self.params.order = owner_order(self)
        return ProjectController.run_query(
            self,
            db.interpolate_query('WHERE username = ?', self.session.username)
        )
    end),
    user_projects = capture_errors(function (self)
        if users_match(self) and not self.params.show_public then
            return ProjectController.my_projects(self)
        else
            self.params.order = owner_order(self)
            return ProjectController.run_query(
                self,
                db.interpolate_query(
                    'WHERE ispublished AND username = ? ',
                    tostring(self.params.username)
                )
            )
        end
    end),
    followed_projects = capture_errors(function (self)
        self.params.order = 'lastupdated DESC'
        return ProjectController.run_query(
            self,
            db.interpolate_query([[
                WHERE ispublished AND username IN (
                    SELECT username FROM users WHERE id IN
                        (SELECT followed_id FROM followers
                            WHERE follower_id = ?)
                )
            ]], self.current_user.id)
        )
    end),
    all_recent_bookmarks = capture_errors(function (self)
        self.params.page_number = 1
        local projects = Projects:recently_bookmarked()
        self.num_pages = math.ceil(#projects /
            (self.items_per_page or 18))
        return projects
    end),
    bookmarked_projects = capture_errors(function (self)
        self.params.order = 'lastupdated DESC'
        return ProjectController.run_query(
            self,
            db.interpolate_query([[
                WHERE id IN (
                    SELECT project_id FROM bookmarks
                        WHERE bookmarker_id = ?
                )
            ]], self.current_user.id)
        )
    end),
    flagged_projects = capture_errors(function (self)
        self.params.order = 'flag_count DESC'
        self.fields = [[active_projects.id AS id,
            active_projects.projectname AS projectname,
            active_projects.username AS username,
            count(*) AS flag_count]]
        local query = [[INNER JOIN flagged_projects ON
                active_projects.id = flagged_projects.project_id
            WHERE active_projects.ispublic
            GROUP BY active_projects.projectname,
                active_projects.username,
                active_projects.id]]
        self.ignore_page_count = true
        if (self.num_pages == nil) then
            local total_flag_count =
                #(Projects:select(query, {fields = self.fields}))
            self.num_pages =
                math.ceil(total_flag_count /
                    (self.params.items_per_page or 18))
        end
        return ProjectController.run_query(self, query)
    end),
    share = capture_errors(function (self)
        local project = Projects:find({ id = self.params.id })
        assert_can_share(self, project)
        project:update({
            lastupdated = db.format_date(),
            lastshared = db.format_date(),
            ispublic = true,
            ispublished = false
        })
        return okResponse()
    end),
    unshare = capture_errors(function (self)
        local project = Projects:find({ id = self.params.id })
        assert_can_share(self, project)
        project:update({
            lastupdated = db.format_date(),
            ispublic = false,
            ispublished = false
        })
        uncache_category('latest')
        uncache_category('latest#count')
        return okResponse()
    end),
    publish = capture_errors(function (self)
        local project = Projects:find({ id = self.params.id })
        assert_can_share(self, project)
        project:update({
            lastupdated = db.format_date(),
            firstpublished = project.firstpublished or db.format_date(),
            ispublic = true,
            ispublished = true
        })
        uncache_category('latest')
        uncache_category('latest#count')
        return okResponse()
    end),
    unpublish = capture_errors(function (self)
        local project = Projects:find({ id = self.params.id })
        assert_can_share(self, project)
        project:update({
            lastupdated = db.format_date(),
            ispublished = false
        })
        uncache_category('latest')
        uncache_category('latest#count')
        return okResponse()
    end),
    set_title = capture_errors(function (self)
        local project = Projects:find({ id = self.params.id })
        assert_can_edit_project(self, project)
        -- Snap! takes quotation marks out of project names (see
        -- IDE_Morph.prototype.newSceneName), and does so again when it
        -- saves: a project given a title with one here would be saved by
        -- Snap! as a new project under the name without it.
        local title = util.trim(
            (tostring(self.params.title or ''):gsub('[\'"]', '')))
        if title == '' then yield_error(err.empty_project_title) end
        if title ~= project.projectname then
            if Projects:find(project.username, title) then
                yield_error(err.project_title_taken)
            end
            purge_deleted_project(project.username, title)
            project:update({
                projectname = title,
                lastupdated = db.format_date()
            })
            if project.ispublished then uncache_explore() end
        end
        return jsonResponse({ redirect = project:url_for('site') })
    end),
    set_notes = capture_errors(function (self)
        local project = Projects:find({ id = self.params.id })
        assert_can_edit_project(self, project)
        local notes = tostring(self.params.notes or ''):gsub('\r\n', '\n')
        -- No notes in the DB (a project last saved before they were stored
        -- there) is not the same as empty notes: the XML may have some.
        if notes ~= (project.notes or '') then
            project:update({
                notes = notes,
                lastupdated = db.format_date()
            })
            if project.ispublished then uncache_explore() end
        end
        return okResponse()
    end),
    -- Reviewer action: (un)flag a project and its whole remix tree
    -- (Projects:set_class_work_tree), so that mark and unmark are exact
    -- inverses of each other.
    set_class_work_on_tree = function (self, flag)
        assert_min_role(self, 'reviewer')
        local project = Projects:find({ id = self.params.id })
        assert_project_exists(self, project)
        Projects:set_class_work_tree(project.id, flag)
        return okResponse()
    end,
    mark_class_project = capture_errors(function (self)
        return ProjectController.set_class_work_on_tree(self, true)
    end),
    unmark_class_project = capture_errors(function (self)
        return ProjectController.set_class_work_on_tree(self, false)
    end),
    metadata = capture_errors(function (self)
        assert_users_match(self)

        if self.current_user:isbanned() and self.params.ispublished then
            yield_error(err.banned)
        end

        local project =
            Projects:find(
                tostring(self.params.username),
                tostring(self.params.projectname)
            )
        if not project then yield_error(err.nonexistent_project) end

        local shouldUpdateSharedDate =
            ((not project.lastshared and self.params.ispublic)
            or (self.params.ispublic and not project.ispublic))

        local result = project:update({
            lastupdated = db.format_date(),
            lastshared = shouldUpdateSharedDate and db.format_date() or nil,
            firstpublished =
                project.firstpublished or
                (self.params.ispublished and db.format_date()) or
                nil,
            ispublic = self.params.ispublic,
            ispublished = self.params.ispublished
        })

        if not result then yield_error({ msg = error, status = 422 }) end

        return okResponse(
            'project ' .. tostring(self.params.projectname) .. ' updated'
        )
    end),
    delete = capture_errors(function (self)
        local project =
            self.params.id and
                Projects:find({id = self.params.id })
            or
                Projects:find(
                    tostring(self.params.username),
                    tostring(self.params.projectname)
                )

        assert_can_delete(self, project)

        local username = project.username -- keep it for after deleting it

        if self.params.reason then
            send_mail(
                self.queried_user.email,
                mail_subjects.project_deleted .. tostring(project.projectname),
                mail_bodies.project_deleted .. self.current_user.role ..
                    '.</p><p>' ..
                    require('lib.util').text_to_html(self.params.reason) .. '</p>')
        end

        -- Do not actually delete the project; flag it as deleted.
        if not (project:update({ deleted = db.format_date() })) then
            yield_error('Could not delete project ' ..
                tostring(self.params.projectname))
        end

        local url =
            ((username == self.current_user.username) and
                self:build_url('my_projects')
            or
                'user?username=' .. package.loaded.util.escape(username)
            )

        return jsonResponse(
            {
                title = 'Project deleted',
                message = 'Project ' .. tostring(project.projectname) ..
                    ' has been deleted.',
                redirect = url
            }
        )
    end),
    flag = capture_errors(function (self)
        assert_current_user_logged_in(self)
        if self.current_user:isbanned() then yield_error(err.banned) end
        local project = Projects:find({ id = self.params.id })
        assert_project_exists(self, project)

        local flag =
            FlaggedProjects:select(
                'WHERE project_id = ? AND flagger_id = ?',
                project.id,
                self.current_user.id
            )[1]

        if flag then yield_error(err.project_already_flagged) end

        FlaggedProjects:create({
            flagger_id = self.current_user.id,
            project_id = project.id,
            reason = self.params.reason,
            notes = self.params.notes
        })

        project.flagged = true
        return okResponse()
    end),
    remove_flag = capture_errors(function (self)
        assert_current_user_logged_in(self)
        -- Check whether we're removing someone else's flag
        if self.params.flagger then assert_min_role(self, 'reviewer') end

        local project = Projects:find({ id = self.params.id })

        local flagger =
            self.params.flagger and
                Users:find_by_username(self.params.flagger) or
                self.current_user

        -- flag:delete() fails with an internal Lapis error
        if not db.delete(
                    'flagged_projects',
                    'project_id = ? AND flagger_id = ?',
                    project.id,
                    flagger.id
                ) then
            yield_error(err.project_never_flagged)
        end
        -- Report the flagger for abusing the flagging system
        if self.params.report then
            flagger:update({ bad_flags = (flagger.bad_flags or 0) + 1 })
            if flagger.bad_flags >= 3 then
                -- TODO ban this user? probably, right?
            end
            send_mail(
                flagger.email,
                mail_subjects.bad_flag,
                mail_bodies.bad_flag(flagger, project)
            )
        end

        return okResponse()
    end),
    bookmark = capture_errors(function (self)
        local project = Projects:find({ id = self.params.id })
        assert_project_exists(self, project)
        if not self.current_user then return okResponse() end

        local bookmark =
            Bookmarks:select(
                'WHERE project_id = ? AND bookmarker_id = ?',
                project.id,
                self.current_user.id
            )[1]

        if not bookmark then
          Bookmarks:create({
              bookmarker_id = self.current_user.id,
              project_id = project.id
          })
        end

        return okResponse()
    end),
    unbookmark = capture_errors(function (self)
        local project = Projects:find({ id = self.params.id })
        assert_project_exists(self, project)
        if not self.current_user then return okResponse() end

        local bookmark =
            Bookmarks:select(
                'WHERE project_id = ? AND bookmarker_id = ?',
                project.id,
                self.current_user.id
            )[1]

        if bookmark then
          db.delete(
              'bookmarks',
              'project_id = ? and bookmarker_id = ?',
              project.id,
              self.current_user.id
          );
        end

        return okResponse()
    end),
    mark_as_remix = capture_errors(function (self)
        local project = assert_can_view_project(
            self, Projects:find({ id = self.params.id }))
        if not project:can_be_marked_as_remix_by(self.current_user) then
            yield_error(err.auth)
        end

        local original_project = assert_can_view_project(
            self,
            Projects:find(
                tostring(self.params.original_username),
                tostring(self.params.original_projectname)
            ))
        if original_project.id == project.id or db.select(
                [[1 FROM remixes
                    WHERE original_project_id = ? AND remixed_project_id = ?
                    LIMIT 1]],
                project.id, original_project.id)[1] then
            yield_error({
                msg = 'A project cannot be a remix of itself, ' ..
                    'or of one of its own remixes',
                status = 400
            })
        end

        -- remixes has a primary key on (original, remixed); marking the
        -- same remix twice is a no-op rather than an error.
        db.insert('remixes', {
            original_project_id = original_project.id,
            remixed_project_id = project.id,
            created = db.format_date()
        }, { on_conflict = 'do_nothing' })
        -- The remix may itself have been remixed before it was linked
        -- to its original, so flag its whole subtree, not just itself.
        if original_project.likely_class_work then
            Projects:set_class_work_tree(project.id, true)
        end

        return okResponse()
    end),
    unmark_as_remix = capture_errors(function (self)
        assert_min_role(self, 'moderator')
        local project = assert_project_exists(
            self, Projects:find({ id = self.params.id }))
        db.delete('remixes', { remixed_project_id = project.id })
        return okResponse()
    end),
    xml = capture_errors(function (self)
        local project =
            self.params.id and
                Projects:find({ id = self.params.id })
            or
                Projects:find(
                    tostring(self.params.username),
                    tostring(self.params.projectname)
                )

        if not project then yield_error(err.nonexistent_project) end

        -- Set self.params to ensure auth checks work when requested with an id instead of username/projectname
        self.params.username = project.username
        self.params.projectname = project.projectname
        if not (project.ispublic or users_match(self)) then
            assert_admin(self, err.nonexistent_project)
        end

        -- self.params.delta picks a version (see disk.BACKUP_VERSIONS):
        -- delta = null will fetch the current version
        -- delta = -1 will fetch the previous saved version
        -- delta = -2 will fetch the last version before today
        -- Any other value is rejected by disk:version_directory.

        local contents =
            disk:retrieve(project.id, 'project.xml', self.params.delta)
        local snapdata_tag = project_xml.snapdata_tag(project.id)

        -- Title and notes edited on the site live in the DB, not the file.
        -- They are patched into the XML as it is served, for files that get
        -- downloaded and for versions of Snap! that don't know better, and
        -- sent as attributes of <snapdata>, which Snap! applies to the
        -- project it opens. ?raw=true serves the stored file untouched, in
        -- case the patching ever goes wrong.
        if self.params.raw ~= 'true' then
            -- The notes in the DB are those of the current version: a backup
            -- keeps its own. The title is what Snap! saves the project
            -- under, so a backup gets the current one too.
            local notes = nil
            if (tonumber(self.params.delta) or 0) == 0 then
                notes = project.notes
            end
            local patched, result = pcall(
                project_xml.rewrite_metadata,
                contents, project.projectname, notes)
            if patched then
                contents = result
            else
                ngx.log(ngx.ERR, 'Could not patch the XML of project ' ..
                    project.id .. ': ' .. tostring(result))
            end
            snapdata_tag = project_xml.snapdata_tag(
                project.id, project.projectname, notes)
        end

        return xmlResponse(
            snapdata_tag ..
                (contents or '<project></project>') ..
                (disk:retrieve(
                    project.id, 'media.xml', self.params.delta) or
                        '<media></media>') ..
                '</snapdata>'
        )
    end),
    thumbnail = capture_errors(function (self)
        local project =
            Projects:find(
                tostring(self.params.username),
                tostring(self.params.projectname)
            )

        if not project then yield_error(err.nonexistent_project) end

        if not users_match(self)
            and not project.ispublic then
            yield_error(err.nonexistent_project)
        end

        -- Lazy thumbnail generation:
        -- * fetch the thumbnail if it exists, or
        -- * try to generate it and fetch it, or
        -- * fail to generate it and return an empty string

        return rawResponse(
            disk:retrieve(project.id, 'thumbnail') or
                (disk:generate_thumbnail(project.id)) or
                    '')
    end),
    versions = capture_errors(function (self)
        local project =
            Projects:find(
                tostring(self.params.username),
                tostring(self.params.projectname)
            )

        if not project then yield_error(err.nonexistent_project) end
        if not project.ispublic then
            assert_users_match(self, err.nonexistent_project)
        end

        -- seconds since last modification
        local query = db.select(
            'extract(epoch from age(now(), ?::timestamp))',
            project.lastupdated)[1]

        local versions = {
            {
                lastupdated = query.date_part,
                thumbnail = disk:retrieve(project.id, 'thumbnail') or
                    disk:generate_thumbnail(project.id),
                -- Projects last saved before notes were stored in the DB
                -- only have them in their XML.
                notes = project.notes or disk:parse_notes(project.id),
                delta = 0
            }
        }
        for delta = -1, -disk.BACKUP_VERSIONS, -1 do
            table.insert(versions, disk:get_version_metadata(project.id, delta))
        end

        return jsonResponse(versions)
    end),
    save = capture_errors(function (self)
        -- rate_limit(self)

        validate.assert_valid(self.params, {
            { 'projectname', exists = true },
            { 'username', exists = true }
        })

        assert_all({assert_queried_user_exists, assert_users_match}, self)

        -- Read request body and parse it into JSON
        ngx.req.read_body()
        local body_data = ngx.req.get_body_data()
        local parsed, body = pcall(util.from_json, body_data)
        if not parsed or type(body) ~= 'table' then
            yield_error(err.invalid_project_data)
        end

        validate.assert_valid(body, {
            { 'xml', exists = true },
            { 'thumbnail', exists = true },
            { 'media', exists = true }
        })

        local username = tostring(self.params.username)
        local projectname = tostring(self.params.projectname)
        local project = Projects:find(username, projectname)
        if not project then
            -- New projects get a trimmed name. Existing ones keep theirs,
            -- so a save under the name as typed may belong to a project
            -- that was created trimmed.
            projectname = trim(projectname)
            if projectname == '' then
                yield_error(err.blank_project_name)
            end
            project = Projects:find(username, projectname)
        end
        local message = 'Project "' .. projectname .. '" saved.'

        if (project) then
            local shouldUpdateSharedDate =
                ((not project.lastshared and self.params.ispublic)
                or (self.params.ispublic and not project.ispublic))

            disk:backup_project(project.id)

            -- Never clear the flag on save: it may have been inherited from
            -- a remix or set by a reviewer. Snap! sends remixID on every
            -- save, so a remix saved over an existing project of the user's
            -- (which takes this branch) inherits the flag too.
            local likely_class_work = project.likely_class_work
                or self.current_user:is_student()
                or is_likely_course_work(project.projectname)
                or Projects:is_class_work(remix_original_id(body))
            project:update({
                lastupdated = db.format_date(),
                lastshared =
                    shouldUpdateSharedDate and db.format_date() or nil,
                firstpublished =
                    project.firstpublished or
                    (self.params.ispublished and db.format_date()) or
                    nil,
                notes = body.notes,
                ispublic = self.params.ispublic or project.ispublic,
                ispublished = self.params.ispublished or project.ispublished,
                likely_class_work = likely_class_work,
            })
        else
            -- Users are automatically verified the first time
            -- they save a project
            if (not self.queried_user.verified) then
                self.queried_user:update({ verified = true })
                self.session.verified = true
                message = message .. '\n\nYour account is now validated.'
            end

            purge_deleted_project(username, projectname)

            local original_id = remix_original_id(body)
            local likely_class_work = self.current_user:is_student()
                or is_likely_course_work(projectname)
                or Projects:is_class_work(original_id)
            Projects:create({
                projectname = projectname,
                username = username,
                created = db.format_date(),
                lastupdated = db.format_date(),
                lastshared = self.params.ispublic and
                    db.format_date() or nil,
                firstpublished = self.params.ispublished
                    and db.format_date() or nil,
                notes = body.notes,
                ispublic = self.params.ispublic or false,
                ispublished = self.params.ispublished or false,
                likely_class_work = likely_class_work,
            }, { on_conflict = 'do_nothing' })
            project = Projects:find(username, projectname)

            -- The original may have been deleted for good since it was
            -- opened; then there is nothing to link to.
            if original_id and db.select(
                    '1 FROM projects WHERE id = ? LIMIT 1', original_id)[1] then
                Remixes:create({
                    original_project_id = original_id,
                    remixed_project_id = project.id,
                    created = db.format_date()
                }, { on_conflict = 'do_nothing' })
            end
        end

        disk:save(project.id, 'project.xml', body.xml)
        -- A thumbnail that isn't an image data URL is not stored, and the
        -- save still succeeds: the project is what must not be lost.
        disk:save_thumbnail(project.id, body.thumbnail)
        disk:save(project.id, 'media.xml', body.media)

        if not (disk:retrieve(project.id, 'project.xml')
            and disk:retrieve(project.id, 'media.xml')) then
            yield_error('Could not save project ' .. projectname)
        else
            -- Snap! keeps the id, and sends it as the remixID of whatever
            -- this project is saved as next.
            return jsonResponse({ message = message, id = project.id })
        end
    end)
}
