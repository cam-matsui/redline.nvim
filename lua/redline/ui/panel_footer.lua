-- One pinned hint, outside the selectable file list. A narrow floating
-- panel uses its own bottom border instead.
local api = vim.api
local M = {}
local ns = api.nvim_create_namespace('redline.panel.footer')
local key_hl, label_hl = 'Special', 'Comment'

local function valid(win)
    return win and api.nvim_win_is_valid(win)
end

function M.close(s)
    local l = s.layout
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
    api.nvim_create_autocmd('OptionSet', {
        group = s.group,
        pattern = 'laststatus',
        callback = function()
            if not s.closed and api.nvim_get_current_tabpage() == l.tabpage then
                M.render(s)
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

local function hint(s, width)
    local keys = require('redline.command').active_shortcuts(s.active and s.active.win).Help
    local key = keys and keys[1]
    if not key or vim.fn.strdisplaywidth(key) > width then
        return
    end
    local space = width - vim.fn.strdisplaywidth(key)
    local pad = space > 0 and ' ' or ''
    local label = space >= 15 and ' All shortcuts' or space >= 6 and ' Keys' or ''
    return { { pad .. key, key_hl }, { label, label_hl } }
end

function M.render(s)
    local l = s.layout
    local panel, win = l.panel_win, l.panel_footer_win
    if not valid(panel) or api.nvim_win_get_buf(panel) ~= l.panel_buf then
        M.close(s)
        return
    end
    local row = hint(s, api.nvim_win_get_width(panel))
    if api.nvim_win_get_config(panel).relative ~= '' then
        api.nvim_win_set_config(panel, { footer = row or '', footer_pos = 'left' })
        return
    end
    -- With per-window statuslines, use only the panel's existing status row.
    -- A non-focusable float stays put even when a statusline plugin refreshes;
    -- no extra [No Name] statuslines and no changes to the user's options.
    local local_status = vim.o.laststatus == 1 or vim.o.laststatus == 2
    if valid(win) and (api.nvim_win_get_config(win).relative ~= '') ~= local_status then
        M.close(s)
        win = nil
    end
    local height = api.nvim_win_get_height(panel)
    if not local_status and valid(win) then
        height = height + api.nvim_win_get_height(win) + 1
    end
    if not row or not local_status and math.min(height, vim.o.lines - vim.o.cmdheight) < 6 then
        M.close(s)
        return
    end
    local layout = local_status
            and {
                relative = 'win',
                win = panel,
                row = height,
                col = 0,
                width = api.nvim_win_get_width(panel),
                height = 1,
                border = 'none',
                zindex = 30,
            }
        or { split = 'below', win = panel, height = 1 }
    local buf
    if not valid(win) then
        buf = api.nvim_create_buf(false, true)
        vim.bo[buf].bufhidden = 'wipe'
        local ok, opened = pcall(
            api.nvim_open_win,
            buf,
            false,
            vim.tbl_extend('force', layout, {
                focusable = false,
                mouse = false,
                style = 'minimal',
                noautocmd = true,
            })
        )
        if not ok then
            api.nvim_buf_delete(buf, { force = true })
            return
        end
        win = opened
        l.panel_footer_win = win
        local wo = vim.wo[win]
        wo.winfixheight, wo.cursorline, wo.wrap, wo.list = true, false, false, false
        wo.number, wo.relativenumber, wo.signcolumn, wo.foldcolumn = false, false, 'no', '0'
        -- A nonempty local statusline adds a second row to floats on 0.12+.
        wo.winbar, wo.statuscolumn, wo.statusline = '', '', local_status and '' or ' '
        if local_status then
            wo.winhighlight = 'Normal:StatusLineNC,NormalFloat:StatusLineNC'
        end
    else
        buf = api.nvim_win_get_buf(win)
        if local_status then
            api.nvim_win_set_config(win, layout)
        elseif api.nvim_win_get_height(win) ~= 1 then
            api.nvim_win_set_height(win, 1)
        end
    end
    local key, label = row[1][1], row[2][1]
    vim.bo[buf].modifiable = true
    api.nvim_buf_set_lines(buf, 0, -1, false, { key .. label })
    vim.bo[buf].modifiable = false
    api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    api.nvim_buf_set_extmark(buf, ns, 0, 0, { end_col = #key, hl_group = key_hl })
    if label ~= '' then
        api.nvim_buf_set_extmark(buf, ns, 0, #key, { end_col = #key + #label, hl_group = label_hl })
    end
end

return M
