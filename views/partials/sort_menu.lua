-- The "Sort by" menu for a listing of one user's projects or collections:
-- their public pages, My Projects and My Collections. Anybody may use it.
-- The values must stay in sync with owner_sortable_columns in
-- controllers/project.lua and controllers/collection.lua.
local locale = package.loaded.locale

local columns = {
    project = {
        updated = 'lastupdated DESC',
        name = 'projectname ASC',
        created = 'created',
        updated_label = 'updated_date',
        created_label = 'created_date'
    },
    collection = {
        updated = 'updated_at DESC',
        name = 'name ASC',
        created = 'collections.created_at',
        updated_label = 'collection_updated_date',
        created_label = 'collection_created_date'
    }
}

-- item_type is 'project' or 'collection'
return function (item_type)
    local order = columns[item_type]
    local created = locale.get(order.created_label)
    return {
        selector = 'order_by',
        label = locale.get('sort_by'),
        options = {
            { label = locale.get(order.updated_label), value = order.updated },
            { label = locale.get('sort_' .. item_type .. '_name'),
                value = order.name },
            { label = created .. ' (' .. locale.get('sort_newest') .. ')',
                value = order.created .. ' DESC' },
            { label = created .. ' (' .. locale.get('sort_oldest') .. ')',
                value = order.created .. ' ASC' },
        }
    }
end
