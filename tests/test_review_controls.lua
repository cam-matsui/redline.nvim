local api = vim.api
local sessions = require('redline.session')
local cfg = require('redline.config')
local function press(keys)
    api.nvim_feedkeys(vim.keycode(keys), 'xt', false)
end

local function fixture(fn)
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, 'p')
    root = vim.uv.fs_realpath(root)
    local files, base, live = {}, {}, {}
    vim.fn.writefile({ 'helper' }, root .. '/helper.txt')
    for i = 1, 16020 do
        base[i] = ('unchanged %d'):format(i)
    end
    base[1] = root .. '/helper.txt'
    live = vim.deepcopy(base)
    live[10] = 'near top'
    live[12000] = 'near middle'
    table.remove(live, 15500)
    for i, name in ipairs({ 'a.txt', 'b.txt', 'c.txt' }) do
        files[i] = { path = name, status = 'M', additions = 1, deletions = 1 }
        vim.fn.writefile(i == 1 and live or { 'updated' }, root .. '/' .. name)
    end
    local begin = api.nvim_get_current_tabpage()
    local options = cfg.get()
    vim.cmd('runtime plugin/redline.lua')
    cfg.setup({})
    sessions.start({
        title = 'Navigation tests',
        list_files = function(cb)
            cb(files)
        end,
        get_content = function(e, cb)
            if e.path == 'a.txt' then
                cb(base, live)
            else
                cb({ 'base' }, { 'updated' })
            end
        end,
    }, root)
    local s = assert(sessions.current)
    local ok, err = xpcall(function()
        fn(s)
    end, debug.traceback)
    sessions.stop(s)
    if api.nvim_tabpage_is_valid(begin) then
        api.nvim_set_current_tabpage(begin)
    end
    for _, buf in ipairs(api.nvim_list_bufs()) do
        if vim.startswith(api.nvim_buf_get_name(buf), root .. '/') then
            api.nvim_buf_delete(buf, { force = true })
        end
    end
    vim.fn.delete(root, 'rf')
    cfg.setup(options)
    assert(ok, err)
end

