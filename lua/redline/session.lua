local config = require('redline.config')
local native = require('redline.native')
local coord = require('redline.coordinates')
local M = { tabs = {}, opening = {} }

setmetatable(M, {
    __index = function(_, key)
        if key == 'current' then
            return M.tabs[vim.api.nvim_get_current_tabpage()]
        end
    end,
})

local function renderer()
    return require('redline.render').get(config.get().view)
end

-- Review panes own their file, navigation requests and saved view. The
-- session owns the shared target, sidebar, discussions and GitHub writer.
function M.add_pane(s, win, from)
    local p = {
        win = win,
        buf = from and from.buf,
        shown = from and from.shown,
        index = from and from.index or 0,
        mode = from and 'inline' or config.get().view,
        positions = {},
        generation = 0,
    }
    s.panes[win] = p
    return p
end

function M.select_pane(s, p)
    s.active = p
    if p then
        s.focus_sequence = (s.focus_sequence or 0) + 1
        p.focus_sequence = s.focus_sequence
    end
    -- Keep a readout of the active pane for status/UI consumers.
    s.layout.right_win, s.layout.right_buf = p and p.win, p and p.buf
    s.shown, s.file_index, s.mode = p and p.shown, p and p.index or 0, p and p.mode
end

function M.pane(s, win)
    if not s or not s.panes then
        return
    end
    win = win or vim.api.nvim_get_current_win()
    return s.panes[win] or (win == s.layout.left_win and s.layout.pair_pane or nil)
end

function M.available(p)
    return p
        and not p.closed
        and vim.api.nvim_win_is_valid(p.win)
        and (not vim.wo[p.win].diff or vim.w[p.win].redline_diff)
end

function M.target_pane(s)
    local focused = M.pane(s)
    if M.available(focused) then
        return focused
    end
    local latest
    for _, p in pairs(s.panes or {}) do
        if M.available(p) and (not latest or (p.focus_sequence or 0) > (latest.focus_sequence or 0)) then
            latest = p
        end
    end
    return latest
end

function M.showing(p)
    return p
        and not p.closed
        and p.shown
        and vim.api.nvim_win_is_valid(p.win)
        and vim.api.nvim_win_get_buf(p.win) == p.buf
end

function M.review_view(s, win)
    if not s or s.closed or not vim.api.nvim_win_is_valid(win) then
        return
    end
    local p = M.pane(s, win)
    if not M.available(p) or not M.showing(p) then
        return
    end
    if win == p.win then
        return p, 'RIGHT'
    end
    if vim.api.nvim_win_get_buf(win) == s.layout.left_buf then
        return p, 'LEFT'
    end
end

function M.context(s, win)
    s, win = s or M.current, win or vim.api.nvim_get_current_win()
    if not s or s.closed or not vim.api.nvim_win_is_valid(win) then
        return nil
    end
    if s.layout.tabpage and vim.api.nvim_win_get_tabpage(win) ~= s.layout.tabpage then
        return
    end
    local p, side = M.review_view(s, win)
    local buf = vim.api.nvim_win_get_buf(win)
    if p then
        return {
            session = s,
            pane = p,
            shown = p.shown,
            win = win,
            buf = buf,
            side = side,
            path = p.shown.entry.path,
        }
    end
    local path = native.relative(s.root, vim.api.nvim_buf_get_name(buf))
    if path then
        return { session = s, pane = p, win = win, buf = buf, side = 'RIGHT', path = path }
    end
end

local function compute_owned(s)
    if not s.source.owned then
        return
    end
    s.source.owned(
        vim.tbl_map(function(f)
            return f.path
        end, s.files),
        function(owned)
            if s.closed then
                return
            end
            s.owned = owned
            M.redraw(s)
        end
    )
end

