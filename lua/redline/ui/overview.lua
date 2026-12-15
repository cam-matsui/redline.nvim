---PR overview: a standard GitHub-style summary of the current PR — state,
---description, CI checks, commit history, and the conversation (top-level,
---non-inline comments) — rendered in a scrollable float. Read-only; `q` or
---`<Esc>` closes it and returns to the diff.

local gh = require('redline.gh')
local util = require('redline.ui.util')

local M = {}

local ns = vim.api.nvim_create_namespace('redline.overview')

local hl = {
    title = 'RedlineOvTitle',
    section = 'RedlineOvSection',
    meta = 'RedlineOvMeta',
    hash = 'RedlineOvHash',
    author = 'RedlineOvAuthor',
    pass = 'RedlineOvPass',
    fail = 'RedlineOvFail',
    pending = 'RedlineOvPending',
    neutral = 'RedlineOvNeutral',
}

local function set_hl(name, link)
    vim.api.nvim_set_hl(0, name, { link = link, default = true })
end
set_hl(hl.title, 'Title')
set_hl(hl.section, 'Function')
set_hl(hl.meta, 'Comment')
set_hl(hl.hash, 'Identifier')
set_hl(hl.author, 'Special')
set_hl(hl.pass, 'DiagnosticOk')
set_hl(hl.fail, 'DiagnosticError')
set_hl(hl.pending, 'DiagnosticWarn')
set_hl(hl.neutral, 'Comment')

local WIDTH = 84

---A tiny line/highlight accumulator so rendering reads top-to-bottom.
local function builder()
    local b = { lines = {}, marks = {}, links = {} }
    ---Append a line; `spans` = { { col_start, col_end, hl }, ... } (col_end -1 = EOL).
    function b.add(text, spans)
        table.insert(b.lines, text or '')
        local row = #b.lines - 1
        for _, s in ipairs(spans or {}) do
            table.insert(b.marks, { row, s[1], s[2], s[3] })
        end
        return row
    end
    ---Whole-line highlight convenience.
    function b.line(text, group)
        return b.add(text, group and { { 0, -1, group } } or nil)
    end
    return b
end

---@param title string
---@param width integer
local function section(b, title, width)
    b.line('')
    local bar = ('── %s '):format(title)
    bar = bar .. ('─'):rep(math.max(0, width - vim.fn.strdisplaywidth(bar)))
    b.line(bar, hl.section)
    b.line('')
end

---Glyph + highlight for a check-run conclusion/state.
---@return string glyph, string highlight
local function check_style(status, conclusion)
    local c = type(conclusion) == 'string' and conclusion:upper() or ''
    local s = type(status) == 'string' and status:upper() or ''
    if c == 'SUCCESS' then
        return '✓', hl.pass
    elseif
        c == 'FAILURE'
        or c == 'ERROR'
        or c == 'TIMED_OUT'
        or c == 'CANCELLED'
        or c == 'ACTION_REQUIRED'
        or c == 'STARTUP_FAILURE'
    then
        return '✗', hl.fail
    elseif c == 'SKIPPED' or c == 'NEUTRAL' then
        return '○', hl.neutral
    elseif s == 'COMPLETED' then
        return '?', hl.neutral
    else
        return '●', hl.pending -- QUEUED / IN_PROGRESS / PENDING
    end
end

---Short human date from an ISO timestamp (YYYY-MM-DD).
local function short_date(iso)
    return type(iso) == 'string' and iso:sub(1, 10) or ''
end

