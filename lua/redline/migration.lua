-- Carry forward only a unique, unchanged line range on a verified patch.
-- Replies belong to the original thread, never to a guessed new location.
local coords = require('redline.coordinates')
local suggestions = require('redline.suggestions')
local M = {}

function M.translate(p, previous, current, entry, patch, threads)
    local result = vim.deepcopy(p)
    result.id, result.remote_id, result.pending_thread = nil, nil, nil
    if p.reply_to then
        for _, c in ipairs(threads) do
            if c.remote.thread_id == p.reply_to and c.viewer_can_reply and not c.is_outdated then
                result.path, result.line, result.start_line = c.path, c.line, c.start_line
                result.side, result.start_side = c.side, c.start_side
                return result
            end
        end
        return nil, 'Original thread unavailable or outdated'
    end
    if not entry or not entry.verified then
        return nil, 'File not in the current GitHub comparison'
    end
    result.path = entry.path
    if p.subject_type == 'FILE' then
        return result
    end
    if not previous or not current then
        return nil, 'Cannot verify both snapshots'
    end
    local first, last = coords.range(coords.hunks(previous, current), p.start_line or p.line, p.line)
    if not first or not suggestions.valid(suggestions.eligible(patch, p.side, current), first, last) then
        return nil, 'Range changed or outside the new patch'
    end
    result.line, result.start_line = last, first ~= last and first or nil
    return result
end

-- A pending draft found by ID stays on GitHub. Never recreate a draft by
-- matching text, or take ownership of a browser-created discussion.
function M.drafts(old, new, state, threads, cb)
    local data = vim.deepcopy(old.writer.data)
    local result = {}
    local keys = vim.tbl_keys(data.wanted)
    table.sort(keys)
    local index = 0
    local function step()
        index = index + 1
        local key = keys[index]
        if not key then
            return cb(result)
        end
        local p, owned = data.wanted[key], data.owned[key]
        local function add(note, draft)
            result[#result + 1] = { original = p, note = note, draft = draft }
            vim.schedule(step)
        end
        if data.in_flight or data.pause then
            return add('Resolve the previous synchronization first')
        end
        if data.viewer and state.viewer.id ~= data.viewer then
            return add('Original review account required')
        end
        if owned and state.comments[owned.id] then
            return add('Already in the GitHub pending review')
        end
        for _, c in ipairs(threads) do
            if owned and c.remote.node_id == owned.id then
                return add('Already on GitHub')
            end
            if c.state == 'pending' and c.body == p.body and c.path == p.path then
                return add('Similar pending comment: inspect on GitHub')
            end
        end
        if p.generated then
            return add('Generated from saved code · inspect the file below')
        end
        if new.writer.data.wanted[key] then
            return add('Already carried forward')
        end
        local entry
        for _, f in ipairs(new.files) do
            if f.path == p.path or f.old_path == p.path then
                if entry then
                    return add('Ambiguous rename')
                end
                entry = f
            end
        end
        local function translated(before, after)
            local draft, why = M.translate(p, before, after, entry, entry and new.pr.patches[entry.path], threads)
            if draft then
                draft.sync_key = key
            end
            add(why or 'Review translated draft', draft)
        end
        if p.reply_to or p.subject_type == 'FILE' or not entry then
            return translated()
        end
        local git = require('redline.git')
        local left = p.side == 'LEFT'
        local source = p.path
        if left then
            for _, f in ipairs(old.files) do
                if f.path == p.path then
                    source = f.old_path or f.path
                end
            end
        end
        git.show(left and old.pr.comparison_base or old.pr.head_oid, source, old.root, function(before)
            git.show(
                left and new.pr.comparison_base or new.pr.head_oid,
                left and entry.old_path or entry.path,
                new.root,
                function(after)
                    translated(before, after)
                end
            )
        end)
    end
    step()
end
return M
