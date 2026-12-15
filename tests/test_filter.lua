-- Owned-files filter: visible_indices decides which files the panel shows.

local session = require('redline.session')

local function fake(files, owned, filter_owned)
    return {
        files = vim.tbl_map(function(p)
            return { path = p, status = 'M', additions = 0, deletions = 0 }
        end, files),
        owned = owned,
        filter_owned = filter_owned,
    }
end

describe('session.visible_indices', function()
    it('shows all files when the filter is off', function()
        local s = fake({ 'a', 'b', 'c' }, { a = true }, false)
        eq({ 1, 2, 3 }, session.visible_indices(s))
    end)

    it('shows only owned files when the filter is on', function()
        local s = fake({ 'a', 'b', 'c' }, { a = true, c = true }, true)
        eq({ 1, 3 }, session.visible_indices(s))
    end)

    it('shows all files when ownership is unknown even if filtering', function()
        local s = fake({ 'a', 'b' }, nil, true)
        eq({ 1, 2 }, session.visible_indices(s))
    end)

    it('does not navigate to hidden files when nothing matches', function()
        local s = fake({ 'a', 'b' }, { z = true }, true)
        eq({}, session.visible_indices(s))
    end)

    it('combines path, pending and unresolved filters and counts local threads once', function()
        local s = fake({ 'abc', 'abc2', 'def' }, nil, false)
        s.filter_path, s.only_unresolved, s.only_drafts = 'ABC', true, true
        s.comments = {
            { path = 'abc', state = 'draft', local_thread = 1 },
            { path = 'abc', state = 'draft', local_thread = 1 },
            { path = 'abc2', state = 'draft', local_thread = 2, is_resolved = true },
            { path = 'def', state = 'pending', pending_thread = 'T' },
        }
        local indexes, counts = session.visible_indices(s)
        eq({ 1 }, indexes)
        eq(1, counts.abc.unresolved)
        eq(2, counts.abc.draft)
    end)
end)
