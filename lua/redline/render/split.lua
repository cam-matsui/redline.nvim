-- Inline and paired views share the same normal source window and file buffer.
local M = {}
local api = vim.api
local config = require('redline.config')
local native = require('redline.native')
local sessions = require('redline.session')
local coord = require('redline.coordinates')
local ns = api.nvim_create_namespace('redline.preview')
local decorations = require('redline.render.marks')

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
    set_diff(win, vim.cmd.diffoff)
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

local function release_scratch(s, buf)
    if not buf or not s.scratch[buf] then
        return
    end
    for _, p in pairs(s.panes) do
        if not p.closed and p.buf == buf then
            return
        end
    end
    if api.nvim_buf_is_valid(buf) then
        if #vim.fn.win_findbuf(buf) > 0 then
            return
        end
        api.nvim_buf_delete(buf, { force = true })
    end
    s.scratch[buf] = nil
end

local function close_left(s, keep_window)
    local l = s.layout
    local win, buf, owner = l.left_win, l.left_buf, l.pair_pane
    l.left_win, l.left_buf, l.paired, l.pair_pane = nil, nil, nil, nil
    diff_off(win)
    diff_off(owner and owner.win)
    if win then
        decorations.clear(win)
    end
    if valid(win) and not keep_window and api.nvim_win_get_buf(win) == buf then
        pcall(api.nvim_win_close, win, false)
    end
    release_scratch(s, buf)
end

local function pair(s, p)
    p.split_blocked = nil
    local l, f = s.layout, p.shown
    if (l.requested_pair and l.requested_pair ~= p) or not f or not valid(p.win) then
        return
    end
    if p.mode ~= 'split' and not p.forced_split then
        if l.pair_pane == p then
            close_left(s)
        end
        if l.requested_pair == p then
            l.requested_pair = nil
        end
        return
    end
    l.requested_pair = p
    if not sessions.showing(p) or f.entry.comparison_unverified or f.entry.binary or f.too_large then
        if l.pair_pane == p then
            close_left(s)
        end
        return
    end
    -- Do not join an unrelated native comparison in this tab.
    for _, win in ipairs(api.nvim_tabpage_list_wins(l.tabpage)) do
        if vim.wo[win].diff and not vim.w[win].redline_diff then
            close_left(s)
            p.split_blocked = 'Split unavailable while another diff is active in this tab'
            return
        end
    end
    if
        valid(l.left_win)
        and l.left_buf
        and l.pair_pane == p
        and l.paired.entry.path == f.entry.path
        and l.paired.entry.old_path == f.entry.old_path
        and vim.deep_equal(l.paired.base, f.base)
        and api.nvim_win_get_buf(l.left_win) == l.left_buf
    then
        l.paired = f
        diff_on(l.left_win, 'LEFT')
        diff_on(p.win, 'RIGHT')
        return
    end
    local old = l.left_buf
    local placeholder = not f.base and '[no base file]' or nil
    local buf = preview(f.base, placeholder, f.entry.old_path or f.entry.path)
    s.scratch[buf] = true
    if not valid(l.left_win) then
        -- Attach a snapshot without changing focus or showing the live
        -- buffer in a temporary window. Keep the inline comparison on E36.
        local ok, win = pcall(api.nvim_open_win, buf, false, { split = 'left', win = p.win })
        if not ok then
            release_scratch(s, buf)
            p.split_blocked = 'Not enough room for a native comparison'
            return
        end
        -- A split can inherit 'diff' (including from the current window
        -- when the target is not current). This is our new scratch window,
        -- so normalize it before claiming it as the Original participant.
        if vim.wo[win].diff then
            set_diff(win, vim.cmd.diffoff)
            require('redline.render.diff_style').restore(win, p.win)
            require('redline.render.diff_style').restore(win, api.nvim_get_current_win())
        end
        vim.w[win].redline_diff = nil
        l.left_win = win
    else
        diff_off(l.left_win)
        api.nvim_win_set_buf(l.left_win, buf)
    end
    l.left_buf = buf
    release_scratch(s, old)
    l.paired, l.pair_pane = f, p
    diff_on(l.left_win, 'LEFT')
    diff_on(p.win, 'RIGHT')
