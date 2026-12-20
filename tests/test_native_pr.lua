local api = vim.api
local gh = require('redline.gh')
local github = require('redline.github')
local sessions = require('redline.session')

local function git(root, ...)
    local out = vim.system(vim.list_extend({ 'git' }, { ... }), { cwd = root, text = true }):wait()
    assert(out.code == 0, out.stderr)
    return vim.trim(out.stdout or '')
end

local function wait(predicate, what)
    assert(vim.wait(8000, predicate, 10), 'timed out: ' .. what)
end

local function setup(root)
    root = root or vim.fn.tempname()
    vim.fn.mkdir(root, 'p')
    root = vim.uv.fs_realpath(root)
    git(root, 'init', '-b', 'main')
    git(root, 'config', 'user.email', 'test@example.com')
    git(root, 'config', 'user.name', 'Redline Test')
    git(root, 'remote', 'add', 'origin', 'https://github.com/redline-test/example.git')
    vim.fn.writefile({ 'LIMIT = 2' }, root .. '/helper.py')
    vim.fn.writefile({ 'FLAG = True' }, root .. '/other.py')
    vim.fn.writefile({ 'from helper import LIMIT', 'value = LIMIT' }, root .. '/a.py')
    git(root, 'add', '--all')
    git(root, 'commit', '-m', 'base')
    local base = git(root, 'rev-parse', 'HEAD')
    vim.fn.writefile({ 'from helper import LIMIT', 'value = LIMIT + 1' }, root .. '/a.py')
    git(root, 'commit', '-am', 'PR head')
    local head = git(root, 'rev-parse', 'HEAD')
    local patch = git(root, 'diff', base, head, '--', 'a.py'):match('(@@.*)')
    git(root, 'switch', '--detach', base)
    vim.fn.writefile({ 'parallel work' }, root .. '/dirty.txt')
    git(root, 'add', 'dirty.txt')
    return root, base, head, patch
end

-- A deterministic in-process LSP peer. The real Nvim client sends requests
-- with file:// URIs, receives a cross-file definition, and pushes the jumplist.
local function start_lsp(s)
    local methods, hover, closing = {}, false, false
    local client = vim.lsp.start({
        name = 'redline-fixture',
        root_dir = s.root,
        cmd = function(dispatch)
            local id = 0
            return {
                request = function(method, params, cb)
                    id = id + 1
                    methods[method] = params
                    local result
                    if method == 'initialize' then
                        result =
                            { capabilities = { definitionProvider = true, hoverProvider = true, textDocumentSync = 1 } }
                    elseif method == 'textDocument/definition' then
                        result = {
                            uri = vim.uri_from_fname(s.root .. '/helper.py'),
                            range = { start = { line = 0, character = 0 }, ['end'] = { line = 0, character = 5 } },
                        }
                    elseif method == 'textDocument/hover' then
                        result = { contents = 'LIMIT: int' }
                        hover = true
                    end
                    if cb then
                        vim.schedule(function()
                            cb(nil, result)
                        end)
                    end
                    return true, id
                end,
                notify = function()
                    return true
                end,
                is_closing = function()
                    return closing
                end,
                terminate = function()
                    closing = true
                    dispatch.on_exit(0, 0)
                end,
            }
        end,
    })
    assert(client)
    wait(function()
        local c = vim.lsp.get_client_by_id(client)
        return c and c.initialized
    end, 'LSP initialized')
    return client, methods, function()
        return hover
    end
end

