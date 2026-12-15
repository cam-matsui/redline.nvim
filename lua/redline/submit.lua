local github = require('redline.github')
local sync = require('redline.sync')
local M = {}

local function unsaved(s)
    local native = require('redline.native')
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
        if vim.bo[buf].modified and vim.bo[buf].buftype == '' then
            local path = native.relative(s.root, vim.api.nvim_buf_get_name(buf))
            if path then
                return path
            end
        end
    end
end

local function blocked(s, state)
    local w = s.writer
    return (unsaved(s) and ('Save or undo unsaved changes in ' .. unsaved(s)))
        or require('redline.save').changed(s)
        or sync.fence(w, state)
        or ((w.data.pause or next(w.data.conflicts) or next(w.data.transforms)) and 'Resolve pending changes with :Review status')
        or (w.data.in_flight and 'A GitHub mutation has an uncertain outcome')
        or (next(w.data.saved) and 'A newer save is not synced')
        or w.error
        or (require('redline.reconcile').plan(w.data, state).kind ~= 'NO_ACTION' and 'Drafts changed; run :Review sync')
end

local function fingerprint(state)
    local keys = vim.tbl_keys(state.comments)
    table.sort(keys)
    local fields = { state.review and state.review.id or '', state.review and state.review.body or '' }
    for _, id in ipairs(keys) do
        local c = state.comments[id]
        vim.list_extend(fields, {
            id,
            c.body,
            c.updatedAt or '',
            c.path or '',
            c.startLine or '',
            c.line or '',
            c.subjectType or '',
            c.outdated or false,
            type(c.replyTo) == 'table' and c.replyTo.id or '',
        })
    end
    return vim.fn.sha256(vim.json.encode(fields))
end

local function report(message)
    vim.notify('redline: ' .. tostring(message), vim.log.levels.WARN)
end

local function post(s, state, event, body)
    local w = s.writer
    local generation = w.generation
    local function guard(waited, ready)
        local function changed()
            return s.closed or generation ~= w.generation or unsaved(s) or require('redline.save').changed(s) or w.error
        end
        if changed() then
            return ready(false, 'Review changed; reopen the preview')
        end
        if not waited then
            return ready(true)
        end
        github.pending(s.pr, function(now, err)
            if
                not now
                or changed()
                or sync.fence(w, now)
                or now.viewer.id ~= state.viewer.id
                or fingerprint(now) ~= fingerprint(state)
            then
                return ready(false, err or 'Pending review changed while queued; reopen the preview')
            end
            local fresh, problem = require('redline.journal').current(w.path, w.data.revision)
            ready(fresh == true, problem)
        end)
    end
    local function submit(review)
        w.data.review = review.id
        w.data.viewer = state.viewer.id
        local batch = vim.deepcopy(w.data.wanted)
        w.data.in_flight = { action = 'submit', id = review.id, body = body, event = event, batch = batch }
        if not sync.persist(w) then
            w.busy = false
            return
        end
        github.mutate(
            s.pr,
            'submit',
            { pullRequestReviewId = review.id, event = event, body = body },
            function(result, err, unknown)
                w.busy = false
                if not result or result.state ~= sync.verdict_states[event] or result.id ~= review.id then
                    if not unknown and not result then
                        w.data.in_flight = nil
                        sync.persist(w)
                    end
                    sync.redraw(w, err or 'Submission not confirmed; verify on GitHub', true)
                    return
                end
                if not sync.mark_submitted(w, batch) then
                    return
                end
                sync.redraw(w, 'Review submitted')
                require('redline.session').reload_threads(s)
                if w.generation ~= generation then
                    sync.retry(s)
                end
            end,
            guard
        )
    end
    if state.review then
        submit(state.review)
        return
    end
    w.data.viewer = state.viewer.id
    w.data.in_flight = { action = 'start' }
    if not sync.persist(w) then
        w.busy = false
        return
    end
    github.mutate(
        s.pr,
        'start',
        { pullRequestId = s.pr.node_id, commitOID = s.pr.head_oid },
        function(review, err, unknown)
            if
                not review
                or review.state ~= 'PENDING'
                or type(review.commit) ~= 'table'
                or review.commit.oid ~= s.pr.head_oid
            then
                w.busy = false
                if not unknown and not review then
                    w.data.in_flight = nil
                    sync.persist(w)
                end
                report(err or 'Pending review not confirmed at the reviewed commit')
                return
            end
            if s.closed or generation ~= w.generation or next(w.data.saved) or unsaved(s) then
                w.busy = false
                w.data.review, w.data.in_flight = review.id, nil
                sync.persist(w)
                sync.retry(s)
                report('A file changed; reopen the submission preview')
                return
            end
            state.review = { id = review.id, body = '' }
            submit(review)
        end,
        guard
    )
end

