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

local function inline_destination(f, buf, line, delta, count)
    local lines = targets(f, buf)
    if #lines == 0 then
        return
    end
    local index = delta > 0 and 1 or #lines
    while lines[index] and (delta > 0 and lines[index] <= line or delta < 0 and lines[index] >= line) do
        index = index + delta
    end
    return lines[(index - 1 + delta * (count - 1)) % #lines + 1]
end

-- Ask Neovim for native diff starts rather than reconstructing its comparison
-- from the text: diffopt, line matching and filler-only changes can move them.
local function split_destination(win, line, delta, count)
    local last = api.nvim_buf_line_count(api.nvim_win_get_buf(win))
    if last == 1 then
        return
    end
    local view = vim.fn.winsaveview()
    local function jump(direction, from)
        if from then
            api.nvim_win_set_cursor(win, { from, 0 })
        end
        local before = api.nvim_win_get_cursor(win)[1]
        vim.cmd.normal({
            args = { direction > 0 and ']c' or '[c' },
            bang = true,
            mods = { keepjumps = true, silent = true, emsg_silent = true },
        })
        local after = api.nvim_win_get_cursor(win)[1]
        return after ~= before and after or nil
    end
    local edge
    local function wrap()
        if not edge then
            -- Probe from one line inward first: an actual change at the
            -- first/last line (including EOF filler) must be reachable.
            if delta > 0 then
                edge = jump(-1, 2) or jump(1, 1)
            else
                edge = jump(1, last - 1) or jump(-1, last)
            end
        end
        if edge then
            api.nvim_win_set_cursor(win, { edge, 0 })
        end
        return edge
    end
    local dest, seen, step = line, {}, 0
    while step < count and dest do
        seen[dest] = step
        dest = jump(delta) or wrap()
        step = step + 1
        -- Don't traverse the same cycle repeatedly for a large count.
        local previous = dest and seen[dest]
        if previous then
            count = step + (count - step) % (step - previous)
        end
    end
    vim.fn.winrestview(view)
    return dest
end

function M.change(delta)
    local s = require('redline.session').current
    local win = api.nvim_get_current_win()
    local pane, side = code_window(s, win)
    if not pane then
        return vim.notify('redline: place the cursor in a reviewed file')
    end
    local line = api.nvim_win_get_cursor(win)[1]
    local count = vim.v.count1
    local dest
    if vim.wo[win].diff then
        dest = split_destination(win, line, delta, count)
    else
        local f = pane.shown
        if side ~= 'RIGHT' or f.entry.binary or f.too_large then
            return vim.notify('redline: no text comparison available')
        end
        dest = inline_destination(f, pane.buf, line, delta, count)
    end
    if not dest or dest == line then
        return
    end
    vim.cmd("normal! m'")
    api.nvim_win_set_cursor(win, { dest, 0 })
    vim.cmd('normal! zv')
end

-- Do not claim keys from other mappings. The same native source buffer can
-- be visible outside a review; the nonrecursive expression returns the
-- original Neovim command there.
local keys = { [']c'] = 'NextChange', ['[c'] = 'PrevChange', [']f'] = 'NextFile', ['[f'] = 'PrevFile' }

local function install(buf, state)
    api.nvim_buf_call(buf, function()
        for lhs, action in pairs(keys) do
            if vim.fn.maparg(lhs, 'n') == '' then
                local callback = function()
                    local s = require('redline.session').current
                    local w = api.nvim_get_current_win()
                    if not code_window(s, w) then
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
