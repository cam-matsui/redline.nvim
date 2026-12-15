local api = vim.api
local comments = require('redline.comments')
local sessions = require('redline.session')
local github = require('redline.github')
local input = require('redline.ui.input')
local sync = require('redline.sync')

local function fixture(fn)
    local tab = api.nvim_get_current_tabpage()
    local s = {
        pr = { node_id = 'PR_' .. vim.uv.hrtime(), head_oid = 'head', base_oid = 'base' },
        root = vim.fn.getcwd(),
        comments = {},
        files = {},
        source = {},
        layout = {},
    }
    local saved = {
        tabs = sessions.tabs[tab],
        context = sessions.context,
        open = input.open,
        select = vim.ui.select,
        notify = vim.notify,
        comment = github.comment,
        pending = github.pending,
        mutate = github.mutate,
        retry = sync.retry,
    }
    sessions.tabs[tab] = s
    local w = sync.attach(s)
    local ok, err = xpcall(function()
        fn(s, w)
    end, debug.traceback)
    sessions.tabs[tab], sessions.context = saved.tabs, saved.context
    input.open, vim.ui.select, vim.notify = saved.open, saved.select, saved.notify
    github.comment, github.pending, github.mutate, sync.retry = saved.comment, saved.pending, saved.mutate, saved.retry
    sync.writers[w.path] = nil
    vim.fn.delete(w.path)
    assert(ok, err)
end

local function remark(id, author, can_update)
    return {
        id = id,
        path = 'a.py',
        line = 1,
        side = 'RIGHT',
        state = 'submitted',
        body = 'Body of ' .. id,
        remote = { node_id = id, author = author, can_update = can_update, updated_at = 'v1', review_id = 'r' },
    }
end

local function view(s)
    local win, buf = api.nvim_get_current_win(), api.nvim_get_current_buf()
    return {
        session = s,
        path = 'a.py',
        side = 'RIGHT',
        win = win,
        buf = buf,
        shown = { entry = { path = 'a.py' }, pinned = api.nvim_buf_get_lines(buf, 0, -1, false) },
    }
end

