local github = require('redline.github')
local sync = require('redline.sync')
local journal = require('redline.journal')
local git = require('redline.git')
local save = require('redline.save')
local compiler = require('redline.suggestions')

local patch = '@@ -1 +1 @@\n-timeout = 15\n+timeout = 30'
local function propose(bytes)
    return compiler.compile('retry.py', { 'timeout = 30' }, { bytes }, patch)
end

local function wait(predicate, label)
    assert(vim.wait(9000, predicate, 10), 'Timed out: ' .. label)
end

local function fixture(fn)
    local id = 'test-' .. tostring(vim.uv.hrtime())
    local pr = {
        node_id = id,
        host = 'github.com',
        url = 'https://github.com/redline-test/fake/pull/1',
        title = 'Test PR',
        workspace = vim.fn.getcwd(),
        head_oid = 'head-1',
        base_oid = 'base-1',
        patches = { ['retry.py'] = patch },
    }
    local s = { pr = pr, comments = {}, files = {}, layout = {} }
    local original_pending, original_mutate, original_threads, original_resolve, original_compile =
        github.pending, github.mutate, github.threads, git.resolve, save.compile
    local remote = {
        viewer = { id = 'V_1', login = 'test' },
        head_oid = pr.head_oid,
        base_oid = pr.base_oid,
        state = 'OPEN',
        comments = {},
    }
    local calls, control = {}, {}
    local review_number = 6
    local function pending(_, cb)
        vim.schedule(function()
            cb(vim.deepcopy(remote))
        end)
    end
    local function mutate(pr_arg, action, input, cb, guard)
        if guard and control.before_dispatch then
            control.before_dispatch(action)
            return guard(true, function(ok, err)
                if ok then
                    return mutate(pr_arg, action, input, cb)
                end
                cb(nil, err, false, true)
            end)
        end
        local intent = assert(journal.read(s.writer.path).in_flight)
        calls[#calls + 1] = { action = action, input = vim.deepcopy(input), kind = intent.kind }
        if action == 'start' then
            eq('head-1', input.commitOID)
            eq(nil, input.event)
            -- GitHub never reuses a submitted review's ID for a later draft.
            review_number = review_number + 1
            remote.review = { id = 'review-' .. review_number, state = 'PENDING', commit = { oid = 'head-1' } }
            vim.schedule(function()
                if control.unknown_start then
                    cb(nil, 'start timed out', true)
                    return
                end
                cb(vim.deepcopy(remote.review))
            end)
        elseif action == 'create' then
            eq(remote.review.id, input.pullRequestReviewId)
            local node = 'draft-' .. #calls
            local comment = {
                id = node,
                body = input.body,
                state = 'PENDING',
                viewerCanUpdate = true,
                path = input.path,
                line = input.line,
                startLine = input.startLine,
                side = input.side,
                thread_id = node .. '-thread',
                author = { login = remote.viewer.login },
                updatedAt = 'v' .. #calls,
                pullRequestReview = { id = remote.review.id },
            }
            remote.comments[node] = comment
            if control.unknown or control.lose_create == #calls then
                vim.schedule(function()
                    cb(nil, 'connection lost after accepting request', true)
                end)
            elseif control.delay then
                control.ack = function()
                    cb(vim.deepcopy(comment))
                end
            else
                vim.schedule(function()
                    cb(vim.deepcopy(comment))
                end)
            end
        elseif action == 'update' then
            local c = assert(remote.comments[input.pullRequestReviewCommentId])
            c.body, c.updatedAt = input.body, 'v' .. #calls
            if control.unknown_update then
                vim.schedule(function()
                    cb(nil, 'update timed out', true)
                end)
            else
                vim.schedule(function()
                    cb(vim.deepcopy(c))
                end)
            end
        elseif action == 'delete' then
            if not control.keep_deleted then
                remote.comments[input.id] = nil
            end
            vim.schedule(function()
                if control.unknown_delete then
                    cb(nil, 'lost delete response', true)
                    return
                end
                cb({ id = input.id })
            end)
        else
            error('Unexpected action: ' .. action)
        end
    end
    local function threads(_, cb)
        local list = {}
        for _, c in pairs(remote.comments) do
            list[#list + 1] = {
                path = c.path,
                side = 'RIGHT',
                line = c.line,
                start_line = c.startLine,
                subject_type = 'LINE',
                body = c.body,
                remote = {
                    node_id = c.id,
                    review_id = remote.review.id,
                    thread_id = c.id .. '-thread',
                    author = c.author.login,
                },
            }
        end
        vim.schedule(function()
            cb(list)
        end)
    end
    github.pending, github.mutate, github.threads = pending, mutate, threads
    git.resolve = function(_, _, cb)
        cb(pr.head_oid)
    end
    save.compile = function(_, _, bytes, cb)
        if control.head then
            local count = #control.head
            local patch_text = ('@@ -1,%d +1,%d @@\n '):format(count, count) .. table.concat(control.head, '\n ')
            cb(compiler.compile('retry.py', control.head, vim.split(bytes, '\n', { plain = true }), patch_text))
        else
            cb(propose(bytes))
        end
    end
    local w = sync.attach(s)
    local ok, err = xpcall(function()
        fn(s, w, remote, calls, control)
    end, debug.traceback)
    github.pending, github.mutate, github.threads, git.resolve, save.compile =
        original_pending, original_mutate, original_threads, original_resolve, original_compile
    sync.writers[w.path] = nil
    vim.fn.delete(w.path)
    assert(ok, err)
end

local function idle(w)
    wait(function()
        return not w.busy and not w.scheduled
    end, 'sync settled')
end

describe('editing a generated pending draft', function()
    it('edits only the explanation inside the open submission form and reloads without publishing', function()
        fixture(function(s, w, remote, calls)
            local api = vim.api
            sync.capture(s, 'retry.py', 'timeout = 45')
            idle(w)
            require('redline.submit').start(s)
            local win = api.nvim_get_current_win()
            wait(function()
                return w.submission and w.submission.state
            end, 'submission form')
            api.nvim_feedkeys(vim.keycode('iSummary text<Esc>'), 'xt', false)
            assert(vim.fn.search('timeout = 45', 'w') > 0)
            api.nvim_feedkeys(vim.keycode('eExplanation<C-s>'), 'xt', false)
            wait(function()
                return w.submission and not w.submission.status
            end, 'refreshed form')
            eq(win, api.nvim_get_current_win())
            eq('Summary text', w.submission.body)
            eq(3, #calls)
            eq('update', calls[3].action)
            eq('draft-2', calls[3].input.pullRequestReviewCommentId)
            local expected = 'Explanation\n\n' .. compiler.body({ 'timeout = 45' })
            eq(expected, remote.comments['draft-2'].body)
            assert(table.concat(api.nvim_buf_get_lines(0, 0, -1, false), '\n'):find(expected, 1, true))
            eq('PENDING', remote.review.state)
            w.submission.close()
        end)
    end)

    it('updates only the explanation on the exact owned ID and retains the suggestion and pending review', function()
        fixture(function(s, w, remote, calls)
            sync.capture(s, 'retry.py', 'timeout = 45')
            idle(w)
            local id, initial = next(remote.comments)
            local comments = require('redline.comments')
            local draft = assert(comments.pending_edit(s, remote, initial))
            local editor = require('redline.ui.input')
            local open, success = editor.open, false
            editor.open = function(opts)
                eq({ '' }, opts.initial)
                opts.on_confirm({ 'Why we need longer' })
            end
            local ok, err = pcall(comments.edit, draft, s, function()
                success = true
            end)
            editor.open = open
            assert(ok, err)
            idle(w)
            eq(true, success)
            eq(
                { 'start', 'create', 'update' },
                vim.tbl_map(function(c)
                    return c.action
                end, calls)
            )
            eq(id, calls[3].input.pullRequestReviewCommentId)
            eq('Why we need longer\n\n' .. compiler.body({ 'timeout = 45' }), remote.comments[id].body)
            eq('PENDING', remote.review.state)
            remote.comments[id].viewerCanUpdate = false
            eq(nil, comments.pending_edit(s, remote, remote.comments[id]))
        end)
    end)
end)

local function saved(s, bytes)
    sync.capture(s, 'retry.py', bytes)
    idle(s.writer)
    eq(nil, s.writer.error)
end

describe('pending review synchronization', function()
    it('stops before a mutation if another writer advanced the journal', function()
        fixture(function(s, w, _, calls)
            assert(sync.persist(w))
            local other = journal.read(w.path)
            other.saved['other.py'] = { bytes = 'retain me' }
            assert(journal.write(w.path, other))
            sync.capture(s, 'retry.py', 'timeout = 90')
            idle(w)
            assert(w.error:find('changed elsewhere', 1, true))
            eq(0, #calls)
            eq('retain me', journal.read(w.path).saved['other.py'].bytes)
        end)
    end)

    it('preserves invalid journals and fails closed even on explicit retry', function()
        fixture(function(s, w, _, calls)
            assert(sync.persist(w))
            vim.fn.writefile({ '{bad' }, w.path)
            sync.writers[w.path] = nil
            s.writer = nil
            local new = sync.attach(s)
            sync.capture(s, 'retry.py', 'timeout = 90')
            sync.retry(s)
            idle(new)
            assert(new.error:find('Invalid draft journal', 1, true))
            eq(0, #calls)
            eq({ '{bad' }, vim.fn.readfile(w.path))
        end)
    end)

    it('does not remove another journal writer’s lock', function()
        fixture(function(_, w)
            assert(sync.persist(w))
            vim.fn.writefile({ 'owner' }, w.path .. '.lock')
            assert(not sync.persist(w))
            eq({ 'owner' }, vim.fn.readfile(w.path .. '.lock'))
            vim.fn.delete(w.path .. '.lock')
        end)
    end)

    it('leaves the exact pending suggestion unchanged across repeated saves and a journal reload', function()
        fixture(function(s, w, remote, calls)
            saved(s, 'timeout = 45')
            local original = vim.deepcopy(remote.comments)
            saved(s, 'timeout = 45')
            sync.writers[w.path] = nil
            local restored = sync.attach(s)
            saved(s, 'timeout = 45')
            eq('NO_ACTION', require('redline.reconcile').plan(restored.data, remote).kind)
            eq(2, #calls)
            eq(original, remote.comments)
            remote.comments['draft-2'].line = 3
            eq('CONFLICT', require('redline.reconcile').plan(restored.data, remote).kind)
            remote.comments['draft-2'].line = 1
            remote.comments['draft-2'].author.login = 'other'
            eq('CONFLICT', require('redline.reconcile').plan(restored.data, remote).kind)
        end)
    end)

    it(
        'creates pending lazily, converges on the last rapid save, and deletes only the owned suggestion on undo',
        function()
            fixture(function(s, w, remote, calls, control)
                eq({}, calls)
                control.delay = true
                sync.capture(s, 'retry.py', 'timeout = 45')
                wait(function()
                    return control.ack
                end, 'first draft mutation')
                eq('start', calls[1].action)
                eq('create', calls[2].action)
                assert(calls[2].input.body:find('timeout = 45', 1, true))
                eq('review-7', journal.read(w.path).review)
                sync.capture(s, 'retry.py', 'timeout = 60')
                sync.capture(s, 'retry.py', 'timeout = 90')
                eq('timeout = 90', journal.read(w.path).saved['retry.py'].bytes)
                remote.comments.browser =
                    { id = 'browser', body = 'Leave this alone', state = 'PENDING', author = { login = 'test' } }
                control.ack()
                wait(function()
                    return not w.busy and not w.scheduled
                end, 'converged draft')
                eq(nil, w.error)
                eq(3, #calls)
                eq('update', calls[3].action)
                eq(2, vim.tbl_count(remote.comments))
                assert(remote.comments['draft-2'].body:find('timeout = 90', 1, true))
                sync.capture(s, 'retry.py', 'timeout = 30')
                wait(function()
                    return not w.busy and not w.scheduled
                end, 'synced undo')
                eq('delete', calls[4].action)
                eq('draft-2', calls[4].input.id)
                eq({ 'browser' }, vim.tbl_keys(remote.comments))
            end)
        end
    )

    it(
        'replaces a widened anchor only after verifying its new draft, even across a lost response and restart',
        function()
            fixture(function(s, w, remote, calls, control)
                control.head = { 'a', 'b', 'c', 'd' }
                saved(s, 'a\nB\nc\nd')
                sync.explain(s, { sync_key = next(w.data.owned) }, 'Important')
                idle(w)
                control.unknown = true
                sync.capture(s, 'retry.py', 'a\nB\nC\nd')
                idle(w)
                local data = journal.read(w.path)
                eq('REPLACE_COMMENT', data.in_flight.kind)
                eq(2, calls[4].input.startLine)
                eq(3, calls[4].input.line)
                eq('Important\n\n' .. compiler.body({ 'B', 'C' }), calls[4].input.body)
                assert(remote.comments['draft-2'])
                sync.writers[w.path] = nil
                local restored = sync.attach(s)
                sync.retry(s)
                idle(restored)
                eq(nil, restored.error)
                eq('delete', calls[5].action)
                eq('REPLACE_COMMENT', calls[5].kind)
                eq({ 'draft-4' }, vim.tbl_keys(remote.comments))
                eq({}, restored.data.transforms)
            end)
        end
    )

    it('merges two drafts, verifies the new range, then resumes cleanup after an interrupted deletion', function()
        fixture(function(s, w, remote, calls, control)
            control.head = { 'a', 'b', 'c', 'd', 'e' }
            saved(s, 'a\nB\nc\nD\ne')
            eq(2, vim.tbl_count(w.data.owned))
            local before = next(w.data.owned)
            sync.explain(s, { sync_key = before }, 'Shared note')
            idle(w)
            remote.comments.browser = { id = 'browser', body = 'keep', state = 'PENDING' }
            control.unknown_delete = true
            sync.capture(s, 'retry.py', 'a\nB\nC\nD\ne')
            idle(w)
            eq('MERGE_COMMENTS', calls[5].kind)
            eq('create', calls[5].action)
            eq(2, calls[5].input.startLine)
            eq(4, calls[5].input.line)
            eq('Shared note\n\n' .. compiler.body({ 'B', 'C', 'D' }), calls[5].input.body)
            eq('delete', w.data.in_flight.action)
            eq(2, #journal.read(w.path).transforms['retry.py'][1].from)
            control.unknown_delete = false
            sync.writers[w.path] = nil
            local restored = sync.attach(s)
            sync.retry(s)
            idle(restored)
            eq(nil, restored.error)
            eq(7, #calls)
            eq('MERGE_COMMENTS', calls[7].kind)
            eq('delete', calls[7].action)
            assert(calls[7].input.id ~= calls[6].input.id)
            eq(2, vim.tbl_count(remote.comments))
            eq('keep', remote.comments.browser.body)
            eq('draft-5', vim.tbl_values(restored.data.owned)[1].id)
        end)
    end)

    it('requires a decision before merging distinct explanations', function()
        fixture(function(s, w, remote, calls, control)
            control.head = { 'a', 'b', 'c' }
            saved(s, 'A\nb\nC')
            for i, key in ipairs(vim.tbl_keys(w.data.owned)) do
                sync.explain(s, { sync_key = key }, 'Reason ' .. i)
            end
            idle(w)
            local original = vim.deepcopy(remote.comments)
            sync.capture(s, 'retry.py', 'A\nB\nC')
            idle(w)
            assert(w.error:find('distinct explanations'))
            eq(original, remote.comments)
            eq(5, #calls)
        end)
    end)

    it('splits a range, keeping the original until both children are verified after restart', function()
        fixture(function(s, w, remote, calls, control)
            control.head = { 'a', 'b', 'c', 'd', 'e' }
            saved(s, 'a\nB\nC\nD\ne')
            control.lose_create = 4
            sync.capture(s, 'retry.py', 'a\nB\nc\nD\ne')
            idle(w)
            eq('SPLIT_COMMENT', calls[3].kind)
            eq('SPLIT_COMMENT', calls[4].kind)
            eq(2, calls[3].input.line)
            eq(4, calls[4].input.line)
            eq(compiler.body({ 'B' }), calls[3].input.body)
            eq(compiler.body({ 'D' }), calls[4].input.body)
            eq(3, vim.tbl_count(remote.comments))
            eq('create', journal.read(w.path).in_flight.action)
            sync.writers[w.path] = nil
            local restored = sync.attach(s)
            sync.retry(s)
            idle(restored)
            eq(nil, restored.error)
            eq(5, #calls)
            eq('SPLIT_COMMENT', calls[5].kind)
            eq('draft-2', calls[5].input.id)
            eq(2, vim.tbl_count(remote.comments))
            eq(2, vim.tbl_count(restored.data.owned))
        end)
    end)

    it('does not guess which split should inherit a reviewer explanation', function()
        fixture(function(s, w, remote, calls, control)
            control.head = { 'a', 'b', 'c' }
            saved(s, 'A\nB\nC')
            sync.explain(s, { sync_key = next(w.data.owned) }, 'Only applies to one part')
            idle(w)
            sync.capture(s, 'retry.py', 'A\nb\nC')
            idle(w)
            assert(w.error:find('distribute the explanation'))
            eq(3, #calls)
            eq(1, vim.tbl_count(remote.comments))
        end)
    end)

    it('replans an interrupted split against the newest saved generation', function()
        fixture(function(s, w, remote, calls, control)
            control.head = { 'a', 'b', 'c' }
            saved(s, 'A\nB\nC')
            control.delay = true
            sync.capture(s, 'retry.py', 'A\nb\nC')
            wait(function()
                return control.ack
            end, 'first child')
            sync.capture(s, 'retry.py', 'A\nB\nC')
            control.delay = false
            control.ack()
            idle(w)
            eq(nil, w.error)
            eq(4, #calls)
            eq('delete', calls[4].action)
            eq('draft-3', calls[4].input.id)
            eq({ 'draft-2' }, vim.tbl_keys(remote.comments))
        end)
    end)

    it('verifies a deleted suggestion disappeared before giving up ownership', function()
        fixture(function(s, w, remote, calls, control)
            saved(s, 'timeout = 45')
            control.keep_deleted = true
            sync.capture(s, 'retry.py', 'timeout = 30')
            idle(w)
            eq('DELETE_OWNED_COMMENT', calls[3].kind)
            eq('delete', w.data.in_flight.action)
            assert(w.error:find('unknown'))
            eq(1, vim.tbl_count(w.data.owned))
            remote.comments['draft-2'] = nil
            sync.retry(s)
            idle(w)
            eq(nil, w.error)
            eq({}, w.data.owned)
            eq(3, #calls)
        end)
    end)

    it('cancels a queued mutation when another editor advances the journal', function()
        fixture(function(s, w, remote, calls, control)
            saved(s, 'timeout = 45')
            control.before_dispatch = function(action)
                eq('delete', action)
                local other = journal.read(w.path)
                other.saved['retry.py'] = { bytes = 'timeout = 60' }
                assert(journal.write(w.path, other))
            end
            sync.capture(s, 'retry.py', 'timeout = 30')
            idle(w)
            assert(w.error:find('changed elsewhere', 1, true))
            eq('timeout = 60', journal.read(w.path).saved['retry.py'].bytes)
            eq(2, #calls)
            assert(remote.comments['draft-2'])
        end)
    end)

    it('does not delete an externally edited suggestion after a queue delay', function()
        fixture(function(s, w, remote, calls, control)
            saved(s, 'timeout = 45')
            control.before_dispatch = function(action)
                eq('delete', action)
                remote.comments['draft-2'].body = 'browser edit while queued'
            end
            sync.capture(s, 'retry.py', 'timeout = 30')
            idle(w)
            assert(w.error:find('outside Redline'))
            eq(2, #calls)
            eq(nil, w.data.in_flight)
        end)
    end)

    it('cancels a queued deletion when a newer save restores the edit', function()
        fixture(function(s, w, remote, calls, control)
            saved(s, 'timeout = 45')
            control.before_dispatch = function(action)
                eq('delete', action)
                sync.capture(s, 'retry.py', 'timeout = 45')
            end
            saved(s, 'timeout = 30')
            eq(2, #calls)
            eq({ 'draft-2' }, vim.tbl_keys(remote.comments))
        end)
    end)

    it('pauses on undo with prose and on unsupported superseding edits', function()
        fixture(function(s, w, remote, calls)
            saved(s, 'timeout = 45')
            sync.explain(s, { sync_key = next(w.data.owned) }, 'Slow link')
            idle(w)
            sync.capture(s, 'retry.py', 'timeout = 30')
            idle(w)
            assert(w.error:find('discard its explanation'))
            sync.capture(s, 'retry.py', nil, 'Unsupported encoding')
            sync.retry(s)
            idle(w)
            assert(w.error:find('Unsupported edit'))
            eq('Unsupported encoding', w.data.blocked['retry.py'])
            eq(3, #calls)
            eq(1, vim.tbl_count(remote.comments))
        end)
    end)

    it('restores a paused conflict and lets the reviewer keep GitHub without another write', function()
        fixture(function(s, w, remote, calls)
            saved(s, 'timeout = 45')
            remote.comments['draft-2'].body = 'Browser content'
            sync.capture(s, 'retry.py', 'timeout = 90')
            idle(w)
            sync.writers[w.path] = nil
            local restored = sync.attach(s)
            local pause = assert(restored.data.pause)
            eq('Browser content', pause.remote.body)
            eq(pause.reason, restored.error)
            eq(false, restored.busy or false)
            assert(sync.resolve(s, pause, restored.generation, 'github'))
            idle(restored)
            saved(s, 'timeout = 90')
            eq(2, #calls)
            eq('Browser content', remote.comments['draft-2'].body)
            eq({}, restored.data.owned)
            eq(nil, journal.read(w.path).pause)
        end)
    end)

    it('rechecks the browser version after choosing local and refuses an outdated decision', function()
        fixture(function(s, w, remote, calls)
            saved(s, 'timeout = 45')
            remote.comments['draft-2'].body = 'Version 1'
            sync.capture(s, 'retry.py', 'timeout = 90')
            idle(w)
            local issue = w.data.pause
            remote.comments['draft-2'].body = 'Version 2'
            assert(sync.resolve(s, issue, w.generation, 'local'))
            idle(w)
            eq('Version 2', w.data.pause.remote.body)
            eq(2, #calls)
            eq(false, sync.resolve(s, issue, w.generation, 'local'))
            assert(sync.resolve(s, w.data.pause, w.generation, 'local'))
            idle(w)
            eq(nil, w.error)
            eq('update', calls[3].action)
            eq(compiler.body({ 'timeout = 90' }), remote.comments['draft-2'].body)
        end)
    end)

    it('resolves an unsupported superseding edit only after approving the obsolete draft removal', function()
        fixture(function(s, w, remote, calls)
            saved(s, 'timeout = 45')
            sync.capture(s, 'retry.py', nil, 'Missing patch')
            idle(w)
            eq(2, #calls)
            assert(sync.resolve(s, assert(w.data.pause), w.generation, 'local'))
            idle(w)
            eq(nil, w.error)
            eq('delete', calls[3].action)
            eq('Missing patch', w.data.blocked['retry.py'])
            eq({}, w.data.approved_removals)
            eq({}, remote.comments)
        end)
    end)

    it('edits one split explanation in the conflict modal and applies only on confirmation', function()
        fixture(function(s, w, remote, calls, control)
            control.head = { 'a', 'b', 'c' }
            saved(s, 'A\nB\nC')
            sync.explain(s, { sync_key = next(w.data.owned) }, 'Old note')
            idle(w)
            sync.capture(s, 'retry.py', 'A\nb\nC')
            idle(w)
            local api, input = vim.api, require('redline.ui.input')
            local confirm, open = vim.fn.confirm, input.open
            local prior = api.nvim_get_current_win()
            local ok, err = xpcall(function()
                input.open = function(opts)
                    opts.on_confirm({ 'First only' })
                end
                require('redline.ui.conflict').open(s)
                local row = vim.fn.search('^retry.py:1$', 'w')
                assert(row > 0)
                api.nvim_feedkeys('e', 'xt', false)
                assert(table.concat(api.nvim_buf_get_lines(0, 0, -1, false), '\n'):find('First only', 1, true))
                vim.fn.confirm = function()
                    return 2
                end
                api.nvim_feedkeys('l', 'xt', false)
                eq(3, #calls)
                assert(w.data.pause)
                vim.fn.confirm = function()
                    return 1
                end
                api.nvim_feedkeys('l', 'xt', false)
                idle(w)
                eq(nil, w.error)
                eq(prior, api.nvim_get_current_win())
                eq('First only\n\n' .. compiler.body({ 'A' }), remote.comments['draft-4'].body)
                eq(compiler.body({ 'C' }), remote.comments['draft-5'].body)
                eq(nil, remote.comments['draft-2'])
            end, debug.traceback)
            vim.fn.confirm, input.open = confirm, open
            if api.nvim_get_current_win() ~= prior then
                api.nvim_win_close(0, true)
            end
            assert(ok, err)
        end)
    end)

    it('does not recreate a submitted suggestion just because it had explanatory text', function()
        fixture(function(s, w, remote, calls)
            saved(s, 'timeout = 45')
            sync.explain(s, { sync_key = next(w.data.owned) }, 'Explanation')
            idle(w)
            remote.review, remote.comments = nil, {}
            assert(sync.mark_submitted(w))
            saved(s, 'timeout = 45')
            eq(3, #calls)
            eq({}, w.data.wanted)
        end)
    end)

    it('updates only the body, keeps prose and recovers a lost update without a second write', function()
        fixture(function(s, w, remote, calls, control)
            saved(s, 'timeout = 45')
            local key = next(w.data.owned)
            sync.explain(s, { sync_key = key }, 'Allow for retries')
            idle(w)
            control.unknown_update = true
            sync.capture(s, 'retry.py', 'timeout = 90')
            idle(w)
            eq('update', w.data.in_flight.action)
            eq('draft-2', calls[4].input.pullRequestReviewCommentId)
            eq('Allow for retries\n\n' .. compiler.body({ 'timeout = 90' }), remote.comments['draft-2'].body)
            sync.writers[w.path] = nil
            local restored = sync.attach(s)
            sync.retry(s)
            idle(restored)
            eq(nil, restored.error)
            eq(nil, restored.data.in_flight)
            eq(4, #calls)
            eq('draft-2', restored.data.owned[key].id)
            remote.comments['draft-2'].body = 'changed in browser'
            sync.capture(s, 'retry.py', 'timeout = 100')
            idle(restored)
            assert(restored.error:find('outside Redline'))
            eq(4, #calls)
        end)
    end)

    it('verifies a lost submission by exact ID and preserves a newer draft', function()
        fixture(function(s, w, remote, calls)
            saved(s, 'timeout = 45')
            local prior = github.review
            local requested
            github.review = function(_, id, cb)
                requested = id
                cb({
                    id = id,
                    state = 'COMMENTED',
                    body = 'Done',
                    viewerDidAuthor = true,
                    pullRequest = { id = s.pr.node_id },
                    commit = { oid = s.pr.head_oid },
                })
            end
            w.data.in_flight = {
                action = 'submit',
                id = w.data.review,
                event = 'COMMENT',
                body = 'Done',
                batch = vim.deepcopy(w.data.wanted),
            }
            remote.review, remote.comments = nil, {}
            local later = { path = 'retry.py', side = 'RIGHT', line = 1, body = 'Later', kind = 'comment' }
            sync.manual(s, later)
            idle(w)
            github.review = prior
            eq('review-7', requested)
            eq('review-7', journal.read(w.path).last_submission.id)
            eq('review-8', calls[4].input.pullRequestReviewId)
            eq(nil, w.error)
            eq(4, #calls)
            eq('start', calls[3].action)
            eq('Later', calls[4].input.body)
            eq(1, vim.tbl_count(w.data.wanted))
        end)
    end)

    it('resumes an existing pending review rather than replacing it', function()
        fixture(function(s, w, remote, calls)
            remote.review = { id = 'review-7', state = 'PENDING', commit = { oid = 'head-1' } }
            sync.capture(s, 'retry.py', 'timeout = 45')
            wait(function()
                return not w.busy and not w.scheduled
            end, 'existing pending review')
            eq(nil, w.error)
            eq(1, #calls)
            eq('create', calls[1].action)
            eq('review-7', calls[1].input.pullRequestReviewId)
        end)
    end)

    it('validates head, base, viewer, pending revision and external ownership before writes', function()
        fixture(function(s, w, remote, calls)
            remote.review = { id = 'review-7', state = 'PENDING', commit = { oid = 'older-head' } }
            sync.capture(s, 'retry.py', 'timeout = 45')
            wait(function()
                return w.error
            end, 'wrong review revision')
            eq({}, calls)
            remote.review = nil
            remote.head_oid = 'head-2'
            sync.retry(s)
            wait(function()
                return w.error
            end, 'advanced head')
            eq({}, calls)
            remote.head_oid, remote.base_oid = 'head-1', 'base-2'
            assert(sync.fence(w, remote):find('PR advanced', 1, true))
            remote.base_oid, w.data.viewer = 'base-1', 'other-viewer'
            assert(sync.fence(w, remote):find('account changed', 1, true))
        end)
    end)

    it(
        'recovers review creation, journals its ID before creating the latest new suggestion, and preserves browser drafts',
        function()
            fixture(function(s, w, remote, calls, control)
                control.unknown_start = true
                sync.capture(s, 'retry.py', 'timeout = 45')
                idle(w)
                eq('start', journal.read(w.path).in_flight.action)
                remote.comments.browser =
                    { id = 'browser', state = 'PENDING', body = 'unrelated', author = remote.viewer }
                sync.capture(s, 'retry.py', 'timeout = 60')
                sync.writers[w.path] = nil
                local restored = sync.attach(s)
                control.delay = true
                sync.retry(s)
                wait(function()
                    return control.ack
                end, 'draft creation')
                local persisted = journal.read(w.path)
                eq('review-7', persisted.review)
                eq('CREATE_COMMENT', persisted.in_flight.kind)
                eq(compiler.body({ 'timeout = 60' }), calls[2].input.body)
                control.ack()
                idle(restored)
                eq(nil, restored.error)
                eq(2, #calls)
                eq('unrelated', remote.comments.browser.body)
                eq('draft-2-thread', vim.tbl_values(restored.data.owned)[1].thread_id)
            end)
        end
    )

    it('reconciles an acknowledged-by-server timeout without creating a duplicate', function()
        fixture(function(s, w, remote, calls, control)
            control.unknown = true
            sync.capture(s, 'retry.py', 'timeout = 45')
            wait(function()
                return w.error and w.data.in_flight
            end, 'uncertain CREATE')
            eq('create', journal.read(w.path).in_flight.action)
            sync.retry(s)
            wait(function()
                return not w.busy and not w.scheduled
            end, 'after reconciliation')
            eq(nil, w.error)
            eq(2, #calls)
            eq(1, vim.tbl_count(remote.comments))
            eq(nil, journal.read(w.path).in_flight)
        end)
    end)

    it('stops on an ambiguous outcome instead of retrying a create', function()
        fixture(function(s, w, remote, calls, control)
            control.unknown = true
            sync.capture(s, 'retry.py', 'timeout = 45')
            wait(function()
                return w.error and w.data.in_flight
            end, 'uncertain CREATE')
            remote.comments.extra = vim.deepcopy(remote.comments['draft-2'])
            remote.comments.extra.id = 'extra'
            sync.retry(s)
            wait(function()
                return not w.busy and not w.scheduled
            end, 'ambiguous reconciliation')
            assert(w.error:find('uniquely reconcile', 1, true))
            eq(2, #calls)
        end)
    end)
end)
