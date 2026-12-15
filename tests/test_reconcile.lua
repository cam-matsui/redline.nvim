local planner = require('redline.reconcile')
local compiler = require('redline.suggestions')
local recovery = require('redline.recovery')

local function proposal(a, b)
    local lines = { 'replacement ' .. a .. '-' .. b }
    return {
        generated = true,
        path = 'lib/main.py',
        side = 'RIGHT',
        start_line = a,
        line = b,
        body = compiler.body(lines),
        replacement = lines,
    }
end

local function desired(items)
    local data =
        { wanted = {}, owned = {}, submitted = {}, blocked = {}, transforms = {}, conflicts = {}, dismissed = {} }
    for _, p in ipairs(items) do
        data.wanted[planner.key(p)] = p
    end
    return data
end

describe('suggestion reconciliation planning', function()
    it('separates independent replacements from a merge, a split and an exact match without mutating inputs', function()
        local before = desired({ proposal(1, 1), proposal(4, 4), proposal(6, 6), proposal(9, 12), proposal(15, 15) })
        local original = vim.deepcopy(before)
        local after = { proposal(1, 2), proposal(4, 6), proposal(9, 9), proposal(11, 12), proposal(15, 15) }
        local new, moves, err = planner.project(before, 'lib/main.py', after)
        eq(nil, err)
        eq(
            { 'REPLACE_COMMENT', 'MERGE_COMMENTS', 'SPLIT_COMMENT' },
            vim.tbl_map(function(g)
                return g.kind
            end, moves)
        )
        eq(5, vim.tbl_count(new))
        eq(original, before)
        new[planner.key(after[1])].body = 'changed'
        eq(proposal(1, 2), after[1])
    end)

    it('pauses ambiguous many-to-many spans and never guesses by proximity', function()
        local data = desired({ proposal(1, 4), proposal(6, 10) })
        local _, _, err = planner.project(data, 'lib/main.py', { proposal(2, 7), proposal(9, 10) })
        assert(err:find('Ambiguous'))
        local _, moves = planner.project(data, 'lib/main.py', { proposal(11, 12) })
        eq({}, moves)
    end)

    it('never adopts or duplicates an overlapping external suggestion, even with an identical body', function()
        local p = proposal(7, 9)
        local data = desired({ p })
        local browser = { id = 'web', body = p.body, path = p.path, startLine = 5, line = 7, state = 'PENDING' }
        local state = { comments = { web = browser } }
        local conflict = planner.plan(data, state)
        eq('CONFLICT', conflict.kind)
        local issue = recovery.describe(data, state, conflict)
        eq(browser.body, issue.remote.body)
        eq(false, recovery.resolve(data, issue, 'local', issue.proposed))
        assert(recovery.resolve(data, issue, 'github'))
        eq('NO_ACTION', planner.plan(data, state).kind)
        eq({}, data.owned)
        eq({}, planner.project(data, p.path, { p }))
        eq(browser, state.comments.web)
    end)

    it('checks the whole ownership set before starting any unrelated write', function()
        local data = desired({ proposal(1, 1), proposal(7, 9) })
        local k = planner.key(proposal(7, 9))
        data.owned[k] = { id = 'gone', path = 'lib/main.py', generated = true }
        local op = planner.plan(data, { comments = {} })
        eq('CONFLICT', op.kind)
        eq(k, op.key)
    end)

    it('does not dispatch a declined operation through the real GitHub queue', function()
        local github = require('redline.github')
        local original = github.gql
        local sent, cancelled = false, false
        github.gql = function()
            sent = true
        end
        local ok, err = pcall(function()
            github.mutate({}, 'delete', { id = 'do-not-delete' }, function(_, _, _, stopped)
                cancelled = stopped
            end, function(_, ready)
                ready(false)
            end)
            assert(vim.wait(3000, function()
                return cancelled
            end, 10))
            eq(false, sent)
        end)
        github.gql = original
        assert(ok, err)
    end)
end)
