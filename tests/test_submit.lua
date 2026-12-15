local api = vim.api
local gh = require('redline.github')
local sync = require('redline.sync')
local input = require('redline.ui.input')
local git = require('redline.git')

local submit = require('redline.submit')
local journal = require('redline.journal')

local function press(keys)
    api.nvim_feedkeys(vim.keycode(keys), 'xt', false)
end

local function content()
    return table.concat(api.nvim_buf_get_lines(0, 0, -1, false), '\n')
end

local function publish()
    assert(vim.fn.search('^  \\[ Publish review', 'cw') > 0, content())
    press('<CR>')
end

local function fixture(fn)
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, 'p')
    local pr = {
        node_id = 'submit-' .. tostring(vim.uv.hrtime()),
        head_oid = 'head',
        base_oid = 'base',
        number = 9,
        workspace = root,
    }
    local s = { pr = pr, root = root, comments = {}, files = {}, layout = {} }
    local w = sync.attach(s)
    local remote = {
        viewer = { id = 'v', login = 'reviewer' },
        author = { login = 'reviewer' },
        head_oid = 'head',
        base_oid = 'base',
        state = 'OPEN',
        review = { id = 'pending-1', commit = { oid = 'head' }, state = 'PENDING' },
        comments = {
            browser = { id = 'browser', path = 'a.txt', line = 7, body = 'Browser-authored draft', updatedAt = 'today' },
        },
    }
    w.data.review, w.data.viewer = 'pending-1', 'v'
    w.data.blocked['new.txt'] = 'Not in the PR diff'
    local f = { sent = {}, reads = 0, retries = 0, notices = {} }
    local original = {
        pending = gh.pending,
        mutate = gh.mutate,
        review = gh.review,
        retry = sync.retry,
        resolve = git.resolve,
        open = input.open,
        select = vim.ui.select,
        confirm = vim.fn.confirm,
        notify = vim.notify,
    }
    gh.pending = function(_, cb, opts)
        f.reads = f.reads + 1
        if f.on_read then
            f.on_read(f.reads, opts)
        end
        cb(vim.deepcopy(remote))
    end
    gh.mutate = function(_, name, args, cb, guard)
        guard(f.queued or false, function(ok, why)
            if not ok then
                return cb(nil, why, false, true)
            end
            eq(name, journal.read(w.path).in_flight.action)
            f.sent[#f.sent + 1] = { name, args }
            local result
            if name == 'start' then
                eq(nil, remote.review)
                eq(nil, args.event, 'creating a pending review cannot publish it')
                remote.review = { id = 'created-' .. #f.sent, state = 'PENDING', commit = { oid = 'head' }, body = '' }
                result = vim.deepcopy(remote.review)
            else
                eq('submit', name)
                eq(remote.review.id, args.pullRequestReviewId)
                result = {
                    id = remote.review.id,
                    state = sync.verdict_states[args.event],
                    body = args.body,
                    viewerDidAuthor = true,
                    pullRequest = { id = pr.node_id },
                    commit = { oid = 'head' },
                }
                remote.review, remote.comments, remote.last_submitted = nil, {}, result
            end
            if f.delay == name then
                f.deliver = function()
                    cb(result)
                end
            elseif f.unknown == name then
                cb(nil, 'Response lost', true)
            else
                cb(result)
            end
        end)
    end
    gh.review = function(_, id, cb)
        f.verified = id
        cb(vim.deepcopy(remote.last_submitted))
    end
    sync.retry = function(session, cb)
        f.retries = f.retries + 1
        if f.real_sync then
            return original.retry(session, cb)
        elseif f.slow_sync then
            f.synced = cb
        elseif cb then
            cb(true)
        end
    end
    git.resolve = function(_, _, cb)
        cb('head')
    end
    local function extra_dialog()
        error('submission should stay in one window')
    end
    input.open, vim.ui.select, vim.fn.confirm = extra_dialog, extra_dialog, extra_dialog
    vim.notify = function(msg)
        f.notices[#f.notices + 1] = msg
    end
    local prior = api.nvim_get_current_win()
    local ok, err = xpcall(function()
        fn(s, remote, f)
    end, debug.traceback)
    if s.writer.submission then
        s.writer.submission.close()
    end
    gh.pending, gh.mutate, gh.review, sync.retry, git.resolve =
        original.pending, original.mutate, original.review, original.retry, original.resolve
    input.open, vim.ui.select, vim.fn.confirm, vim.notify =
        original.open, original.select, original.confirm, original.notify
    sync.writers[w.path] = nil
    vim.fn.delete(w.path)
    vim.fn.delete(root, 'rf')
    eq(prior, api.nvim_get_current_win())
    assert(ok, err)
end

local function scenario(change, action)
    fixture(function(s, remote, f)
        f.on_read = function(n, opts)
            assert(opts.history)
            if n == 2 and change then
                change(remote, s)
            end
        end
        submit.start(s)
        local win = api.nvim_get_current_win()
        assert(content():find('Browser-authored draft', 1, true))
        assert(content():find('new.txt: Not in the PR diff', 1, true))
        assert(not content():find('Approve', 1, true) and not content():find('Request changes', 1, true))
        press('<CR>iSummary<Esc>')
        eq(win, api.nvim_get_current_win())
        assert(content():find('Summary', 1, true))
        eq(false, vim.bo.modifiable)
        eq({}, f.sent)
        press('<Tab>')
        assert(api.nvim_get_current_line():find('[ Publish review · Comment ]', 1, true), content())
        press('<CR>')
        eq(2, f.reads)
        if action then
            eq(1, #f.sent)
            eq('submit', f.sent[1][1])
            eq({ pullRequestReviewId = 'pending-1', event = 'COMMENT', body = 'Summary' }, f.sent[1][2])
            eq(false, api.nvim_win_is_valid(win))
            eq('pending-1', journal.read(s.writer.path).last_submission.id)
        else
            eq({}, f.sent)
            assert(#f.notices > 0, 'expected a preflight refusal')
        end
    end)
end

describe('review submission', function()
    it('blocks publication before syncing when a restored conflict is paused', function()
        local notify, message = vim.notify, nil
        vim.notify = function(text)
            message = text
        end
        local ok, err = pcall(
            require('redline.submit').start,
            { pr = {}, writer = { data = { pause = { reason = 'Browser content changed' } } } }
        )
        vim.notify = notify
        assert(ok, err)
        assert(message and message:find('Review status'))
    end)

    it('blocks before syncing when a reviewed file has unsaved text', function()
        local dir = vim.fn.tempname()
        vim.fn.mkdir(dir, 'p')
        local path = dir .. '/dirty.txt'
        local buf = vim.fn.bufadd(path)
        vim.fn.bufload(buf)
        api.nvim_buf_set_lines(buf, 0, -1, false, { 'not written' })
        local prior_retry, prior_notify = sync.retry, vim.notify
        local notified
        sync.retry = function()
            error('must not sync unsaved text')
        end
        vim.notify = function(text)
            notified = text
        end
        local ok, err = pcall(require('redline.submit').start, { pr = {}, root = dir })
        vim.notify, sync.retry = prior_notify, prior_retry
        api.nvim_buf_delete(buf, { force = true })
        vim.fn.delete(dir, 'rf')
        assert(ok, err)
        assert(notified and notified:find('Save or undo', 1, true))
    end)
    it('previews external drafts and submits the exact pending review ID', function()
        scenario(nil, true)
    end)
    it('rechecks pending contents at confirmation and refuses browser changes', function()
        scenario(function(remote)
            remote.comments.browser.body = 'Changed in browser during preview'
        end, false)
    end)
    it('refuses a changed GitHub anchor even when ID, body and timestamp are unchanged', function()
        scenario(function(remote)
            remote.comments.browser.line = 9
        end, false)
    end)
    it('refuses a formatter rewrite after the preview without importing the new bytes', function()
        scenario(function(_, s)
            local path = s.root .. '/a.txt'
            s.writer.data.fingerprints['a.txt'] = vim.fn.sha256('saved' .. string.char(10))
            vim.fn.writefile({ 'saved' }, path)
            local save = require('redline.save')
            eq(nil, save.changed(s))
            vim.fn.writefile({ 'changed after save' }, path)
            assert(save.changed(s):find('changed on disk', 1, true))
            eq({}, s.writer.data.saved)
        end, false)
    end)
    it('refuses a changed authenticated account', function()
        scenario(function(remote)
            remote.viewer.id = 'not-the-same-viewer'
        end, false)
    end)
    it('navigates verdicts and edits a multiline browser summary without a second dialog', function()
        fixture(function(s, remote, f)
            remote.author.login = 'author'
            remote.review.body = 'From browser'
            local count = #api.nvim_list_wins()
            submit.start(s)
            local win = api.nvim_get_current_win()
            eq(count + 1, #api.nvim_list_wins())
            assert(api.nvim_win_get_height(win) > 10)
            assert(content():find('From browser', 1, true))
            press('<Tab><Tab><S-Tab><CR>')
            assert(api.nvim_get_current_line():find('●  Approve', 1, true))
            press('i<CR>Second line<C-s>')
            eq(false, vim.bo.modifiable)
            eq(win, api.nvim_get_current_win())
            eq(count + 1, #api.nvim_list_wins())
            assert(content():find('From browser\nSecond line', 1, true))
            eq({}, f.sent)
            publish()
            eq(
                { pullRequestReviewId = 'pending-1', event = 'APPROVE', body = 'From browser\nSecond line' },
                f.sent[1][2]
            )
        end)
    end)

    it('does not treat edits outside the summary or Enter on a verdict as publication', function()
        fixture(function(s, remote, f)
            remote.author.login = 'author'
            submit.start(s)
            press('jj<CR><CR>i<Up>oops<Esc>')
            assert(not content():find('oops', 1, true))
            assert(f.notices[1]:find('only the selected field', 1, true))
            publish()
            assert(f.notices[2]:find('summary', 1, true))
            eq({}, f.sent)
            press('iNeeds tests<Esc>')
            publish()
            eq('REQUEST_CHANGES', f.sent[1][2].event)
            eq('Needs tests', f.sent[1][2].body)
        end)
    end)

    it('cancels loading and ignores the old response when the user reopens', function()
        fixture(function(s, _, f)
            f.slow_sync = true
            submit.start(s)
            local win = api.nvim_get_current_win()
            local first = f.synced
            submit.start(s)
            eq(win, api.nvim_get_current_win())
            eq(1, f.retries)
            press('q')
            eq(nil, s.writer.submission)
            submit.start(s)
            first(true)
            eq(0, f.reads)
            f.synced(true)
            eq(1, f.reads)
            press('iDo not send<Esc>q')
            eq({}, f.sent)
            eq(nil, s.writer.submission)
        end)
    end)

    it('reserves a single submission while opening, preflighting and awaiting a slow response', function()
        fixture(function(s, remote, f)
            remote.author.login = 'author'
            f.delay = 'submit'
            local deliver
            git.resolve = function(_, _, cb)
                assert(not deliver, 'second publication preflight')
                deliver = cb
            end
            submit.start(s)
            local win = api.nvim_get_current_win()
            press('j<CR>')
            publish()
            press('<CR>')
            submit.start(s)
            eq(win, api.nvim_get_current_win())
            eq(1, f.retries)
            eq({}, f.sent)
            deliver('head')
            eq('APPROVE', f.sent[1][2].event)
            press('<CR>q')
            eq(false, api.nvim_win_is_valid(win))
            submit.start(s)
            eq(1, f.retries)
            assert(f.notices[1]:find('in progress', 1, true))
            f.deliver()
            eq(nil, s.writer.submission)
            eq(false, s.writer.busy)
            eq(1, #f.sent)
        end)
    end)

    it('leaves a slow pending creation unsubmitted if the form closes before publication', function()
        fixture(function(s, remote, f)
            remote.author.login = 'author'
            remote.review, remote.comments, s.writer.data.review = nil, {}, nil
            f.delay = 'start'
            submit.start(s)
            press('j<CR>')
            publish()
            submit.start(s)
            press('<CR>q')
            eq(1, f.retries)
            f.deliver()
            eq(1, #f.sent)
            eq('start', f.sent[1][1])
            eq('created-1', journal.read(s.writer.path).review)
            eq(nil, s.writer.data.in_flight)
            eq(nil, s.writer.error)
            eq(nil, s.writer.submission)
        end)
    end)

    it('checks a just-created review for browser drafts even without a queue delay', function()
        fixture(function(s, remote, f)
            remote.author.login = 'author'
            remote.review, remote.comments, s.writer.data.review = nil, {}, nil
            f.on_read = function(n)
                if n == 3 then
                    remote.comments.external = { id = 'external', body = 'Not in the preview' }
                end
            end
            submit.start(s)
            press('j<CR>')
            publish()
            eq(3, f.reads)
            eq(1, #f.sent)
            eq('start', f.sent[1][1])
            eq(nil, s.writer.data.in_flight)
            eq('created-1', s.writer.data.review)
        end)
    end)

    it('does not create or submit a second bare approval, including after journal reload', function()
        fixture(function(s, remote, f)
            remote.author.login = 'author'
            remote.review, remote.comments, s.writer.data.review = nil, {}, nil
            f.queued = true
            submit.start(s)
            publish()
            eq({}, f.sent, 'empty comment cannot be published')
            press('gg')
            assert(vim.fn.search('Approve', 'w') > 0)
            press('<CR>')
            publish()
            eq('start', f.sent[1][1])
            eq('submit', f.sent[2][1])
            eq('created-1', f.sent[2][2].pullRequestReviewId)
            eq('APPROVE', f.sent[2][2].event)
            eq(2, #f.sent)
            sync.writers[s.writer.path] = nil
            sync.attach(s)
            remote.last_submitted = nil -- GitHub history has not caught up yet.
            submit.start(s)
            assert(content():find('Your last review on this revision: Approved', 1, true))
            press('j<CR>')
            publish()
            eq(2, #f.sent)
            assert(f.notices[#f.notices]:find('already submitted', 1, true))
            press('q')
            remote.review = { id = 'created-1', state = 'PENDING', commit = { oid = 'head' } }
            submit.start(s)
            eq(nil, s.writer.submission)
            assert(f.notices[#f.notices]:find('already submitted', 1, true))
            eq(2, #f.sent)
        end)
    end)

    it('suppresses duplicate feedback found on GitHub, but permits a new summary or new drafts', function()
        fixture(function(s, remote, f)
            remote.last_submitted = {
                id = 'earlier',
                state = 'COMMENTED',
                body = 'Thanks',
                viewerDidAuthor = true,
                commit = { oid = 'head' },
            }
            remote.comments = {}
            submit.start(s)
            press('iThanks<Esc>')
            publish()
            eq({}, f.sent)
            assert(f.notices[#f.notices]:find('already submitted', 1, true))
            press('i again<Esc>')
            publish()
            eq('Thanks again', f.sent[1][2].body)
            remote.review = { id = 'different', state = 'PENDING', commit = { oid = 'head' }, body = 'Thanks again' }
            remote.comments = { id2 = { id = 'id2', body = 'New feedback' } }
            submit.start(s)
            publish()
            eq('different', f.sent[2][2].pullRequestReviewId)
            eq(2, #f.sent)
        end)
    end)

    it('prefers a confirmed local receipt to lagging history but honors a later dismissal', function()
        fixture(function(s, remote, f)
            remote.author.login = 'author'
            local old =
                { id = 'old', state = 'COMMENTED', body = 'Earlier', viewerDidAuthor = true, commit = { oid = 'head' } }
            remote.last_submitted = old
            submit.start(s)
            press('j<CR>')
            publish()
            local sent = remote.last_submitted
            eq('APPROVED', sent.state)
            remote.last_submitted = old
            submit.start(s)
            press('j<CR>')
            publish()
            eq(1, #f.sent)
            press('q')
            remote.last_submitted = sent
            sent.state = 'DISMISSED'
            submit.start(s)
            press('j<CR>')
            publish()
            eq('start', f.sent[2][1])
            eq('APPROVE', f.sent[3][2].event)
        end)
    end)

    it('allows approvals on new commits and after a dismissal', function()
        for _, prior in ipairs({ { 'old', 'APPROVED' }, { 'head', 'DISMISSED' } }) do
            fixture(function(s, remote, f)
                remote.author.login = 'author'
                remote.comments = {}
                remote.last_submitted = {
                    id = 'previous',
                    state = prior[2],
                    body = '',
                    viewerDidAuthor = true,
                    commit = { oid = prior[1] },
                }
                submit.start(s)
                press('j<CR>')
                publish()
                eq('APPROVE', f.sent[1][2].event)
            end)
        end
    end)

    it('rejects a review published from another client during preview or queue delay', function()
        for _, read in ipairs({ 2, 3 }) do
            fixture(function(s, remote, f)
                f.queued = true
                f.on_read = function(n)
                    if n == read then
                        remote.last_submitted = {
                            id = 'other',
                            state = 'COMMENTED',
                            body = 'sent',
                            viewerDidAuthor = true,
                            commit = { oid = 'head' },
                        }
                    end
                end
                submit.start(s)
                publish()
                eq(read, f.reads)
                eq({}, f.sent)
                eq(nil, s.writer.data.in_flight)
                assert(f.notices[#f.notices]:find('changed', 1, true))
            end)
        end
    end)

    it('recovers a lost response by exact ID and ends the request instead of opening a new review', function()
        fixture(function(s, remote, f)
            f.unknown = 'submit'
            remote.author.login = 'author'
            submit.start(s)
            press('j<CR>')
            publish()
            eq('submit', journal.read(s.writer.path).in_flight.action)
            eq(1, #f.sent)
            f.real_sync = true
            submit.start(s)
            assert(vim.wait(2000, function()
                return not s.writer.submission
            end, 10))
            eq('pending-1', f.verified)
            eq('pending-1', journal.read(s.writer.path).last_submission.id)
            eq(nil, s.writer.data.in_flight)
            eq(1, #f.sent)
            assert(f.notices[#f.notices]:find('no second review', 1, true))
        end)
    end)

    it('keeps an uncertain submission paused when a different review has the same body and verdict', function()
        fixture(function(s, remote, f)
            f.unknown = 'submit'
            submit.start(s)
            press('iDone<Esc>')
            publish()
            remote.last_submitted.id = 'not-the-verified-review'
            f.real_sync = true
            submit.start(s)
            assert(vim.wait(2000, function()
                return not s.writer.submission
            end, 10))
            eq('pending-1', f.verified)
            eq('pending-1', journal.read(s.writer.path).in_flight.id)
            eq(nil, s.writer.data.last_submission)
            eq(1, #f.sent)
        end)
    end)

    it('refuses a changed head', function()
        scenario(function(remote)
            remote.head_oid = 'head-2'
        end, false)
    end)
end)
