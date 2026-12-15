-- Public coordinates are one-based closed ranges. Neovim's zero-count
-- diff starts name the line *before* the insertion point (possibly zero).
local M = {}
local api = vim.api

function M.snapshot(shown, buf)
    local tick, eol = api.nvim_buf_get_changedtick(buf), vim.bo[buf].endofline
    local state = shown.buffer_state
    if state and state.buf == buf and state.tick == tick and state.eol == eol then
        return state
    end
    local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
    if #lines == 1 and lines[1] == '' and not eol then
        lines = {}
    end
    state = { buf = buf, tick = tick, eol = eol, lines = lines }
    shown.buffer_state = state
    return state
end

function M.projection(shown, buf)
    if not shown.pinned then
        return {}
    end
    local state = M.snapshot(shown, buf)
    if not state.edits or state.pinned ~= shown.pinned then
        state.edits = M.hunks(shown.pinned, state.lines)
        state.pinned = shown.pinned
    end
    return state.edits
end

function M.hunks(a, b)
    local function text(lines)
        return #lines > 0 and (table.concat(lines, '\n') .. '\n') or ''
    end
    if #a == 0 and #b == 0 then
        return {}
    end
    local diff = (vim.text and vim.text.diff) or vim.diff
    return diff(text(a), text(b), { result_type = 'indices', algorithm = 'histogram' })
end

function M.line(hunks, lnum, inverse)
    local delta = 0
    for _, h in ipairs(hunks) do
        local start, count, other = h[1], h[2], h[4]
        if inverse then
            start, count, other = h[3], h[4], h[2]
        end
        if count == 0 then
            if lnum > start then
                delta = delta + other
            end
        elseif lnum >= start and lnum < start + count then
            return nil
        elseif lnum >= start + count then
            delta = delta + other - count
        end
    end
    return lnum + delta
end

function M.range(hunks, first, last, inverse)
    if not first or not last or first > last then
        return nil
    end
    local a = M.line(hunks, first, inverse)
    if not a then
        return nil
    end
    for line = first + 1, last do
        if M.line(hunks, line, inverse) ~= a + line - first then
            return nil
        end
    end
    return a, a + last - first
end

function M.boundary(hunks, after)
    local delta = 0
    for _, h in ipairs(hunks) do
        if h[2] == 0 then
            if after >= h[1] then
                delta = delta + h[4]
            end
        elseif after >= h[1] + h[2] - 1 then
            delta = delta + h[4] - h[2]
        elseif after >= h[1] then
            return h[3] - (h[4] > 0 and 1 or 0)
        end
    end
    return after + delta
end

return M