local function edit_fixture(s)
    local sent, warnings = {}, {}
    local remote = {}
    vim.notify = function(msg)
        warnings[#warnings + 1] = msg
    end
    input.open = function(opts)
        opts.on_confirm({ 'Amended' })
    end
    github.comment = function(_, id, cb)
        cb(remote[id])
    end
    github.mutate = function(_, action, args, cb, guard)
        assert(guard, 'comment updates require a fresh read at dispatch')
        guard(true, function(ok, why)
            if not ok then
                return cb(nil, why, false, true)
            end
            eq('update', action)
            local id = args.pullRequestReviewCommentId
            sent[#sent + 1] = id
            local c = assert(remote[id])
            c.body, c.updatedAt = args.body, 'v2'
            cb(c)
        end)
    end
    local function item(c, status)
        remote[c.id] = {
            id = c.id,
            body = c.body,
            updatedAt = 'v1',
            viewerCanUpdate = true,
            state = status or 'SUBMITTED',
            pullRequest = { id = s.pr.node_id },
            pullRequestReview = { id = 'r' },
        }
        return remote[c.id]
    end
    return sent, warnings, item
end

describe('review comment editing', function()
    it('skips a noneditable root and edits your reply on the same line directly', function()
        fixture(function(s)
            local sent, _, item = edit_fixture(s)
            local root, reply = remark('root', 'other', false), remark('reply', 'you', true)
            reply.remote.in_reply_to = root.id
            s.comments = { root, reply }
            item(root)
            item(reply)
            sessions.context = function()
                return view(s)
            end
            vim.ui.select = function()
                error('only one editable comment')
            end
            api.nvim_win_set_cursor(0, { 1, 0 })
            comments.edit_at_cursor()
            eq({ 'reply' }, sent)
            eq('Amended', reply.body)
            eq('Body of root', root.body)
        end)
    end)

    it('lets you pick overlapping drafts and published replies independently', function()
        fixture(function(s)
            local sent, _, item = edit_fixture(s)
            local first, second = remark('first', 'you', true), remark('second', 'you', true)
            first.state = 'pending'
            s.comments = { first, second }
            item(first, 'PENDING')
            item(second)
            sessions.context = function()
                return view(s)
            end
            vim.ui.select = function(options, opts, cb)
                eq(2, #options)
                assert(opts.format_item(options[1]):find('pending', 1, true))
                assert(opts.format_item(options[2]):find('published', 1, true))
                cb(second)
            end
            api.nvim_win_set_cursor(0, { 1, 0 })
            comments.edit_at_cursor()
            eq({ 'second' }, sent)
        end)
    end)

    it('refuses a browser change, lost permissions, and publishing since the preview', function()
        fixture(function(s)
            local sent, warnings, item = edit_fixture(s)
            local c = remark('draft', 'you', true)
            c.state = 'pending'
            local fresh = item(c, 'PENDING')
            fresh.updatedAt = 'edited-in-browser'
            comments.edit(c, s)
            assert(warnings[#warnings]:find('changed on GitHub', 1, true))
            fresh.updatedAt, fresh.viewerCanUpdate = 'v1', false
            comments.edit(c, s)
            assert(warnings[#warnings]:find('no longer allows', 1, true))
            fresh.viewerCanUpdate, fresh.state = true, 'SUBMITTED'
            comments.edit(c, s)
            assert(warnings[#warnings]:find('changed on GitHub', 1, true))
            eq({}, sent)
        end)
    end)

    it('edits a pending review preview by ID and rebuilds it without a submit mutation', function()
        fixture(function(s, w)
            local sent, _, item = edit_fixture(s)
            local c = remark('draft', 'you', true)
            local api_comment = item(c, 'PENDING')
            api_comment.path, api_comment.line = 'a.py', 1
            local state = {
                head_oid = 'head',
                base_oid = 'base',
                state = 'OPEN',
                viewer = { id = 'v', login = 'you' },
                review = { id = 'r', state = 'PENDING', body = '', commit = { oid = 'head' } },
                comments = { draft = api_comment },
            }
            w.data.viewer, w.data.review = 'v', 'r'
            github.pending = function(_, cb)
                cb(vim.deepcopy(state))
            end
            sync.retry = function(_, cb)
                cb(true)
            end
            require('redline.submit').start(s)
            local win = api.nvim_get_current_win()
            assert(vim.w[win].redline_modal)
            api.nvim_feedkeys(vim.keycode('j<CR>iA local summary<Esc>'), 'xt', false)
            assert(vim.fn.search('Body of draft', 'w') > 0)
            api.nvim_feedkeys(vim.keycode('e<Esc>ccAmended<C-s>'), 'xt', false)
            eq({ 'draft' }, sent)
            eq(win, api.nvim_get_current_win())
            local lines = table.concat(api.nvim_buf_get_lines(0, 0, -1, false), '\n')
            assert(lines:find('Amended', 1, true) and lines:find('1 pending GitHub comment', 1, true))
            assert(lines:find('A local summary', 1, true) and lines:find('●  Approve', 1, true))
            eq('PENDING', api_comment.state)
            vim.cmd.close()
        end)
    end)

    it('uses the journal for a created suggestion and never edits generated code directly', function()
        fixture(function(s, w)
            local c = remark('suggestion', 'you', true)
            c.state = 'PENDING'
            c.viewerCanUpdate = true
            c.updatedAt = 'v1'
            w.data.owned.generation = { id = c.id, body = c.body, updated = 'v1' }
            w.data.wanted.generation =
                { body = c.body, generated = true, prose = 'Existing explanation', replacement = { 'saved code' } }
            local proposal = assert(comments.pending_edit(s, { review = { id = 'r' } }, c))
            eq('generation', proposal.sync_key)
            eq(nil, proposal.remote)
            input.open = function(opts)
                assert(opts.title:find('explanation', 1, true))
                eq({ 'Existing explanation' }, opts.initial)
                assert(type(opts.on_confirm) == 'function')
            end
            comments.edit(proposal, s)
        end)
    end)
end)
