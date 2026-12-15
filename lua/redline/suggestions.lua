local coords = require('redline.coordinates')
local M = {}

-- Track actual rows, not only the envelope of @@ ranges. When given an
-- immutable snapshot, verify the patch's context against it before trusting it.
function M.eligible(patch, side, snapshot)
    local lines, segment, left, right = {}, 0, nil, nil
    if type(patch) ~= 'string' then
        return lines, false
    end
    local function add(lnum, text)
        if snapshot and text ~= snapshot[lnum] then
            return false
        end
        lines[lnum] = segment
        return true
    end
    for _, row in ipairs(vim.split(patch, '\n', { plain = true })) do
        local a, b = row:match('^@@ %-(%d+),?%d* %+(%d+),?%d* @@')
        if a then
            segment, left, right = segment + 1, tonumber(a), tonumber(b)
        elseif left and right then
            local sign = row:sub(1, 1)
            local text = row:sub(2):gsub('\r$', '')
            if sign == ' ' or sign == '-' then
                if side == 'LEFT' then
                    if snapshot and snapshot[left] ~= text then
                        return {}, false
                    end
                    if sign == '-' then
                        add(left, text)
                    end
                end
                left = left + 1
            end
            if sign == ' ' or sign == '+' then
                if side == 'RIGHT' and not add(right, text) then
                    return {}, false
                end
                right = right + 1
            end
        end
    end
    return lines, segment > 0
end

function M.valid(lines, first, last)
    if not first or not last or first > last or not lines[first] then
        return false
    end
    for i = first + 1, last do
        if lines[i] ~= lines[first] then
            return false
        end
    end
    return true
end

function M.body(lines)
    local code = table.concat(lines, '\n')
    -- Keep the suggestion fence intact, including when suggesting Markdown.
    local max = 2
    for ticks in code:gmatch('`+') do
        max = math.max(max, #ticks)
    end
    local fence = ('`'):rep(max + 1)
    return fence .. 'suggestion\n' .. (#lines > 0 and (code .. '\n') or '') .. fence
end

function M.compile(path, head, saved, patch)
    local eligible = M.eligible(patch, 'RIGHT', head)
    local proposals, skipped = {}, {}
    local diffs = coords.hunks(head, saved)
    local function skip(h)
        skipped[#skipped + 1] = { line = math.max(1, h[3]), reason = 'No verified GitHub range for this edit' }
    end
    local function occupied(lnum, index)
        for i, h in ipairs(diffs) do
            if i ~= index and h[2] > 0 and lnum >= h[1] and lnum < h[1] + h[2] then
                return true
            end
        end
        for _, p in ipairs(proposals) do
            if lnum >= p.start_line and lnum <= p.line then
                return true
            end
        end
        return false
    end
    for i, h in ipairs(diffs) do
        local first, last = h[1], h[1] + h[2] - 1
        local text = h[4] == 0 and {} or vim.list_slice(saved, h[3], h[3] + h[4] - 1)
        if h[2] == 0 then
            local after, before = h[1] + 1, h[1]
            if eligible[after] and not occupied(after, i) then
                first, last = after, after
                text[#text + 1] = head[after]
            elseif eligible[before] and not occupied(before, i) then
                first, last = before, before
                table.insert(text, 1, head[before])
            end
        end
        if M.valid(eligible, first, last) then
            local body = M.body(text)
            if #body <= 65536 then
                proposals[#proposals + 1] = {
                    path = path,
                    side = 'RIGHT',
                    start_line = first,
                    line = last,
                    subject_type = 'LINE',
                    body = body,
                    replacement = text,
                    kind = 'suggestion',
                }
            else
                skip(h)
            end
        else
            skip(h)
        end
    end
    return proposals, skipped
end

function M.merge(old, new, edited)
    local mapping = coords.hunks(old, new)
    local changes = {}
    for _, h in ipairs(coords.hunks(old, edited)) do
        local start
        if h[2] == 0 then
            local left = h[1] == 0 and 0 or coords.line(mapping, h[1])
            local right = h[1] == #old and (#new + 1) or coords.line(mapping, h[1] + 1)
            if left and right and right == left + 1 then
                start = left + 1
            end
        else
            start = coords.range(mapping, h[1], h[1] + h[2] - 1)
        end
        if not start then
            return nil, 'Reviewer edit overlaps changes to the reviewed revision'
        end
        changes[#changes + 1] = { start, h[2], h[4] == 0 and {} or vim.list_slice(edited, h[3], h[3] + h[4] - 1) }
    end
    local result = vim.deepcopy(new)
    for i = #changes, 1, -1 do
        local h = changes[i]
        for _ = 1, h[2] do
            table.remove(result, h[1])
        end
        for j = #h[3], 1, -1 do
            table.insert(result, h[1], h[3][j])
        end
    end
    return result
end

return M
