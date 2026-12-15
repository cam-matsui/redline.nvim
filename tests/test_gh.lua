-- gh.lua is exercised with vim.system stubbed out — no network, no gh binary.

local gh = require('redline.gh')

---Run `fn` with vim.system replaced by a fake that records the call and
---responds with `result`.
local function with_fake_system(result, fn)
    local calls = {}
    local real = vim.system
    vim.system = function(cmd, opts, on_exit)
        table.insert(calls, { cmd = cmd, opts = opts })
        on_exit(result)
    end
    local ok, err = pcall(fn, calls)
    vim.system = real
    assert(ok, err)
end

describe('gh wrapper', function()
    it('flattens paginated --slurp output', function()
        local pages = '[[{"id":1},{"id":2}],[{"id":3}]]'
        with_fake_system({ code = 0, stdout = pages }, function(calls)
            local got
            gh.api('repos/x/y/pulls/1/files', { paginate = true }, function(data)
                got = data
            end)
            vim.wait(1000, function()
                return got ~= nil
            end)
            eq({ { id = 1 }, { id = 2 }, { id = 3 } }, got)
            assert(vim.list_contains(calls[1].cmd, '--paginate'))
            assert(vim.list_contains(calls[1].cmd, '--slurp'))
        end)
    end)

    it('posts JSON bodies via stdin, never argv', function()
        with_fake_system({ code = 0, stdout = '{"id": 9}' }, function(calls)
            local got
            gh.post('repos/x/y/pulls/1/reviews', { event = 'APPROVE', body = 'lgtm' }, {}, function(data)
                got = data
            end)
            vim.wait(1000, function()
                return got ~= nil
            end)
            eq(9, got.id)
            local call = calls[1]
            assert(vim.list_contains(call.cmd, '--method'))
            assert(vim.list_contains(call.cmd, '--input'))
            eq({ body = 'lgtm', event = 'APPROVE' }, vim.json.decode(call.opts.stdin))
        end)
    end)

    it('queries review requests for the authenticated user', function()
        with_fake_system({ code = 0, stdout = '[{"number":7,"title":"x"}]' }, function(calls)
            local got
            gh.review_requests(function(data)
                got = data
            end)
            vim.wait(1000, function()
                return got ~= nil
            end)
            eq(7, got[1].number)
            local cmd = calls[1].cmd
            assert(vim.list_contains(cmd, 'search'))
            assert(vim.list_contains(cmd, 'prs'))
            assert(vim.list_contains(cmd, '--review-requested'))
            assert(vim.list_contains(cmd, '@me'))
        end)
    end)

    it('requests the authenticated viewer’s previous verdict only for submission reads', function()
        local github = require('redline.github')
        local gql = github.gql
        local last = { id = 'prior', state = 'APPROVED', viewerDidAuthor = true, commit = { oid = 'head' } }
        local reads, missing = {}, false
        github.gql = function(_, query, variables, _, _, cb)
            if query:find('viewer { id login }', 1, true) then
                return cb({ viewer = { id = 'user-id', login = 'reviewer' } })
            end
            eq('reviewer', variables.author)
            assert(query:find('lastSubmitted: reviews(author:$author', 1, true))
            reads[#reads + 1] = variables.history
            cb({
                node = {
                    state = 'OPEN',
                    headRefOid = 'head',
                    baseRefOid = 'base',
                    reviews = { nodes = {} },
                    lastSubmitted = variables.history and not missing and { nodes = { last } } or nil,
                },
            })
        end
        local ok, err = pcall(function()
            local pr = { node_id = 'pr' }
            github.pending(pr, function(state)
                eq(nil, state.last_submitted)
            end)
            github.pending(pr, function(state)
                eq(nil, state.review)
                eq(last, state.last_submitted)
            end, { history = true })
            missing = true
            github.pending(pr, function(state, problem)
                eq(nil, state)
                assert(problem:find('previous review', 1, true))
            end, { history = true })
            eq({ false, true, true }, reads)
        end)
        github.gql = gql
        assert(ok, err)
    end)

    it('reports errors without decoding', function()
        with_fake_system({ code = 1, stderr = 'HTTP 422' }, function()
            local err
            gh.post('repos/x/y/pulls/1/reviews', {}, {}, function(data, e)
                err = e or (data == nil and 'nil' or '')
            end)
            vim.wait(1000, function()
                return err ~= nil
            end)
            eq('HTTP 422', err)
        end)
    end)
end)
