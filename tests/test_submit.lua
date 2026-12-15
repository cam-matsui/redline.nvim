local api = vim.api
local gh = require('redline.github')
local sync = require('redline.sync')
local input = require('redline.ui.input')
local git = require('redline.git')

local function scenario(change, action)
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, 'p')
    local pr = { node_id = 'submit-' .. tostring(vim.uv.hrtime()), head_oid = 'head', base_oid = 'base', number = 9 }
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
    local mutations, calls, warnings, verdicts = {}, 0, {}, nil
    local orig = {
        pending = gh.pending,
        mutate = gh.mutate,
        retry = sync.retry,
        resolve = git.resolve,
        open = input.open,
        select = vim.ui.select,
        confirm = vim.fn.confirm,
        notify = vim.notify,
    }
    gh.pending = function(_, cb)
        calls = calls + 1
        if calls == 2 and change then
            change(remote, s)
        end
        cb(vim.deepcopy(remote))
    end
    gh.mutate = function(_, name, args, cb)
        mutations[#mutations + 1] = { name, args }
        cb({ id = args.pullRequestReviewId, state = 'COMMENTED' })
    end
    sync.retry = function(_, cb)
        cb(true)
    end
    git.resolve = function(_, _, cb)
        cb('head')
    end
    input.open = function(opts)
        opts.on_confirm({ 'Summary' })
    end
    vim.ui.select = function(options, _, cb)
        verdicts = options
        cb(options[1])
    end
    vim.fn.confirm = function()
        return 1
    end
    vim.notify = function(msg)
        warnings[#warnings + 1] = msg
    end
    local ok, err = xpcall(function()
        require('redline.submit').start(s)
        local preview = table.concat(api.nvim_buf_get_lines(0, 0, -1, false), '\n')
        assert(preview:find('Browser-authored draft', 1, true))
        assert(preview:find('new.txt: Not in the PR diff', 1, true))
        api.nvim_feedkeys(vim.keycode('<CR>'), 'xt', false)
        eq({ 'COMMENT' }, verdicts)
        eq(2, calls)
        if action then
            eq(1, #mutations)
            eq('submit', mutations[1][1])
            eq({ pullRequestReviewId = 'pending-1', event = 'COMMENT', body = 'Summary' }, mutations[1][2])
        else
            eq({}, mutations)
            assert(#warnings > 0, 'expected a preflight refusal')
        end
    end, debug.traceback)
    gh.pending, gh.mutate, sync.retry, git.resolve = orig.pending, orig.mutate, orig.retry, orig.resolve
    input.open, vim.ui.select, vim.fn.confirm, vim.notify = orig.open, orig.select, orig.confirm, orig.notify
    sync.writers[w.path] = nil
    vim.fn.delete(w.path)
    vim.fn.delete(root, 'rf')
    assert(ok, err)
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
    it('refuses a changed head', function()
        scenario(function(remote)
            remote.head_oid = 'head-2'
        end, false)
    end)
end)
