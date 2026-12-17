local github = require('redline.github')
local sync = require('redline.sync')
local M = {}
local verdicts = {
    COMMENT = 'Submitted review comment on',
    APPROVE = 'Approved',
    REQUEST_CHANGES = 'Requested changes on',
}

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

-- A user may start editing while the publication request is in flight.
local function has_unsaved_tab(s)
    local tab = s.layout.tabpage
    if not tab or not vim.api.nvim_tabpage_is_valid(tab) then
        return false
    end
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
        local buf = vim.api.nvim_win_get_buf(win)
        local opts = vim.bo[buf]
        if opts.modified and (opts.buftype == '' or opts.buftype == 'acwrite') then
            return true
        end
    end
    return false
end

local function blocked(s, state)
    local w = s.writer
    local dirty = unsaved(s)
    return (dirty and ('Save or undo unsaved changes in ' .. dirty))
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
    local last = state.last_submitted
    if last then
        vim.list_extend(fields, { last.id, last.state, last.body or '' })
    end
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

-- Include the viewer's latest verdict in the existing pending-review read.
-- This is never inferred from the overview cache or a count of timeline rows.
local function pending(s, cb)
    github.pending(s.pr, cb, { history = true })
end

local function previous(w, state)
    local last, receipt = state.last_submitted, w.data.last_submission
    -- GitHub can still return the verdict that preceded our last confirmed
    -- write. Prefer the receipt in that case, but honor a newer verdict or
    -- dismissal. The journal is scoped to the pinned revision and viewer.
    if receipt and (not last or last.id == receipt.previous_id) then
        return receipt.state, receipt.digest
    end
    if last and last.viewerDidAuthor and type(last.commit) == 'table' and last.commit.oid == w.pr.head_oid then
        return last.state, sync.summary_digest(last.body)
    end
end

local function duplicate(w, state, event, body)
    if next(state.comments) then
        return -- A follow-up with new pending drafts is a different review.
    end
    local verdict, digest = previous(w, state)
    if verdict == sync.verdict_states[event] and (vim.trim(body) == '' or digest == sync.summary_digest(body)) then
        return 'You already submitted this verdict on this revision. Add new feedback or change the verdict.'
    end
end

local function same_preview(state, now)
    return state.viewer.id == now.viewer.id and fingerprint(state) == fingerprint(now)
end

-- Keep the writer reserved from the first journalled intent through the
-- response, even if the user closes the modal while the request is running.
local function post(s, view, state, event, body)
    local w = s.writer
    local generation = w.generation
    local creating = not state.review
    w.busy, view.sending = true, true
    view.wait('Publishing review…')
    local function finish(problem)
        view.close()
        w.submission = nil
        if problem then
            local pause = w.data.in_flight ~= nil or w.error ~= nil
            sync.finish(w, problem:gsub('[\r\n]', ' '), pause)
            if not pause then
                report(problem)
            end
            return
        end
        local sessions = require('redline.session')
        local keep_open = not s.closed and (unsaved(s) or has_unsaved_tab(s))
        if not keep_open then
            sessions.stop(s)
        end
        sync.finish(w, 'Review submitted')
        for session in pairs(w.sessions) do
            sessions.reload_threads(session)
        end
        local suffix = keep_open and ' · review left open because of unsaved changes' or ''
        vim.notify(('redline: %s PR #%s%s'):format(verdicts[event], s.pr.number, suffix))
    end
    local function persist()
        if sync.persist(w) then
            return true
        end
        finish(w.error)
    end
    local function changed()
        return s.closed
            or not view.valid()
            or generation ~= w.generation
            or unsaved(s)
            or require('redline.save').changed(s)
            or w.error
    end
    local function guard(waited, ready)
        local function check_journal()
            local fresh, problem = require('redline.journal').current(w.path, w.data.revision)
            ready(fresh == true, problem)
        end
        if changed() then
            return ready(false, 'Review changed or closed; reopen the preview')
        end
        -- A just-created pending review has not yet been read by ID. Even
        -- without a queue delay, verify it is still empty before publication.
        if not waited and not (creating and state.review) then
            return check_journal()
        end
        pending(s, function(now, err)
            if not now or changed() or sync.fence(w, now) or not same_preview(state, now) then
                return ready(false, err or 'Pending review changed while queued; reopen the preview')
            end
            check_journal()
        end)
    end
    local function failed(err, certain)
        if certain then
            w.data.in_flight = nil
            if not persist() then
                return
            end
        else
            err = (err or 'Submission not confirmed') .. ' · verify on GitHub or run :Review sync before retrying'
        end
        finish(err or 'Review not submitted')
    end
    local function submit(review)
        w.data.review = review.id
        local batch = vim.deepcopy(w.data.wanted)
        w.data.in_flight = {
            action = 'submit',
            id = review.id,
            previous_id = state.last_submitted and state.last_submitted.id,
            body = body,
            event = event,
            batch = batch,
        }
        if not persist() then
            return
        end
        github.mutate(
            s.pr,
            'submit',
            { pullRequestReviewId = review.id, event = event, body = body },
            function(result, err, unknown)
                if not result or result.state ~= sync.verdict_states[event] or result.id ~= review.id then
                    return failed(err, not result and unknown == false)
                end
                if not sync.mark_submitted(w, batch) then
                    return finish(w.error)
                end
                finish()
            end,
            guard
        )
    end
    w.data.viewer = state.viewer.id
    if state.review then
        return submit(state.review)
    end
    w.data.in_flight = { action = 'start' }
    if not persist() then
        return
    end
    github.mutate(
        s.pr,
        'start',
        { pullRequestId = s.pr.node_id, commitOID = s.pr.head_oid },
        function(review, err, unknown)
            if
                not review
                or not review.id
                or review.viewerDidAuthor == false
                or review.state ~= 'PENDING'
                or type(review.commit) ~= 'table'
                or review.commit.oid ~= s.pr.head_oid
            then
                return failed(
                    err or 'Pending review not confirmed at the reviewed commit',
                    not review and unknown == false
                )
            end
            if changed() then
                w.data.review = review.id
                return failed('Review changed or closed; the new review is still pending', true)
            end
            state.review = review
            submit(review)
        end,
        guard
    )
