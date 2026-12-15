-- PR overview rendering: a synthetic PR JSON should produce readable lines
-- with the expected sections.

local overview = require('redline.ui.overview')

local PR = {
    number = 42,
    title = 'Add a widget',
    url = 'https://github.com/o/r/pull/42',
    state = 'OPEN',
    isDraft = false,
    author = { login = 'alice' },
    body = 'This adds a widget.\n\nIt is very useful.',
    baseRefName = 'main',
    headRefName = 'feature',
    additions = 10,
    deletions = 2,
    changedFiles = 3,
    mergeable = 'MERGEABLE',
    reviewDecision = 'CHANGES_REQUESTED',
    commits = {
        { oid = 'abcdef1234567890', messageHeadline = 'First', authors = { { login = 'alice' } } },
        { oid = '1234567890abcdef', messageHeadline = 'Second', authors = { { login = 'bob' } } },
    },
    statusCheckRollup = {
        { name = 'build', status = 'COMPLETED', conclusion = 'SUCCESS' },
        { name = 'lint', status = 'COMPLETED', conclusion = 'FAILURE' },
        { context = 'legacy-ci', state = 'PENDING' },
    },
    comments = {
        { author = { login = 'bob' }, body = 'Please fix lint.', createdAt = '2026-07-01T10:00:00Z' },
    },
}

