-- The file list and legend have separate viewports, so even the last file is
-- selectable. A narrow floating panel instead uses its own bottom border.
local api = vim.api
local util = require('redline.ui.util')
local M = {}
local ns = api.nvim_create_namespace('redline.panel.footer')
local key_hl, label_hl = 'Special', 'Comment'
local divider_text = '%#Comment# Shortcuts'

local function valid(win)
    return win and api.nvim_win_is_valid(win)
end

local function divider(l, enabled)
    local saved = l.panel_footer_divider
    if enabled and vim.o.laststatus ~= 3 then
        if not saved then
            l.panel_footer_divider = { win = l.panel_win, original = vim.wo[l.panel_win].statusline }
            vim.wo[l.panel_win].statusline = divider_text
        end
    elseif saved then
        if valid(saved.win) and vim.wo[saved.win].statusline == divider_text then
            vim.wo[saved.win].statusline = saved.original
        end
        l.panel_footer_divider = nil
    end
end

function M.close(s)
    local l = s.layout
    divider(l, false)
    if valid(l.panel_footer_win) then
        api.nvim_win_close(l.panel_footer_win, false)
    end
    l.panel_footer_win = nil
end

function M.hide(s)
    M.close(s)
    if valid(s.layout.panel_win) then
        api.nvim_win_close(s.layout.panel_win, false)
    end
end

function M.watch(s)
    if s.watching_panel_footer then
        return
    end
    s.watching_panel_footer = true
    local l = s.layout
    api.nvim_create_autocmd('WinEnter', {
        group = s.group,
        callback = function()
            -- Directional wincmds can enter non-focusable *splits*, unlike
            -- floats. Route them to the file list in the same sidebar.
            if api.nvim_get_current_win() == l.panel_footer_win then
                local target = valid(l.panel_win) and l.panel_win or l.right_win
                if valid(target) then
                    api.nvim_set_current_win(target)
                end
            end
        end,
    })
    api.nvim_create_autocmd('WinClosed', {
        group = s.group,
        callback = function(event)
            local win = tonumber(event.match)
            if win == l.panel_win then
                vim.schedule(function()
                    if not s.closed and l.panel_win == win then
                        M.close(s)
                    end
                end)
            end
        end,
    })
    api.nvim_create_autocmd('BufWinLeave', {
        group = s.group,
        callback = function(event)
            if event.buf == l.panel_buf then
                vim.schedule(function()
                    if not s.closed and valid(l.panel_win) and api.nvim_win_get_buf(l.panel_win) ~= l.panel_buf then
                        M.close(s)
                    end
                end)
            end
        end,
    })
    api.nvim_create_autocmd({ 'VimResized', 'WinResized', 'TabEnter' }, {
        group = s.group,
        callback = function(event)
            if event.event == 'WinResized' then
                local resized = vim.v.event.windows or {}
                if not vim.tbl_contains(resized, l.panel_win) and not vim.tbl_contains(resized, l.panel_footer_win) then
                    return
                end
            end
            if not s.closed and api.nvim_get_current_tabpage() == l.tabpage then
                require('redline.ui.panel').render(s)
            end
        end,
    })
end

local function first(keys)
    return keys and keys[1]
end

local function pair(previous, next)
    if previous and next then
        return previous .. (previous:sub(1, 1) == '[' and next:sub(1, 1) == ']' and ' ' or ' / ') .. next
    end
    return previous or next
end

