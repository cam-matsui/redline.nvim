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
    end
    s.comments[#s.comments + 1] = c
    change(s, c)
end

local function canonical(ctx, first, last, file)
    local s = ctx.session
    if not s.pr then
        return first, last, true
    end
    local shown = ctx.shown
    if not shown or shown.entry.path ~= ctx.path or not shown.entry.verified then
        vim.notify('redline: file does not have a verified PR anchor')
        return
    end
    if file then
        return nil, nil, true
    end
    if ctx.side == 'RIGHT' then
        first, last = coords.range(coords.projection(shown, ctx.buf), first, last, true)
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
    local line = vim.api.nvim_win_get_cursor(ctx.win)[1]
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
    local draft = {
        path = ctx.path,
        side = ctx.side,
        line = not file and b or nil,
        start_line = not file and a ~= b and a or nil,
        start_side = not file and a ~= b and ctx.side or nil,
        subject_type = file and 'FILE' or 'LINE',
        kind = suggestion and 'suggestion' or 'comment',
    }
    if not ctx.session.pr then
        require('redline.local_review').anchor(draft, ctx.buf)
    end
    require('redline.ui.input').open({
        title = title,
        initial = seed,
        cursor = seed and { 2, 0 },
        anchor = not file and { win = ctx.win, buf = ctx.buf, line = first, last = last } or nil,
        on_confirm = function(lines)
            local body = table.concat(lines, '\n')
            if vim.trim(body) == '' then
                return
            end
            draft.body = body
            create(ctx.session, draft)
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

local function under_cursor(ctx)
    local line = vim.api.nvim_win_get_cursor(ctx.win)[1]
    return vim.tbl_filter(function(c)
        if c.path ~= ctx.path or c.side ~= ctx.side then
            return false
        end
        local a, b = session.display(ctx.session, c, ctx.shown, ctx.buf)
        return a and b and line >= a and line <= b
    end, ctx.session.comments)
end

function M.at_cursor()
    local ctx = context()
    if not ctx then
        return
    end
    local found = under_cursor(ctx)
    for _, c in ipairs(found) do
        if not c.remote and not c.reply_to then
            return c
        end
    end
    return found[1]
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

function M.can_edit(c)
    return not c.remote or c.remote.can_update == true
end

local function label(c)
    local names = { draft = 'local draft', pending = 'pending', submitted = 'published', outdated = 'outdated' }
    local kind = c.generated and ' · generated suggestion'
        or (c.reply_to or (c.remote and c.remote.in_reply_to)) and ' · reply'
        or ''
    return ('%s · %s%s'):format(
        c.remote and '@' .. (c.remote.author or '?') or 'You',
        names[c.state] or 'comment',
        kind
    )
end

local function discussion_anchor(s, c)
    local win = vim.api.nvim_get_current_win()
    local ctx = session.context(s, win)
    if ctx and ctx.path == c.path and ctx.side == c.side then
        local first, last = session.display(s, c, ctx.shown, ctx.buf)
        if first then
            return { win = win, buf = ctx.buf, line = first, last = last, decorations = true }
        end
    end
end

-- Read the exact ID after taking the mutation queue slot. GitHub has no
-- comment compare-and-swap: a lost response is never grounds to retry.
local function update_remote(s, c, body, done)
    local github = require('redline.github')
    local r = c.remote
    local expected = c.state == 'pending' and 'PENDING' or 'SUBMITTED'
    github.mutate(
        s.pr,
        'update',
        { pullRequestReviewCommentId = r.node_id, body = body },
        function(result, err, unknown)
            if not result or result.id ~= r.node_id or result.body ~= body or result.state ~= expected then
                session.reload_threads(s)
                if done then
                    done(false)
                end
                return vim.notify(
                    'redline: '
                        .. (err or 'Comment edit not confirmed')
                        .. (unknown and ' · verify on GitHub before retrying' or ''),
                    vim.log.levels.WARN
                )
            end
            if not s.closed then
                for _, live in ipairs(s.comments) do
                    if live.remote and live.remote.node_id == r.node_id and live.body == c.body then
                        live.body, live.remote.updated_at = body, result.updatedAt
                    end
                end
                session.redraw(s)
                session.reload_threads(s)
                if done then
                    done()
                end
            end
        end,
        function(_, ready)
            if s.closed then
                return ready(false, 'Review closed; edit not sent')
            end
            github.comment(s.pr, r.node_id, function(now, err)
                if s.closed then
                    return ready(false, 'Review closed; edit not sent')
                end
                for _, owned in pairs(s.writer and s.writer.data.owned or {}) do
                    if owned.id == r.node_id then
                        return ready(false, 'Draft ownership changed; reopen the comment')
                    end
                end
                if not now then
                    return ready(false, err or 'Comment unavailable')
                end
                if
                    now.viewerCanUpdate ~= true
                    or now.id ~= r.node_id
                    or type(now.pullRequest) ~= 'table'
                    or now.pullRequest.id ~= s.pr.node_id
                then
                    return ready(false, 'GitHub no longer allows editing this comment')
                end
                if
                    now.body ~= c.body
                    or (r.updated_at and now.updatedAt ~= r.updated_at)
                    or now.state ~= expected
                    or (
                        r.review_id
                        and (type(now.pullRequestReview) ~= 'table' or now.pullRequestReview.id ~= r.review_id)
                    )
                then
                    return ready(false, 'Comment changed on GitHub; edit not sent. Refresh and reopen the comment.')
                end
                ready(true)
            end)
        end
    )
end

function M.edit(c, s, done, compose)
    if s.closed or not M.can_edit(c) then
        vim.notify('redline: this comment cannot be edited')
        return
    end
    local snapshot = vim.deepcopy(c)
    local starting = c.generated and (c.prose or '') or c.body
    local title = c.generated and ' Edit explanation (code comes from file) '
        or c.state == 'pending' and ' Edit pending comment (not published) '
        or c.remote and ' Edit published comment on GitHub '
        or ' Edit local comment '
    local open = compose or require('redline.ui.input').open
    open({
        title = title,
        initial = vim.split(starting, '\n', { plain = true }),
        anchor = not compose and discussion_anchor(s, snapshot) or nil,
        on_confirm = function(lines)
            if s.closed then
                return
            end
            local body = table.concat(lines, '\n')
            if body == starting then
                if done then
                    done()
                end
                return
            end
            if not c.generated and vim.trim(body) == '' then
                return vim.notify('redline: a comment cannot be empty; use Delete instead')
            end
            if c.remote then
                update_remote(s, snapshot, body, done)
            elseif s.pr then
                require('redline.sync').edit(s, snapshot, body, done)
            elseif vim.list_contains(s.comments, c) and c.body == snapshot.body then
                c.body = body
                change(s, c)
                if done then
                    done()
                end
            else
                vim.notify('redline: local comment changed; reopen it before editing')
            end
        end,
    })
end

function M.edit_at_cursor(selected)
    local s = session.current
    if not s then
        return
    end
    if selected then
        return M.edit(selected, s)
    end
    local ctx = context()
    if not ctx then
        return
    end
    local candidates = vim.tbl_filter(M.can_edit, under_cursor(ctx))
    if #candidates == 1 then
        return M.edit(candidates[1], s)
    end
    if #candidates == 0 then
        return vim.notify('redline: no editable comment here; try :Review list')
    end
    vim.ui.select(candidates, {
        prompt = 'Edit review comment',
        format_item = function(c)
            return label(c) .. ': ' .. (c.prose or c.body):match('[^\n]*')
        end,
    }, function(c)
        if c and session.current == s then
            M.edit(c, s)
        end
    end)
end

-- Use the IDs from the submission preview. A Redline-owned draft must
-- stay in the journal's update path, including generated explanations.
function M.pending_edit(s, state, c)
    if c.viewerCanUpdate ~= true or c.state ~= 'PENDING' then
        return nil, 'This draft cannot be edited'
    end
    local data = s.writer.data
    for key, owned in pairs(data.owned) do
        if owned.id == c.id then
            local draft = data.wanted[key]
            if not draft or draft.body ~= c.body or (owned.updated and owned.updated ~= c.updatedAt) then
                return nil, 'Draft changed; run :Review sync or inspect :Review status'
            end
            local result = vim.deepcopy(draft)
            result.sync_key, result.remote_id, result.state = key, c.id, 'pending'
            return result
        end
    end
    return {
        body = c.body,
        state = 'pending',
        remote = {
            node_id = c.id,
            can_update = true,
            review_id = state.review and state.review.id,
            updated_at = c.updatedAt,
            author = type(c.author) == 'table' and c.author.login or state.viewer.login,
        },
    }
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
        anchor = discussion_anchor(s, c),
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
    local lines, rows, thread = {}, {}, require('redline.ui.threads')
    local same = M.ordered(s, function(c)
        return thread._thread_key(c) == thread._thread_key(choice)
    end)
    table.sort(same, thread._thread_order)
    for _, c in ipairs(same) do
        local first = #lines + 1
        lines[first] = label(c)
        vim.list_extend(lines, vim.split(c.body, '\n', { plain = true }))
        for i = first, #lines do
            rows[i] = c
        end
        lines[#lines + 1] = ''
    end
    local buf, win = require('redline.ui.overview').show(lines, {}, ' Discussion · e Edit · q Close ')
    vim.keymap.set('n', 'e', function()
        local c = rows[vim.api.nvim_win_get_cursor(win)[1]]
        if not c or not M.can_edit(c) then
            return vim.notify('redline: select an editable comment')
        end
        vim.api.nvim_win_close(win, false)
        M.edit(c, s)
    end, { buffer = buf, desc = 'Edit selected comment' })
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
            local left = c.side == 'LEFT'
            session.goto_file(i, function(p, focus)
                local l = s.layout
                local win = p.win
                if left then
                    if l.pair_pane ~= p or not l.left_win then
                        return vim.notify('redline: Original is not available; try reading the discussion')
                    end
                    win = l.left_win
                end
                local ctx = session.context(s, win)
                if ctx then
                    local _, line = session.display(s, c, ctx.shown, ctx.buf)
                    if focus then
                        vim.api.nvim_set_current_win(win)
                    end
                    if line then
                        pcall(vim.api.nvim_win_set_cursor, win, { line, 0 })
                    end
                end
            end, s, { mode = left and 'split' or nil })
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
            return ('%s:%s %s%s: %s'):format(
                c.path,
                c.line or c.original_line or 'file',
                badge,
                label(c),
                c.body:match('[^\n]*')
            )
        end,
    }, function(choice)
        if choice and not s.closed then
            local options = { 'Open', 'Read discussion', 'Reply' }
            if M.can_edit(choice) then
                options[#options + 1] = 'Edit'
            end
            if not choice.remote or choice.remote.can_delete then
                options[#options + 1] = 'Delete'
            end
            options[#options + 1] = choice.is_resolved and 'Reopen' or 'Resolve'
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

function M.remap(s, done, current)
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
        if s.closed or (current and not current()) then
            return
        end
        local path = table.remove(queue)
        if not path then
            if next(paths) then
                require('redline.local_review').persist(s)
            end
            done()
            return
        end
        local function reanchor(head)
            if s.closed or (current and not current()) then
                return
            end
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