describe('overview render', function()
    local lines = overview._render(PR)
    local text = table.concat(lines, '\n')

    it('shows the header with number and title', function()
        assert(text:find('#42  Add a widget', 1, true), 'header present')
    end)

    it('shows the merge direction and review decision', function()
        assert(text:find('@alice wants to merge feature → main', 1, true), 'merge direction')
        assert(text:find('CHANGES REQUESTED', 1, true), 'review decision')
    end)

    it('renders each section', function()
        for _, s in ipairs({ 'Description', 'Checks (3)', 'Commits (2)', 'Conversation (1)' }) do
            assert(text:find(s, 1, true), 'section ' .. s)
        end
    end)

    it('lists commits with short shas', function()
        assert(text:find('abcdef12', 1, true), 'first sha')
        assert(text:find('First', 1, true), 'first message')
    end)

    it('includes check names and the conversation comment', function()
        assert(text:find('build', 1, true), 'check name')
        assert(text:find('Please fix lint.', 1, true), 'comment body')
    end)

    it('shows the pinned comparison, nullable stack decisions and full check links at narrow widths', function()
        local pr = vim.deepcopy(PR)
        pr.pinned, pr.headRefOid = '123456789', '987654321'
        pr.stack = {
            number = 8,
            baseRefName = 'main',
            position = 1,
            size = 1,
            entries = {
                {
                    position = 1,
                    pullRequest = {
                        number = 42,
                        title = PR.title,
                        state = 'OPEN',
                        reviewDecision = vim.NIL,
                        url = PR.url,
                    },
                },
            },
        }
        pr.statusCheckRollup[1].detailsUrl = 'https://example.org/some/very/long/url/to/check'
        local rows, _, links = overview._render(pr, 24)
        local content = table.concat(rows, '\n')
        assert(content:find('comparison changed', 1, true))
        assert(content:find('Stack #8 · 1 of 1', 1, true))
        assert(not content:find('vim.NIL', 1, true))
        assert(vim.list_contains(vim.tbl_values(links), pr.statusCheckRollup[1].detailsUrl))
    end)

    it('sizes the PR modal before loading, keeps cursor position and reflows on resize', function()
        local api = vim.api
        local sessions, gh, github = require('redline.session'), require('redline.gh'), require('redline.github')
        local tab = api.nvim_get_current_tabpage()
        local old, view, stack = sessions.tabs[tab], gh.pr_overview, github.stack
        local cols, lines = vim.o.columns, vim.o.lines
        local deliver, details, win, opened
        local open = vim.ui.open
        vim.ui.open = function(url)
            opened = url
        end
        gh.pr_overview = function(_, _, cb)
            deliver = cb
        end
        github.stack = function(_, cb)
            details = cb
        end
        sessions.tabs[tab] = { source = {}, pr = vim.tbl_extend('force', PR, { head_oid = 'abcdef1234' }), layout = {} }
        local ok, err = xpcall(function()
            vim.o.columns, vim.o.lines = 170, 56
            overview.open()
            win = api.nvim_get_current_win()
            local buf = api.nvim_win_get_buf(win)
            local initial = api.nvim_win_get_config(win)
            assert(initial.width > 90 and initial.height > 35, 'PR modal too small while loading')
            vim.schedule(function()
                local response = vim.deepcopy(PR)
                response.body = string.rep('A paragraph that wraps differently as the window gets narrower.\n', 64)
                response.statusCheckRollup[1].detailsUrl = 'https://example.org/build/7'
                deliver(response)
            end)
            assert(vim.wait(500, function()
                return api.nvim_buf_line_count(buf) > 10
            end, 5))
            eq(initial.height, api.nvim_win_get_height(win))
            local function find(key)
                for i, line in ipairs(api.nvim_buf_get_lines(buf, 0, -1, false)) do
                    if line:find(key, 1, true) then
                        return i
                    end
                end
                error('missing ' .. key)
            end
            api.nvim_win_set_cursor(win, { find('✓ build'), 0 })
            api.nvim_win_call(win, function()
                vim.cmd('normal! zt')
            end)
            local function near_top()
                local top = api.nvim_win_call(win, vim.fn.winsaveview).topline
                assert(math.abs(top - find('✓ build')) <= 2, 'viewport lost its place')
            end
            near_top()
            details({ number = 1, position = 1, size = 1, baseRefName = 'main', entries = {} })
            eq(find('✓ build'), api.nvim_win_get_cursor(win)[1])
            near_top()
            local desc = find('── Description')
            local wide = #api.nvim_buf_get_lines(buf, desc - 1, desc, false)[1]
            -- A headless fixture has no attached UI to emit WinScrolled.
            api.nvim_exec_autocmds('WinScrolled', { pattern = tostring(win) })
            vim.o.columns, vim.o.lines = 70, 31
            api.nvim_exec_autocmds('VimResized', {})
            eq(find('✓ build'), api.nvim_win_get_cursor(win)[1])
            near_top()
            assert(#api.nvim_buf_get_lines(buf, desc - 1, desc, false)[1] < wide)
            api.nvim_feedkeys('gx', 'xt', false)
            eq('https://example.org/build/7', opened)
            api.nvim_win_set_cursor(win, { 1, 0 })
            api.nvim_feedkeys('gx', 'xt', false)
            eq(PR.url, opened)
            assert(api.nvim_win_get_width(win) < initial.width and api.nvim_win_get_height(win) < initial.height)
            local _, small = overview.show({ 'short' }, {}, ' Test ')
            eq(2, api.nvim_win_get_height(small))
            api.nvim_win_close(small, false)
        end, debug.traceback)
        if win and api.nvim_win_is_valid(win) then
            api.nvim_win_close(win, false)
        end
        vim.o.columns, vim.o.lines = cols, lines
        sessions.tabs[tab], gh.pr_overview, github.stack = old, view, stack
        vim.ui.open = open
        assert(ok, err)
    end)

    it('renders cached PR and stack data before refresh, ignoring stale requests across opens', function()
        local api = vim.api
        local sessions, gh, github = require('redline.session'), require('redline.gh'), require('redline.github')
        local tab = api.nvim_get_current_tabpage()
        local saved, view, stack, open = sessions.tabs[tab], gh.pr_overview, github.stack, vim.ui.open
        local overview_data, stack_data, url, win
        gh.pr_overview = function(_, _, cb)
            overview_data = cb
        end
        github.stack = function(_, cb)
            stack_data = cb
        end
        vim.ui.open = function(link)
            url = link
        end
        local function start()
            overview.open()
            win = api.nvim_get_current_win()
        end
        local function content()
            return table.concat(api.nvim_buf_get_lines(0, 0, -1, false), '\n')
        end
        local function has(text)
            assert(content():find(text, 1, true), 'missing ' .. text)
        end
        local s = { pr = { url = PR.url, number = 42, head_oid = 'head' }, layout = {} }
        sessions.tabs[tab] = s
        local ok, err = xpcall(function()
            start()
            has('Loading PR details')
            local response = vim.deepcopy(PR)
            response.statusCheckRollup[1].detailsUrl = 'https://example.org/build/old'
            overview_data(response)
            stack_data({ number = 18, size = 1, position = 1, baseRefName = 'main', entries = {} })
            has('Stack #18')
            api.nvim_win_close(win, false)
            s.sync_status = 'New sync status'
            start()
            has('Showing cached PR details')
            has('New sync status')
            has('Please fix lint.')
            has('Stack #18')
            assert(not content():find('Loading PR details', 1, true))
            vim.fn.search('✓ build')
            api.nvim_feedkeys('gx', 'xt', false)
            eq(response.statusCheckRollup[1].detailsUrl, url)
            local stale, old_stack = overview_data, stack_data
            api.nvim_win_close(win, false)
            start()
            overview_data(nil)
            stack_data(nil, 'unavailable')
            has('Refresh failed')
            has('Please fix lint.')
            has('Stack #18')
            api.nvim_feedkeys('R', 'xt', false)
            has('Showing cached PR details')
            local fresh = vim.deepcopy(PR)
            fresh.body = 'Updated description'
            overview_data(fresh)
            has('Updated description')
            has('Stack #18')
            stack_data(false)
            stale(response)
            old_stack({ number = 99, size = 1, position = 1, baseRefName = 'main', entries = {} })
            api.nvim_win_close(win, false)
            start()
            has('Updated description')
            assert(not content():find('Stack #', 1, true))
            api.nvim_win_close(win, false)
            sessions.tabs[tab] = { pr = { url = 'https://github.com/other/r/pull/42', number = 42 }, layout = {} }
            start()
            has('Loading PR details')
            assert(not content():find('Updated description', 1, true))
            eq(nil, response.stack, 'cached API data should not be annotated by the renderer')
        end, debug.traceback)
        if win and api.nvim_win_is_valid(win) then
            api.nvim_win_close(win, false)
        end
        sessions.tabs[tab], gh.pr_overview, github.stack, vim.ui.open = saved, view, stack, open
        assert(ok, err)
    end)

    it('handles a missing body and empty conversation', function()
        local empty = vim.tbl_extend('force', PR, { body = '', comments = {} })
        local t = table.concat(overview._render(empty), '\n')
        assert(t:find('(no description)', 1, true), 'no-description placeholder')
        assert(t:find('(no conversation comments)', 1, true), 'empty conversation placeholder')
    end)
end)
