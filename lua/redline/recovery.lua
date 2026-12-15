-- User decisions amend desired state only. The normal writer re-reads GitHub
-- and applies all account, revision, ownership and anchor checks afterwards.
local planner = require('redline.reconcile')
local M = {}

function M.replace(data, path, proposed, moves)
    for key, p in pairs(data.wanted) do
        if p.generated and p.path == path then
            data.wanted[key] = nil
        end
    end
    for key, p in pairs(proposed) do
        data.wanted[key] = p
    end
    data.transforms[path] = #moves > 0 and moves or nil
    data.conflicts[path] = nil
end

-- Only an already owned ID at the same verified anchor can be explicitly
-- overwritten. A different author or an outdated location is never adopted.
function M.describe(data, state, conflict)
    local key, path = conflict.key, conflict.path
    local item = key and data.owned[key]
    local remote = state.comments[conflict.external_id or (item and item.id)]
    local proposal = data.conflicts[path]
    local result = {
        reason = conflict.reason,
        path = path,
        key = key,
        previous = {},
        proposed = {},
        file = proposal ~= nil,
        generated = proposal ~= nil or item and item.generated,
    }
    if proposal then
        result.proposed = vim.deepcopy(proposal.proposed)
        for k, p in pairs(data.wanted) do
            if p.generated and p.path == path then
                result.previous[k] = vim.deepcopy(p)
            end
        end
        result.allow_local = true
    elseif not item and key then
        result.proposed[key] = vim.deepcopy(data.wanted[key])
        result.remote = remote and { body = remote.body, updated = remote.updatedAt }
    elseif item then
        result.previous[key] = vim.deepcopy(item)
        if data.wanted[key] then
            result.proposed[key] = vim.deepcopy(data.wanted[key])
        end
        result.remote = remote and { body = remote.body, updated = remote.updatedAt }
        if remote then
            local expected = vim.deepcopy(item)
            expected.body, expected.updated = remote.body, remote.updatedAt
            result.allow_local = planner.matches(key, expected, state)
        else
            -- Explicit restoration after a verified external deletion.
            result.allow_local = true
        end
    end
    return result
end

function M.resolve(data, issue, choice, proposals)
    local key, path = issue.key, issue.path
    if choice == 'github' then
        -- Release ownership; never synthesize a DELETE for a draft the
        -- reviewer explicitly chose to leave on GitHub.
        if issue.file then
            for k, p in pairs(data.owned) do
                if p.generated and p.path == path then
                    data.owned[k] = nil
                end
            end
            M.replace(data, path, {}, {})
        else
            data.wanted[key], data.owned[key] = nil, nil
        end
        for k, p in pairs(issue.proposed) do
            if p.generated then
                data.dismissed[k] = require('redline.suggestions').body(p.replacement)
            end
        end
    elseif choice == 'local' and issue.allow_local then
        if issue.file then
            M.replace(data, path, proposals, data.conflicts[path].moves)
        else
            local known = data.owned[key]
            if issue.remote then
                known.body, known.updated = issue.remote.body, issue.remote.updated
            else
                data.owned[key] = nil
            end
            data.wanted[key] = proposals[key]
        end
        -- Explicitly approved obsolete drafts only, never a path-wide grant.
        for k, p in pairs(data.owned) do
            if p.generated and p.path == path and (issue.file or k == key) and not data.wanted[k] then
                data.approved_removals[k] = p.id
            end
        end
    else
        return false
    end
    data.pause = nil
    return true
end

return M
