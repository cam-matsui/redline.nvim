local migration = require('redline.migration')
local original = { path = 'old.lua', side = 'RIGHT', line = 2, body = 'Consider this', subject_type = 'LINE' }
local entry = { path = 'new.lua', old_path = 'old.lua', verified = true }
local patch = '@@ -1,2 +1,3 @@\n+added\n a\n b'

describe('explicit migration', function()
    it('translates a verified renamed range without changing its original anchor', function()
        local p = assert(migration.translate(original, { 'a', 'b' }, { 'added', 'a', 'b' }, entry, patch, {}))
        eq('new.lua', p.path)
        eq(3, p.line)
        eq(2, original.line)
        eq('old.lua', original.path)
    end)
    it('refuses rewritten lines, unverified patches and gone threads', function()
        eq(nil, migration.translate(original, { 'a', 'b' }, { 'a', 'rewrite' }, entry, patch, {}))
        eq(nil, migration.translate(original, { 'a', 'b' }, { 'a', 'b' }, entry, nil, {}))
        local p = vim.tbl_extend('force', original, { reply_to = 'thread' })
        eq(nil, migration.translate(p, nil, nil, nil, nil, {}))
        local reply = migration.translate(
            p,
            nil,
            nil,
            nil,
            nil,
            {
                {
                    remote = { thread_id = 'thread' },
                    viewer_can_reply = true,
                    path = 'new.lua',
                    line = 7,
                    side = 'RIGHT',
                },
            }
        )
        eq(7, reply.line)
        eq('thread', reply.reply_to)
    end)
    it('never copies owned pending or published drafts and does not assume ownership by matching text', function()
        local data = { wanted = {}, owned = {} }
        for _, k in ipairs({ 'pending', 'published', 'new', 'duplicate' }) do
            data.wanted[k] = { path = entry.path, body = k, subject_type = 'FILE' }
        end
        data.owned.pending = { id = 'P' }
        data.owned.published = { id = 'C' }
        local remote = { comments = { P = { id = 'P' } } }
        local threads = {
            { remote = { node_id = 'C' } },
            { remote = { node_id = 'X' }, state = 'pending', body = 'duplicate', path = entry.path },
        }
        local actual
        migration.drafts(
            { writer = { data = data } },
            { writer = { data = { wanted = {} } }, files = { entry }, pr = { patches = {} } },
            remote,
            threads,
            function(items)
                actual = items
            end
        )
        assert(vim.wait(1500, function()
            return actual
        end, 5))
        local copyable = {}
        for _, item in ipairs(actual) do
            if item.draft then
                copyable[#copyable + 1] = item.draft.sync_key
            end
        end
        eq({ 'new' }, copyable)
        eq('P', data.owned.pending.id)
    end)
end)