end

local function set_mode(s, p, mode)
    local l = s.layout
    local previous = l.requested_pair
    if mode == 'split' and previous ~= p then
        if previous then
            previous.mode, previous.forced_split, previous.split_blocked = 'inline', false, nil
        end
        l.requested_pair = p
        close_left(s)
    end
    p.mode, p.forced_split = mode, false
    if s.active == p then
        sessions.select_pane(s, p)
    end
    pair(s, p)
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

local function draw_pane(s, p)
    if not sessions.showing(p) or not sessions.available(p) then
        decorations.clear(p.win)
        return
    end
    local l, f, win, buf = s.layout, p.shown, p.win, p.buf
    local state = coord.snapshot(f, buf)
    local live = state.lines
    local author_head = f.pinned or live
    local author_hunks, edits = {}, {}
    local marks = {}
    if not f.entry.binary and not f.too_large and api.nvim_buf_line_count(buf) <= 15000 then
        local base = f.base or {}
        author_hunks = state.change_inputs and state.change_inputs.author or coord.hunks(base, author_head)
        edits = coord.projection(f, buf)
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
        if p.split_blocked then
            marks[#marks + 1] = {
                row = 0,
                overlay = { virt_text = { { '  · ' .. p.split_blocked, 'RedlineMarker' } }, virt_text_pos = 'eol' },
            }
        end
        if
            not (l.pair_pane == p and valid(l.left_win) and vim.wo[win].diff)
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
    state.change_inputs = api.nvim_buf_line_count(buf) <= 15000 and { author = author_hunks, edits = edits } or nil
    vim.list_extend(marks, require('redline.ui.threads').marks(s, 'RIGHT', buf, win, f))
    decorations.draw(win, buf, marks)
end

function M.draw(s)
    if s.closed then
        return
    end
    require('redline.navigation').update(s)
    for _, p in pairs(s.panes or {}) do
        draw_pane(s, p)
    end
    local l = s.layout
    if valid(l.left_win) and api.nvim_win_get_buf(l.left_win) == l.left_buf then
        decorations.draw(
            l.left_win,
            l.left_buf,
            require('redline.ui.threads').marks(s, 'LEFT', l.left_buf, l.left_win, l.paired)
        )
    elseif l.left_win then
        decorations.clear(l.left_win)
    end
end