end

function M.start(s)
    if not s or not s.pr or s.closed then
        return
    end
    if s.writer and s.writer.data.pause then
        return report('Resolve the pending conflict with :Review status')
    end
    local path = unsaved(s)
    if path then
        return report('Save or undo unsaved changes in ' .. path)
    end
    local changed = require('redline.save').changed(s)
    if changed then
        return report(changed)
    end
    local w = s.writer or sync.attach(s)
    local active = w.submission
    if active and (active.sending or active.valid()) then
        if active.valid() and vim.api.nvim_win_get_tabpage(active.win) == vim.api.nvim_get_current_tabpage() then
            vim.api.nvim_set_current_win(active.win)
        else
            report('Review submission already in progress')
        end
        return
    end
    local view = require('redline.ui.submission').open(s)
    w.submission = view
    local generation
    local function current()
        return w.submission == view and not s.closed and view.valid()
    end
    function view.on_close()
        if not view.sending and w.submission == view then
            w.submission = nil
        end
    end
    local function stop(message)
        if view.state then
            -- Keep the composed summary visible for copying after a stale read.
            view.wait(message:gsub('[\r\n]', ' '))
        else
            view.close()
        end
        report(message)
    end
    local function load()
        local intent = w.data.in_flight
        local recovering = intent and intent.action == 'submit'
        sync.retry(s, function(ok, err)
            if not current() then
                return
            end
            if not ok then
                return stop(err or 'Draft synchronization failed')
            end
            if recovering then
                -- Reconciliation confirmed the exact previous submission.
                -- This invocation is recovery, not permission for another one.
                if w.data.last_submission and w.data.last_submission.id == intent.id then
                    return stop('Previous review already submitted; no second review sent')
                end
                return stop('Previous submission not confirmed; inspect it on GitHub')
            end
            pending(s, function(state, problem)
                if not current() then
                    return
                end
                local issue = state and blocked(s, state)
                if not state or issue then
                    return stop(problem or issue or 'Cannot load the pending review')
                end
                local old = view.state
                if
                    old
                    and (
                        old.viewer.id ~= state.viewer.id
                        or not state.review
                        or state.review.id ~= old.review.id
                        or state.review.body ~= old.review.body
                    )
                then
                    return stop('Review or summary changed on GitHub; reopen the preview')
                end
                generation = w.generation
                view.show(state, previous(w, state))
            end)
        end)
    end
    local function outdated()
        return w.busy or w.scheduled or generation ~= w.generation
    end
    function view.on_edit(c, compose)
        if outdated() then
            return stop('Synchronization changed; reopen the preview')
        end
        local comments = require('redline.comments')
        local draft, err = comments.pending_edit(s, view.state, c)
        if not draft then
            return report(err)
        end
        comments.edit(draft, s, function(ok)
            if current() then
                if ok == false then
                    return stop('Draft edit not confirmed; inspect GitHub and reopen the preview')
                end
                load()
            end
        end, function(input)
            local apply = input.on_confirm
            input.on_confirm = function(text)
                if not current() or outdated() then
                    return stop('Synchronization changed; reopen the preview')
                end
                if not draft.generated and vim.trim(table.concat(text, '\n')) == '' then
                    return report('A comment cannot be empty')
                end
                view.wait('Updating pending comment…')
                apply(text)
            end
            compose(input)
        end)
    end
    function view.on_publish(event, body)
        local state = view.state
        if vim.trim(body) == '' and (event == 'REQUEST_CHANGES' or event == 'COMMENT' and not next(state.comments)) then
            return report('Enter a summary for this verdict')
        end
        if outdated() then
            return stop('Synchronization changed; reopen the preview')
        end
        local repeat_review = duplicate(w, state, event, body)
        if repeat_review then
            return report(repeat_review)
        end
        view.wait('Verifying review before publication…')
        require('redline.git').resolve(s.root, 'HEAD', function(oid)
            if not current() then
                return
            end
            if oid ~= s.pr.head_oid then
                return stop('Workspace HEAD changed')
            end
            pending(s, function(now, err)
                if not current() then
                    return
                end
                local problem = now and (blocked(s, now) or duplicate(w, now, event, body))
                if not now or problem or outdated() or not same_preview(state, now) then
                    return stop(err or problem or 'Pending review changed; reopen the preview')
                end
                post(s, view, now, event, body)
            end)
        end)
    end
    load()
end

return M
