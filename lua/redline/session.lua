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

function M.context(s, win)
    s, win = s or M.current, win or vim.api.nvim_get_current_win()
    if not s or not vim.api.nvim_win_is_valid(win) then
        return nil
    end
    local v = s.views and s.views[win]
    local buf = vim.api.nvim_win_get_buf(win)
    if v and v.buf == buf then
        return { session = s, buf = buf, side = v.side, path = v.path }
    end
    local path = native.relative(s.root, vim.api.nvim_buf_get_name(buf))
    if path then
        return { session = s, buf = buf, side = 'RIGHT', path = path }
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
        head_snapshots = {},
        view_generation = 0,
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

function M.goto_file(i, cb, s, focus, reuse)
    s = s or M.current
    if not s or #s.files == 0 then
        return
    end
    i = ((i - 1) % #s.files) + 1
    s.file_index = i
    s.view_generation = s.view_generation + 1
    local generation = s.view_generation
    local e = s.files[i]
    s.source.get_content(e, function(base, head, pinned)
        if s.closed or generation ~= s.view_generation then
            return
        end
        if
            reuse
            and (
                not vim.api.nvim_win_is_valid(s.layout.right_win)
                or vim.api.nvim_win_get_buf(s.layout.right_win) ~= reuse
            )
        then
            return
        end
        s.head_snapshots[e.path] = head
        renderer().show_file(s, e, base, head, pinned, focus ~= false, reuse)
        M.redraw(s)
        if cb then
            cb()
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
    local visible = M.visible_indices(s)
    if #visible == 0 then
        return
    end
    local current = delta > 0 and 0 or 1
    for i, index in ipairs(visible) do
        if index == s.file_index then
            current = i
            break
        end
    end
    M.goto_file(visible[(current - 1 + delta) % #visible + 1])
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
    s.source.list_files(function(files)
        if s.closed or generation ~= s.reload_generation or not files then
            return
        end
        local ctx = M.context(s, s.layout.right_win)
        local path = s.shown and s.shown.entry.path
        s.files = files
        if not s.pr then
            require('redline.comments').remap(s, function()
                if not s.closed then
                    M.redraw(s)
                end
            end)
        end
        if path then
            -- A disk refresh does not pull the user out of an exploration file.
            for i, e in ipairs(files) do
                if e.path == path then
                    s.file_index = i
                    if ctx and ctx.path == path then
                        M.goto_file(i, nil, s, false)
                    end
                    break
                end
            end
        elseif #files > 0 then
            M.goto_file(1, nil, s, false)
        end
        M.redraw(s)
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
        for _, w in ipairs(vim.api.nvim_tabpage_list_wins(s.layout.tabpage)) do
            local b = vim.api.nvim_win_get_buf(w)
            if vim.bo[b].buftype == '' and not vim.bo[b].modified then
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
function M.display(s, c)
    if c.subject_type == 'FILE' then
        return nil
    end
    if c.state == 'outdated' or c.is_outdated then
        return nil
    end
    if s.pr and c.side == 'RIGHT' and s.shown and s.shown.entry.path == c.path then
        return coord.range(s.shown.edits or {}, c.start_line or c.line, c.line)
    end
    return c.start_line or c.line, c.line
end

return M
