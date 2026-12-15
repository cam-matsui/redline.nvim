---Comment input: a small floating window holding a real markdown scratch
---buffer, so multi-line bodies, undo, and text objects all behave normally.
---
---Confirm with <C-s> (insert or normal) or <CR> in normal mode; cancel with
---q or <Esc><Esc> in normal mode. A single <Esc> only leaves insert mode, so
---a stray press never discards the comment. Closing the window any other way
---also cancels.

local M = {}

---@class redline.InputAnchor
---@field win integer source window
---@field buf integer|nil buffer the position belongs to
---@field line integer first protected buffer line (1-based)
---@field last integer|nil last protected line (defaults to line)
---@field col integer|nil byte column of the cursor (0-based)
---@field decorations boolean|nil also keep the virtual lines/filler just below the range visible

---@class redline.InputOpts
---@field title string window title
---@field initial string[]|nil prefilled lines (e.g. a fenced suggestion)
---@field cursor { [1]: integer, [2]: integer }|nil initial cursor position
---@field anchor redline.InputAnchor|nil protected source location (defaults to the cursor)
---@field on_confirm fun(lines: string[])

local api = vim.api

local function bands(a)
    local win = a.win
    local info = vim.fn.getwininfo(win)[1]
    local top, bottom = info.winrow + info.winbar, info.winrow + info.winbar + info.height - 1
    local count = api.nvim_buf_line_count(a.buf)
    local first, last = math.min(a.line, count), math.min(a.last or a.line, count)
    if first > info.botline or last < info.topline then
        first = api.nvim_win_get_cursor(win)[1]
        last = first
    end
    local function screen(line)
        local row = vim.fn.screenpos(win, line, 1).row
        if row == 0 then
            -- The first byte can be horizontally scrolled out of view.
            -- With nowrap each buffer line occupies just one text row.
            row = vim.fn.screenpos(win, line, (a.col or 0) + 1).row
            if row == 0 then
                local origin = info.topline
                local before =
                    api.nvim_win_text_height(win, { start_row = origin - 1, end_row = line - 1, end_vcol = 0 })
                local view = api.nvim_win_call(win, vim.fn.winsaveview)
                local hidden =
                    api.nvim_win_text_height(win, { start_row = origin - 1, end_row = origin - 1, end_vcol = 0 })
                row = top + before.all - hidden.all + view.topfill
            end
        end
        return row
    end
    local start = first < info.topline and top or screen(first)
    local finish = bottom
    if last <= info.botline then
        local range = { start_row = last - 1, start_vcol = 0 }
        if not a.decorations then
            range.end_row = last - 1
        elseif last < count then
            range.end_row, range.end_vcol = last, 0
        end
        finish = math.min(bottom, screen(last) + api.nvim_win_text_height(win, range).all - 1)
    end
    local col = vim.fn.screenpos(win, first, (a.col or 0) + 1).col
    local function clip(row)
        return math.max(top, math.min(bottom, row))
    end
    return clip(start), clip(finish), col > 0 and col - 1 or info.wincol - 1 + info.textoff, info
end