describe('native PR workflow', function()
    it('opens a pinned real worktree and navigates, saves, toggles, and undoes in ordinary buffers', function()
        local root, base, head, patch = setup()
        local original_index = git(root, 'diff', '--cached')
        local old_cwd = vim.fn.getcwd()
        local origin = api.nvim_get_current_tabpage()
        local old_view, old_api, old_threads, old_pending, old_mutate =
            gh.pr_view, gh.api, github.threads, github.pending, github.mutate
        local id = 'fixture-' .. tostring(vim.uv.hrtime())
        local url = 'https://github.com/redline-test/example/pull/42'
        local read_events = {}
        local group = api.nvim_create_augroup('redline.test.nativepr', { clear = true })
        api.nvim_create_autocmd('BufReadPost', {
            group = group,
            pattern = '*.py',
            callback = function(event)
                read_events[event.buf] = true
            end,
        })
        gh.pr_view = function(_, _, cb)
            cb({
                url = url,
                id = id,
                number = 42,
                title = 'Native',
                baseRefName = 'main',
                baseRefOid = base,
                headRefOid = head,
            })
        end
        gh.api = function(endpoint, _, cb)
            assert(endpoint:find('/files$', 1), endpoint)
            cb({ { filename = 'a.py', patch = patch, status = 'modified', additions = 1, deletions = 1 } })
        end
        github.threads = function(_, cb)
            cb({})
        end
        local remote = {
            viewer = { id = 'sample', login = 'fixture' },
            head_oid = head,
            base_oid = base,
            state = 'OPEN',
            review = { id = 'review-fixture', state = 'PENDING', commit = { oid = head } },
            comments = {},
        }
        github.pending = function(_, cb)
            cb(vim.deepcopy(remote))
        end
        local sync = require('redline.sync')
        local old_capture = sync.capture
        local saves, mutations = {}, {}
        sync.capture = function(s, path, bytes, err)
            saves[#saves + 1] = { s = s, path = path, bytes = bytes }
            old_capture(s, path, bytes, err)
        end
        github.mutate = function(_, action, input, cb, guard)
            assert(guard)
            guard(true, function(ok, reason)
                assert(ok, reason or 'mutation refused by preflight')
                mutations[#mutations + 1] = { action = action, input = vim.deepcopy(input) }
                eq('create', action)
                eq(remote.review.id, input.pullRequestReviewId)
                local id = 'comment-fixture'
                local draft = {
                    id = id,
                    body = input.body,
                    state = 'PENDING',
                    path = input.path,
                    line = input.line,
                    side = input.side,
                    subjectType = input.subjectType,
                    viewerCanUpdate = true,
                    thread_id = 'thread-fixture',
                    author = { login = remote.viewer.login },
                    updatedAt = 'fixture-v1',
                    pullRequestReview = { id = remote.review.id },
                }
                remote.comments[id] = draft
                cb(vim.deepcopy(draft))
            end)
        end
        local s, client, methods, hover
        local ok, err = xpcall(function()
            vim.cmd('filetype on')
            vim.cmd.cd(vim.fn.fnameescape(root))
            require('redline.source.pr').start(url)
            wait(function()
                local candidate = sessions.current
                if candidate and candidate.pr and candidate.pr.node_id == id and candidate.shown then
                    s = candidate
                    return true
                end
            end, 'native PR tab')
            assert(s.root ~= root)
            eq(head, git(s.root, 'rev-parse', 'HEAD'))
            eq(s.root, vim.fn.getcwd())
            eq(s.root .. '/a.py', api.nvim_buf_get_name(s.layout.right_buf))
            eq('', vim.bo[s.layout.right_buf].buftype)
            eq('python', vim.bo[s.layout.right_buf].filetype)
            assert(read_events[s.layout.right_buf])
            client, methods, hover = start_lsp(s)
            local original_buf = api.nvim_get_current_buf()
            local renderer = require('redline.render.split')
            renderer.toggle(s)
            eq(true, vim.wo[s.layout.right_win].diff)
            api.nvim_win_set_cursor(0, { 2, 1 })
            vim.keymap.set('n', 'gd', vim.lsp.buf.definition, { buffer = original_buf })
            api.nvim_feedkeys('gd', 'xt', false)
            wait(function()
                return api.nvim_buf_get_name(0) == s.root .. '/helper.py'
            end, 'definition in unchanged file')
            local helper = api.nvim_get_current_buf()
            wait(function()
                return not s.layout.left_win
            end, 'detach split after gd')
            eq(false, vim.wo[s.layout.right_win].diff)
            vim.lsp.buf_attach_client(helper, client)
            vim.keymap.set('n', 'K', vim.lsp.buf.hover, { buffer = helper })
            api.nvim_feedkeys('K', 'xt', false)
            wait(hover, 'hover request')
            eq(vim.uri_from_fname(s.root .. '/helper.py'), methods['textDocument/hover'].textDocument.uri)
            api.nvim_feedkeys(vim.keycode('<C-o>'), 'xt', false)
            eq(original_buf, api.nvim_get_current_buf())
            wait(function()
                return s.layout.left_win and vim.wo[s.layout.right_win].diff
            end, 'restore split after jump-back')
            renderer.toggle(s)
            if vim.env.REDLINE_TEST_TELESCOPE == '1' then
                vim.opt.rtp:append(vim.fn.expand('~/.local/share/nvim/lazy/plenary.nvim'))
                vim.opt.rtp:append(vim.fn.expand('~/.local/share/nvim/lazy/telescope.nvim'))
                -- No interactive insert-mode typeahead should leak into the next modal test.
                require('telescope.builtin').find_files({ default_text = 'other.py', initial_mode = 'normal' })
                local prompt = api.nvim_get_current_buf()
                api.nvim_feedkeys('', 'x', false) -- Execute Telescope's A<Esc> in its own prompt.
                wait(function()
                    return require('telescope.actions.state').get_selected_entry() ~= nil
                end, 'Telescope result')
                require('telescope.actions').select_default(prompt)
                eq(s.root .. '/other.py', api.nvim_buf_get_name(0))
            else
                vim.cmd.edit('other.py')
                eq(s.root .. '/other.py', api.nvim_buf_get_name(0))
            end
            sessions.goto_file(1)
            wait(function()
                return api.nvim_get_current_buf() == original_buf
            end, 'return to diff')
            local first = api.nvim_get_current_win()
            vim.cmd.split()
            local second = api.nvim_get_current_win()
            assert(second ~= first)
            eq(original_buf, api.nvim_win_get_buf(first))
            eq(original_buf, api.nvim_win_get_buf(second))
            eq(client, vim.lsp.get_clients({ name = 'redline-fixture', bufnr = original_buf })[1].id)
            api.nvim_buf_set_lines(original_buf, 1, 2, false, { 'value = LIMIT + 99' })
            eq(0, #saves, 'unsaved shared edit triggered sync')
            vim.cmd.write()
            wait(function()
                return not s.writer.busy and not s.writer.scheduled
            end, 'one shared-buffer save settled')
            eq(nil, s.writer.error)
            eq(1, #saves)
            eq('a.py', saves[1].path)
            assert(saves[1].bytes:find('LIMIT + 99', 1, true))
            eq(1, #mutations)
            eq(1, vim.tbl_count(remote.comments))
            eq('PENDING', remote.review.state)
            eq(2, mutations[1].input.line)
            assert(mutations[1].input.body:find('LIMIT + 99', 1, true))
            renderer.toggle(s)
            eq(original_buf, s.layout.right_buf)
            renderer.toggle(s)
            eq(original_buf, api.nvim_get_current_buf())
            vim.cmd.undo()
            eq('value = LIMIT + 1', api.nvim_get_current_line())
            eq(base, git(root, 'rev-parse', 'HEAD'))
            eq(original_index, git(root, 'diff', '--cached'))
            eq('from helper import LIMIT\nvalue = LIMIT', git(root, 'show', 'HEAD:a.py'))
        end, debug.traceback)
        gh.pr_view, gh.api, github.threads, github.pending, github.mutate =
            old_view, old_api, old_threads, old_pending, old_mutate
        sync.capture = old_capture
        api.nvim_del_augroup_by_id(group)
        if client then
            vim.lsp.stop_client(client, true)
        end
        if s then
            if s.layout.right_buf and api.nvim_buf_is_valid(s.layout.right_buf) then
                vim.bo[s.layout.right_buf].modified = false
            end
            sessions.stop(s)
            git(root, 'worktree', 'remove', '--force', s.root) -- Test fixture, never product cleanup.
        end
        if api.nvim_tabpage_is_valid(origin) then
            api.nvim_set_current_tabpage(origin)
        end
        vim.cmd.cd(vim.fn.fnameescape(old_cwd))
        vim.fn.delete(root, 'rf')
        assert(ok, err)
    end)

    it('opens project numbers and pasted URLs in separate pinned tabs without changing either checkout', function()
        local config = require('redline.config')
        local projects = vim.fn.tempname() .. '/projects with spaces'
        vim.fn.mkdir(projects, 'p')
        projects = vim.uv.fs_realpath(projects)
        local backend, backend_base, backend_head, backend_patch = setup(projects .. '/backend')
        local data, data_base, data_head, data_patch = setup(projects .. '/data')
        git(backend, 'remote', 'set-url', 'origin', 'git@github.com:Example-Org/main-service.git')
        git(data, 'remote', 'set-url', 'origin', 'https://github.com/Example-Org/data.git')
        local nested = backend .. '/src/lib'
        vim.fn.mkdir(nested, 'p')
        local backend_status, data_status = git(backend, 'status', '--porcelain'), git(data, 'status', '--porcelain')

        local before = api.nvim_get_current_tabpage()
        vim.cmd.tabnew()
        local origin = api.nvim_get_current_tabpage()
        local old_view, old_api, old_threads, old_pending, old_select =
            gh.pr_view, gh.api, github.threads, github.pending, vim.ui.select
        local function tcd(path)
            api.nvim_cmd({ cmd = 'tcd', args = { path } }, {})
        end
        local function url(repo, n)
            return ('https://github.com/Example-Org/%s/pull/%d'):format(repo, n)
        end
        local backend_url, data_url = url('main-service', 42), url('data', 117)
        local cases = {
            { command = 'pr data 23', selector = '23', cwd = nested, n = 23 },
            { command = 'pr backend 42', selector = '42', cwd = data, n = 42, backend = true },
            {
                command = backend_url .. '/files?x=1#discussion_r42',
                selector = backend_url,
                cwd = projects,
                n = 42,
                backend = true,
            },
            { command = data_url, selector = data_url, cwd = nested, n = 117 },
            { command = 'pr ' .. data_url, selector = data_url, cwd = nested, n = 117 },
            { command = 'pr 23', selector = '23', cwd = data, n = 23 },
        }
        github.threads = function(_, cb)
            cb({})
        end
        github.pending = function(pr, cb)
            cb({
                viewer = { id = 'fixture', login = 'fixture' },
                head_oid = pr.head_oid,
                base_oid = pr.base_oid,
                state = 'OPEN',
                comments = {},
            })
        end
        local worktrees = {}
        local ok, err = xpcall(function()
            config.setup({ projects_root = projects, repo_aliases = { ['Example-Org/main-service'] = 'backend' } })
            vim.cmd('runtime plugin/redline.lua')
            for i, case in ipairs(cases) do
                tcd(case.cwd)
                local root, base, head, patch = data, data_base, data_head, data_patch
                if case.backend then
                    root, base, head, patch = backend, backend_base, backend_head, backend_patch
                end
                local id = 'cross-project-' .. i
                local requests = {}
                gh.pr_view = function(selector, cwd, cb)
                    requests[#requests + 1] = { selector, cwd }
                    cb({
                        url = url(case.backend and 'main-service' or 'data', case.n),
                        id = id,
                        number = case.n,
                        title = 'Cross-project',
                        baseRefName = 'main',
                        baseRefOid = base,
                        headRefOid = head,
                    })
                end
                gh.api = function(endpoint, _, cb)
                    assert(endpoint:find('/files$', 1), endpoint)
                    cb({ { filename = 'a.py', patch = patch, status = 'modified', additions = 1, deletions = 1 } })
                end
                vim.cmd('Review ' .. case.command)
                if i == 1 then
                    -- Change Neovim's effective CWD before asynchronous Git finishes.
                    api.nvim_set_current_tabpage(before)
                end
                local s
                wait(function()
                    s = sessions.current
                    return s and s.pr and s.pr.node_id == id and s.shown
                end, case.command)
                worktrees[s.root] = root
                eq({ { case.selector, root } }, requests)
                eq(case.n, s.pr.number)
                assert(s.layout.tabpage ~= origin and s.layout.tabpage ~= before)
                assert(s.root ~= root)
                eq(s.root, vim.fn.getcwd())
                eq(head, git(s.root, 'rev-parse', 'HEAD'))
                eq(git(root, 'rev-parse', '--absolute-git-dir'), git(s.root, 'rev-parse', '--git-common-dir'))
                sessions.stop(s)
                api.nvim_set_current_tabpage(origin)
                eq(case.cwd, vim.fn.getcwd())
            end
            eq(3, vim.tbl_count(worktrees), 'reopening the same PR reuses its worktree')
            eq(backend_base, git(backend, 'rev-parse', 'HEAD'))
            eq(data_base, git(data, 'rev-parse', 'HEAD'))
            eq(backend_status, git(backend, 'status', '--porcelain'))
            eq(data_status, git(data, 'status', '--porcelain'))

            local prompted
            local missing = url('not-checked-out', 1)
            gh.pr_view = function(_, _, cb)
                cb({ url = missing, number = 1, title = 'Missing', baseRefName = 'main' })
            end
            vim.ui.select = function(choices, _, cb)
                prompted = choices
                cb('Cancel')
            end
            local tabs = api.nvim_list_tabpages()
            vim.cmd('Review ' .. missing)
            wait(function()
                return prompted ~= nil
            end, 'managed clone prompt')
            eq({ 'Create managed clone', 'Cancel' }, prompted)
            eq(tabs, api.nvim_list_tabpages())
            eq(data, vim.fn.getcwd())
        end, debug.traceback)
        gh.pr_view, gh.api, github.threads, github.pending, vim.ui.select =
            old_view, old_api, old_threads, old_pending, old_select
        for _, s in ipairs(vim.tbl_values(sessions.tabs)) do
            if s.pr and (s.pr.node_id or ''):match('^cross%-project%-') then
                sessions.stop(s)
            end
        end
        api.nvim_set_current_tabpage(origin)
        vim.cmd.tabclose()
        api.nvim_set_current_tabpage(before)
        config.setup({})
        for worktree, root in pairs(worktrees) do
            git(root, 'worktree', 'remove', '--force', worktree)
        end
        vim.fn.delete(vim.fs.dirname(projects), 'rf')
        assert(ok, err)
    end)
end)
