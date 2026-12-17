local api = vim.api
local sessions = require('redline.session')
local config = require('redline.config')
local renderer = require('redline.render.split')

local function press(keys)
    api.nvim_feedkeys(vim.keycode(keys), 'xt', false)
end

local function wait(predicate, why)
    assert(vim.wait(1000, predicate, 5), why)
end

local function fixture(fn, pinned)
    local origin, settings = api.nvim_get_current_tabpage(), config.get()
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, 'p')
    root = vim.uv.fs_realpath(root)
    config.setup({ view = 'inline' })
    vim.cmd('runtime plugin/redline.lua')
    local files, base, head = {}, {}, {}
    for i, name in ipairs({ 'a.txt', 'b.txt', 'c.txt' }) do
        local line = i * 6
        base[i] = vim.tbl_map(tostring, vim.fn.range(1, 80))
        base[i][line] = 'changed old ' .. name
        head[i] = vim.deepcopy(base[i])
        head[i][line] = 'changed new ' .. name
        vim.fn.writefile(head[i], root .. '/' .. name)
        files[i] = { path = name, status = 'M', additions = 1, deletions = 1, verified = true, index = i }
    end
    vim.fn.writefile({ 'definition outside the comparison' }, root .. '/helper.txt')
    local source = {
        title = 'Independent review panes',
        head_oid = pinned and 'pinned-fixture' or nil,
        list_files = function(cb)
            cb(files)
        end,
        get_content = function(e, cb)
            cb(base[e.index], head[e.index], pinned and head[e.index] or nil)
        end,
    }
    local s = sessions.start(source, root)
    local ok, err = xpcall(function()
        fn(s, s.active)
    end, debug.traceback)
    sessions.stop(s)
    if api.nvim_tabpage_is_valid(origin) then
        api.nvim_set_current_tabpage(origin)
    end
    for _, buf in ipairs(api.nvim_list_bufs()) do
        if vim.startswith(api.nvim_buf_get_name(buf), root .. '/') then
            api.nvim_buf_delete(buf, { force = true })
        end
    end
    config.setup(settings)
    vim.fn.delete(root, 'rf')
    assert(ok, err)
end

local function fill(win)
    return api.nvim_win_text_height(win, { start_row = 0, end_row = 22 }).fill
end

local function panel_open(s, index)
    local win = s.layout.panel_win
    for row, item in pairs(s.panel_rows) do
        if item.index == index then
            api.nvim_set_current_win(win)
            api.nvim_win_set_cursor(win, { row, 0 })
            press('<CR>')
            return
        end
    end
    error('file not visible in fixture panel')
end

local function current_pane(s)
    return assert(s.panes[api.nvim_get_current_win()])
end

