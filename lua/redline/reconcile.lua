-- Pure decisions over desired and acknowledged state. Never infer ownership
-- from a matching GitHub body; only a journaled node ID can authorize a write.
local M = {}

function M.anchor(p)
    return table.concat({ p.path, p.side or '', tostring(p.start_line or p.line or ''), tostring(p.line or '') }, '\0')
end

function M.key(p)
    return 'generated:' .. M.anchor(p)
end

local function sorted(map)
    local keys = vim.tbl_keys(map)
    table.sort(keys)
    return keys
end

function M.matches(key, known, state)
    local c = state.comments[known.id]
    if
        not c
        or c.id ~= known.id
        or c.state ~= 'PENDING'
        or c.body ~= known.body
        or (known.updated and c.updatedAt ~= known.updated)
        or type(c.author) ~= 'table'
        or c.author.login ~= state.viewer.login
    then
        return false
    end
    if not known.generated then
        return true
    end
    -- GitHub omits startLine on a single line. A generated draft always
    -- points at the right side, and GitHub cannot move an existing comment.
    if c.path ~= known.path or not c.line or c.line == vim.NIL or c.outdated then
        return false
    end
    return key
        == M.key({
            path = c.path,
            side = c.side or 'RIGHT',
            line = c.line,
            start_line = c.startLine ~= vim.NIL and c.startLine or nil,
        })
end