local function placement(a, desired, title)
    local util = require('redline.ui.util')
    local available = math.max(1, vim.o.lines - vim.o.cmdheight)
    local columns = vim.o.columns
    local width = math.min(80, math.max(1, columns - 2))
    local opts = { relative = 'editor', width = width, border = 'rounded' }
    if not api.nvim_win_is_valid(a.win) or api.nvim_win_get_buf(a.win) ~= a.buf then
        return
    end
    local first, last, col, info = bands(a)
    local function place(space, border, edge, above)
        border = border and columns >= 3
        opts.border = border and 'rounded' or 'none'
        local frame = border and 2 or 0
        opts.height = math.min(desired, space - frame)
        opts.row = above and edge - opts.height - frame or edge
    end
    local above, below = math.max(0, first - 1), math.max(0, available - last)
    if below >= desired + 2 then
        place(below, true, last)
    elseif above >= below and above > 0 then
        place(above, above >= 3, first - 1, true)
    elseif below > 0 then
        place(below, below >= 3, last)
    else
        -- A selection may fill the whole screen. Use a separate column if
        -- available; otherwise no placement can preserve the whole range.
        local left, right = info.wincol - 1, columns - info.wincol + 1 - info.width
        local use_right = right >= left
        local side = use_right and right or left
        if side > 0 then
            local border = side >= 3 and available >= 3
            width = math.min(width, side - (border and 2 or 0))
            opts.width = width
            col = use_right and info.wincol - 1 + info.width or 0
            place(available, border, 0)
        else
            local cursor = api.nvim_win_get_cursor(a.win)
            local spot = vim.fn.screenpos(a.win, cursor[1], cursor[2] + 1).row
            if spot <= 0 or available < 2 then
                place(available, available >= 3, available, true)
            elseif spot - 1 >= available - spot then
                place(spot - 1, spot >= 4, spot - 1, true)
            else
                place(available - spot, available - spot >= 3, spot)
            end
        end
    end
    local bordered = opts.border ~= 'none'
    opts.col = math.max(0, math.min(col, columns - width - (bordered and 2 or 0)))
    local footer = ' Ctrl-s Confirm · q Cancel '
    opts.title, opts.title_pos = bordered and util.truncate(title, width) or '', 'left'
    opts.footer, opts.footer_pos = bordered and width >= #footer and footer or '', 'center'
    return opts
end

---@param opts redline.InputOpts
function M.open(opts)
    local host = api.nvim_get_current_win()
    local cursor = api.nvim_win_get_cursor(host)
    local anchor = vim.tbl_extend('force', { win = host, line = cursor[1], col = cursor[2] }, opts.anchor or {})
    if not api.nvim_win_is_valid(anchor.win) then
        return
    end
    anchor.buf = anchor.buf or api.nvim_win_get_buf(anchor.win)
    local desired = math.min(20, math.max(#(opts.initial or {}) + 2, 5))
    local geometry = placement(anchor, desired, opts.title)
    if not geometry then
        return
    end
    local buf = api.nvim_create_buf(false, true)
    vim.bo[buf].filetype = 'markdown'
    if opts.initial then
        api.nvim_buf_set_lines(buf, 0, -1, false, opts.initial)
    end
    geometry.style, geometry.zindex = 'minimal', 55
    local win = api.nvim_open_win(buf, true, geometry)
    -- Keep the measured footprint even with window-local statusline plugins.
    vim.wo[win].wrap, vim.wo[win].statusline, vim.wo[win].winbar = true, '', ''
    vim.w[win].redline_modal = true

    local resize = api.nvim_create_autocmd({ 'VimResized', 'WinResized' }, {
        callback = function(event)
            if event.event == 'WinResized' and not vim.tbl_contains(vim.v.event.windows or {}, anchor.win) then
                return
            end
            if api.nvim_win_is_valid(win) then
                local next_geometry = placement(anchor, desired, opts.title)
                if next_geometry then
                    api.nvim_win_set_config(win, next_geometry)
                end
            end
        end,
    })

    local confirmed = false
    local function close()
        if api.nvim_win_is_valid(win) then
            api.nvim_win_close(win, true)
        end
    end
    local function confirm()
        if confirmed then
            return
        end
        confirmed = true
        local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
        close()
        opts.on_confirm(lines)
    end

    local map_opts = { buffer = buf, nowait = true }
    vim.keymap.set({ 'n', 'i' }, '<C-s>', confirm, map_opts)
    vim.keymap.set('n', '<CR>', confirm, map_opts)
    vim.keymap.set('n', 'q', close, map_opts)
    -- Double <Esc> to cancel: a single <Esc> in insert mode just returns to
    -- normal mode, so it can't accidentally throw the comment away.
    vim.keymap.set('n', '<Esc><Esc>', close, map_opts)

    -- Wipe the buffer whenever the window goes away (confirm, cancel, :q).
    api.nvim_create_autocmd('WinClosed', {
        pattern = tostring(win),
        once = true,
        callback = function()
            pcall(api.nvim_del_autocmd, resize)
            vim.schedule(function()
                if api.nvim_buf_is_valid(buf) then
                    api.nvim_buf_delete(buf, { force = true })
                end
            end)
        end,
    })

    if opts.cursor then
        pcall(api.nvim_win_set_cursor, win, opts.cursor)
    elseif not opts.initial then
        vim.cmd.startinsert()
    end
    return win
end

return M