describe('independent review panes', function()
    it('shows full diffs on the real shared buffer through all four native split commands', function()
        fixture(function(s, a)
            local buf = a.buf
            for _, split in ipairs({ 'split', 'vsplit', '<C-w>s', '<C-w>v' }) do
                api.nvim_set_current_win(a.win)
                if split:sub(1, 1) == '<' then
                    press(split)
                else
                    vim.cmd(split)
                end
                local b = current_pane(s)
                assert(b ~= a)
                eq(buf, b.buf)
                eq(buf, api.nvim_win_get_buf(b.win))
                wait(function()
                    return fill(b.win) == 1
                end, 'missing full virtual deletion in shared buffer')
                eq(1, fill(a.win))
                for _, group in ipairs({ 'RedlineAdd', 'RedlineWord' }) do
                    assert(
                        vim.iter(api.nvim_buf_get_extmarks(buf, -1, 0, -1, { details = true })):any(function(mark)
                            return mark[4].hl_group == group
                        end),
                        'missing scoped ' .. group
                    )
                end
                vim.cmd.close()
                wait(function()
                    return not s.panes[b.win]
                end, 'closed split still registered')
            end
            api.nvim_set_current_win(a.win)
            vim.cmd('tab split')
            eq(nil, sessions.current)
            eq(buf, api.nvim_get_current_buf())
            eq(0, fill(api.nvim_get_current_win()), 'review deletion leaked into ordinary tab')
            vim.cmd.tabclose()
            eq(1, fill(a.win))
        end)
    end)

    it('moves only the focused pane through changes, filtered files and sidebar selection', function()
        fixture(function(s, a)
            vim.cmd.vsplit(s.root .. '/b.txt')
            local b = current_pane(s)
            wait(function()
                return b.shown.entry.path == 'b.txt'
            end, 'explicit filename did not attach a comparison')
            api.nvim_win_set_cursor(b.win, { 1, 0 })
            press(']c')
            eq(12, api.nvim_win_get_cursor(b.win)[1])
            api.nvim_set_current_win(a.win)
            api.nvim_win_set_cursor(a.win, { 1, 0 })
            press(']c')
            eq(6, api.nvim_win_get_cursor(a.win)[1])
            vim.cmd('normal! zt')
            local old = vim.fn.winsaveview()
            s.filter_owned, s.owned = true, { ['a.txt'] = true, ['c.txt'] = true }
            press(']f')
            eq('c.txt', a.shown.entry.path)
            eq('b.txt', b.shown.entry.path)
            press('[f')
            eq(old, vim.fn.winsaveview())
            panel_open(s, 3)
            eq(a.win, api.nvim_get_current_win())
            eq('c.txt', a.shown.entry.path)
            eq('b.txt', b.shown.entry.path)
            eq(12, api.nvim_win_get_cursor(b.win)[1])
            api.nvim_set_current_win(b.win)
            api.nvim_win_set_cursor(b.win, { 20, 0 })
            press('[c')
            eq(12, api.nvim_win_get_cursor(b.win)[1])
            -- A new unsaved hunk is now the last change in this pane only.
            api.nvim_buf_set_lines(b.buf, 29, 30, false, { 'second change in B' })
            local peer_line = api.nvim_win_get_cursor(a.win)[1]
            press('[c')
            eq(30, api.nvim_win_get_cursor(b.win)[1])
            press(']c')
            eq(12, api.nvim_win_get_cursor(b.win)[1])
            eq(peer_line, api.nvim_win_get_cursor(a.win)[1])
            panel_open(s, 1)
            eq(b.win, api.nvim_get_current_win())
            eq('a.txt', b.shown.entry.path)
            eq('c.txt', a.shown.entry.path)
        end)
    end)

    it('mixes one native pair with inline peers and transfers it only on request', function()
        fixture(function(s, a)
            renderer.toggle(s)
            local original = s.layout.left_win
            api.nvim_set_current_win(original)
            vim.cmd.split()
            local b = current_pane(s)
            wait(function()
                return api.nvim_win_get_buf(b.win) == a.buf and fill(b.win) == 1
            end, 'split from Original did not open the live buffer inline')
            eq(false, vim.wo[b.win].diff)
            eq(a, s.layout.pair_pane)
            sessions.goto_file(2)
            eq(original, s.layout.left_win)
            eq('b.txt', b.shown.entry.path)
            eq(true, vim.wo[a.win].diff)
            renderer.toggle(s)
            eq(b, s.layout.pair_pane)
            eq(false, vim.wo[a.win].diff)
            eq(nil, vim.w[a.win].redline_diff)
            eq(1, fill(a.win))
            eq(true, vim.w[s.layout.left_win].redline_diff)
            eq(0, vim.fn.diff_hlID(2, 1), 'a third buffer joined the native pair')
            renderer.toggle(s)
            eq(nil, s.layout.left_win)
            eq(1, fill(a.win))
            eq(1, fill(b.win))
        end)
    end)

    it('ignores stale per-pane file loads and never refocuses a background result', function()
        fixture(function(s, a)
            vim.cmd.split()
            local b = current_pane(s)
            local content, pending = s.source.get_content, {}
            s.source.get_content = function(e, cb)
                pending[#pending + 1] = function()
                    content(e, cb)
                end
            end
            api.nvim_set_current_win(a.win)
            sessions.goto_file(2)
            sessions.goto_file(3)
            api.nvim_set_current_win(b.win)
            sessions.goto_file(2)
            pending[2]()
            pending[3]()
            pending[1]()
            eq(b.win, api.nvim_get_current_win())
            eq('c.txt', a.shown.entry.path)
            eq('b.txt', b.shown.entry.path)
            sessions.goto_file(1)
            vim.cmd.close()
            pending[4]()
            wait(function()
                return not s.panes[b.win]
            end, 'late callback kept the closed pane alive')
            eq('c.txt', a.shown.entry.path)
        end)
    end)

    it('keeps discussions shared but canonical pinned ranges file- and side-specific', function()
        fixture(function(s, a)
            local sync, input, comments =
                require('redline.sync'), require('redline.ui.input'), require('redline.comments')
            local manual, open = sync.manual, input.open
            local anchor, captures
            captures = {}
            sync.manual = function(_, c)
                captures[#captures + 1] = c
            end
            input.open = function(opts)
                anchor = opts.anchor
                opts.on_confirm({ 'fixture comment' })
            end
            local ok, err = xpcall(function()
                s.pr = { patches = {} }
                for _, entry in ipairs(s.files) do
                    local n, name = entry.index * 6, entry.path
                    s.pr.patches[name] = ('@@ -%d,1 +%d,1 @@\n-changed old %s\n+changed new %s'):format(
                        n,
                        n,
                        name,
                        name
                    )
                end
                vim.cmd.vsplit()
                local b = current_pane(s)
                sessions.goto_file(2)
                api.nvim_buf_set_lines(a.buf, 0, 0, false, { 'unsaved inserted line' })
                api.nvim_win_call(a.win, function()
                    comments.add(7, 7)
                    eq(a.win, anchor.win)
                    eq(7, anchor.line)
                    api.nvim_win_set_cursor(a.win, { 7, 0 })
                    eq(captures[1], comments.at_cursor())
                end)
                eq('a.txt', captures[1].path)
                eq(6, captures[1].line)
                assert(
                    vim.iter(api.nvim_buf_get_extmarks(a.buf, -1, 0, -1, { details = true })):any(function(mark)
                        local text = mark[4].virt_text
                        return text and text[1][1]:find('reviewer edit', 1, true)
                    end),
                    'reviewer edit marker was not drawn'
                )
                comments.add(12, 12)
                eq('b.txt', captures[2].path)
                eq(12, captures[2].line)
                renderer.toggle(s)
                api.nvim_set_current_win(s.layout.left_win)
                comments.add(12, 12)
                eq('LEFT', captures[3].side)
                eq('b.txt', captures[3].path)
                eq(12, captures[3].line)
                eq(3, #s.comments)
                eq(3, #captures)
                eq(b, s.layout.pair_pane)
            end, debug.traceback)
            sync.manual, input.open = manual, open
            assert(ok, err)
        end, true)
    end)

    it('shares individual thread choices across panes, file switches and GitHub refreshes', function()
        fixture(function(s, a)
            local root = {
                id = 'comment',
                path = 'a.txt',
                side = 'RIGHT',
                line = 10,
                body = 'review',
                remote = { thread_id = 'thread', node_id = 'comment', author = 'alice' },
            }
            s.source.threads = function(cb)
                cb({ vim.deepcopy(root) })
            end
            sessions.reload_threads(s)
            eq(4, fill(a.win)) -- one virtual deletion plus three card rows
            vim.cmd.split()
            local b = current_pane(s)
            wait(function()
                return fill(b.win) == 4
            end, 'missing default card in peer')
            api.nvim_win_set_cursor(b.win, { 10, 0 })
            press('<leader>rt')
            eq(1, fill(a.win))
            eq(1, fill(b.win))
            sessions.goto_file(2)
            root.body = 'updated body'
            sessions.reload_threads(s)
            sessions.goto_file(1)
            eq(1, fill(b.win))
            renderer.toggle(s)
            renderer.toggle(s)
            eq(1, fill(b.win))
            api.nvim_win_set_cursor(b.win, { 10, 0 })
            vim.cmd('Review toggle-threads')
            eq(4, fill(a.win))
            eq(4, fill(b.win))
            root.is_resolved = true
            sessions.reload_threads(s)
            eq(4, fill(a.win), 'explicit expansion lost on resolution')
        end)
    end)

    it('follows resolution until a manual choice and toggles all files from the sidebar', function()
        fixture(function(s, a)
            local root = { id = 1, path = 'a.txt', local_thread = 1, side = 'RIGHT', line = 10, body = 'first' }
            local other = {
                id = 2,
                path = 'b.txt',
                local_thread = 2,
                side = 'RIGHT',
                line = 10,
                body = 'second',
                is_resolved = true,
            }
            s.comments = { root, other }
            sessions.redraw(s)
            eq(4, fill(a.win))
            local comments = require('redline.comments')
            comments.resolve_at_cursor(root)
            eq(1, fill(a.win))
            comments.resolve_at_cursor(root)
            eq(4, fill(a.win))
            api.nvim_set_current_win(s.layout.panel_win)
            press('<leader>rT') -- mixed state: expand everything
            sessions.goto_file(2)
            eq(4, fill(a.win))
            vim.cmd('Review toggle-all-threads')
            eq(1, fill(a.win))
            comments.resolve_at_cursor(other)
            eq(1, fill(a.win), 'manual collapse lost on reopen')
            sessions.goto_file(1)
            eq(1, fill(a.win))
            press('<leader>rT')
            eq(4, fill(a.win))
        end)
    end)

    it('falls back to a summary in a narrow pane without collapsing a wider peer', function()
        fixture(function(s, a)
            s.comments = { { id = 1, path = 'a.txt', side = 'RIGHT', line = 10, body = 'short note' } }
            sessions.redraw(s)
            vim.cmd.vsplit()
            local b = current_pane(s)
            api.nvim_win_set_width(b.win, 12)
            sessions.redraw(s)
            eq(4, fill(a.win))
            eq(1, fill(b.win))
            local summary = require('redline.ui.threads').marks(s, 'RIGHT', b.buf, b.win, b.shown)[1].overlay
            eq('eol', summary.virt_text_pos)
            assert(vim.fn.strdisplaywidth(summary.virt_text[1][1]) <= 12)
            api.nvim_win_set_width(b.win, 40)
            sessions.redraw(s)
            eq(4, fill(b.win))
        end)
    end)

    it('keeps a peer and its edits intact on excursions, resize, refresh and close', function()
        fixture(function(s, a)
            renderer.toggle(s)
            local original = s.layout.left_win
            vim.cmd.split(s.root .. '/b.txt')
            local b = current_pane(s)
            wait(function()
                return b.shown.entry.path == 'b.txt'
            end, 'second file did not attach')
            local buf = b.buf
            api.nvim_buf_set_lines(buf, 0, 1, false, { 'unsaved shared text' })
            api.nvim_win_set_height(b.win, 6)
            vim.cmd("normal! m'")
            vim.cmd.edit(s.root .. '/helper.txt')
            eq(nil, sessions.context().shown)
            sessions.refresh(s)
            eq(original, s.layout.left_win)
            press('<C-o>')
            eq(buf, api.nvim_get_current_buf())
            eq(true, vim.bo[buf].modified)
            api.nvim_set_current_win(a.win)
            vim.cmd("normal! m'")
            vim.cmd.edit(s.root .. '/helper.txt')
            wait(function()
                return not s.layout.left_win
            end, 'Original was not detached on a cross-file jump')
            press('<C-o>')
            wait(function()
                return s.layout.left_win ~= nil
            end, 'native pair did not resume after jump-back')
            local scratch = s.layout.left_buf
            api.nvim_win_close(s.layout.left_win, false)
            wait(function()
                return not s.layout.left_win
            end, 'pair survived closing Original')
            eq(false, api.nvim_buf_is_valid(scratch))
            vim.cmd.close()
            wait(function()
                return not s.panes[a.win]
            end, 'closed Updated still had a pane')
            eq(buf, api.nvim_win_get_buf(b.win))
            eq({ 'unsaved shared text' }, api.nvim_buf_get_lines(buf, 0, 1, false))
            sessions.stop(s)
            eq(true, vim.bo[buf].modified)
            eq({}, api.nvim_buf_get_extmarks(buf, -1, 0, -1, {}))
        end)
    end)
end)