local function decide(s, state, preview_generation)
    local w = s.writer
    local options = { 'COMMENT' }
    if not state.author or state.viewer.login ~= state.author.login then
        vim.list_extend(options, { 'APPROVE', 'REQUEST_CHANGES' })
    end
    vim.ui.select(options, { prompt = 'Review verdict' }, function(event)
        if not event or s.closed then
            return
        end
        local initial = state.review and state.review.body or ''
        require('redline.ui.input').open({
            title = ' Review summary · <C-s> to confirm ',
            initial = vim.split(initial, '\n', { plain = true }),
            on_confirm = function(lines)
                local body = table.concat(lines, '\n')
                if
                    vim.trim(body) == ''
                    and (event == 'REQUEST_CHANGES' or (event == 'COMMENT' and not next(state.comments)))
                then
                    report('Enter a summary for this verdict')
                    return
                end
                if w.busy or w.scheduled or w.generation ~= preview_generation then
                    report('Synchronization changed; reopen the preview')
                    return
                end
                if
                    vim.fn.confirm(
                        ('Publish %s as @%s at %s with %d pending comments?\n%d local-only files excluded.\n\n%s'):format(
                            event,
                            state.viewer.login,
                            s.pr.head_oid:sub(1, 8),
                            vim.tbl_count(state.comments),
                            vim.tbl_count(w.data.blocked),
                            body
                        ),
                        '&Publish\n&Cancel',
                        2
                    ) ~= 1
                then
                    return
                end
                w.busy = true
                require('redline.git').resolve(s.root, 'HEAD', function(oid)
                    if oid ~= s.pr.head_oid then
                        w.busy = false
                        report('Workspace HEAD changed')
                        return
                    end
                    github.pending(s.pr, function(now, err)
                        if not now or s.closed then
                            w.busy = false
                            if err then
                                report(err)
                            end
                            return
                        end
                        local problem = blocked(s, now)
                        if
                            problem
                            or w.generation ~= preview_generation
                            or now.viewer.id ~= state.viewer.id
                            or fingerprint(now) ~= fingerprint(state)
                        then
                            w.busy = false
                            report(problem or 'Pending review changed; reopen the preview')
                            return
                        end
                        post(s, now, event, body)
                    end)
                end)
            end,
        })
    end)
end

function M.start(s)
    if not s or not s.pr then
        return
    end
    if s.writer and s.writer.data.pause then
        report('Resolve the pending conflict with :Review status')
        return
    end
    local path = unsaved(s)
    if path then
        report('Save or undo unsaved changes in ' .. path)
        return
    end
    local changed = require('redline.save').changed(s)
    if changed then
        return report(changed)
    end
    sync.retry(s, function(ok, err)
        if not ok or s.closed then
            if err then
                report(err)
            end
            return
        end
        github.pending(s.pr, function(state, error)
            if not state or s.closed then
                if error then
                    report(error)
                end
                return
            end
            local problem = blocked(s, state)
            if problem then
                report(problem)
                return
            end
            local lines = {
                ('%d pending GitHub comments · %s'):format(vim.tbl_count(state.comments), s.pr.head_oid:sub(1, 8)),
                '',
            }
            local preview_generation = s.writer.generation
            if state.review and state.review.body and state.review.body ~= '' then
                vim.list_extend(lines, vim.split(state.review.body, '\n', { plain = true }))
                lines[#lines + 1] = ''
            end
            local rows = {}
            local ordered = vim.tbl_values(state.comments)
            table.sort(ordered, function(a, b)
                return (a.path or '') .. a.id < (b.path or '') .. b.id
            end)
            for _, c in ipairs(ordered) do
                local first = type(c.startLine) == 'number' and c.startLine .. '–' or ''
                local badge = type(c.replyTo) == 'table' and ' · reply' or ''
                if c.outdated then
                    badge = badge .. ' · outdated'
                end
                local row = #lines + 1
                lines[row] = ('%s:%s%s%s'):format(
                    c.path or 'Review',
                    first,
                    c.line ~= vim.NIL and c.line or 'file',
                    badge
                )
                vim.list_extend(lines, vim.split(c.body, '\n', { plain = true }))
                for i = row, #lines do
                    rows[i] = c
                end
                lines[#lines + 1] = ''
            end
            if next(s.writer.data.blocked) then
                lines[#lines + 1] = 'Local-only changes (not included):'
                for file, reason in pairs(s.writer.data.blocked) do
                    lines[#lines + 1] = file .. ': ' .. reason
                end
            end
            local buf, win =
                require('redline.ui.overview').show(lines, {}, ' Pending review · e Edit · Enter Continue ')
            if win then
                vim.keymap.set('n', 'e', function()
                    local c = rows[vim.api.nvim_win_get_cursor(win)[1]]
                    if not c then
                        return report('Select a pending comment')
                    end
                    local comments = require('redline.comments')
                    local draft, err = comments.pending_edit(s, state, c)
                    if not draft then
                        return report(err)
                    end
                    -- Never leave a stale submission preview open during an
                    -- edit. On success build a new verified preview.
                    vim.api.nvim_win_close(win, false)
                    comments.edit(draft, s, function()
                        if not s.closed and require('redline.session').current == s then
                            M.start(s)
                        end
                    end)
                end, { buffer = buf, desc = 'Edit pending comment' })
                vim.keymap.set('n', '<CR>', function()
                    vim.api.nvim_win_close(win, false)
                    decide(s, state, preview_generation)
                end, { buffer = vim.api.nvim_win_get_buf(win), nowait = true })
            end
        end)
    end)
end

return M
