local compiler = require('redline.suggestions')
local coord = require('redline.coordinates')

local base = { 'before', 'target()', 'after' }
local patch = '@@ -1,3 +1,3 @@\n before\n-old()\n+target()\n after'

local function apply(head, proposals)
    local result = vim.deepcopy(head)
    for i = #proposals, 1, -1 do
        local p = proposals[i]
        for _ = p.start_line, p.line do
            table.remove(result, p.start_line)
        end
        for j = #p.replacement, 1, -1 do
            table.insert(result, p.start_line, p.replacement[j])
        end
    end
    return result
end

describe('suggestion compiler', function()
    it('reproduces replacements, insertions at both boundaries, and deletions', function()
        for _, edited in ipairs({
            { 'before', '  replacement()\t', 'after' },
            { 'leading', 'before', 'target()', 'after' },
            { 'before', 'target()', 'after', 'trailing' },
            { 'before', 'after' },
            { 'before', 'line one', 'line two', 'after' },
        }) do
            local proposals, blocked = compiler.compile('target.lua', base, edited, patch)
            eq({}, blocked)
            eq(edited, apply(base, proposals))
        end
    end)

    it('rejects missing patches, differing PR contents and split-range anchors', function()
        local _, missing = compiler.compile('target.lua', base, { 'before', 'edited()', 'after' }, nil)
        eq(1, #missing)
        local _, mismatched =
            compiler.compile('target.lua', base, { 'before', 'edited()', 'after' }, patch:gsub('target', 'wrong'))
        eq(1, #mismatched)
        local rows = compiler.eligible('@@ -1 +1 @@\n-a\n+b\n@@ -2 +2 @@\n-c\n+d', 'RIGHT', { 'b', 'd' })
        eq(false, compiler.valid(rows, 1, 2))
        eq(true, compiler.valid(rows, 2, 2))
    end)

    it('preserves Markdown fences and leaves rewritten ranges unmapped', function()
        eq('````suggestion\n```\n````', compiler.body({ '```' }))
        local changes = coord.hunks(base, { 'new header', 'before', 'rewrite', 'after' })
        eq(2, coord.line(changes, 1))
        eq(nil, coord.line(changes, 2))
        eq(4, coord.line(changes, 3))
        eq(nil, coord.range(changes, 1, 3))
    end)
end)

describe('carry forward edits', function()
    it('projects independent reviewer edits onto a newer head', function()
        local result = compiler.merge(
            base,
            { 'updated title', 'before', 'target()', 'after' },
            { 'before', 'reviewer change', 'after' }
        )
        eq({ 'updated title', 'before', 'reviewer change', 'after' }, result)
    end)
    it('blocks overlap instead of guessing at a new anchor', function()
        local result, reason = compiler.merge(
            base,
            { 'before', 'author edit', 'after' },
            { 'before', 'reviewer edit', 'after' }
        )
        eq(nil, result)
        assert(reason:find('overlap', 1, true))
    end)
end)