local function bindings(s, compact)
    local l = s.layout
    local keys = require('redline.command').active_shortcuts(l.right_win)
    local function panel(lhs, action, display)
        local map = vim.fn.maparg(lhs, 'n', false, true)
        return map.buffer == 1 and map.desc == 'Redline panel: ' .. action and (display or lhs) or nil
    end
    local common, tail = {}, {}
    local function add(items, key, label)
        if key then
            items[#items + 1] = { key, label }
        end
    end
    local panel_help
    api.nvim_buf_call(l.panel_buf, function()
        add(common, panel('<CR>', 'Open', 'Enter'), 'Open')
        add(
            common,
            pair(panel('[f', 'PrevFile') or first(keys.PrevFile), panel(']f', 'NextFile') or first(keys.NextFile)),
            'Files'
        )
        add(common, panel('/', 'Filter'), 'Filter')
        add(common, panel('v', 'Viewed'), 'Viewed')
        panel_help = panel('?', 'Help')
    end)
    add(common, pair(first(keys.PrevChange), first(keys.NextChange)), 'Changes')
    for _, item in ipairs({
        { 'Split', 'Split' },
        { 'Overview', 'Overview' },
        { 'Comment', 'Comment' },
        { 'Edit', 'Edit' },
        { 'Reply', 'Reply' },
    }) do
        add(common, first(keys[item[1]]), item[2])
    end
    add(tail, first(keys.Help) or panel_help, compact and 'Keys' or 'All shortcuts')
    if s.pr then
        add(tail, first(keys.Browse), 'GitHub')
        add(tail, first(keys.Submit), 'Submit')
    else
        add(tail, first(keys.Export), compact and 'Export' or 'Export Markdown')
    end
    return common, tail
end

-- Pack whole bindings into rows. Only descriptions may be shortened; a
-- clipped chord would tell the user to type the wrong keys.
local function pack(items, width)
    local rows, used = {}, 0
    for _, item in ipairs(items) do
        local key, label = item[1], item[2]
        local cells = vim.fn.strdisplaywidth(key)
        if cells < width then
            label = cells + 2 < width and util.truncate(label, width - cells - 2) or ''
            local words = label ~= '' and ' ' .. label or ''
            local size = cells + vim.fn.strdisplaywidth(words)
            if used == 0 or used + 2 + size > width then
                rows[#rows + 1] = {}
                used = 0
            end
            local row = rows[#rows]
            local gap = used == 0 and ' ' or '  '
            row[#row + 1] = { gap .. key, key_hl }
            row[#row + 1] = { words, label_hl }
            used = used + #gap + size
        end
    end
    return rows
end

local function compose(s, width, budget)
    local common, tail = bindings(s, budget == 1)
    local rows, keep = pack(common, width), pack(tail, width)
    while #rows > math.max(0, budget - #keep) do
        rows[#rows] = nil
    end
    for i = 1, math.min(#keep, budget) do
        rows[#rows + 1] = keep[i]
    end
    return rows
end

function M.render(s)
    local l = s.layout
    local panel, win = l.panel_win, l.panel_footer_win
    if not valid(panel) or api.nvim_win_get_buf(panel) ~= l.panel_buf then
        M.close(s)
        return
    end
    local width, height = api.nvim_win_get_width(panel), api.nvim_win_get_height(panel)
    if api.nvim_win_get_config(panel).relative ~= '' then
        local rows = compose(s, width, 1)
        api.nvim_win_set_config(panel, { footer = rows[1] or '', footer_pos = 'left' })
        return
    end
    if valid(win) then
        height = height + api.nvim_win_get_height(win) + 1
    end
    -- The grid size can update before Neovim adjusts the individual splits.
    height = math.min(height, vim.o.lines - vim.o.cmdheight)
    -- Leave room to browse a short file list even in a shallow terminal.
    local budget = math.max(0, math.min(12, math.floor(height / 3), height - 5))
    local rows = budget > 0 and compose(s, width, budget) or {}
    if #rows == 0 then
        M.close(s)
        return
    end
    local buf
    if not valid(win) then
        buf = api.nvim_create_buf(false, true)
        vim.bo[buf].bufhidden = 'wipe'
        local ok, opened = pcall(api.nvim_open_win, buf, false, {
            split = 'below',
            win = panel,
            height = #rows,
            focusable = false,
            mouse = false,
            style = 'minimal',
            noautocmd = true,
        })
        if not ok then
            api.nvim_buf_delete(buf, { force = true })
            return
        end
        win = opened
        l.panel_footer_win = win
        local wo = vim.wo[win]
        wo.winfixheight, wo.cursorline, wo.wrap, wo.list = true, false, false, false
        wo.number, wo.relativenumber, wo.signcolumn, wo.foldcolumn = false, false, 'no', '0'
        wo.winbar, wo.statuscolumn, wo.statusline = '', '', ' '
        api.nvim_win_call(win, function()
            vim.opt_local.fillchars:append({ eob = ' ' })
        end)
    else
        buf = api.nvim_win_get_buf(win)
        if api.nvim_win_get_height(win) ~= #rows then
            api.nvim_win_set_height(win, #rows)
        end
    end
    divider(l, true)
    local lines = {}
    for i, row in ipairs(rows) do
        local line = ''
        for _, chunk in ipairs(row) do
            line = line .. chunk[1]
        end
        lines[i] = line
    end
    vim.bo[buf].modifiable = true
    api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].modifiable = false
    api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    for i, row in ipairs(rows) do
        local col = 0
        for _, chunk in ipairs(row) do
            if #chunk[1] > 0 then
                api.nvim_buf_set_extmark(buf, ns, i - 1, col, { end_col = col + #chunk[1], hl_group = chunk[2] })
                col = col + #chunk[1]
            end
        end
    end
end

return M
