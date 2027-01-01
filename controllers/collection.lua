-- Collection controller
-- =====================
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

local Projects = package.loaded.Projects
local Collections = package.loaded.Collections
local CollectionMemberships = package.loaded.CollectionMemberships
local Users = package.loaded.Users
local db = package.loaded.db
local cached_query = package.loaded.cached_query
local uncache_category = package.loaded.uncache_category
local disk = package.loaded.disk
local assert_error = package.loaded.app_helpers.assert_error
local yield_error = package.loaded.yield_error
local capture_errors = package.loaded.capture_errors

local validations = require('validation')
local escape_html = require('lib.util').escape_html
local assert_current_user_logged_in = validations.assert_current_user_logged_in
local assert_project_is_visible = validations.assert_project_is_visible
local order_by_clause = validations.order_by_clause

-- Columns that requests may sort collections by. Anything else is rejected, as
-- these names end up spliced straight into SQL.
local sortable_columns = {
    published_at = true,
    updated_at = true,
    name = true,
    ['collections.created_at'] = true
}
-- What anybody may sort one user's collections by: their public collections
-- page and My Collections. Keep in sync with views/partials/sort_menu.lua.
local owner_sortable_columns = {
    updated_at = true,
    name = true,
    ['collections.created_at'] = true
}
-- The order for a listing of one user's collections: the visitor's choice
-- from the sort menu, checked against the columns above, or last updated
-- first.
local function owner_order(self)
    return order_by_clause(
        self.params.filter_order_by, owner_sortable_columns,
        'updated_at DESC')
end

