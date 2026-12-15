local api = vim.api
local M = {}
local installed = {}

local function code_window(s, win)
    return require('redline.session').review_view(s, win)
end

local function targets(f, buf)
    local coord = require('redline.coordinates')
    local state = coord.snapshot(f, buf)
    if state.navigation then
        return state.navigation
    end
    local live = state.lines
    local inputs = state.change_inputs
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
        collect(coord.projection(f, buf))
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
    state.navigation = lines
    return lines
end

function M.change(delta)
    local s = require('redline.session').current
    local win = api.nvim_get_current_win()
    local pane, side = code_window(s, win)
    if not pane then
        return vim.notify('redline: place the cursor in a reviewed file')
    end
    if vim.wo[win].diff then
        vim.cmd.normal({ args = { vim.v.count1 .. (delta > 0 and ']c' or '[c') }, bang = true })
        return
    end
    local f = pane.shown
    if side ~= 'RIGHT' or f.entry.binary or f.too_large then
        return vim.notify('redline: no text comparison available')
    end
    local lines = targets(f, pane.buf)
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
        for win, p in pairs(s.panes or {}) do
            if code_window(s, win) then
                desired[p.buf] = true
            end
        end
        local l = s.layout
        if l.left_win and code_window(s, l.left_win) then
            desired[l.left_buf] = true
        end
        for buf in pairs(desired) do
            if not installed[buf] then
                installed[buf] = { maps = {}, sessions = {} }
                install(buf, installed[buf])
            end
            installed[buf].sessions[s] = true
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