function M.open(s)
    vim.cmd.tabnew()
    local win = api.nvim_get_current_win()
    local tab = api.nvim_get_current_tabpage()
    s.layout = { tabpage = tab, panel_buf = api.nvim_create_buf(false, true) }
    s.scratch = {}
    local p = sessions.add_pane(s, win)
    sessions.select_pane(s, p)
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
    local l = s.layout
    local leaving
    local affected, scheduled = {}, false
    local detached = {}

    local function restore_membership(w)
        local state = detached[w]
        detached[w] = nil
        if not state or not valid(w) or not vim.w[w].redline_diff then
            return
        end
        if api.nvim_win_get_buf(w) ~= state.buf then
            diff_off(w)
            return
        end
        set_diff(w, function()
            -- Without [0], new buffers and floats also inherit diff mode.
            vim.wo[w][0].diff = true
        end)
        for win, v in pairs(state.views) do
            if valid(win) and vim.w[win].redline_diff and api.nvim_win_get_buf(win) == v.buf then
                api.nvim_win_call(win, function()
                    vim.fn.winrestview(v.view)
                end)
            end
        end
    end

    local function choose(pane)
        if sessions.available(pane) and s.active ~= pane then
            sessions.select_pane(s, pane)
            require('redline.ui.panel').render(s)
        end
    end
    local function recover(w)
        if not valid(w) or api.nvim_win_get_tabpage(w) ~= tab then
            return
        end
        local buf = api.nvim_win_get_buf(w)
        if w == l.left_win and buf ~= l.left_buf then
            -- An explicit :edit in Original keeps the user's new file/window.
            local owner = l.pair_pane
            close_left(s, true)
            owner.mode, owner.forced_split = 'inline', false
            l.requested_pair = nil
            if s.active == owner then
                sessions.select_pane(s, owner)
            end
            sessions.add_pane(s, w)
        end
        local pane = s.panes[w]
        if not pane or pane.switching or not sessions.available(pane) then
            return
        end
        if sessions.showing(pane) then
            if w == api.nvim_get_current_win() then
                choose(pane)
            end
            if pane.mode == 'split' or pane.forced_split then
                pair(s, pane)
            end
            return
        end
        if l.pair_pane == pane then
            close_left(s)
        end
        local path = native.relative(s.root, api.nvim_buf_get_name(buf))
        if path and pane.loading ~= path then
            for i, file in ipairs(s.files) do
                if file.path == path then
                    sessions.goto_file(i, function()
                        if w == api.nvim_get_current_win() then
                            choose(pane)
                        end
                    end, s, { pane = pane, focus = false, reuse = buf })
                    break
                end
            end
        end
    end
    local function update(changed)
        if changed then
            affected[changed] = true
        end
        if scheduled then
            return
        end
        scheduled = true
        vim.schedule(function()
            scheduled = false
            if s.closed then
                return
            end
            local windows = affected
            affected = {}
            for w in pairs(windows) do
                restore_membership(w)
                recover(w)
            end
            M.draw(s)
        end)
    end

    local function observe(event)
        if s.closed then
            return
        end
        local name = event.event
        local w = api.nvim_get_current_win()
        local in_tab = api.nvim_get_current_tabpage() == tab
        if name == 'WinLeave' then
            restore_membership(w)
            leaving = in_tab and w or nil
            return
        elseif name == 'WinNew' then
            if
                not valid(leaving)
                or w == leaving
                or api.nvim_win_get_config(w).relative ~= ''
                or api.nvim_win_get_buf(w) ~= api.nvim_win_get_buf(leaving)
            then
                return
            end
            -- Ordinary splits (including :tab split) must not inherit the
            -- parent's native diff membership or directional colors.
            local parent_diff = vim.w[leaving].redline_diff
            if parent_diff then
                vim.w[w].redline_diff = nil
                if vim.wo[w].diff then
                    set_diff(w, vim.cmd.diffoff)
                end
                require('redline.render.diff_style').restore(w, leaving)
            end
            local from = sessions.pane(s, leaving)
            if in_tab and not s.creating_panel and sessions.available(from) then
                local child = sessions.add_pane(s, w, from)
                child.attaching = true -- :split {file} has not changed buffers yet.
                local original = l.left_buf == api.nvim_win_get_buf(w) and l.left_buf or nil
                vim.schedule(function()
                    if s.closed or child.closed or not valid(w) then
                        return
                    end
                    child.attaching = nil
                    if original and api.nvim_win_get_buf(w) == original and api.nvim_buf_is_loaded(child.buf) then
                        local cursor = api.nvim_win_get_cursor(w)
                        api.nvim_win_set_buf(w, child.buf)
                        cursor[1] = math.min(cursor[1], api.nvim_buf_line_count(child.buf))
                        pcall(api.nvim_win_set_cursor, w, cursor)
                    end
                    update(w)
                end)
            end
        elseif name == 'WinEnter' then
            leaving = nil
            local pane = sessions.review_view(s, w)
            if pane and not pane.attaching then
                choose(pane)
            end
        elseif name == 'TextChanged' or name == 'TextChangedI' then
            for _, pane in pairs(s.panes) do
                if pane.buf == event.buf then
                    queue_draw()
                    break
                end
            end
            return
        elseif name == 'BufWritePost' then
            require('redline.save').observe(s, event.buf, event.file)
            return
        elseif name == 'ColorScheme' then
            highlights()
            require('redline.render.diff_style').refresh()
            sessions.redraw(s)
            return
        elseif name == 'WinClosed' then
            local closed = tonumber(event.match)
            local pane = s.panes[closed]
            detached[closed] = nil
            local original = l.left_win == closed
            local owner = original and l.pair_pane or nil
            if pane then
                pane.closed = true
            elseif original then
                owner.mode, owner.forced_split = 'inline', false
                l.requested_pair = nil
            end
            if pane or original then
                diff_off(closed)
            end
            vim.schedule(function()
                if s.closed then
                    return
                end
                decorations.clear(closed)
                require('redline.render.diff_style').restore(closed)
                if pane then
                    s.panes[closed] = nil
                    if l.requested_pair == pane then
                        l.requested_pair = nil
                    end
                    if l.pair_pane == pane then
                        close_left(s)
                    end
                    release_scratch(s, pane.buf)
                    if s.active == pane then
                        sessions.select_pane(s, sessions.target_pane(s))
                    end
                elseif original and l.left_win == closed then
                    close_left(s)
                    if s.active == owner then
                        sessions.select_pane(s, owner)
                    end
                end
                local request = l.requested_pair
                if not l.pair_pane and sessions.showing(request) then
                    pair(s, request)
                end
                sessions.redraw(s)
            end)
            return
        end
        if not in_tab then
            return
        end
        if name == 'BufLeave' then
            local pane = s.panes[w]
            if sessions.showing(pane) and not pane.switching then
                pane.positions[pane.shown.entry.path] = vim.fn.winsaveview()
            end
            if vim.w[w].redline_diff and vim.wo[w].diff then
                -- BufLeave precedes both a replacement and a focus change.
                -- Detach before the old buffer becomes hidden, without
                -- resetting the local native diff options for focus changes.
                local state = { buf = event.buf, views = {} }
                local owner = l.pair_pane
                for _, win in ipairs({ l.left_win or -1, owner and owner.win or -1 }) do
                    if valid(win) then
                        state.views[win] = {
                            buf = api.nvim_win_get_buf(win),
                            view = api.nvim_win_call(win, vim.fn.winsaveview),
                        }
                    end
                end
                detached[w] = state
                set_diff(w, function()
                    vim.wo[w][0].diff = false
                end)
            end
        elseif name == 'BufEnter' then
            local pane = s.panes[w]
            if pane and not pane.switching and pane.loading and pane.request_buf ~= event.buf then
                pane.generation = pane.generation + 1
                pane.loading = nil
            end
            if detached[w] and detached[w].buf ~= event.buf then
                restore_membership(w)
            end
        end
        if name == 'FocusGained' and config.get().auto_refresh then
            vim.schedule(function()
                if not s.closed then
                    sessions.refresh(s)
                end
            end)
        end
        if name == 'BufLeave' or name == 'BufEnter' or name == 'BufWinEnter' or name == 'WinEnter' then
            update(w)
        elseif name == 'VimResized' or name == 'WinResized' or name == 'TabEnter' then
            update()
        end
    end
    api.nvim_create_autocmd({
        'BufEnter',
        'BufLeave',
        'BufWinEnter',
        'WinNew',
        'WinLeave',
        'WinEnter',
        'WinClosed',
        'TextChanged',
        'TextChangedI',
        'BufWritePost',
        'FocusGained',
        'VimResized',
        'WinResized',
        'ColorScheme',
        'TabEnter',
    }, { group = s.group, callback = observe })
    api.nvim_create_autocmd('OptionSet', {
        group = s.group,
        pattern = 'diff',
        callback = function()
            local win = api.nvim_get_current_win()
            if s.closed or changing_diff[win] or api.nvim_get_current_tabpage() ~= tab then
                return
            end
            local owner = l.pair_pane
            local manual_off = vim.w[win].redline_diff and not vim.wo[win].diff
            vim.schedule(function()
                if s.closed then
                    return
                end
                if owner and l.pair_pane == owner and not owner.switching then
                    if manual_off then
                        owner.mode, owner.forced_split = 'inline', false
                        if s.active == owner then
                            sessions.select_pane(s, owner)
                        end
                    end
                    pair(s, owner)
                elseif not l.pair_pane then
                    local target = l.requested_pair or s.active
                    if
                        sessions.showing(target)
                        and not target.switching
                        and (target.mode == 'split' or target.forced_split)
                    then
                        pair(s, target)
                    end
                end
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
    local target = sessions.target_pane(s)
    if not target then
        return
    end
    require('redline.ui.panel_footer').close(s)
    s.creating_panel = true
    api.nvim_win_call(target.win, function()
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
    s.creating_panel = nil
    require('redline.ui.panel').setup(s)
    require('redline.ui.panel').render(s)
    if not ensure then
        api.nvim_set_current_win(l.panel_win)
    end
end

function M.ensure_pane(s)
    local l = s.layout
    if api.nvim_get_current_tabpage() ~= l.tabpage then
        return
    end
    local win = api.nvim_get_current_win()
    if win == l.panel_win or api.nvim_win_get_config(win).relative ~= '' then
        if not valid(l.panel_win) or api.nvim_win_get_config(l.panel_win).relative ~= '' then
            return
        end
        api.nvim_win_call(l.panel_win, function()
            vim.cmd('leftabove vsplit')
            win = api.nvim_get_current_win()
        end)
    end
    if vim.wo[win].diff then
        return
    end
    local p = sessions.add_pane(s, win)
    sessions.select_pane(s, p)
    return p
end

function M.show_file(s, p, entry, base, head, pinned, opts)
    local l, win, old = s.layout, p.win, p.buf
    local same = p.shown and p.shown.entry.path == entry.path
    local focus, reuse = opts.focus, opts.reuse
    if not valid(win) or api.nvim_win_get_tabpage(win) ~= l.tabpage then
        return
    end
    if sessions.showing(p) and not same then
        p.positions[p.shown.entry.path] = api.nvim_win_call(win, vim.fn.winsaveview)
    end
    decorations.clear(win)
    p.switching = true
    -- Detach before replacing either buffer; hidden diff participants are
    -- otherwise retained by Neovim and corrupt the next comparison.
    if not reuse or not same then
        diff_off(win)
        if l.pair_pane == p then
            diff_off(l.left_win)
        end
    end
    local abs = native.path(s.root, entry.path)
    local stat = abs and vim.uv.fs_stat(abs)
    local previous = abs and vim.fn.bufnr(abs) or -1
    local known = previous >= 0 and api.nvim_buf_is_loaded(previous)
    local buf = reuse
    local too_large = stat and stat.size > 4 * 1024 * 1024
    if not buf and not entry.binary and not too_large and (known or (stat and stat.type == 'file')) then
        buf = old == previous and api.nvim_win_get_buf(win) == old and old or native.open(win, s.root, entry.path)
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
        api.nvim_win_set_buf(win, buf)
    end
    p.buf, p.index = buf, opts.index
    -- nil means absent for pinned comparisons; an empty postimage is still a snapshot.
    p.shown =
        { entry = entry, base = base, pinned = s.source.head_oid and (pinned or {}) or nil, too_large = too_large }
    if old ~= buf then
        release_scratch(s, old)
    end
    if not (same and reuse) then
        p.forced_split = not head and not known and (base ~= nil or entry.status == 'D') and not stat
    end
    if focus or s.active == p then
        sessions.select_pane(s, p)
    end
    if opts.mode then
        set_mode(s, p, opts.mode)
    else
        pair(s, p)
    end
    local saved = p.positions[entry.path]
    if old ~= buf and not reuse then
        if saved then
            api.nvim_win_call(win, function()
                vim.fn.winrestview(saved)
            end)
        elseif not known then
            local change = coord.hunks(base or {}, coord.snapshot(p.shown, buf).lines)[1]
            if change then
                pcall(api.nvim_win_set_cursor, win, { math.max(1, change[3]), 0 })
            end
        end
    end
    if focus and api.nvim_get_current_tabpage() == l.tabpage then
        api.nvim_set_current_win(win)
    end
    p.switching = false
end

function M.toggle(s)
    local p = sessions.target_pane(s)
    if not sessions.showing(p) then
        return vim.notify('redline: place the cursor in a reviewed file')
    end
    sessions.select_pane(s, p)
    -- There is one native diff group per tab. The previous pair's live
    -- window returns to inline; it does not join the new comparison.
    set_mode(s, p, (p.mode == 'split' or p.forced_split) and 'inline' or 'split')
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
    if l.left_win then
        decorations.clear(l.left_win)
        diff_off(l.left_win)
    end
    for win in pairs(s.panes or {}) do
        decorations.clear(win)
        diff_off(win)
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
        if api.nvim_buf_is_valid(buf) then
            if #vim.fn.win_findbuf(buf) == 0 then
                api.nvim_buf_delete(buf, { force = true })
            else
                vim.bo[buf].bufhidden = 'wipe'
            end
        end
    end
end

return M