local function threads(s)
    if not s.source or not s.source.threads then
        return
    end
    s.thread_generation = (s.thread_generation or 0) + 1
    local generation = s.thread_generation
    s.source.threads(function(remote)
        if s.closed or s.thread_generation ~= generation or not remote then
            return
        end
        local comments = vim.tbl_filter(function(c)
            return not c.remote
        end, s.comments)
        local known = {}
        for _, c in ipairs(comments) do
            if c.remote_id then
                known[c.remote_id] = true
            end
        end
        for _, c in ipairs(remote) do
            if not (c.remote and known[c.remote.node_id]) then
                comments[#comments + 1] = c
            end
        end
        s.comments = comments
        M.redraw(s)
    end)
end

function M.start(source, root, opts)
    opts = opts or {}
    local origin = vim.api.nvim_get_current_tabpage()
    local old = M.opening[origin]
    if old then
        old.closed = true
    end
    local s = {
        source = source,
        root = root,
        pr = source.pr,
        files = {},
        file_index = 0,
        comments = {},
        next_comment_id = 1,
        layout = {},
        panes = {},
        head_snapshots = {},
        reload_generation = 0,
        opts = opts,
    }
    M.opening[origin] = s
    source.list_files(function(files)
        if s.closed or M.opening[origin] ~= s then
            return
        end
        M.opening[origin] = nil
        if not files then
            vim.notify('redline: could not list changes', vim.log.levels.ERROR)
            return
        end
        s.files = files
        require('redline.local_review').attach(s)
        renderer().open(s)
        M.tabs[s.layout.tabpage] = s
        if s.pr then
            local sync = require('redline.sync')
            sync.attach(s)
            sync.refresh(s, function(state)
                if s.writer.error or s.closed then
                    return
                end
                if state.review and s.writer.status == nil then
                    sync.redraw(s.writer, 'Pending GitHub review found')
                end
            end)
        end
        local ready = opts.on_loaded and function()
            opts.on_loaded(s)
        end or nil
        if #files > 0 then
            M.goto_file(1, ready, s)
        elseif ready then
            ready()
        end
        M.redraw(s)
        compute_owned(s)
        threads(s)
    end)
    return s
end

function M.stop(s, tab_gone)
    s = s or M.current
    if not s or s.closed then
        return
    end
    s.closed = true
    s.overview_cache = nil
    if s.layout.tabpage then
        M.tabs[s.layout.tabpage] = nil
    end
    renderer().close(s, tab_gone)
end

function M.goto_file(i, cb, s, opts)
    s, opts = s or M.current, opts or {}
    if not s or s.closed or #s.files == 0 then
        return
    end
    local p = opts.pane or M.target_pane(s) or renderer().ensure_pane(s)
    if not M.available(p) then
        return
    end
    local win = p.win
    local launch = vim.api.nvim_get_current_win()
    local before = vim.api.nvim_win_get_buf(win)
    i = ((i - 1) % #s.files) + 1
    p.generation = p.generation + 1
    local generation = p.generation
    local files = s.files
    local e = files[i]
    p.loading, p.request_buf = e.path, before
    s.source.get_content(e, function(base, head, pinned)
        if s.closed or p.closed or generation ~= p.generation then
            return
        end
        p.loading = nil
        if not M.available(p) or vim.api.nvim_win_get_buf(win) ~= before or (opts.reuse and before ~= opts.reuse) then
            return
        end
        if s.files ~= files then
            i = nil
            for index, entry in ipairs(s.files) do
                if entry.path == e.path then
                    i = index
                    break
                end
            end
            if not i then
                return
            end
        end
        s.head_snapshots[e.path] = head
        local focus = opts.focus ~= false
            and vim.api.nvim_get_current_win() == launch
            and vim.api.nvim_get_current_tabpage() == s.layout.tabpage
        renderer().show_file(s, p, e, base, head, pinned, {
            focus = focus,
            reuse = opts.reuse,
            index = i,
            mode = opts.mode,
        })
        M.redraw(s)
        if cb then
            cb(p, focus)
        end
    end)
end

function M.visible_indices(s)
    local counts, seen_threads = {}, {}
    for _, c in ipairs(s.comments or {}) do
        local count = counts[c.path] or { draft = 0, unresolved = 0 }
        local id = c.remote and c.remote.thread_id or c.pending_thread or c.local_thread
        if id and not c.is_resolved and not c.is_outdated and c.state ~= 'outdated' and not seen_threads[id] then
            count.unresolved = count.unresolved + 1
            seen_threads[id] = true
        end
        if not c.is_resolved and (c.state == 'draft' or c.state == 'pending') then
            count.draft = count.draft + 1
        end
        counts[c.path] = count
    end
    local out = {}
    for i, e in ipairs(s.files) do
        local count = counts[e.path]
        if
            (not s.filter_owned or not s.owned or s.owned[e.path])
            and (not s.filter_path or e.path:lower():find(s.filter_path:lower(), 1, true))
            and (not s.only_unresolved or count and count.unresolved > 0)
            and (not s.only_drafts or count and count.draft > 0)
        then
            out[#out + 1] = i
        end
    end
    return out, counts
end

local function step(delta)
    local s = M.current
    if not s then
        return
    end
    local p = M.target_pane(s)
    local visible = M.visible_indices(s)
    if #visible == 0 then
        return
    end
    local current = delta > 0 and 0 or 1
    for i, index in ipairs(visible) do
        if p and p.shown and s.files[index].path == p.shown.entry.path then
            current = i
            break
        end
    end
    M.goto_file(visible[(current - 1 + delta) % #visible + 1], nil, s, { pane = p })
end
function M.next_file()
    step(vim.v.count1)
end
function M.prev_file()
    step(-vim.v.count1)
end

function M.set_filter_owned(on)
    local s = M.current
    if not s then
        return
    end
    if not s.owned then
        vim.notify('redline: no CODEOWNERS information')
        return
    end
    if on == nil then
        on = not s.filter_owned
    end
    s.filter_owned = on
    M.redraw(s)
end

function M.reload_files(s)
    s.reload_generation = s.reload_generation + 1
    local generation = s.reload_generation
    local function current()
        return not s.closed and generation == s.reload_generation
    end
    s.source.list_files(function(files)
        if not current() or not files then
            return
        end
        s.files = files
        local indices = {}
        for i, entry in ipairs(files) do
            indices[entry.path] = i
        end
        local function refresh_visible()
            if not current() then
                return
            end
            for _, p in pairs(s.panes) do
                local i = p.shown and indices[p.shown.entry.path]
                p.index = i or 0
                if i and not p.loading and M.showing(p) and M.available(p) then
                    -- Refresh snapshots without opening a file in an excursion
                    -- window, changing focus or discarding a peer's viewport.
                    M.goto_file(i, nil, s, { pane = p, reuse = p.buf, focus = false })
                end
            end
            local p = s.active
            s.file_index = p and p.index or 0
            if
                #files > 0
                and p
                and not p.shown
                and not p.loading
                and vim.api.nvim_win_is_valid(p.win)
                and vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(p.win)) == ''
            then
                M.goto_file(1, nil, s, { pane = p, focus = false })
            end
            M.redraw(s)
        end
        if s.pr then
            refresh_visible()
        else
            require('redline.comments').remap(s, refresh_visible, current)
        end
    end)
end

function M.reload_threads(s)
    if s and not s.closed then
        threads(s)
    end
end

function M.refresh(s)
    s = s or M.current
    if not s then
        return
    end
    if s.pr then
        require('redline.sync').refresh(s, function()
            threads(s)
        end)
    else
        local checked = {}
        for _, w in ipairs(vim.api.nvim_tabpage_list_wins(s.layout.tabpage)) do
            local b = vim.api.nvim_win_get_buf(w)
            if not checked[b] and vim.bo[b].buftype == '' and not vim.bo[b].modified then
                checked[b] = true
                pcall(vim.cmd.checktime, tostring(b))
            end
        end
        M.reload_files(s)
    end
end

function M.redraw(s)
    s = s or M.current
    if not s or s.closed then
        return
    end
    require('redline.ui.panel').render(s)
    renderer().draw(s)
end

-- Map a canonical GitHub anchor without changing it. Rewritten ranges remain
-- available in the discussions list, but are never clamped onto nearby code.
function M.display(s, c, shown, buf)
    if c.subject_type == 'FILE' then
        return nil
    end
    if c.state == 'outdated' or c.is_outdated then
        return nil
    end
    if s.pr and c.side == 'RIGHT' then
        if not shown or shown.entry.path ~= c.path or not buf then
            return nil
        end
        return coord.range(coord.projection(shown, buf), c.start_line or c.line, c.line)
    end
    return c.start_line or c.line, c.line
end

return M
