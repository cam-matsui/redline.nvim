local api = vim.api
local M = {}
local installed = {}

local function code_window(s, win)
    if not s or s.closed or not s.shown then
        return false
    end
    local l = s.layout
    return (win == l.right_win and api.nvim_win_get_buf(win) == l.right_buf)
        or (win == l.left_win and api.nvim_win_get_buf(win) == l.left_buf)
end

local function targets(s, buf)
    local f = s.shown
    local tick = api.nvim_buf_get_changedtick(buf)
    if f.navigation and f.navigation.tick == tick and f.navigation.buf == buf then
        return f.navigation.lines
    end
    local coord = require('redline.coordinates')
    local live = api.nvim_buf_get_lines(buf, 0, -1, false)
    if #live == 1 and live[1] == '' and not vim.bo[buf].endofline then
        live = {}
    end
    local inputs = f.change_inputs and f.change_inputs.tick == tick and f.change_inputs
    local ranges, lines = {}, {}
    local function collect(hunks)
        for _, h in ipairs(hunks) do
            local first = math.max(1, math.min(math.max(1, #live), h[3] + (h[4] == 0 and 1 or 0)))
            ranges[#ranges + 1] = { first, first + math.max(0, h[4] - 1) }
        end
    end
    if not f.entry.comparison_unverified and not f.entry.reviewer_only then
        collect(inputs and #inputs.edits == 0 and inputs.author or coord.hunks(f.base or {}, live))
    end
    if f.pinned then
        collect(inputs and inputs.edits or coord.hunks(f.pinned, live))
    end
    table.sort(ranges, function(a, b)
        return a[1] < b[1]
    end)
    local stop = 0
    for _, r in ipairs(ranges) do
        if r[1] > stop then
            lines[#lines + 1] = r[1]
        end
        stop = math.max(stop, r[2])
    end
    f.navigation = { buf = buf, tick = tick, lines = lines }
    return lines
end

function M.change(delta)
    local s = require('redline.session').current
    local win = api.nvim_get_current_win()
    if not code_window(s, win) then
        return vim.notify('redline: place the cursor in a reviewed file')
    end
    if vim.wo[win].diff then
        vim.cmd.normal({ args = { vim.v.count1 .. (delta > 0 and ']c' or '[c') }, bang = true })
        return
    end
    local f = s.shown
    if win ~= s.layout.right_win or f.entry.binary or f.too_large then
        return vim.notify('redline: no text comparison available')
    end
    local lines = targets(s, api.nvim_win_get_buf(win))
    local line = api.nvim_win_get_cursor(win)[1]
    local index = delta > 0 and 1 or #lines
    while lines[index] and (delta > 0 and lines[index] <= line or delta < 0 and lines[index] >= line) do
        index = index + delta
    end
    local dest = lines[index + delta * (vim.v.count1 - 1)]
    if not dest then
        return vim.notify('redline: no further change in this direction')
    end
    vim.cmd("normal! m'")
    api.nvim_win_set_cursor(win, { dest, 0 })
    vim.cmd('normal! zv')
end

-- Do not claim keys from other mappings. The same native source buffer can
-- be visible outside a review; the nonrecursive expression returns the
-- original Neovim command there (and for native [c / ]c in split mode).
local keys = { [']c'] = 'NextChange', ['[c'] = 'PrevChange', [']f'] = 'NextFile', ['[f'] = 'PrevFile' }

local function install(buf, state)
    api.nvim_buf_call(buf, function()
        for lhs, action in pairs(keys) do
            if vim.fn.maparg(lhs, 'n') == '' then
                local callback = function()
                    local s = require('redline.session').current
                    local w = api.nvim_get_current_win()
                    if not code_window(s, w) or (lhs:sub(2) == 'c' and vim.wo[w].diff) then
                        return lhs
                    end
                    return '<Plug>(Review' .. action .. ')'
                end
                vim.keymap.set(
                    'n',
                    lhs,
                    callback,
                    { buffer = buf, expr = true, replace_keycodes = true, desc = 'Redline: ' .. action }
                )
                state.maps[lhs] = callback
            end
        end
    end)
end

local function release(s, buf)
    local state = installed[buf]
    if not state then
        return
    end
    state.sessions[s] = nil
    if next(state.sessions) then
        return
    end
    installed[buf] = nil
    if not api.nvim_buf_is_valid(buf) then
        return
    end
    api.nvim_buf_call(buf, function()
        for key, cb in pairs(state.maps) do
            local map = vim.fn.maparg(key, 'n', false, true)
            if map.buffer == 1 and map.callback == cb then
                pcall(vim.keymap.del, 'n', key, { buffer = buf })
            end
        end
    end)
end

function M.update(s)
    local desired = {}
    local config = require('redline.config').get().keymaps
    if not s.closed and config.enabled and config.brackets then
        local l = s.layout
        for _, win in ipairs({ l.right_win or -1, l.left_win or -1 }) do
            if api.nvim_win_is_valid(win) and code_window(s, win) then
                local buf = api.nvim_win_get_buf(win)
                desired[buf] = true
                if not installed[buf] then
                    installed[buf] = { maps = {}, sessions = {} }
                    install(buf, installed[buf])
                end
                installed[buf].sessions[s] = true
            end
        end
    end
    for buf in pairs(s.nav_buffers or {}) do
        if not desired[buf] then
            release(s, buf)
        end
    end
    s.nav_buffers = desired
end

return M