CollectionController = {
    run_query = function (self, query)
        self.params.page_number = tonumber(self.params.page_number) or 1
        local paginator = Collections:paginated(
            query ..
                (self.params.search_term and (db.interpolate_query(
                    ' AND (name ILIKE ? OR description ILIKE ?)',
                    '%' .. tostring(self.params.search_term) .. '%',
                    '%' .. tostring(self.params.search_term) .. '%')
                ) or '') ..
            ' ORDER BY ' .. order_by_clause(
                self.params.order, sortable_columns, 'published_at DESC'),
            {
                per_page = self.params.per_page or 15,
                fields = self.fields or
                    [[collections.id, collections.creator_id, collections.created_at,
                    published, collections.published_at, shared,
                    collections.shared_at, collections.updated_at, name,
                    description, thumbnail_id, username, editor_ids]]
            }
        )

        if not self.params.ignore_page_count then
            self.num_pages = paginator:num_pages()
        end

        local items = paginator:get_page(self.params.page_number)
        disk:process_thumbnails(items, 'thumbnail_id')
        return items
    end,
    fetch = capture_errors(function (self)
        return CollectionController.run_query(
            self,
            [[JOIN active_users ON
                (active_users.id = collections.creator_id)
                WHERE collections.published]]
        )
    end),
    totms = capture_errors(function (self)
        self.params.order = 'updated_at DESC'
        return CollectionController.run_query(
            self,
            [[JOIN active_users ON
                (active_users.id = collections.creator_id)
                WHERE (collections.creator_id =
                    (SELECT id FROM users WHERE username = 'snapcloud')
                AND collections.description LIKE 'TOTM%')]]
        )
    end),
    my_collections = capture_errors(function (self)
        self.params.order = owner_order(self)
        self.params.per_page = self.params.per_page or 18
        return CollectionController.run_query(
            self,
            db.interpolate_query(
                [[JOIN active_users ON
                    (active_users.id = collections.creator_id)
                    WHERE (collections.creator_id = ? OR editor_ids @> ARRAY[?])]],
                self.current_user.id,
                self.current_user.id)
        )
    end),
    user_collections = capture_errors(function (self)
        self.params.order = owner_order(self)
        return CollectionController.run_query(
            self,
            db.interpolate_query(
                [[JOIN active_users ON
                    (active_users.id = collections.creator_id)
                    WHERE (collections.creator_id = ?)
                    AND published]],
                self.params.user_id,
                self.params.user_id
            )
        )
    end),
    projects = capture_errors(function (self)
        self.params.page_number = tonumber(self.params.page_number) or 1
        -- self.current_user is nil for logged-out visitors, who then only
        -- get shared and published projects.
        local paginator =
            self.collection:projects_visible_to(self.current_user)
        paginator.per_page = self.items_per_page
        local items = {}
        if self.cached then
            items = cached_query(
                { paginator._clause, self.params.page_number },
                'collection#' .. tostring(self.collection.id),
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
        if not ignore_page_count then
            if self.cached then
                self.num_pages = cached_query(
                    { paginator._clause, 'count' },
                    'collection#' .. tostring(self.collection.id) .. '#count',
                    nil,
                    function ()
                        return paginator:num_pages()
                    end
                )
            else
                self.num_pages = paginator:num_pages()
            end
        end
        self.page_item_count = #(items)
        return items
    end),
    containing_project = capture_errors(function (self)
        self.params.order =  'collections.created_at DESC'
        self.fields =
            [[collections.creator_id, collections.name,
            collection_memberships.project_id, collections.thumbnail_id,
            collections.shared, collections.published, users.username]]
        return CollectionController.run_query(
            self,
            db.interpolate_query(
                [[INNER JOIN collection_memberships
                    ON collection_memberships.collection_id = collections.id
                INNER JOIN users
                    ON collections.creator_id = users.id
                WHERE collection_memberships.project_id = ?
                AND collections.published]],
                self.params.project_id
            )
        )
    end),
    new = capture_errors(function (self)
        rate_limit(self)
        prevent_tor_access(self)

        assert_can_create_collection(self)
        local collection =
            Collections:find(self.current_user.id, self.params.name)
        if not collection then
            collection = assert_error(Collections:create({
                name = self.params.name,
                creator_id = self.current_user.id
            }))
        end
        collection.username = self.current_user.username -- needed by url_for
        return jsonResponse({ redirect = collection:url_for('site') })
    end),
    add_project = capture_errors(function (self)
        local collection = Collections:find({ id = self.params.id })
        local project = Projects:find({ id = self.params.project_id })
        assert_can_add_project_to_collection(self, project, collection)
        assert_project_not_in_collection(self, project, collection)

        if not collection.thumbnail_id then
            collection:update({
                thumbnail_id = project.id
            })
        end

        CollectionMemberships:create({
            collection_id = collection.id,
            project_id = project.id,
            user_id = self.current_user.id -- who added it to the collection
        })

        uncache_category('collection#' .. tostring(collection.id))
        uncache_category('collection#' .. tostring(collection.id) .. '#count')

        return jsonResponse({ redirect = project:url_for('site') })
    end),
    remove_project = capture_errors(function (self)
        assert_current_user_logged_in(self)

        local collection = Collections:find({ id = self.params.id })
        local project = Projects:find({ id = self.params.project_id })
        -- Only creators, mods and owners of a particular project can remove
        -- it from a collection.
        if (collection.creator_id ~= self.current_user.id) and
            (self.current_user.username ~= project.username) then
            assert_min_role(self, 'moderator')
        end

        db.delete(
            'collection_memberships',
            {
                collection_id = collection.id,
                project_id = self.params.project_id
            })

        uncache_category('collection#' .. tostring(collection.id))
        uncache_category('collection#' .. tostring(collection.id) .. '#count')

        return okResponse()
    end),
    set_thumbnail = capture_errors(function (self)
        local collection =
            Collections:find({ id = self.params.id })

        if (self.current_user == nil) or
              (collection.creator_id ~= self.current_user.id) then
            assert_min_role(self, 'moderator')
        end

        -- The thumbnail is a project's stage image: only take it from a
        -- project that exists and that this user is allowed to see.
        -- (Without a project_id there is nothing to look up, and an empty
        -- condition makes Model:find raise.)
        local project = assert_project_is_visible(
            self,
            self.params.project_id and
                Projects:find({ id = self.params.project_id }) or nil)

        collection:update({ thumbnail_id = project.id })
        collection.thumbnail =
            package.loaded.disk:retrieve_thumbnail(collection.thumbnail_id)
        return okResponse()
    end),
    share = capture_errors(function (self)
        local collection =
            Collections:find({ id = self.params.id })
        assert_can_share(self, collection)
        collection:update({
            updated_at = db.format_date(),
            shared_at = db.format_date(),
            shared = true,
            published = false
        })
        return okResponse()
    end),
    unshare = capture_errors(function (self)
        local collection =
            Collections:find({ id = self.params.id })
        assert_can_share(self, collection)
        collection:update({
            updated_at = db.format_date(),
            shared = false,
            published = false
        })
        return okResponse()
    end),
    publish = capture_errors(function (self)
        local collection =
            Collections:find({ id = self.params.id })
        assert_can_share(self, collection)
        collection:update({
            updated_at = db.format_date(),
            published_at = collection.published_at or db.format_date(),
            shared = true,
            published = true
        })
        return okResponse()
    end),
    unpublish = capture_errors(function (self)
        local collection =
            Collections:find({ id = self.params.id })
        assert_can_share(self, collection)
        collection:update({
            updated_at = db.format_date(),
            published = false
        })
        return okResponse()
    end),
    delete = capture_errors(function (self)
        local collection =
            Collections:find({ id = self.params.id })
        local name = collection.name
        assert_can_delete(self, collection)
        db.delete('collection_memberships', { collection_id = collection.id })
        db.delete('collections', { id = collection.id })
        return jsonResponse({ redirect = self:build_url('my_collections') })
    end),
    make_ffa = capture_errors(function (self)
        assert_min_role(self, 'moderator')
        local collection =
            Collections:find({ id = self.params.id })
        collection:update({ free_for_all = true })
        if collection.editor_ids then
            collection.editors = Users:find_all(
                collection.editor_ids,
                { fields = 'username, id' }
            )
        end
        collection.creator = Users:find({ id = collection.creator_id })
        return jsonResponse({
            message = 'Collection <em>' .. escape_html(collection.name) ..
                '</em> is now free for all.',
            html = true,
            title = 'Free for all'
        })
    end),
    unmake_ffa = capture_errors(function (self)
        assert_min_role(self, 'moderator')
        local collection =
            Collections:find({ id = self.params.id })
        collection:update({ free_for_all = false })
        if collection.editor_ids then
            collection.editors = Users:find_all(
            collection.editor_ids,
            { fields = 'username, id' })
        end
        collection.creator = Users:find({ id = collection.creator_id })
        return jsonResponse({
            message = 'Collection <em>' .. escape_html(collection.name) ..
                '</em> is no longer free for all.',
            html = true,
            title = 'Free for all'
        })
    end),
    unenroll = capture_errors(function (self)
        local collection =
            Collections:find({ id = self.params.id })
        if is_editor(self, collection) then
            collection:update({
                editor_ids =
                    db.raw(db.interpolate_query(
                        'array_remove(editor_ids, ?)',
                        self.current_user.id))
            })
        end
        return jsonResponse({ redirect = self:build_url('my_collections') })
    end),
    add_editor = capture_errors(function (self)
        local collection =
            Collections:find({ id = self.params.id })
        if collection.creator_id ~= self.current_user.id then
            assert_admin(self)
        end

        local editor = assert_queried_user_exists(self)

        collection:update({
            editor_ids =
                db.raw(db.interpolate_query(
                    'array_append(editor_ids, ?)',
                    editor.id))
        })

        return okResponse('Editor added')
    end),
    remove_editor = capture_errors(function (self)
        local collection =
            Collections:find({ id = self.params.id })
        assert_current_user_logged_in(self)
        if collection.creator_id == self.current_user.id or
                is_editor(self, collection) or
                self.current_user:isadmin() then
            if (collection:update({
                editor_ids =
                    db.raw(db.interpolate_query(
                        'array_remove(editor_ids, ?)',
                        self.params.editor_id))
            })) then
                return okResponse('Editor removed')
            else
                yield_error()
            end
        else
            yield_error(err.auth)
        end
    end),
    rename = capture_errors(function (self)
        local collection = Collections:find({ id = self.params.id })
        if (self.current_user == nil) or
              (collection.creator_id ~= self.current_user.id) then
            assert_admin(self)
        end
        -- assign the creator so we can redirect to the new collection URL
        collection.creator = Users:find({ id = collection.creator_id })
        if not (collection:update({ name = self.params.new_name })) then
            return errorResponse(self, 'Collection could not be renamed')
        else
            return jsonResponse({ redirect = collection:url_for('site') })
        end
    end),
    set_description = capture_errors(function (self)
        local collection = Collections:find({ id = self.params.id })
        if (self.current_user == nil) or
              (collection.creator_id ~= self.current_user.id) then
            assert_admin(self)
        end
        if not
            (collection:update({ description = self.params.new_description }))
                then
            return errorResponse(self, 'Collection description could not be updated')
        else
            return okResponse('Collection description updated')
        end
    end),

    -- Get or generate a join token for a collection
    get_join_token = capture_errors(function (self)
        local collection = Collections:find({ id = self.params.id })

        -- TODO: assert creator or admin function
        if (self.current_user == nil) or
              (collection.creator_id ~= self.current_user.id) then
            assert_admin(self)
        end

        -- TODO: Would be better to have a model method for this
        -- URL safe characters: 1-9, A-Z, a-z, -, _, ~, except: l, I, O,
        if not collection.join_token then
            local charset = {}
            -- Add 1-9
            for c = 49, 57 do table.insert(charset, string.char(c)) end -- 1-9
            -- Add A-Z except I and O
            for c = 65, 90 do
                local ch = string.char(c)
                if ch ~= 'I' and ch ~= 'O' then
                    table.insert(charset, ch)
                end
            end
            -- Add a-z except l
            for c = 97, 122 do
                local ch = string.char(c)
                if ch ~= 'l' then
                    table.insert(charset, ch)
                end
            end
            table.insert(charset, '-')
            table.insert(charset, '_')
            table.insert(charset, '~')
            math.randomseed(os.time() + collection.id)
            local token = {}
            for i = 1, 8 do
                table.insert(token, charset[math.random(#charset)])
            end
            -- TODO: Ensure token is unique?
            collection:update({ join_token = table.concat(token) })
        end
        return jsonResponse({ join_token = collection.join_token })
    end),

    remove_join_token = capture_errors(function (self)
        local collection = Collections:find({ id = self.params.id })
        assert(collection, 'Collection not found')
        if (self.current_user == nil) or
              (collection.creator_id ~= self.current_user.id) then
            assert_admin(self)
        end

        collection:update({ join_token = db.NULL })
        return okResponse('Join token removed')
    end),
}