---@param pr table gh pr view JSON (see gh.pr_overview)
---@param width integer|nil content width in cells (defaults to WIDTH)
---@return string[] lines, table[] marks
local function render(pr, width)
    local W = width or WIDTH
    local b = builder()

    -- Header: "#N  Title" with a state badge.
    local head = util.truncate(('#%d  %s'):format(pr.number, pr.title or ''), W - 8)
    local badge = pr.isDraft and 'DRAFT' or (pr.state or ''):upper()
    local badge_hl = pr.isDraft and hl.neutral
        or (pr.state == 'OPEN' and hl.pass)
        or (pr.state == 'MERGED' and hl.author)
        or hl.fail
    local pad = math.max(1, W - vim.fn.strdisplaywidth(head) - #badge)
    b.add(head .. (' '):rep(pad) .. badge, {
        { 0, #head, hl.title },
        { #head + pad, -1, badge_hl },
    })

    local author = type(pr.author) == 'table' and pr.author.login or '?'
    b.line(('@%s wants to merge %s → %s'):format(author, pr.headRefName or '?', pr.baseRefName or '?'), hl.meta)
    b.line(pr.url or '', hl.meta)
    if pr.pinned then
        local stale = pr.headRefOid ~= pr.pinned or pr.baseRefOid ~= pr.pinned_base
        b.line(
            'Reviewing ' .. pr.pinned:sub(1, 8) .. (stale and ' · comparison changed · :Review latest' or ''),
            stale and hl.pending or hl.hash
        )
    end
    if pr.refresh_status then
        b.line(pr.refresh_status, hl.pending)
    end
    if pr.sync_status then
        b.line(pr.sync_status, hl.meta)
    end
    local labels, assigned, requested = {}, {}, {}
    for _, label in ipairs(pr.labels or {}) do
        labels[#labels + 1] = label.name
    end
    for _, actor in ipairs(pr.assignees or {}) do
        assigned[#assigned + 1] = '@' .. actor.login
    end
    for _, actor in ipairs(pr.reviewRequests or {}) do
        requested[#requested + 1] = actor.login or actor.slug or actor.name or '(reviewer)'
    end
    if #labels > 0 then
        b.line('Labels: ' .. table.concat(labels, ', '), hl.meta)
    end
    if #assigned > 0 then
        b.line('Assigned: ' .. table.concat(assigned, ', '), hl.meta)
    end
    if #requested > 0 then
        b.line('Review requested: ' .. table.concat(requested, ', '), hl.meta)
    end
    if pr.mergeStateStatus then
        b.line('Merge status: ' .. pr.mergeStateStatus:gsub('_', ' '), hl.meta)
    end
    if type(pr.stack) == 'table' then
        section(b, ('Stack #%s · %s of %s'):format(pr.stack.number, pr.stack.position or '?', pr.stack.size), W)
        b.line('Target: ' .. pr.stack.baseRefName, hl.meta)
        for _, entry in ipairs(pr.stack.entries) do
            local item = entry.pullRequest
            if type(item) == 'table' then
                local state = item.isDraft and 'DRAFT'
                    or type(item.reviewDecision) == 'string' and item.reviewDecision
                    or item.state
                b.line(
                    (' %s #%d %s · %s'):format(
                        entry.position == pr.stack.position and '▸' or ' ',
                        item.number,
                        item.title,
                        state
                    )
                )
                b.links[#b.lines] = item.url
            end
        end
        b.line('s  Open stack member', hl.meta)
    elseif pr.stack == nil then
        b.line(pr.stack_error or 'Loading stack…', hl.meta)
    end

    -- Status line: review decision, mergeability, diffstat.
    local bits = {}
    local decision = pr.reviewDecision
    if type(decision) == 'string' and decision ~= '' then
        table.insert(bits, (decision:gsub('_', ' ')))
    end
    if pr.mergeable and pr.mergeable ~= 'UNKNOWN' then
        table.insert(bits, pr.mergeable == 'MERGEABLE' and 'mergeable' or 'conflicts')
    end
    table.insert(
        bits,
        ('+%d −%d in %d file%s'):format(
            pr.additions or 0,
            pr.deletions or 0,
            pr.changedFiles or 0,
            (pr.changedFiles == 1) and '' or 's'
        )
    )
    b.line('')
    b.line(table.concat(bits, '   ·   '), hl.meta)

    -- Description.
    section(b, 'Description', W)
    local body = vim.trim(pr.body or '')
    if body == '' then
        b.line('(no description)', hl.meta)
    else
        for _, l in ipairs(vim.split(body, '\n', { plain = true })) do
            b.line(l)
        end
    end

    if type(pr.latestReviews) == 'table' and #pr.latestReviews > 0 then
        section(b, 'Latest reviews', W)
        for _, review in ipairs(pr.latestReviews) do
            local who = type(review.author) == 'table' and review.author.login or '?'
            b.line(('@%s · %s'):format(who, review.state or 'unknown'), hl.meta)
        end
    end
    -- Checks.
    local checks = type(pr.statusCheckRollup) == 'table' and pr.statusCheckRollup or {}
    if #checks > 0 then
        section(b, ('Checks (%d)'):format(#checks), W)
        for _, c in ipairs(checks) do
            local glyph, ghl = check_style(c.status, c.conclusion or c.state)
            local name = c.name or c.context or c.workflowName or '(check)'
            local url = c.detailsUrl or c.targetUrl
            -- Keep full links out of visual truncation; gx uses the row map.
            if c.workflowName and c.name and c.workflowName ~= c.name then
                name = c.workflowName .. ' / ' .. c.name
            end
            b.add((' %s %s'):format(glyph, util.truncate(name, W - 3)), { { 0, 1 + #glyph, ghl } })
            if type(url) == 'string' and url ~= '' then
                b.links[#b.lines] = url
            end
        end
    end

    -- Commits.
    local commits = pr.commits or {}
    section(b, ('Commits (%d)'):format(#commits), W)
    for _, c in ipairs(commits) do
        local sha = (c.oid or ''):sub(1, 8)
        local who = ''
        if c.authors and c.authors[1] then
            who = '@' .. (c.authors[1].login or c.authors[1].name or '?')
        end
        local who_w = vim.fn.strdisplaywidth(who)
        -- Truncate the message so the sha + right-aligned author always fit.
        local msg = util.truncate(c.messageHeadline or '', W - 4 - #sha - who_w - 1)
        local left = (' %s  %s'):format(sha, msg)
        local avail = W - vim.fn.strdisplaywidth(left) - who_w
        local line = avail > 0 and (left .. (' '):rep(avail) .. who) or (left .. ' ' .. who)
        b.add(line, {
            { 1, 1 + #sha, hl.hash },
            { #line - #who, -1, hl.author },
        })
    end

    -- Conversation (top-level issue comments, not inline review comments).
    local comments = pr.comments or {}
    section(b, ('Conversation (%d)'):format(#comments), W)
    if #comments == 0 then
        b.line('(no conversation comments)', hl.meta)
    else
        for i, c in ipairs(comments) do
            local who = c.author and c.author.login or '?'
            b.line(('@%s · %s'):format(who, short_date(c.createdAt)), hl.author)
            for _, l in ipairs(vim.split(vim.trim(c.body or ''), '\n', { plain = true })) do
                b.line('  ' .. l)
            end
            if i < #comments then
                b.line('')
            end
        end
    end

    return b.lines, b.marks, b.links
end

-- Preserve the visible rows when async details insert sections above them.
-- Prose is wrapped by the window so resizing does not renumber its rows.
local function update_buffer(buf, lines, marks, win)
    local view = win and vim.api.nvim_win_call(win, vim.fn.winsaveview)
    if view then
        local function row_key(text)
            text = text or ''
            return vim.trim(vim.startswith(text, '── ') and (text:gsub('─', '')) or text)
        end
        local function locate(row)
            local text = row_key(vim.api.nvim_buf_get_lines(buf, row - 1, row, false)[1])
            if text == '' then
                return
            end
            local found
            for i, line in ipairs(lines) do
                if row_key(line) == text and (not found or math.abs(i - row) < math.abs(found - row)) then
                    found = i
                end
            end
            return found
        end
        local cursor, top = locate(view.lnum), locate(view.topline)
        local shift = cursor and cursor - view.lnum or top and top - view.topline or 0
        view.lnum = cursor or math.max(1, view.lnum + shift)
        view.topline = top or math.max(1, view.topline + shift)
    end
    vim.bo[buf].modifiable = true
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].modifiable = false
    vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    for _, m in ipairs(marks) do
        pcall(vim.hl.range, buf, ns, m[4], { m[1], m[2] }, { m[1], m[3] })
    end
    if view then
        vim.api.nvim_win_call(win, function()
            vim.fn.winrestview(view)
        end)
    end
end

local function geometry(large, line_count)
    local cols, rows = vim.o.columns, vim.o.lines - vim.o.cmdheight
    local width = math.max(1, math.min(cols - 2, large and math.floor(cols * 0.85) or WIDTH + 4))
    local height = math.max(1, math.min(rows - 2, math.floor(rows * 0.85), large and rows or line_count + 1))
    return {
        relative = 'editor',
        width = width,
        height = height,
        row = math.max(0, math.floor((rows - height - 2) / 2)),
        col = math.max(0, math.floor((cols - width - 2) / 2)),
    }
end

function M.show(lines, marks, title, opts)
    opts = opts or {}
    local buf = vim.api.nvim_create_buf(false, true)
    update_buffer(buf, lines, marks)
    vim.bo[buf].filetype = 'redline-overview'

    local function layout()
        local dims = geometry(opts.large, vim.api.nvim_buf_line_count(buf))
        dims.title = util.truncate(title or ' Review overview ', dims.width)
        dims.footer = opts.footer and util.truncate(opts.footer, dims.width) or nil
        return dims
    end
    local win = vim.api.nvim_open_win(
        buf,
        true,
        vim.tbl_extend('force', layout(), {
            style = 'minimal',
            border = 'rounded',
            title_pos = 'center',
            footer_pos = opts.footer and 'center' or nil,
        })
    )
    local observers = {}
    if opts.large then
        local cols, rows = vim.o.columns, vim.o.lines
        local function save_view()
            return vim.api.nvim_win_call(win, vim.fn.winsaveview)
        end
        local remembered = save_view()
        -- Neovim can shift the floating window's topline as it resizes the
        -- editor, before VimResized runs. Keep the last view actually drawn
        -- at the old size, not the already shifted viewport.
        observers[1] = vim.api.nvim_create_autocmd('WinScrolled', {
            callback = function(event)
                if
                    (event.match == tostring(win) or vim.v.event[tostring(win)])
                    and vim.o.columns == cols
                    and vim.o.lines == rows
                    and vim.api.nvim_win_is_valid(win)
                then
                    remembered = save_view()
                end
            end,
        })
        observers[2] = vim.api.nvim_create_autocmd('VimResized', {
            callback = function()
                if not vim.api.nvim_win_is_valid(win) then
                    return
                end
                local current = save_view()
                local size_changed = cols ~= vim.o.columns or rows ~= vim.o.lines
                local same_cursor = current.lnum == remembered.lnum and current.col == remembered.col
                local view = size_changed and same_cursor and remembered or current
                vim.api.nvim_win_set_config(win, layout())
                if opts.on_resize then
                    opts.on_resize(buf, win)
                end
                vim.api.nvim_win_call(win, function()
                    vim.fn.winrestview(view)
                end)
                cols, rows = vim.o.columns, vim.o.lines
                remembered = save_view()
            end,
        })
    end
    vim.wo[win].wrap = true
    vim.wo[win].linebreak = true
    vim.wo[win].breakindent = true
    vim.wo[win].cursorline = true
    vim.w[win].redline_modal = true

    local function close()
        if vim.api.nvim_win_is_valid(win) then
            vim.api.nvim_win_close(win, true)
        end
    end
    for _, key in ipairs({ 'q', '<Esc>' }) do
        vim.keymap.set('n', key, close, { buffer = buf, nowait = true })
    end
    vim.api.nvim_create_autocmd('WinClosed', {
        pattern = tostring(win),
        once = true,
        callback = function()
            for _, id in ipairs(observers) do
                pcall(vim.api.nvim_del_autocmd, id)
            end
            vim.schedule(function()
                if vim.api.nvim_buf_is_valid(buf) then
                    vim.api.nvim_buf_delete(buf, { force = true })
                end
            end)
        end,
    })
    return buf, win
end

-- Keep paths as data, not text to be parsed out of a rendered row.
local function render_local(session, commits, width)
    local src, b = session.source, builder()
    local added, deleted, viewed = 0, 0, 0
    for _, file in ipairs(session.files) do
        added, deleted = added + file.additions, deleted + file.deletions
        if session.viewed and session.viewed[file.path] then
            viewed = viewed + 1
        end
    end
    b.line(src.title, hl.title)
    b.line(
        ('%d/%d viewed   ·   +%d −%d   ·   %d comments'):format(
            viewed,
            #session.files,
            added,
            deleted,
            #session.comments
        ),
        hl.meta
    )
    b.line(session.root:gsub('[\r\n]', ' '), hl.meta)
    if src.base_oid then
        b.line(
            ('Base %s  →  %s'):format(
                src.base_oid:sub(1, 10),
                src.head_oid and src.head_oid:sub(1, 10) or 'working tree'
            ),
            hl.hash
        )
    end
    section(b, src.kind == 'range' and 'Commits' or src.kind == 'commit' and 'Commit' or 'Current HEAD', width)
    for _, line in ipairs(commits or { 'No commit details available' }) do
        b.line(
            line,
            vim.startswith(line, 'commit ') and hl.hash or vim.startswith(line, 'Author:') and hl.author or nil
        )
    end
    section(b, 'Changed files · Enter to open', width)
    for _, file in ipairs(session.files) do
        local path = file.old_path and (file.old_path .. ' → ' .. file.path) or file.path
        local row = b.line(
            (' %s  %s   +%d −%d'):format(file.status, path:gsub('[\r\n\t]', ' '), file.additions, file.deletions)
        )
        b.links[row + 1] = file.path
    end
    return b
end

local function local_overview(session, args)
    local b, commits, loaded
    local function update(buf, win)
        if not loaded then
            return
        end
        b = render_local(session, commits, math.max(1, vim.api.nvim_win_get_width(win) - 3))
        update_buffer(buf, b.lines, b.marks, win)
    end
    local buf, win = M.show({ session.source.title, '', 'Loading commit details…' }, {}, ' Review overview ', {
        large = true,
        footer = ' Enter Open file · ? Shortcuts · q Close ',
        on_resize = update,
    })
    require('redline.git').run(args, { cwd = session.root, silent = true }, function(result)
        if not session.closed and vim.api.nvim_win_is_valid(win) then
            commits, loaded = result, true
            update(buf, win)
        end
    end)
    vim.keymap.set('n', '?', function()
        require('redline.command').help()
    end, { buffer = buf })
    vim.keymap.set('n', '<CR>', function()
        local path = b and b.links[vim.api.nvim_win_get_cursor(win)[1]]
        if not path or session.closed then
            return
        end
        for i, file in ipairs(session.files) do
            if file.path == path then
                vim.api.nvim_win_close(win, false)
                require('redline.session').goto_file(i, nil, session)
                return
            end
        end
    end, { buffer = buf })
end

---Fetch and display the overview for the active review session.
function M.open()
    local session = require('redline.session').current
    if not session then
        return
    end
    local src, pr = session.source, session.pr
    if not pr then
        local args = { 'show', '--no-patch', '--format=fuller', '--decorate', src.head_oid or 'HEAD', '--' }
        if src.kind == 'range' then
            local range = src.includes_root and src.head_oid or src.base_oid .. '..' .. src.head_oid
            args = { 'log', '--format=%h  %s%n    %an · %as%n%b', '--decorate', range, '--' }
        end
        local_overview(session, args)
        return
    end
    -- Cache only successful read responses in this pinned session. Rebuild
    -- rows, links, sync status and width-dependent formatting on every open.
    local request = session.overview_cache or {}
    local links = {}
    local function loading(message)
        return { ('#%d  %s'):format(pr.number, pr.title or ''), pr.url, '', message }
    end
    local function update(buf, win)
        if session.closed or not vim.api.nvim_win_is_valid(win) then
            return
        end
        if not request.meta then
            local message = request.meta_failed and 'PR details unavailable · R to retry' or 'Loading PR details…'
            update_buffer(buf, loading(message), {}, win)
            return
        end
        local status
        if request.meta_failed then
            status = 'Refresh failed · showing cached PR details · R to retry'
        elseif request.stack_failed and type(request.stack) == 'table' then
            status = 'Stack refresh failed · showing cached stack · R to retry'
        elseif request.loading then
            status = 'Showing cached PR details · refreshing…'
        end
        local model = vim.tbl_extend('force', request.meta, {
            pinned = pr.head_oid,
            pinned_base = pr.base_oid,
            sync_status = session.sync_status,
            stack = request.stack,
            stack_error = request.stack_failed and 'Native stack information unavailable' or nil,
            refresh_status = status,
        })
        local lines, marks, targets = render(model, math.max(1, vim.api.nvim_win_get_width(win) - 3))
        links = targets
        update_buffer(buf, lines, marks, win)
    end
    local buf, win = M.show(loading('Loading PR details…'), {}, ' PR overview ', {
        large = true,
        footer = ' gx Browser/link · s Stack · R Refresh · ? Shortcuts · q Close ',
        on_resize = update,
    })
    local function refresh()
        -- A response may populate the cache after q, but must never replace
        -- a newer refresh, including one started in a reopened window.
        local current = { meta = request.meta, stack = request.stack, loading = true }
        request, session.overview_cache = current, current
        update(buf, win)
        gh.pr_overview(pr.url, session.root, function(data)
            if session.closed or session.overview_cache ~= current then
                return
            end
            current.loading, current.meta_failed = false, not data
            if data then
                current.meta = data
            end
            update(buf, win)
        end)
        require('redline.github').stack(pr, function(result, err)
            if session.closed or session.overview_cache ~= current then
                return
            end
            current.stack_failed = err ~= nil or result == nil
            if not current.stack_failed then
                current.stack = result -- false means no stack
            end
            update(buf, win)
        end)
    end
    vim.keymap.set('n', 'R', refresh, { buffer = buf, desc = 'Refresh PR details' })
    vim.keymap.set('n', '?', function()
        require('redline.command').help()
    end, { buffer = buf, desc = 'Show review shortcuts' })
    vim.keymap.set('n', 's', function()
        local stack = request.stack
        if type(stack) ~= 'table' then
            return
        end
        local entries = vim.tbl_filter(function(e)
            return type(e.pullRequest) == 'table'
        end, stack.entries)
        vim.ui.select(entries, {
            prompt = 'Open PR from stack',
            format_item = function(e)
                return ('%d · #%d %s'):format(e.position, e.pullRequest.number, e.pullRequest.title)
            end,
        }, function(e)
            if e then
                vim.api.nvim_win_close(win, false)
                require('redline.source.pr').start(e.pullRequest.url)
            end
        end)
    end, { buffer = buf, desc = 'Open stack member' })
    vim.keymap.set('n', 'gx', function()
        local line = vim.api.nvim_get_current_line()
        vim.ui.open(links[vim.api.nvim_win_get_cursor(win)[1]] or line:match('https?://%S+') or pr.url)
    end, { buffer = buf, desc = 'Open details in browser' })
    refresh()
end

-- Submission uses the same responsive float and highlighted sections.
M.builder = builder
M.section = section
M.update = update_buffer

-- Exposed for tests.
M._render = render

return M