-- Build connected components of closed HEAD ranges. Within each snapshot
-- compiler output is disjoint. An equal anchor is an update, not a move.
local function groups(old, new)
    local ranges, result = {}, {}
    local function collect(source, other, field)
        for key, p in pairs(source) do
            if not other[key] then
                ranges[#ranges + 1] = { key = key, field = field, first = p.start_line or p.line, last = p.line }
            end
        end
    end
    collect(old, new, 'from')
    collect(new, old, 'to')
    table.sort(ranges, function(a, b)
        if a.first == b.first then
            return a.key < b.key
        end
        return a.first < b.first
    end)
    local current, last
    for _, r in ipairs(ranges) do
        if not current or r.first > last then
            current = { from = {}, to = {} }
            result[#result + 1] = current
            last = r.last
        end
        last = math.max(last, r.last)
        table.insert(current[r.field], r.key)
    end
    return result
end

local function explain(p, prose)
    if prose then
        p.prose = prose
        p.body = prose .. '\n\n' .. p.body
    end
end

-- Return a whole file's desired set, without mutating the previous generation.
-- Persist the intent before the first create. The owned map records progress,
-- so a restart never needs to replay a list of already completed operations.
function M.project(data, path, proposals, blocked)
    local old, new, moves = {}, {}, {}
    for key, p in pairs(data.wanted) do
        if p.generated and p.path == path then
            old[key] = p
        end
    end
    for _, item in ipairs(proposals or {}) do
        local key, p = M.key(item), vim.deepcopy(item)
        p.generated = true
        explain(p, old[key] and old[key].prose)
        if not data.dismissed or data.dismissed[key] ~= item.body then
            new[key] = p
        end
    end
    local problem
    for _, group in ipairs(groups(old, new)) do
        local n, m = #group.from, #group.to
        if n > 0 and blocked then
            problem = 'Unsupported edit may supersede a pending suggestion'
        elseif n == 1 and m == 0 and old[group.from[1]].prose then
            problem = 'Removing this suggestion would discard its explanation'
        elseif n > 0 and m > 0 then
            if n == 1 and m == 1 then
                group.kind = 'REPLACE_COMMENT'
                explain(new[group.to[1]], old[group.from[1]].prose)
            elseif m == 1 then
                group.kind = 'MERGE_COMMENTS'
                local prose
                for _, key in ipairs(group.from) do
                    local note = old[key].prose
                    if note and prose and note ~= prose then
                        problem = 'Merging suggestions with distinct explanations requires a decision'
                    end
                    prose = note or prose
                end
                if not problem then
                    explain(new[group.to[1]], prose)
                end
            elseif n == 1 then
                group.kind = 'SPLIT_COMMENT'
                if old[group.from[1]].prose then
                    problem = 'Choose how to distribute the explanation before splitting this suggestion'
                end
            else
                problem = 'Ambiguous change to multiple suggestion ranges'
            end
            moves[#moves + 1] = group
        end
    end
    for key, p in pairs(new) do
        if
            data.submitted[key] == p.body
            or (p.prose and data.submitted[key] == require('redline.suggestions').body(p.replacement))
        then
            new[key] = nil
        end
    end
    return new, moves, problem
end

local function operation(data, path, op)
    for _, group in ipairs((data.transforms or {})[path] or {}) do
        if vim.list_contains(group.from, op.key) or vim.list_contains(group.to, op.key) then
            op.kind = group.kind
            break
        end
    end
    return op
end

function M.plan(data, state)
    for _, path in ipairs(sorted(data.conflicts or {})) do
        return { kind = 'CONFLICT', path = path, reason = data.conflicts[path].reason .. ': ' .. path }
    end
    local owned_keys, owned_ids = sorted(data.owned), {}
    -- Check the entire old set before issuing even the first new write.
    for _, key in ipairs(owned_keys) do
        local known = data.owned[key]
        owned_ids[known.id] = true
        if not M.matches(key, known, state) then
            return {
                kind = 'CONFLICT',
                key = key,
                path = known.path,
                reason = 'Draft changed outside Redline: ' .. known.path,
            }
        end
    end
    local desired_keys = sorted(data.wanted)
    -- Browser-created suggestions are not candidates for adoption. Do not
    -- generate a second replacement on top of one, even after Keep GitHub.
    local external = {}
    for _, id in ipairs(sorted(state.comments)) do
        local c = state.comments[id]
        if not owned_ids[id] and type(c.line) == 'number' and c.body:find('```suggestion', 1, true) then
            external[#external + 1] = c
        end
    end
    for _, key in ipairs(desired_keys) do
        local p = data.wanted[key]
        if p.generated and (#p.body > 65536 or key ~= M.key(p)) then
            return {
                kind = 'CONFLICT',
                key = key,
                path = p.path,
                reason = 'Invalid suggestion anchor or body length: ' .. p.path,
            }
        end
        if p.generated and not data.owned[key] then
            for _, c in ipairs(external) do
                local first = type(c.startLine) == 'number' and c.startLine or c.line
                if c.path == p.path and first <= p.line and c.line >= (p.start_line or p.line) then
                    return {
                        kind = 'CONFLICT',
                        key = key,
                        path = p.path,
                        external_id = c.id,
                        reason = 'Another pending suggestion overlaps this range: ' .. p.path,
                    }
                end
            end
        end
    end
    for _, key in ipairs(desired_keys) do
        local p, owned = data.wanted[key], data.owned[key]
        if not owned then
            return operation(data, p.path, {
                kind = 'CREATE_COMMENT',
                action = p.reply_to and 'reply' or 'create',
                key = key,
                body = p.body,
                proposal = vim.deepcopy(p),
            })
        elseif p.body ~= owned.body then
            if state.comments[owned.id].viewerCanUpdate == false then
                return {
                    kind = 'CONFLICT',
                    key = key,
                    path = p.path,
                    reason = 'GitHub no longer allows editing the draft in ' .. p.path,
                }
            end
            return {
                kind = 'UPDATE_COMMENT',
                action = 'update',
                key = key,
                id = owned.id,
                body = p.body,
                proposal = vim.deepcopy(p),
            }
        end
    end
    for _, key in ipairs(owned_keys) do
        local owned = data.owned[key]
        if not data.wanted[key] then
            if owned.generated and data.blocked[owned.path] and (data.approved_removals or {})[key] ~= owned.id then
                return {
                    kind = 'CONFLICT',
                    key = key,
                    path = owned.path,
                    reason = 'Unsupported edit may supersede a pending suggestion: ' .. owned.path,
                }
            end
            return operation(
                data,
                owned.path,
                { kind = 'DELETE_OWNED_COMMENT', action = 'delete', key = key, id = owned.id }
            )
        end
    end
    return { kind = 'NO_ACTION' }
end

return M