describe('review shortcuts', function()
    it('jumps counted changes in a large inline file, including deletions and newer edits', function()
        fixture(function(s)
            local win, buf = s.layout.right_win, s.layout.right_buf
            api.nvim_win_set_cursor(win, { 1, 0 })
            press('2]c')
            eq(12000, api.nvim_win_get_cursor(win)[1])
            press(']c')
            eq(15500, api.nvim_win_get_cursor(win)[1])
            press('2[c')
            eq(10, api.nvim_win_get_cursor(win)[1])
            api.nvim_buf_set_lines(buf, 300, 301, false, { 'new unsaved edit' })
            press(']c')
            eq(301, api.nvim_win_get_cursor(win)[1])
            eq(true, vim.bo[buf].modified)
        end)
    end)

    it('wraps counts in both directions without changing files or adding extra jumps', function()
        fixture(function(s)
            api.nvim_win_set_cursor(0, { 10, 0 })
            press('[c')
            eq(15500, api.nvim_win_get_cursor(0)[1])
            press('<C-o>')
            eq(10, api.nvim_win_get_cursor(0)[1])
            press('2[c')
            eq(12000, api.nvim_win_get_cursor(0)[1])
            press('4]c')
            eq(15500, api.nvim_win_get_cursor(0)[1])
            vim.cmd('Review next-change')
            eq(10, api.nvim_win_get_cursor(0)[1])
            vim.cmd('Review prev-change')
            eq(15500, api.nvim_win_get_cursor(0)[1])
            eq('a.txt', s.shown.entry.path)
        end)
    end)

    it('cycles over native changes in Original and Updated, including deletion-only filler', function()
        fixture(function(s)
            require('redline.render.split').toggle(s)
            for _, win in ipairs({ s.layout.right_win, s.layout.left_win }) do
                api.nvim_set_current_win(win)
                assert(vim.wo[win].diff)
                api.nvim_win_set_cursor(win, { 10, 0 })
                press('[c')
                eq(15500, api.nvim_win_get_cursor(win)[1])
                press(']c')
                eq(10, api.nvim_win_get_cursor(win)[1])
                press('10001[c') -- two steps modulo three, without replaying each lap.
                eq(12000, api.nvim_win_get_cursor(win)[1])
                press('3]c')
                eq(12000, api.nvim_win_get_cursor(win)[1])
                press('2]c')
                eq(10, api.nvim_win_get_cursor(win)[1])
            end
        end)
    end)

    it('includes first-line and EOF changes in both native panes', function()
        fixture(function(s)
            local buf = s.active.buf
            local base = s.shown.base
            local live = vim.list_slice(base, 1, #base - 1)
            live[1] = 'new opening line'
            api.nvim_buf_set_lines(buf, 0, -1, false, live)
            require('redline.render.split').toggle(s)
            for _, win in ipairs({ s.layout.right_win, s.layout.left_win }) do
                api.nvim_set_current_win(win)
                local last = api.nvim_buf_line_count(0)
                api.nvim_win_set_cursor(win, { 1, 0 })
                press('[c')
                eq(last, api.nvim_win_get_cursor(win)[1])
                press(']c')
                eq(1, api.nvim_win_get_cursor(win)[1])
                press('5]c')
                eq(last, api.nvim_win_get_cursor(win)[1])
            end
        end)
    end)

    it('handles one change or no changes without moving to another file', function()
        fixture(function(s)
            local win, buf = s.layout.right_win, s.layout.right_buf
            local lines = vim.deepcopy(s.shown.base)
            lines[50] = 'only edit'
            api.nvim_buf_set_lines(buf, 0, -1, false, lines)
            for _, mode in ipairs({ 'inline', 'split' }) do
                if mode == 'split' then
                    require('redline.render.split').toggle(s)
                end
                api.nvim_win_set_cursor(win, { 1, 0 })
                press('10[c')
                eq(50, api.nvim_win_get_cursor(win)[1])
                press(']c')
                eq(50, api.nvim_win_get_cursor(win)[1])
                eq('a.txt', s.shown.entry.path)
            end
            api.nvim_buf_set_lines(buf, 0, -1, false, s.shown.base)
            vim.cmd.diffupdate()
            press(']c[c')
            eq(50, api.nvim_win_get_cursor(win)[1])
            require('redline.render.split').toggle(s)
            press(']c[c')
            eq(50, api.nvim_win_get_cursor(win)[1])
        end)
    end)

    it('leaves native diff motions unwrapped outside reviews', function()
        fixture(function(s)
            local tab, buf = s.layout.tabpage, s.layout.right_buf
            vim.cmd.tabnew()
            api.nvim_win_set_buf(0, buf)
            local outside = api.nvim_get_current_win()
            local base = api.nvim_create_buf(false, true)
            vim.bo[base].bufhidden = 'wipe'
            api.nvim_buf_set_lines(base, 0, -1, false, s.shown.base)
            local left = api.nvim_open_win(base, false, { split = 'left', win = outside })
            api.nvim_win_call(left, vim.cmd.diffthis)
            vim.cmd.diffthis()
            api.nvim_win_set_cursor(outside, { 10, 0 })
            press('[c')
            eq(10, api.nvim_win_get_cursor(outside)[1])
            press(']c')
            eq(12000, api.nvim_win_get_cursor(outside)[1])
            vim.cmd.tabclose()
            eq(tab, api.nvim_get_current_tabpage())
        end)
    end)

    it('uses the filtered files from both panes without losing the prior view or unsaved buffer', function()
        fixture(function(s)
            local a = s.layout.right_buf
            api.nvim_win_set_cursor(s.layout.right_win, { 500, 0 })
            api.nvim_buf_set_lines(a, 500, 501, false, { 'unsaved' })
            s.owned = { ['a.txt'] = true, ['c.txt'] = true }
            s.filter_owned = true
            press(']f')
            eq('c.txt', s.shown.entry.path)
            require('redline.render.split').toggle(s)
            api.nvim_set_current_win(s.layout.left_win)
            assert(vim.wait(400, function()
                return vim.wo[s.layout.left_win].diff and vim.wo[s.layout.right_win].diff
            end, 5))
            press('[f')
            eq('a.txt', s.shown.entry.path)
            eq(a, s.layout.right_buf)
            eq(true, vim.bo[a].modified)
            eq(500, api.nvim_win_get_cursor(s.layout.right_win)[1])
        end)
    end)

    it('does not replace a user mapping or move review files from a shared buffer in another tab', function()
        local ran, change = false, false
        vim.keymap.set('n', ']f', function()
            ran = true
        end)
        vim.keymap.set('n', '[c', function()
            change = true
        end)
        local ok, err = xpcall(function()
            fixture(function(s)
                press(']f[c')
                eq(true, ran)
                eq(true, change)
                eq('a.txt', s.shown.entry.path)
                local tab = api.nvim_get_current_tabpage()
                vim.cmd.tabnew()
                api.nvim_win_set_buf(0, s.layout.right_buf)
                api.nvim_win_set_cursor(0, { 1, 0 })
                press('[f')
                eq('a.txt', s.shown.entry.path)
                eq(s.root .. '/helper.txt', api.nvim_buf_get_name(0))
                vim.cmd.tabclose()
                eq(tab, api.nvim_get_current_tabpage())
            end)
        end, debug.traceback)
        vim.keymap.del('n', ']f')
        vim.keymap.del('n', '[c')
        assert(ok, err)
    end)

    it('opens the current PR URL without an API call and lists active shortcuts', function()
        fixture(function(s)
            local old, opened = vim.ui.open, nil
            vim.ui.open = function(url)
                opened = url
            end
            local ok, err = xpcall(function()
                s.pr = { url = 'https://github.com/redline-test/repo/pull/7' }
                vim.cmd('Review browse')
                eq(s.pr.url, opened)
                opened = nil
                press((vim.g.mapleader or '\\') .. 'rw')
                eq(s.pr.url, opened)
                vim.cmd('Review help')
                local screen = table.concat(api.nvim_buf_get_lines(0, 0, -1, false), '\n')
                assert(screen:find(']c', 1, true) and screen:find(':Review browse', 1, true))
                press('q')
            end, debug.traceback)
            vim.ui.open = old
            assert(ok, err)
        end)
    end)
end)
