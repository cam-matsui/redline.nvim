-- Inline and paired views share the same normal source window and file buffer.
local M = {}
local api = vim.api
local config = require('redline.config')
local native = require('redline.native')
local coord = require('redline.coordinates')
local ns = api.nvim_create_namespace('redline.inline')
local decorated = {}
local presentations = {}

local function valid(win)
    return win and api.nvim_win_is_valid(win)
end

local function highlights()
    for name, link in pairs({
        Add = 'DiffAdd',
        Delete = 'DiffDelete',
        Word = 'DiffText',
        Edit = 'DiagnosticInfo',
        Marker = 'Special',
    }) do
        api.nvim_set_hl(0, 'Redline' .. name, { link = link, default = true })
    end
end
highlights()

-- 0.11 supports window-scoped ephemeral highlights, but not all combinations
-- of ephemeral signs/virtual lines. Shared buffers get compact per-window marks;
-- persistent virtual lines are used only if this is the sole view of the buffer.
api.nvim_set_decoration_provider(ns, {
    on_win = function(_, win, buf, top, bottom)
        local p = presentations[win]
        if not p or p.buf ~= buf then
            return false
        end
        for _, mark in ipairs(p.marks) do
            if mark.row >= top and mark.row < bottom then
                local opts = mark.overlay
                if opts then
                    opts.ephemeral = true
                    api.nvim_buf_set_extmark(buf, ns, mark.row, mark.col or 0, opts)
                end
            end
        end
        return false
    end,
})

local function clear(buf)
    if buf and decorated[buf] and api.nvim_buf_is_valid(buf) then
        api.nvim_buf_clear_namespace(buf, ns, 0, -1)
        decorated[buf] = nil
    end
end

