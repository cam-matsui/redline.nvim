local github = require('redline.github')
local journal = require('redline.journal')
local planner = require('redline.reconcile')
local recovery = require('redline.recovery')
local M = {
    writers = {},
    verdict_states = { COMMENT = 'COMMENTED', APPROVE = 'APPROVED', REQUEST_CHANGES = 'CHANGES_REQUESTED' },
}

local function same_commit(review, oid)
    return review
        and review.id
        and review.viewerDidAuthor ~= false
        and review.state == 'PENDING'
        and type(review.commit) == 'table'
        and review.commit.oid == oid
end

local function redraw(w, text, error)
    w.status = text
    for s in pairs(w.sessions) do
        if s.closed then
            w.sessions[s] = nil
        else
            local owned_ids = {}
            for _, remote in pairs(w.data.owned) do
                owned_ids[remote.id] = true
            end
            local comments = vim.tbl_filter(function(c)
                return not c.sync_key and not (c.remote and owned_ids[c.remote.node_id])
            end, s.comments)
            for key, p in pairs(w.data.wanted) do
                local c = vim.deepcopy(p)
                local owned = w.data.owned[key]
                c.sync_key, c.id = key, key
                c.remote_id = owned and owned.id
                c.pending_thread = owned and owned.thread_id
                c.state = owned and owned.body == c.body and 'pending' or 'draft'
                comments[#comments + 1] = c
            end
            s.comments, s.sync_status = comments, text
            require('redline.session').redraw(s)
        end
    end
    if error then
        vim.notify('redline: ' .. text, vim.log.levels.WARN)
    end
end

local function persist(w)
    if w.invalid then
        w.error = w.invalid
        return false
    end
    local ok, err = journal.write(w.path, w.data)
    if not ok then
        w.error = 'Cannot persist pending review: ' .. tostring(err)
        redraw(w, w.error, true)
    end
    return ok
end

function M.attach(s)
    local path = journal.path(s.pr)
    local key = (s.pr.host or 'github.com') .. '/' .. s.pr.node_id
    local w = M.writers[path]
    if not w then
        local data, err = journal.read(path)
        if data then
            for _, k in ipairs({ 'wanted', 'owned', 'saved', 'blocked', 'submitted' }) do
                if type(data[k]) ~= 'table' then
                    data, err = nil, 'Incomplete pending journal; inspect before continuing: ' .. path
                    break
                end
            end
        end
        local receipt = data and data.last_submission
        if
            receipt ~= nil
            and (
                type(receipt) ~= 'table'
                or type(receipt.id) ~= 'string'
                or type(receipt.state) ~= 'string'
                or type(receipt.digest) ~= 'string'
            )
        then
            data, err = nil, 'Invalid submission receipt; inspect before continuing: ' .. path
        end
        w = {
            data = data or { version = 1, wanted = {}, owned = {}, saved = {}, blocked = {}, submitted = {} },
            pr = s.pr,
            path = path,
            key = key,
            sessions = {},
            error = err,
            invalid = err,
            generation = 0,
        }
        w.data.fingerprints = w.data.fingerprints or {}
        w.data.approved_removals = w.data.approved_removals or {}
        w.data.dismissed = w.data.dismissed or {}
        w.data.transforms = w.data.transforms or {}
        w.data.conflicts = w.data.conflicts or {}
        if w.data.pause then
            w.error = w.data.pause.reason
        end
        M.writers[path] = w
    end
    w.sessions[s] = true
    s.writer = w
    if w.error then
        redraw(w, w.error, true)
    elseif next(w.data.wanted) then
        redraw(w, 'Restored pending drafts')
    end
    return w
end

local function writer(s)
    return s.writer or M.attach(s)
end

local locks = {}
local schedule, apply_saved
local function finish(w, text, err)
    w.busy = false
    if locks[w.key] == w then
        locks[w.key] = nil
    end
    w.error = err and text or nil
    redraw(w, text, err)
    if w.after then
        local callbacks = w.after
        w.after = nil
        for _, cb in ipairs(callbacks) do
            cb(not err, text)
        end
    end
    if not err and w.dirty then
        schedule(w)
    end
end

function M.fence(w, state)
    if state.head_oid ~= w.pr.head_oid or state.base_oid ~= w.pr.base_oid then
        return 'PR advanced · sync paused (use :Review latest)'
    end
    if state.state ~= 'OPEN' then
        return 'PR is no longer open · sync paused'
    end
    if
        (w.data.viewer and state.viewer.id ~= w.data.viewer)
        or (state.last_submitted and state.last_submitted.viewerDidAuthor == false)
    then
        return 'GitHub account changed · sync paused'
    end
    if state.review and w.data.last_submission and state.review.id == w.data.last_submission.id then
        return 'This review was already submitted · refresh GitHub before continuing'
    end
    if state.review and not same_commit(state.review, w.pr.head_oid) then
        return 'Existing pending review targets a different revision'
    end
    if w.data.review and (not state.review or state.review.id ~= w.data.review) then
        return 'The pending review was changed, submitted or discarded outside Redline'
    end
end

local function same_op(data, state, operation)
    local remote = operation.id and state.comments[operation.id]
    if operation.action == 'delete' and not remote then
        local known = data.owned[operation.key]
        return known and known.id == operation.id
    end
    if operation.action == 'update' and remote and remote.body == operation.body then
        local expected = vim.deepcopy(data.owned[operation.key])
        if expected and expected.id == operation.id then
            expected.body, expected.updated = operation.body, nil
            if planner.matches(operation.key, expected, state) then
                return remote
            end
        end
    end
    return nil
end

function M.next_action(data, state)
    local op = planner.plan(data, state)
    if op.kind == 'CONFLICT' then
        return nil, op.reason, op
    end
    if op.kind ~= 'NO_ACTION' then
        return op
    end
end

local function acknowledge(w, op, value)
    if op.action == 'delete' then
        -- A mutation response alone is not proof that the pending comment
        -- disappeared. Keep the intent and ownership until the next read.
        if value ~= true then
            return value.id == op.id
        end
        w.data.owned[op.key], w.data.approved_removals[op.key] = nil, nil
    elseif op.action == 'start' then
        if not same_commit(value, w.pr.head_oid) then
            return false
        end
        w.data.review = value.id
    else
        if
            not value.id
            or (op.action == 'update' and value.id ~= op.id)
            or value.body ~= op.body
            or type(value.author) ~= 'table'
            or value.author.login ~= op.viewer_login
            or value.state ~= 'PENDING'
            or type(value.pullRequestReview) ~= 'table'
            or value.pullRequestReview.id ~= w.data.review
        then
            return false
        end
        local p = op.proposal or w.data.wanted[op.key]
        local old = w.data.owned[op.key]
        w.data.owned[op.key] = {
            id = value.id,
            body = op.body,
            path = p.path,
            start_line = p.start_line,
            line = p.line,
            generated = p.generated,
            updated = value.updatedAt,
            thread_id = value.thread_id or (old and old.thread_id) or p.reply_to,
        }
    end
    w.data.in_flight = nil
    return persist(w)
end

local function uncertain(w, state, cb)
    local op = w.data.in_flight
    if not op then
        cb(true)
        return
    end
    if op.action == 'submit' then
        cb(nil, 'Submission outcome is unknown; verify on GitHub before retrying')
        return
    end
    if op.action == 'start' and state.review and same_commit(state.review, w.pr.head_oid) then
        cb(acknowledge(w, op, state.review))
        return
    end
    -- Journals predating the login field are still fenced by the viewer node ID.
    op.viewer_login = op.viewer_login or state.viewer.login
    local matched = same_op(w.data, state, op)
    if matched then
        if type(matched) == 'table' then
            matched.pullRequestReview = { id = w.data.review }
        end
        cb(acknowledge(w, op, matched))
        return
    end
    if op.action ~= 'create' and op.action ~= 'reply' then
        cb(nil, 'Mutation outcome is unknown; verify on GitHub before retrying')
        return
    end
    github.threads(w.pr, function(threads, err)
        if not threads then
            cb(nil, err)
            return
        end
        local p, candidates = op.proposal, {}
        for _, c in ipairs(threads) do
            local r = c.remote
            if
                r
                and state.comments[r.node_id]
                and state.comments[r.node_id].state == 'PENDING'
                and state.comments[r.node_id].body == op.body
                and not op.previous[r.node_id]
                and r.review_id == w.data.review
                and r.author == state.viewer.login
                and c.body == op.body
                and (
                    op.action == 'reply' and r.thread_id == p.reply_to
                    or op.action == 'create'
                        and c.path == p.path
                        and c.subject_type == p.subject_type
                        and (p.subject_type == 'FILE' or planner.anchor(c) == planner.anchor(p))
                )
            then
                candidates[#candidates + 1] = c
            end
        end
        if #candidates ~= 1 then
            cb(nil, 'Could not uniquely reconcile the pending write; no mutation retried')
            return
        end
        local r = candidates[1].remote
        local remote = state.comments[r.node_id]
        remote.pullRequestReview, remote.thread_id = { id = w.data.review }, r.thread_id
        cb(acknowledge(w, op, remote))
    end)
end

local function input_for(w, op, state)
    local input = {}
    if op.action == 'start' then
        input.pullRequestId, input.commitOID = w.pr.node_id, w.pr.head_oid
    elseif op.action == 'update' then
        input.pullRequestReviewCommentId, input.body = op.id, op.body
    elseif op.action == 'delete' then
        input.id = op.id
    elseif op.action == 'reply' then
        input.pullRequestReviewId, input.pullRequestReviewThreadId, input.body =
            state.review.id, op.proposal.reply_to, op.body
    else
        local p = op.proposal
        input.pullRequestReviewId, input.body, input.path, input.subjectType =
            state.review.id, op.body, p.path, p.subject_type or 'LINE'
        if input.subjectType == 'LINE' then
            input.line, input.side = p.line, p.side
            if p.start_line and p.start_line ~= p.line then
                input.startLine, input.startSide = p.start_line, p.start_side or p.side
            end
        end
    end
    input.clientMutationId = tostring(vim.uv.hrtime())
    return input
end

-- The global queue may wait behind another PR or a rate limit. Never use a
-- stale read to delete or overwrite a draft after taking that queue slot.
local function dispatch_guard(w, generation, op)
    return function(waited, ready)
        if generation ~= w.generation then
            return ready(false)
        end
        if not waited then
            return ready(true)
        end
        github.pending(w.pr, function(state, err)
            if not state then
                return ready(false, err or 'Cannot verify pending review')
            end
            local fence = M.fence(w, state)
            if fence then
                return ready(false, fence)
            end
            if generation ~= w.generation then
                return ready(false)
            end
            local fresh, problem = journal.current(w.path, w.data.revision)
            if not fresh then
                return ready(false, problem)
            end
            if op.action == 'start' then
                return ready(not state.review)
            end
            local current = planner.plan(w.data, state)
            if current.kind == 'CONFLICT' then
                return ready(false)
            end
            if
                current.action ~= op.action
                or current.key ~= op.key
                or current.id ~= op.id
                or current.body ~= op.body
            then
                return ready(false)
            end
            if op.action == 'create' or op.action == 'reply' then
                if vim.tbl_count(state.comments) ~= vim.tbl_count(op.previous) then
                    return ready(false)
                end
                for id in pairs(state.comments) do
                    if not op.previous[id] then
                        return ready(false)
                    end
                end
            end
            ready(true)
        end)
    end
end

local function reconcile(w)
    w.dirty = false
    if next(w.data.saved) then
        apply_saved(w, function()
            if not persist(w) then
                finish(w, w.error, true)
                return
            end
            reconcile(w)
        end)
        return
    end
    local generation = w.generation
    github.pending(w.pr, function(state, err)
        if not state then
            finish(w, err or 'GitHub unavailable · drafts saved locally', true)
            return
        end
        local pending = w.data.in_flight
        if pending and pending.action == 'submit' and w.data.viewer == state.viewer.id and not state.review then
            -- A lost submit response is never grounds to submit again. Inspect
            -- exactly that review, not the most recent review on the PR.
            github.review(w.pr, pending.id, function(review, problem)
                if
                    not review
                    or not review.viewerDidAuthor
                    or review.id ~= pending.id
                    or type(review.pullRequest) ~= 'table'
                    or review.pullRequest.id ~= w.pr.node_id
                    or type(review.commit) ~= 'table'
                    or review.commit.oid ~= w.pr.head_oid
                    or review.body ~= pending.body
                    or review.state ~= M.verdict_states[pending.event]
                then
                    return finish(w, problem or 'Unconfirmed submission; inspect GitHub before proceeding', true)
                end
                if not M.mark_submitted(w, pending.batch) then
                    return finish(w, w.error, true)
                end
                for s in pairs(w.sessions) do
                    require('redline.session').reload_threads(s)
                end
                reconcile(w)
            end)
            return
        end
        local fence = M.fence(w, state)
        if fence then
            finish(w, fence, true)
            return
        end
        w.data.viewer = state.viewer.id
        if state.review then
            w.data.review = state.review.id
        end
        uncertain(w, state, function(resolved, conflict)
            if not resolved then
                finish(w, conflict or 'Unacknowledged pending mutation', true)
                return
            end
            -- A save during discovery supersedes any unwritten draft version.
            if w.generation ~= generation or w.dirty then
                reconcile(w)
                return
            end
            -- The remote snapshot already reflects the recovered operation.
            local op, planning_err, problem = M.next_action(w.data, state)
            if planning_err then
                w.data.pause = recovery.describe(w.data, state, problem)
                if not persist(w) then
                    return finish(w, w.error, true)
                end
                finish(w, planning_err .. ' · :Review status', true)
                return
            end
            w.data.pause = nil
            if not op then
                w.data.transforms = {}
                if not persist(w) then
                    finish(w, w.error, true)
                    return
                end
                finish(
                    w,
                    next(w.data.blocked) and 'Local edits could not be synced · :Review status' or 'Drafts synced'
                )
                return
            end
            if not state.review then
                op = { action = 'start' }
            end
            op.viewer_login = state.viewer.login
            op.previous = {}
            if op.action == 'create' or op.action == 'reply' then
                for id in pairs(state.comments) do
                    op.previous[id] = true
                end
            end
            local input = input_for(w, op, state)
            w.data.in_flight = op
            if not persist(w) then
                finish(w, w.error, true)
                return
            end
            github.mutate(w.pr, op.action, input, function(result, mutation_error, unknown, cancelled)
                if cancelled and not mutation_error then
                    w.data.in_flight = nil
                    if not persist(w) then
                        return finish(w, w.error, true)
                    end
                    return reconcile(w)
                end
                if not result then
                    if not unknown then
                        w.data.in_flight = nil
                        persist(w)
                    end
                    finish(w, mutation_error or 'Could not sync pending draft', true)
                    return
                end
                if not acknowledge(w, op, result) then
                    finish(w, w.error or 'GitHub did not confirm a pending mutation', true)
                    return
                end
                -- The next pass reads the remote review, picking up any newer
                -- save or external edit before issuing another mutation.
                -- github_queue owns the delay between remote writes.
                vim.schedule(function()
                    reconcile(w)
                end)
            end, dispatch_guard(w, generation, op))
        end)
    end)
end

apply_saved = function(w, cb)
    local paths = vim.tbl_keys(w.data.saved)
    table.sort(paths)
    local function step(i)
        local path = paths[i]
        if not path then
            cb()
            return
        end
        local save = w.data.saved[path]
        if not save then
            step(i + 1)
            return
        end
        local function compiled(proposals, issues)
            if w.data.saved[path] ~= save then
                step(i + 1)
                return
            end
            if not proposals or #issues > 0 then
                w.data.blocked[path] = proposals and issues[1].reason or tostring(issues)
            else
                w.data.blocked[path] = nil
            end
            for key in pairs(w.data.approved_removals) do
                local owned = w.data.owned[key]
                if not owned or owned.path == path then
                    w.data.approved_removals[key] = nil
                end
            end
            local wanted, moves, problem = planner.project(w.data, path, proposals, w.data.blocked[path])
            if problem then
                w.data.conflicts[path] = { reason = problem, proposed = wanted, moves = moves }
            else
                recovery.replace(w.data, path, wanted, moves)
            end
            w.data.saved[path] = nil
            step(i + 1)
        end
        if save.bytes then
            require('redline.save').compile(w.pr, path, save.bytes, compiled)
        else
            compiled(nil, save.error)
        end
    end
    step(1)
end

schedule = function(w)
    if w.busy or w.scheduled or w.error then
        return
    end
    w.scheduled = true
    vim.defer_fn(function()
        w.scheduled = false
        if w.busy or w.error then
            return
        end
        if locks[w.key] then
            schedule(w)
            return
        end
        locks[w.key], w.busy = w, true
        redraw(w, 'Syncing pending review')
        local function apply()
            w.dirty = false
            apply_saved(w, function()
                if next(w.data.saved) then
                    apply()
                    return
                end
                if not persist(w) then
                    finish(w, w.error, true)
                    return
                end
                if
                    not (
                        next(w.data.wanted)
                        or next(w.data.owned)
                        or next(w.data.conflicts)
                        or w.data.pause
                        or w.data.in_flight
                    )
                then
                    finish(
                        w,
                        next(w.data.blocked) and 'Local edits could not be synced · :Review status'
                            or 'No changes to sync'
                    )
                    return
                end
                reconcile(w)
            end)
        end
        require('redline.git').resolve(w.pr.workspace, 'HEAD', function(oid)
            if oid ~= w.pr.head_oid then
                finish(w, 'Workspace HEAD changed · sync paused', true)
                return
            end
            apply()
        end)
    end, 90)
end

function M.capture(s, path, bytes, err)
    local w = writer(s)
    w.generation = w.generation + 1
    w.data.saved[path] = { bytes = bytes, error = err or 'Cannot read saved file', generation = w.generation }
    w.data.fingerprints[path] = bytes and vim.fn.sha256(bytes) or nil
    w.dirty = true
    if persist(w) then
        schedule(w)
    end
end

function M.manual(s, c)
    local w = writer(s)
    w.generation = w.generation + 1
    c.sync_key = c.sync_key or ('manual:' .. tostring(vim.uv.hrtime()))
    w.data.wanted[c.sync_key] = vim.deepcopy(c)
    w.data.wanted[c.sync_key].subject_type = c.subject_type or 'LINE'
    w.dirty = true
    if persist(w) then
        schedule(w)
    end
end

function M.edit(s, c, body, done)
    local w = writer(s)
    local key = c.sync_key
    local current = key and w.data.wanted[key]
    local owned = key and w.data.owned[key]
    if not current or current.body ~= c.body or (c.remote_id and (not owned or owned.id ~= c.remote_id)) then
        if done then
            done(false)
        end
        return vim.notify('redline: local draft changed; reopen the comment', vim.log.levels.WARN)
    end
    if current.generated then
        M.explain(s, c, body)
    else
        local draft = vim.deepcopy(current)
        draft.body, draft.sync_key = body, key
        M.manual(s, draft)
    end
    if done and w.error then
        done(false)
    elseif done then
        w.after = w.after or {}
        w.after[#w.after + 1] = function(ok)
            if not s.closed then
                done(ok)
            end
        end
    end
end

function M.explain(s, c, body)
    local w = writer(s)
    local p = c.sync_key and w.data.wanted[c.sync_key]
    if not p then
        return
    end
    p.prose = vim.trim(body) ~= '' and body or nil
    p.body = (p.prose and (p.prose .. '\n\n') or '') .. require('redline.suggestions').body(p.replacement)
    w.generation = w.generation + 1
    w.dirty = true
    if persist(w) then
        schedule(w)
    end
end

function M.remove(s, c)
    local w = writer(s)
    if not c.sync_key then
        return
    end
    w.generation = w.generation + 1
    w.data.wanted[c.sync_key] = nil
    w.dirty = true
    if persist(w) then
        schedule(w)
    end
end

function M.retry(s, cb)
    local w = writer(s)
    if cb then
        w.after = w.after or {}
        table.insert(w.after, cb)
    end
    w.error = nil
    schedule(w)
end

function M.refresh(s, cb)
    local w = writer(s)
    github.pending(s.pr, function(state, err)
        if s.closed then
            return
        end
        if not state then
            redraw(w, err or 'GitHub unavailable', true)
            return
        end
        local fence = M.fence(w, state)
        if fence then
            w.error = fence
            redraw(w, fence, false)
        end
        if cb then
            cb(state)
        end
    end)
end

function M.resolve(s, issue, generation, choice, proposals)
    local w = writer(s)
    if
        s.closed
        or w.busy
        or w.scheduled
        or w.data.pause ~= issue
        or generation ~= w.generation
        or next(w.data.saved)
        or w.data.in_flight
    then
        vim.notify('redline: status changed; reconcile and inspect again', vim.log.levels.WARN)
        return false
    end
    if not recovery.resolve(w.data, issue, choice, proposals or issue.proposed) then
        return false
    end
    w.generation = w.generation + 1
    if not persist(w) then
        return false
    end
    M.retry(s)
    return true
end

function M.status(s)
    local w = writer(s)
    local lines = {
        w.status or 'No sync in progress',
        '',
        ('%d saved changes waiting · %d owned drafts'):format(
            vim.tbl_count(w.data.saved),
            vim.tbl_count(w.data.owned)
        ),
        'Draft journal: ' .. w.path,
    }
    local changed = require('redline.save').changed(s)
    if changed then
        lines[#lines + 1] = changed
    end
    for path, problem in pairs(w.data.blocked) do
        lines[#lines + 1] = path .. ': ' .. problem
    end
    if w.data.in_flight then
        lines[#lines + 1] = 'Unacknowledged operation: ' .. w.data.in_flight.action
    end
    return lines
end

-- Persist a receipt, not another copy of the review text. A lost response
-- verified by exact review ID must leave the same guard as a direct success.
function M.summary_digest(body)
    return vim.fn.sha256(vim.trim((body or ''):gsub('\r\n', '\n')))
end

function M.mark_submitted(w, batch)
    local op = w.data.in_flight
    if op and op.action == 'submit' then
        w.data.last_submission = {
            id = op.id,
            previous_id = op.previous_id,
            state = M.verdict_states[op.event],
            digest = M.summary_digest(op.body),
        }
    end
    for key, p in pairs(batch or w.data.wanted) do
        if vim.deep_equal(p, w.data.wanted[key]) then
            w.data.wanted[key] = nil
        end
        if p.generated then
            w.data.submitted[key] = require('redline.suggestions').body(p.replacement)
        end
    end
    for path in pairs(w.data.fingerprints) do
        if not w.data.saved[path] then
            w.data.fingerprints[path] = nil
        end
    end
    w.data.review, w.data.in_flight, w.data.owned = nil, nil, {}
    return persist(w)
end

M.finish = finish
M.persist = persist
M.redraw = redraw
return M
