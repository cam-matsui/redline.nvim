-- Thread grouping and ordering for inline comment display.

local threads = require('redline.ui.threads')

local function remote(gh_id, reply_to, at)
    return {
        id = -gh_id,
        remote = { gh_id = gh_id, in_reply_to = reply_to, author = 'a', created_at = at },
    }
end

describe('threads._thread_key', function()
    it('gives a standalone draft its own key', function()
        eq('d7', threads._thread_key({ id = 7 }))
    end)

    it('groups a remote reply with its root', function()
        local root = remote(100, nil, '2026-07-01T00:00:00Z')
        local reply = remote(101, 100, '2026-07-02T00:00:00Z')
        eq(threads._thread_key(root), threads._thread_key(reply))
    end)

    it('groups a draft reply with the remote root it answers', function()
        local root = remote(100, nil, '2026-07-01T00:00:00Z')
        local draft_reply = { id = 5, reply_to = 100 }
        eq(threads._thread_key(root), threads._thread_key(draft_reply))
    end)
end)

describe('threads._thread_order', function()
    it('sorts remote comments oldest-first', function()
        local a = remote(100, nil, '2026-07-01T09:00:00Z')
        local b = remote(101, 100, '2026-07-02T09:00:00Z')
        assert(threads._thread_order(a, b), 'older remote sorts before newer')
        assert(not threads._thread_order(b, a), 'and not the reverse')
    end)

    it('puts existing remote comments before local drafts', function()
        local r = remote(100, nil, '2026-07-01T09:00:00Z')
        local d = { id = 1 }
        assert(threads._thread_order(r, d), 'remote before draft')
        assert(not threads._thread_order(d, r), 'draft after remote')
    end)

    it('sorts drafts by creation order', function()
        assert(threads._thread_order({ id = 1 }, { id = 2 }), 'earlier draft first')
    end)

    it('produces oldest-first, newest-last when sorted', function()
        local list = {
            { id = 9 }, -- a fresh draft reply (newest)
            remote(101, 100, '2026-07-02T09:00:00Z'),
            remote(100, nil, '2026-07-01T09:00:00Z'),
        }
        table.sort(list, threads._thread_order)
        eq(100, list[1].remote.gh_id) -- oldest original on top
        eq(101, list[2].remote.gh_id)
        eq(9, list[3].id) -- newest draft reply at the bottom
    end)
end)

local config = require('redline.config')
local api = vim.api

local function with_config(fn)
    local saved = config.get()
    local ok, err = xpcall(fn, debug.traceback)
    config.setup(saved)
    assert(ok, err)
end

local function presentation(comments, overrides)
    local s = { comments = comments, expanded = overrides }
    local shown = { entry = { path = 'review.txt' } }
    return threads.marks(s, 'RIGHT', api.nvim_get_current_buf(), api.nvim_get_current_win(), shown)
end

local function comment(id, extra)
    return vim.tbl_extend('force', {
        id = id,
        body = 'Comment ' .. id,
        state = 'draft',
        path = 'review.txt',
        line = 1,
        side = 'RIGHT',
    }, extra or {})
end

describe('thread display settings', function()
    it('validates the public configuration and uses unresolved by default', function()
        with_config(function()
            local setup = require('redline').setup
            setup()
            eq('unresolved', config.get().threads.expanded)
            for _, invalid in ipairs({ 'open', false, 1, {} }) do
                local ok, err = pcall(setup, { threads = { expanded = invalid } })
                assert(not ok and tostring(err):find('threads.expanded', 1, true))
            end
            assert(not pcall(setup, { threads = false }))
            eq('unresolved', config.get().threads.expanded)
        end)
    end)

    it('applies all three modes to GitHub, local, pending and draft threads', function()
        with_config(function()
            local comments = {
                comment(1, { remote = { author = 'alice', thread_id = 'A' } }),
                comment(2, { remote = { author = 'bob', thread_id = 'B' }, is_resolved = true }),
                comment(3, { local_thread = 3, is_resolved = true }),
                comment(
                    4,
                    { pending_thread = 'P', state = 'pending', kind = 'suggestion', body = '```suggestion\nnew\n```' }
                ),
                comment(5),
                comment(6, { local_thread = 6 }),
                comment(7, { local_thread = 6 }),
                comment(8, { subject_type = 'FILE' }),
                comment(9, { is_outdated = true }),
            }
            for mode, expected in pairs({
                unresolved = { true, false, false, true, true, true },
                all = { true, true, true, true, true, true },
                none = { false, false, false, false, false, false },
            }) do
                config.setup({ threads = { expanded = mode } })
                local marks = presentation(comments)
                eq(#expected, #marks)
                for i, open in ipairs(expected) do
                    eq(open, marks[i].virtual ~= nil, mode .. ': thread ' .. i)
                    eq(not open, marks[i].overlay ~= nil)
                end
                if mode == 'unresolved' then
                    assert(marks[2].overlay.virt_text[1][1]:find('resolved', 1, true))
                    eq('RedlineCardSuggest', marks[4].virtual.virt_lines[3][2][2])
                    eq(5, #marks[6].virtual.virt_lines, 'a reply belongs to the root card')
                end
            end
        end)
    end)

    it('keeps a manual collapse when a draft receives its pending GitHub thread ID', function()
        with_config(function()
            config.setup({})
            local draft = comment(1, { sync_key = 'manual:one' })
            local overrides = { [threads._thread_key(draft)] = false }
            draft.id, draft.pending_thread, draft.state = draft.sync_key, 'T', 'pending'
            assert(presentation({ draft }, overrides)[1].overlay)
            assert(presentation({ draft })[1].virtual, 'override leaked to another session')
            overrides[threads._thread_key(draft)] = true
            assert(presentation({ draft }, overrides)[1].virtual)
        end)
    end)

    it('exposes remapped thread actions in Help and leaves occupied mappings alone', function()
        with_config(function()
            vim.cmd('runtime plugin/redline.lua')
            local keymaps = { toggle_threads = '<leader>z1', toggle_all_threads = '<leader>z2' }
            config.setup({ keymaps = keymaps })
            eq('<Plug>(ReviewToggleThreads)', vim.fn.maparg('<leader>z1', 'n'))
            eq('<Plug>(ReviewToggleAllThreads)', vim.fn.maparg('<leader>z2', 'n'))
            require('redline.command').help()
            local help = table.concat(api.nvim_buf_get_lines(0, 0, -1, false), '\n')
            vim.cmd.close()
            assert(help:match('z1 +:Review toggle%-threads'))
            assert(help:match('z2 +:Review toggle%-all%-threads'))
            vim.keymap.set('n', '<leader>z2', '<Nop>')
            config.setup({ keymaps = keymaps })
            local mapped = vim.fn.maparg('<leader>z2', 'n')
            vim.keymap.del('n', '<leader>z2')
            eq('<Nop>', mapped)
            config.setup({ keymaps = { enabled = false } })
            eq('', vim.fn.maparg('<leader>z1', 'n'))
            eq('', vim.fn.maparg('<leader>rT', 'n'))
        end)
    end)
end)