local function preview(lines, fallback, file)
    local buf = api.nvim_create_buf(false, true)
    vim.bo[buf].bufhidden = 'hide'
    if lines then
        api.nvim_buf_set_lines(buf, 0, -1, false, #lines > 0 and lines or { '' })
    end
    if fallback then
        api.nvim_buf_set_extmark(buf, ns, 0, 0, { virt_text = { { fallback, 'Comment' } }, virt_text_pos = 'overlay' })
    end
    vim.bo[buf].filetype = vim.filetype.match({ filename = file or '' }) or ''
    vim.bo[buf].modifiable = false
    return buf
end

local changing_diff = {}
local function set_diff(win, command)
    api.nvim_win_call(win, function()
        -- :diffthis and :diffoff can change the *global* scrollopt. Keep
        -- the user's setting while Neovim aligns the two review windows.
        local scrollopt = vim.o.scrollopt
        changing_diff[win] = true
        local ok, err = pcall(command)
        changing_diff[win] = nil
        if vim.o.scrollopt ~= scrollopt then
            vim.o.scrollopt = scrollopt
        end
        if not ok then
            error(err)
        end
    end)
end

local function diff_off(win)
    if not valid(win) or not vim.w[win].redline_diff then
        return
    end
    vim.w[win].redline_diff = nil
    if vim.wo[win].diff then
        set_diff(win, vim.cmd.diffoff)
    end
    require('redline.render.diff_style').restore(win)
end

local function diff_on(win, side)
    if not valid(win) or vim.wo[win].diff then
        return
    end
    -- A user may have run :diffoff since the last pairing.
    diff_off(win)
    set_diff(win, vim.cmd.diffthis)
    vim.w[win].redline_diff = true
    require('redline.render.diff_style').apply(win, side)
end

local function close_left(s)
    local l = s.layout
    diff_off(l.left_win)
    diff_off(l.right_win)
    if l.left_win then
        presentations[l.left_win] = nil
    end
    if valid(l.left_win) then
        pcall(api.nvim_win_close, l.left_win, false)
    end
    if l.left_buf and s.scratch[l.left_buf] and api.nvim_buf_is_valid(l.left_buf) then
        api.nvim_buf_delete(l.left_buf, { force = true })
        s.scratch[l.left_buf] = nil
    end
    l.left_win, l.left_buf, l.paired = nil, nil, nil
end

local function pair(s)
    s.split_blocked = nil
    local l, f = s.layout, s.shown
    if not f or not valid(l.right_win) then
        return
    end
    if (s.mode ~= 'split' and not s.forced_split) or api.nvim_win_get_buf(l.right_win) ~= l.right_buf then
        close_left(s)
        return
    end
    if f.entry.comparison_unverified or f.entry.binary or f.too_large then
        close_left(s)
        return
    end
    -- Do not join an unrelated native comparison in this tab.
    for _, win in ipairs(api.nvim_tabpage_list_wins(l.tabpage)) do
        if vim.wo[win].diff and not vim.w[win].redline_diff then
            close_left(s)
            s.split_blocked = 'Split unavailable while another diff is active in this tab'
            return
        end
    end
    if valid(l.left_win) and l.left_buf and l.paired == f and api.nvim_win_get_buf(l.left_win) == l.left_buf then
        diff_on(l.left_win, 'LEFT')
        diff_on(l.right_win, 'RIGHT')
        return
    end
    if not valid(l.left_win) then
        -- Keep the code window itself unchanged so its cursor and undo survive.
        api.nvim_win_call(l.right_win, function()
            vim.cmd('leftabove vsplit')
            l.left_win = api.nvim_get_current_win()
        end)
    end
    diff_off(l.left_win)
    local old = l.left_buf
    local placeholder = not f.base and '[no base file]' or nil
    l.left_buf = preview(f.base, placeholder, f.entry.old_path or f.entry.path)
    s.scratch[l.left_buf] = true
    api.nvim_win_set_buf(l.left_win, l.left_buf)
    native.associate(s, l.left_win, l.left_buf, f.entry.path, 'LEFT')
    if old and s.scratch[old] and api.nvim_buf_is_valid(old) then
        api.nvim_buf_delete(old, { force = true })
        s.scratch[old] = nil
    end
    l.paired = f
    diff_on(l.left_win, 'LEFT')
    diff_on(l.right_win, 'RIGHT')
end

local function add_virtual(marks, row, text, hl, above)
    local lines = vim.tbl_map(function(line)
        -- Virtual lines already start after the number/sign columns, just
        -- like source text. A prefix here shifts indentation and tab stops.
        return { { line == '' and ' ' or line, hl } }
    end, text)
    marks[#marks + 1] = {
        row = row,
        virtual = { virt_lines = lines, virt_lines_above = above, virt_lines_overflow = 'scroll' },
        fallback = { '− ' .. text[1], hl },
    }
end

local function word_span(old, new)
    if not old or not new or #old > 768 or #new > 768 or #new == 0 then
        return
    end
    local a, b = vim.fn.split(old, '\\zs'), vim.fn.split(new, '\\zs')
    local left, right = 1, 0
    while left <= math.min(#a, #b) and a[left] == b[left] do
        left = left + 1
    end
    while right < math.min(#a, #b) - left + 1 and a[#a - right] == b[#b - right] do
        right = right + 1
    end
    local col, stop = #table.concat(b, '', 1, left - 1), #table.concat(b, '', 1, #b - right)
    if stop > col then
        return col, stop
    end
end

function M.draw(s)
    require('redline.navigation').update(s)
    local l, f = s.layout, s.shown
    if not f or not valid(l.right_win) then
        return
    end
    local win, buf = l.right_win, l.right_buf
    if not buf or api.nvim_win_get_buf(win) ~= buf then
        if buf then
            clear(buf)
        end
        return
    end
    clear(buf)
    local live = api.nvim_buf_get_lines(buf, 0, -1, false)
    if #live == 1 and live[1] == '' and not vim.bo[buf].endofline then
        live = {}
    end
    local author_head = f.pinned or live
    local author_hunks, edits = {}, {}
    local marks = {}
    if not f.entry.binary and not f.too_large and api.nvim_buf_line_count(buf) <= 15000 then
        local base = f.base or {}
        author_hunks = coord.hunks(base, author_head)
        edits = f.pinned and coord.hunks(f.pinned, live) or {}
        local function highlight(row, group)
            if row >= 0 and row < #live then
                marks[#marks + 1] = {
                    row = row,
                    overlay = { end_row = row + 1, end_col = 0, hl_group = group, hl_eol = true, priority = 85 },
                }
            end
        end
        if f.entry.comparison_unverified then
            marks[#marks + 1] = {
                row = 0,
                overlay = {
                    virt_text = { { '  · GitHub comparison base unavailable', 'RedlineMarker' } },
                    virt_text_pos = 'eol',
                },
            }
        end
        if s.split_blocked then
            marks[#marks + 1] = {
                row = 0,
                overlay = { virt_text = { { '  · ' .. s.split_blocked, 'RedlineMarker' } }, virt_text_pos = 'eol' },
            }
        end
        if
            not (valid(l.left_win) and l.paired == f and vim.wo[win].diff)
            and not f.entry.reviewer_only
            and not f.entry.comparison_unverified
        then
            for _, h in ipairs(author_hunks) do
                for j = 0, h[4] - 1 do
                    local current = coord.line(edits, h[3] + j)
                    if current then
                        highlight(current - 1, 'RedlineAdd')
                        local a, b = word_span(j < h[2] and base[h[1] + j] or nil, live[current])
                        if a then
                            marks[#marks + 1] = {
                                row = current - 1,
                                col = a,
                                overlay = { end_col = b, hl_group = 'RedlineWord', priority = 90 },
                            }
                        end
                    end
                end
                if h[2] > 0 then
                    local before = coord.boundary(edits, h[3] - (h[4] > 0 and 1 or 0))
                    local at = math.max(0, math.min(before, #live - 1))
                    local removed = {}
                    if h[2] > 8 then
                        removed[1] = ('%d lines removed · <leader>rd to compare'):format(h[2])
                    else
                        for j = h[1], h[1] + h[2] - 1 do
                            removed[#removed + 1] = base[j]
                        end
                    end
                    add_virtual(marks, at, removed, 'RedlineDelete', before < #live)
                end
            end
        end
        for _, h in ipairs(edits) do
            local row = math.min(math.max(0, h[3] - 1), math.max(0, #live - 1))
            marks[#marks + 1] = {
                row = row,
                overlay = { virt_text = { { '  · reviewer edit', 'RedlineEdit' } }, virt_text_pos = 'eol' },
            }
        end
    end
    f.live, f.edits = live, edits
    f.change_inputs = api.nvim_buf_line_count(buf) <= 15000
            and {
                tick = api.nvim_buf_get_changedtick(buf),
                author = author_hunks,
                edits = edits,
            }
        or nil
    local thread_ui = require('redline.ui.threads')
    for _, mark in ipairs(thread_ui.marks(s, 'RIGHT', buf, win)) do
        marks[#marks + 1] = mark
    end
    presentations[win] = { buf = buf, marks = marks }
    local exclusive = #vim.fn.win_findbuf(buf) == 1
    for _, mark in ipairs(marks) do
        if mark.virtual then
            if exclusive then
                api.nvim_buf_set_extmark(buf, ns, mark.row, 0, mark.virtual)
                decorated[buf] = true
                mark.overlay = nil
            elseif mark.fallback then
                mark.overlay = { virt_text = { { '  ' .. mark.fallback[1], mark.fallback[2] } }, virt_text_pos = 'eol' }
            end
        end
    end
    if valid(l.left_win) and l.left_buf then
        clear(l.left_buf)
        local old = thread_ui.marks(s, 'LEFT', l.left_buf, l.left_win)
        presentations[l.left_win] = { buf = l.left_buf, marks = old }
        for _, mark in ipairs(old) do
            if mark.virtual then
                api.nvim_buf_set_extmark(l.left_buf, ns, mark.row, 0, mark.virtual)
                decorated[l.left_buf] = true
            end
        end
    end
end

function M.open(s)
    vim.cmd.tabnew()
    local win = api.nvim_get_current_win()
    local tab = api.nvim_get_current_tabpage()
    s.layout = { tabpage = tab, right_win = win, panel_buf = api.nvim_create_buf(false, true) }
    s.scratch, s.mode, s.positions, s.views = {}, config.get().view, {}, {}
    s.group = api.nvim_create_augroup('redline.session.' .. tab, { clear = true })
    if s.root then
        api.nvim_cmd({ cmd = 'tcd', args = { s.root } }, {})
    end
    M.panel(s, true)
    local function queue_draw()
        if not s.draw_timer then
            s.draw_timer = vim.uv.new_timer()
        end
        s.draw_timer:stop()
        s.draw_timer:start(
            35,
            0,
            vim.schedule_wrap(function()
                if not s.closed then
                    M.draw(s)
                end
            end)
        )
    end
    local leaving
    local function observe(event)
        if s.closed then
            return
        end
        if event.event == 'TextChanged' or event.event == 'TextChangedI' then
            if event.buf == s.layout.right_buf then
                queue_draw()
            end
            return
        end
        local current_win = api.nvim_get_current_win()
        local is_review = api.nvim_get_current_tabpage() == tab
        local selecting = s.switching
        if event.event == 'WinLeave' then
            leaving = is_review and current_win or nil
            return
        end
        if event.event == 'WinNew' then
            -- :split copies window-local options, including 'diff' and
            -- winhighlight. Do not enroll the duplicated source window.
            if
                valid(leaving)
                and vim.w[leaving].redline_diff
                and api.nvim_win_get_config(current_win).relative == ''
                and api.nvim_win_get_buf(current_win) == api.nvim_win_get_buf(leaving)
            then
                if vim.wo[current_win].diff then
                    set_diff(current_win, vim.cmd.diffoff)
                end
                require('redline.render.diff_style').restore(current_win, leaving)
            end
            return
        end
        if
            is_review
            and not selecting
            and event.event == 'BufLeave'
            and current_win == s.layout.right_win
            and event.buf == s.layout.right_buf
            and s.shown
        then
            s.positions[s.shown.entry.path] = vim.fn.winsaveview()
        end
        -- Before :edit, :buffer or an LSP jump changes the source buffer.
        -- A normal focus change also fires BufLeave; pair again if the
        -- same two buffers are still visible on the next tick.
        if event.event == 'BufLeave' and is_review then
            diff_off(current_win)
        end
        if event.event == 'BufWritePost' then
            require('redline.save').observe(s, event.buf, event.file)
        end
        vim.schedule(function()
            if s.closed then
                return
            end
            if event.event == 'WinClosed' then
                require('redline.render.diff_style').restore(tonumber(event.match))
            end
            if event.event == 'FocusGained' and is_review and config.get().auto_refresh then
                require('redline.session').refresh(s)
            end
            if
                is_review
                and valid(current_win)
                and s.shown
                and not s.switching
                and (event.event == 'BufLeave' or event.event == 'BufEnter')
            then
                local l = s.layout
                if valid(l.left_win) and api.nvim_win_get_buf(l.left_win) ~= l.left_buf then
                    -- Preserve a user-opened file in the old preview window.
                    diff_off(l.right_win)
                    if l.left_buf and s.scratch[l.left_buf] then
                        clear(l.left_buf)
                        api.nvim_buf_delete(l.left_buf, { force = true })
                        s.scratch[l.left_buf] = nil
                    end
                    presentations[l.left_win] = nil
                    l.left_win, l.left_buf, l.paired = nil, nil, nil
                    s.mode, s.forced_split = 'inline', false
                end
                local showing = valid(l.right_win) and api.nvim_win_get_buf(l.right_win) == l.right_buf
                if not showing and valid(s.layout.left_win) then
                    close_left(s)
                    require('redline.navigation').update(s)
                end
                if
                    not showing
                    and current_win == l.right_win
                    and event.event == 'BufEnter'
                    and not selecting
                    and api.nvim_win_get_buf(current_win) == event.buf
                then
                    local path = native.relative(s.root, api.nvim_buf_get_name(event.buf))
                    for i, file in ipairs(s.files) do
                        if file.path == path then
                            require('redline.session').goto_file(i, nil, s, false, event.buf)
                            break
                        end
                    end
                elseif showing and (s.mode == 'split' or s.forced_split) then
                    pair(s)
                end
            end
            if event.event == 'BufWinEnter' and s.layout.right_buf == event.buf then
                M.draw(s)
            elseif event.event == 'ColorScheme' then
                highlights()
                require('redline.render.diff_style').refresh()
                require('redline.session').redraw(s)
            elseif
                is_review
                and (event.buf == s.layout.right_buf or event.event == 'WinClosed' or event.event == 'VimResized')
            then
                M.draw(s)
            end
        end)
    end
    api.nvim_create_autocmd({
        'BufEnter',
        'BufLeave',
        'BufWinEnter',
        'WinNew',
        'WinLeave',
        'WinClosed',
        'TextChanged',
        'TextChangedI',
        'BufWritePost',
        'FileChangedShellPost',
        'FocusGained',
        'VimResized',
        'ColorScheme',
    }, {
        group = s.group,
        callback = observe,
    })
    api.nvim_create_autocmd('OptionSet', {
        group = s.group,
        pattern = 'diff',
        callback = function()
            local win = api.nvim_get_current_win()
            if s.closed or changing_diff[win] or api.nvim_get_current_tabpage() ~= tab then
                return
            end
            local manual_off = vim.w[win].redline_diff and not vim.wo[win].diff
            vim.schedule(function()
                if s.closed or s.switching or not (s.mode == 'split' or s.forced_split) then
                    return
                end
                if manual_off then
                    s.mode, s.forced_split = 'inline', false
                end
                pair(s)
                M.draw(s)
            end)
        end,
    })
    api.nvim_create_autocmd('TabClosed', {
        group = s.group,
        callback = function()
            vim.schedule(function()
                if not s.closed and not api.nvim_tabpage_is_valid(tab) then
                    require('redline.session').stop(s, true)
                end
            end)
        end,
    })
    api.nvim_set_current_win(win)
end

function M.panel(s, ensure)
    local l = s.layout
    if valid(l.panel_win) then
        if not ensure and api.nvim_get_current_win() == l.panel_win then
            require('redline.ui.panel_footer').hide(s)
        elseif not ensure then
            api.nvim_set_current_win(l.panel_win)
        end
        return
    end
    if not valid(l.right_win) then
        return
    end
    require('redline.ui.panel_footer').close(s)
    api.nvim_win_call(l.right_win, function()
        local p = config.get().panel
        local width = math.max(12, math.min(p.width, math.floor(vim.o.columns / 3)))
        if vim.o.columns < 76 then
            l.panel_win = api.nvim_open_win(l.panel_buf, false, {
                relative = 'editor',
                width = math.min(p.width, vim.o.columns - 4),
                height = math.max(1, math.min(vim.o.lines - 4, 22)),
                row = 1,
                col = 1,
                border = 'rounded',
                style = 'minimal',
            })
        else
            vim.cmd(('%s %dvsplit'):format(p.position == 'left' and 'topleft' or 'botright', width))
            l.panel_win = api.nvim_get_current_win()
            api.nvim_win_set_buf(l.panel_win, l.panel_buf)
            vim.wo[l.panel_win].winfixwidth = true
        end
    end)
    require('redline.ui.panel').setup(s)
    require('redline.ui.panel').render(s)
    if not ensure then
        api.nvim_set_current_win(l.panel_win)
    end
end

function M.show_file(s, entry, base, head, pinned, focus, reuse)
    local l = s.layout
    if not valid(l.right_win) and api.nvim_get_current_tabpage() == l.tabpage then
        if api.nvim_get_current_win() == l.panel_win then
            local anchor = l.panel_win
            api.nvim_win_call(anchor, function()
                vim.cmd('leftabove vsplit')
                l.right_win = api.nvim_get_current_win()
            end)
        else
            l.right_win = api.nvim_get_current_win()
        end
    end
    if not valid(l.right_win) or api.nvim_win_get_tabpage(l.right_win) ~= l.tabpage then
        return
    end
    if s.shown and api.nvim_win_get_buf(l.right_win) == l.right_buf and s.shown.entry.path ~= entry.path then
        local name = s.shown.entry.path
        s.positions[name] = api.nvim_win_call(l.right_win, vim.fn.winsaveview)
    end
    local old = l.right_buf
    clear(old)
    s.switching = true
    -- Detach before replacing either buffer; hidden diff participants are
    -- otherwise retained by Neovim and corrupt the next comparison.
    diff_off(l.right_win)
    diff_off(l.left_win)
    local abs = native.path(s.root, entry.path)
    local stat = abs and vim.uv.fs_stat(abs)
    local previous = abs and vim.fn.bufnr(abs) or -1
    local known = previous >= 0 and api.nvim_buf_is_loaded(previous)
    local buf = reuse
    local too_large = stat and stat.size > 4 * 1024 * 1024
    if not buf and not entry.binary and not too_large and (known or (stat and stat.type == 'file')) then
        buf = native.open(l.right_win, s.root, entry.path)
    end
    if not buf then
        buf = preview(
            head,
            too_large and '[large file: open normally to edit]'
                or not head and (entry.binary and '[binary file]' or '[file absent at this revision]')
                or nil,
            entry.path
        )
        s.scratch[buf] = true
        api.nvim_win_set_buf(l.right_win, buf)
    end
    l.right_buf = buf
    native.associate(s, l.right_win, buf, entry.path, 'RIGHT')
    -- nil means absent for pinned comparisons; an empty postimage is still a snapshot.
    s.shown =
        { entry = entry, base = base, pinned = s.source.head_oid and (pinned or {}) or nil, too_large = too_large }
    if old and old ~= buf and s.scratch[old] and api.nvim_buf_is_valid(old) then
        api.nvim_buf_delete(old, { force = true })
        s.scratch[old] = nil
    end
    s.forced_split = not head and not known and (base ~= nil or entry.status == 'D') and not stat
    pair(s)
    M.draw(s)
    local saved = s.positions[entry.path]
    if old ~= buf and not reuse then
        if saved then
            api.nvim_win_call(l.right_win, function()
                vim.fn.winrestview(saved)
            end)
        elseif not known then
            local change = coord.hunks(base or {}, s.shown.live or {})[1]
            if change then
                pcall(api.nvim_win_set_cursor, l.right_win, { math.max(1, change[3]), 0 })
            end
        end
    end
    if focus and api.nvim_get_current_tabpage() == l.tabpage then
        api.nvim_set_current_win(l.right_win)
    end
    s.switching = false
end

function M.toggle(s)
    if s.forced_split then
        s.forced_split = false
        s.mode = 'inline'
    else
        s.mode = s.mode == 'split' and 'inline' or 'split'
    end
    pair(s)
    M.draw(s)
    require('redline.ui.panel_footer').render(s)
end

function M.close(s, tab_gone)
    require('redline.navigation').update(s)
    require('redline.ui.panel_footer').close(s)
    local l = s.layout or {}
    if s.group then
        pcall(api.nvim_del_augroup_by_id, s.group)
    end
    if s.draw_timer then
        s.draw_timer:stop()
        s.draw_timer:close()
        s.draw_timer = nil
    end
    clear(l.right_buf)
    presentations[l.right_win or 0] = nil
    for _, win in ipairs({ l.left_win or -1, l.panel_win or -1, l.right_win or -1 }) do
        if valid(win) then
            diff_off(win)
        end
    end
    if not tab_gone and l.tabpage and api.nvim_tabpage_is_valid(l.tabpage) then
        -- Keep normal buffers, including modified/hidden ones. Never force-wipe
        -- a source buffer; :tabclose follows Neovim's ordinary close policy.
        local nr = api.nvim_tabpage_get_number(l.tabpage)
        local ok = pcall(vim.cmd, ('tabclose %d'):format(nr))
        if not ok then
            for _, win in ipairs({ l.left_win or -1, l.panel_win or -1 }) do
                if valid(win) then
                    pcall(api.nvim_win_close, win, false)
                end
            end
        end
    end
    if l.panel_buf and api.nvim_buf_is_valid(l.panel_buf) then
        api.nvim_buf_delete(l.panel_buf, { force = true })
    end
    for buf in pairs(s.scratch or {}) do
        clear(buf)
        if api.nvim_buf_is_valid(buf) then
            api.nvim_buf_delete(buf, { force = true })
        end
    end
end

function M.target_buf(s, side)
    return side == 'LEFT' and s.layout.left_buf or s.layout.right_buf
end

return M
