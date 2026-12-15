-- Canonical anchors are immutable for PRs. Display positions are projections.
local M = {}
local session = require('redline.session')
local coords = require('redline.coordinates')
local suggestions = require('redline.suggestions')

local function context()
    local ctx = session.context()
    if not ctx then
        vim.notify('redline: place the cursor in a reviewed file', vim.log.levels.WARN)
    end
    return ctx
end

local function change(s, c)
    if s.pr then
        require('redline.sync').manual(s, c)
    else
        require('redline.local_review').persist(s)
    end
    session.redraw(s)
end

local function create(s, c)
    if s.closed then
        return
    end
    c.id, c.state, c.kind = s.next_comment_id, c.state or 'draft', c.kind or 'comment'
    s.next_comment_id = s.next_comment_id + 1
    if not s.pr then
        c.local_thread = c.local_thread or c.id
        if not c.digest then
            require('redline.local_review').anchor(s, c)
        end
    end
    s.comments[#s.comments + 1] = c
    change(s, c)
end

local function canonical(ctx, first, last, file)
    local s = ctx.session
    if not s.pr then
        return first, last, true
    end
    local shown = s.shown
    if not shown or shown.entry.path ~= ctx.path or not shown.entry.verified then
        vim.notify('redline: file does not have a verified PR anchor')
        return
    end
    if file then
        return nil, nil, true
    end
    if ctx.side == 'RIGHT' then
        local live = vim.api.nvim_buf_get_lines(ctx.buf, 0, -1, false)
        first, last = coords.range(coords.hunks(shown.pinned or {}, live), first, last, true)
    end
    local patch = s.pr.patches[ctx.path]
    if
        not suggestions.valid(
            suggestions.eligible(patch, ctx.side, ctx.side == 'RIGHT' and shown.pinned or shown.base),
            first,
            last
        )
    then
        vim.notify('redline: no verified GitHub line range here; try :Review comment-file')
        return
    end
    return first, last, true
end

local function compose(ctx, first, last, file, suggestion)
    local line = vim.api.nvim_win_get_cursor(0)[1]
    first, last = first or line, last or first or line
    if first > last then
        first, last = last, first
    end
    local a, b, ok = canonical(ctx, first, last, file)
    if not ok then
        return
    end
    local title = (' %s:%s '):format(ctx.path, file and 'file' or a == b and tostring(a) or a .. '–' .. b)
    local seed
    if suggestion then
        if ctx.side ~= 'RIGHT' then
            vim.notify('redline: suggestions require the right side')
            return
        end
        seed = vim.split(
            suggestions.body(vim.api.nvim_buf_get_lines(ctx.buf, first - 1, last, false)),
            '\n',
            { plain = true }
        )
    end
    require('redline.ui.input').open({
        title = title,
        initial = seed,
        cursor = seed and { 2, 0 },
        on_confirm = function(lines)
            local body = table.concat(lines, '\n')
            if vim.trim(body) == '' then
                return
            end
            create(ctx.session, {
                path = ctx.path,
                side = ctx.side,
                line = not file and b or nil,
                start_line = not file and a ~= b and a or nil,
                start_side = not file and a ~= b and ctx.side or nil,
                subject_type = file and 'FILE' or 'LINE',
                body = body,
                kind = suggestion and 'suggestion' or 'comment',
            })
        end,
    })
end

function M.add(first, last, file)
    local ctx = context()
    if ctx then
        compose(ctx, first, last, file, false)
    end
end
function M.add_visual()
    M.add(vim.fn.line("'<"), vim.fn.line("'>"))
end
function M.suggest(first, last)
    local ctx = context()
    if ctx then
        compose(ctx, first, last, false, true)
    end
end
function M.suggest_visual()
    M.suggest(vim.fn.line("'<"), vim.fn.line("'>"))
end

function M.at_cursor()
    local ctx = context()
    if not ctx then
        return
    end
    local line = vim.api.nvim_win_get_cursor(0)[1]
    local found
    for _, c in ipairs(ctx.session.comments) do
        if c.path == ctx.path and c.side == ctx.side then
            local a, b = session.display(ctx.session, c)
            if a and b and line >= a and line <= b then
                if not c.remote and not c.reply_to then
                    return c
                end
                found = found or c
            end
        end
    end
    return found
end

local function required()
    local c = M.at_cursor()
    if not c then
        vim.notify('redline: no discussion under cursor; try :Review list')
    end
    return c
end

function M.remove(s, c)
    for i, item in ipairs(s.comments) do
        if item == c then
            table.remove(s.comments, i)
            break
        end
    end
    if s.pr then
        require('redline.sync').remove(s, c)
    else
        require('redline.local_review').persist(s)
    end
    session.redraw(s)
end

function M.edit_at_cursor(selected)
    local c, s = selected or required(), session.current
    if not c then
        return
    end
    if c.remote and not c.remote.can_update then
        vim.notify('redline: this comment cannot be edited')
        return
    end
    local starting = c.generated and (c.prose or '') or c.body
    require('redline.ui.input').open({
        title = c.generated and ' Explain suggestion ' or ' Edit comment ',
        initial = vim.split(starting, '\n', { plain = true }),
        on_confirm = function(lines)
            local body = table.concat(lines, '\n')
            if c.generated then
                require('redline.sync').explain(s, c, body)
            elseif c.remote then
                if vim.trim(body) == '' then
                    return
                end
                require('redline.github').mutate(
                    s.pr,
                    'update',
                    { pullRequestReviewCommentId = c.remote.node_id, body = body },
                    function(result, err)
                        if result then
                            c.body = body
                            session.redraw(s)
                        else
                            vim.notify('redline: ' .. tostring(err))
                        end
                    end
                )
            elseif vim.trim(body) ~= '' then
                c.body = body
                change(s, c)
            end
        end,
    })
end

function M.delete_at_cursor(selected)
    local c, s = selected or required(), session.current
    if not c then
        return
    end
    if not c.remote then
        M.remove(s, c)
        return
    end
    if not c.remote.can_delete then
        vim.notify('redline: this comment cannot be deleted')
        return
    end
    if vim.fn.confirm('Delete this GitHub comment?', '&Delete\n&Cancel', 2) ~= 1 then
        return
    end
    require('redline.github').mutate(s.pr, 'delete', { id = c.remote.node_id }, function(result, err)
        if result then
            M.remove(s, c)
        else
            vim.notify('redline: ' .. tostring(err))
        end
    end)
end

function M.reply_at_cursor()
    local ctx, c = context(), M.at_cursor()
    if not ctx or not c then
        vim.notify('redline: no discussion under cursor; try :Review list')
        return
    end
    M.reply(c, ctx.session)
end

function M.reply(c, s)
    local thread = c.remote and c.remote.thread_id or c.pending_thread or c.reply_to
    if s.pr and (not thread or c.viewer_can_reply == false) then
        vim.notify('redline: this thread is not available for replies')
        return
    end
    require('redline.ui.input').open({
        title = c.remote and (' Reply to @' .. c.remote.author .. ' ') or ' Reply to discussion ',
        on_confirm = function(lines)
            local body = table.concat(lines, '\n')
            if vim.trim(body) ~= '' then
                create(s, {
                    path = c.path,
                    side = c.side,
                    line = c.line,
                    start_line = c.start_line,
                    subject_type = c.subject_type,
                    body = body,
                    reply_to = thread,
                    local_thread = not s.pr and (c.local_thread or c.id) or nil,
                    digest = c.digest,
                    state = not s.pr and c.state or nil,
                    is_resolved = c.is_resolved,
                })
            end
        end,
    })
end

function M.resolve_at_cursor(selected)
    local c, s = selected or required(), session.current
    if c and not s.pr then
        local resolved = not c.is_resolved
        for _, item in ipairs(s.comments) do
            if (item.local_thread or item.id) == (c.local_thread or c.id) then
                item.is_resolved = resolved
            end
        end
        change(s, c)
        return
    end
    if not c or not c.remote or not c.remote.thread_id then
        return
    end
    if c.is_resolved and not c.viewer_can_unresolve or not c.is_resolved and not c.viewer_can_resolve then
        vim.notify('redline: GitHub does not allow changing this thread')
        return
    end
    require('redline.github').mutate(
        s.pr,
        c.is_resolved and 'unresolve' or 'resolve',
        { threadId = c.remote.thread_id },
        function(result, err)
            if not result then
                vim.notify('redline: ' .. tostring(err))
                return
            end
            for _, item in ipairs(s.comments) do
                if item.remote and item.remote.thread_id == result.id then
                    item.is_resolved = result.isResolved
                end
            end
            session.redraw(s)
        end
    )
end

function M.ordered(s, predicate)
    local indexes = {}
    for i, e in ipairs(s.files) do
        indexes[e.path] = i
    end
    local list = vim.tbl_filter(function(c)
        return not predicate or predicate(c)
    end, s.comments)
    table.sort(list, function(a, b)
        local ai, bi = indexes[a.path] or math.huge, indexes[b.path] or math.huge
        if ai ~= bi then
            return ai < bi
        end
        if a.path ~= b.path then
            return a.path < b.path
        end
        if (a.line or 0) ~= (b.line or 0) then
            return (a.line or 0) < (b.line or 0)
        end
        if type(a.id) == 'number' and type(b.id) == 'number' then
            return a.id < b.id
        end
        return tostring(a.id) < tostring(b.id)
    end)
    return list
end

local function read_discussion(s, choice)
    local lines, thread = {}, require('redline.ui.threads')
    local same = M.ordered(s, function(c)
        return thread._thread_key(c) == thread._thread_key(choice)
    end)
    table.sort(same, thread._thread_order)
    for _, c in ipairs(same) do
        lines[#lines + 1] = c.remote and '@' .. c.remote.author or 'You'
        vim.list_extend(lines, vim.split(c.body, '\n', { plain = true }))
        lines[#lines + 1] = ''
    end
    require('redline.ui.overview').show(lines, {}, ' Discussion ')
end

function M.goto_comment(c)
    local s = session.current
    if not s then
        return
    end
    if c.is_outdated or c.state == 'outdated' or c.subject_type == 'FILE' then
        local options = { 'Read discussion' }
        if not s.pr or c.viewer_can_reply or c.pending_thread then
            options[2] = 'Reply'
        end
        vim.ui.select(
            options,
            { prompt = c.path .. ':' .. tostring(c.original_line or c.line or 'file') },
            function(choice)
                if choice == 'Reply' then
                    M.reply(c, s)
                elseif choice then
                    read_discussion(s, c)
                end
            end
        )
        return
    end
    for i, e in ipairs(s.files) do
        if e.path == c.path then
            if c.side == 'LEFT' then
                s.mode = 'split'
            end
            session.goto_file(i, function()
                local win = c.side == 'LEFT' and s.layout.left_win or s.layout.right_win
                local _, line = session.display(s, c)
                if
                    win
                    and vim.api.nvim_win_is_valid(win)
                    and vim.api.nvim_get_current_tabpage() == s.layout.tabpage
                then
                    vim.api.nvim_set_current_win(win)
                    if line then
                        pcall(vim.api.nvim_win_set_cursor, win, { line, 0 })
                    end
                end
            end)
            return
        end
    end
    vim.notify('redline: discussion file has left the review')
end

function M.jump(delta)
    local s = session.current
    if not s then
        return
    end
    local list = M.ordered(s)
    if #list == 0 then
        vim.notify('redline: no discussions')
        return
    end
    s.discussion_index = ((s.discussion_index or (delta > 0 and 0 or 1)) - 1 + delta) % #list + 1
    M.goto_comment(list[s.discussion_index])
end

function M.pick()
    local s = session.current
    if not s then
        return
    end
    vim.ui.select(M.ordered(s), {
        prompt = 'Review discussions',
        format_item = function(c)
            local badge = (c.is_outdated or c.state == 'outdated') and '[outdated] '
                or c.is_resolved and '[resolved] '
                or c.kind == 'suggestion' and '[suggestion] '
                or ''
            return ('%s:%s %s%s'):format(c.path, c.line or c.original_line or 'file', badge, c.body:match('[^\n]*'))
        end,
    }, function(choice)
        if choice and not s.closed then
            local options =
                { 'Open', 'Read discussion', 'Reply', 'Edit', 'Delete', choice.is_resolved and 'Reopen' or 'Resolve' }
            vim.ui.select(options, { prompt = choice.path }, function(action)
                if not action or s.closed or session.current ~= s then
                    return
                end
                if action == 'Open' then
                    M.goto_comment(choice)
                elseif action == 'Reply' then
                    M.reply(choice, s)
                elseif action == 'Edit' then
                    M.edit_at_cursor(choice)
                elseif action == 'Delete' then
                    M.delete_at_cursor(choice)
                elseif action == 'Read discussion' then
                    read_discussion(s, choice)
                else
                    M.resolve_at_cursor(choice)
                end
            end)
        end
    end)
end

function M.decorate(s)
    session.redraw(s)
end
M.diff_hunks = coords.hunks
M.remap_line = coords.line

function M.remap(s, done)
    local entries, paths = {}, {}
    for _, e in ipairs(s.files) do
        entries[e.path] = e
    end
    for _, c in ipairs(s.comments) do
        if c.side == 'RIGHT' and not c.remote and c.line and s.head_snapshots[c.path] then
            paths[c.path] = true
        end
    end
    local queue = vim.tbl_keys(paths)
    local function step()
        local path = table.remove(queue)
        if not path then
            if next(paths) then
                require('redline.local_review').persist(s)
            end
            done()
            return
        end
        local function reanchor(head)
            local map = head and coords.hunks(s.head_snapshots[path], head)
            for _, c in ipairs(s.comments) do
                if c.path == path and c.side == 'RIGHT' and c.line and not c.remote and c.state ~= 'outdated' then
                    local a, b
                    if map then
                        a, b = coords.range(map, c.start_line or c.line, c.line)
                    end
                    if a then
                        c.line, c.start_line = b, a ~= b and a or nil
                    else
                        c.state = 'outdated'
                    end
                end
            end
            s.head_snapshots[path] = head
            step()
        end
        if entries[path] then
            s.source.get_content(entries[path], function(_, head)
                reanchor(head)
            end)
        else
            reanchor(nil)
        end
    end
    step()
end

return M
