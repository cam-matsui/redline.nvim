local api = vim.api
local sessions = require('redline.session')
local config = require('redline.config')

local function fixture(fn)
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, 'p')
    root = vim.uv.fs_realpath(root)
    local opts, origin = config.get(), api.nvim_get_current_tabpage()
    config.setup({ view = 'split' })
    local files = {}
    local function lines(i, new)
        return { 'first ' .. i, 'same ' .. i, new and 'NEW' or 'old', 'last ' .. i }
    end
    for i = 1, 12 do
        local path = ('f%02d.lua'):format(i)
        files[i] = { path = path, status = 'M', additions = 1, deletions = 1, i = i }
        vim.fn.writefile(lines(i, true), root .. '/' .. path)
    end
    vim.fn.writefile({ '-- unrelated' }, root .. '/helper.lua')
    sessions.start({
        title = 'Split lifecycle',
        list_files = function(cb)
            cb(files)
        end,
        get_content = function(e, cb)
            cb(lines(e.i), lines(e.i, true))
        end,
    }, root)
    local s = assert(sessions.current)
    local ok, err = xpcall(function()
        fn(s)
    end, debug.traceback)
    sessions.stop(s)
    config.setup(opts)
    if api.nvim_tabpage_is_valid(origin) then
        api.nvim_set_current_tabpage(origin)
    end
    for _, buf in ipairs(api.nvim_list_bufs()) do
        if vim.startswith(api.nvim_buf_get_name(buf), root .. '/') then
            api.nvim_buf_delete(buf, { force = true })
        end
    end
    vim.fn.delete(root, 'rf')
    assert(ok, err)
end

local function assert_pair(s)
    local l = s.layout
    for _, win in ipairs({ l.left_win, l.right_win }) do
        assert(vim.wo[win].diff, 'review pane not in diff mode')
        api.nvim_win_call(win, function()
            eq(0, vim.fn.diff_hlID(2, 1), 'unchanged code was highlighted')
            eq(0, vim.fn.diff_filler(2), 'unrelated filler between unchanged lines')
            assert(vim.fn.diff_hlID(3, 1) > 0, 'changed line not highlighted')
        end)
    end
    eq(false, vim.wo[l.panel_win].diff)
end

describe('split comparison lifecycle', function()
    it('compares only the displayed pair after switching through twelve files', function()
        fixture(function(s)
            assert_pair(s)
            local first = s.layout.right_buf
            api.nvim_buf_set_lines(first, 2, 3, false, { 'unsaved' })
            for i = 2, 12 do
                sessions.goto_file(i)
                assert_pair(s)
            end
            sessions.goto_file(1)
            eq(first, s.layout.right_buf)
            eq(true, vim.bo[first].modified)
            eq({ 'unsaved' }, api.nvim_buf_get_lines(first, 2, 3, false))
            assert_pair(s)
        end)
    end)

    it('places unprefixed deletions at the code column in inline mode', function()
        fixture(function(s)
            local renderer = require('redline.render.split')
            local buf = s.layout.right_buf
            local before = { 'plain old', '    old', '\told' }
            local after = { 'plain new', '    new', '\tnew' }
            s.shown.base = vim.deepcopy(before)
            api.nvim_buf_set_lines(buf, 0, -1, false, after)
            local tick = api.nvim_buf_get_changedtick(buf)
            renderer.toggle(s)
            local function virtual()
                return vim.tbl_filter(function(m)
                    return m[4].virt_lines ~= nil
                end, api.nvim_buf_get_extmarks(buf, -1, 0, -1, { details = true }))
            end
            local marks = virtual()
            eq(1, #marks)
            local mark = marks[1][4]
            eq(true, mark.virt_lines_above)
            eq('scroll', mark.virt_lines_overflow)
            for i, line in ipairs(before) do
                eq(line, mark.virt_lines[i][1][1])
            end
            eq(after, api.nvim_buf_get_lines(buf, 0, -1, false))
            eq(tick, api.nvim_buf_get_changedtick(buf))
            renderer.toggle(s)
            eq({}, virtual())
        end)
    end)

    it('keeps context floats out of the comparison after focusing the sidebar', function()
        fixture(function(s)
            local l = s.layout
            api.nvim_set_current_win(l.panel_win)
            api.nvim_set_current_win(l.right_win)

            -- Model a sticky context header without depending on a plugin.
            local buf = api.nvim_create_buf(false, true)
            vim.bo[buf].bufhidden = 'wipe'
            api.nvim_buf_set_lines(buf, 0, -1, false, { 'context header' })
            local float = api.nvim_open_win(buf, false, {
                relative = 'win',
                win = l.right_win,
                row = 0,
                col = 0,
                width = 14,
                height = 1,
                focusable = false,
                style = 'minimal',
                noautocmd = true,
            })
            assert_pair(s)
            eq(false, vim.wo[float].diff)
            api.nvim_win_close(float, true)
        end)
    end)

    it('keeps the next file inline after moving focus between comparison panes', function()
        fixture(function(s)
            local l = s.layout
            api.nvim_set_current_win(l.left_win)
            api.nvim_set_current_win(l.right_win)
            assert_pair(s)
            require('redline.render.split').toggle(s)
            sessions.goto_file(2)
            eq('f02.lua', s.shown.entry.path)
            eq(false, vim.wo[l.right_win].diff)
            eq(false, api.nvim_get_option_value('diff', { win = l.right_win, scope = 'global' }))
            eq(1, api.nvim_win_text_height(l.right_win, {}).fill, 'missing inline deletion')
        end)
    end)

    it('does not carry diff mode into a normal extra split', function()
        fixture(function(s)
            vim.cmd.split(s.root .. '/helper.lua')
            local helper = api.nvim_get_current_win()
            vim.wait(50, function()
                return false
            end, 5)
            eq(false, vim.wo[helper].diff)
            assert(not vim.wo[helper].winhighlight:find('RedlineSplit', 1, true), 'split inherited review palette')
            assert_pair(s)
            vim.cmd.close()
            api.nvim_set_current_win(s.layout.right_win)
            vim.cmd('tab split')
            eq(false, vim.wo.diff)
            assert(not vim.wo.winhighlight:find('RedlineSplit', 1, true))
            vim.cmd.tabclose()
            assert_pair(s)
        end)
    end)

    it('shares the editable buffer and its undo history with a normal split', function()
        fixture(function(s)
            require('redline.render.split').toggle(s)
            local one, buf = s.layout.right_win, s.layout.right_buf
            vim.cmd.split()
            local two = api.nvim_get_current_win()
            eq(buf, api.nvim_win_get_buf(two))
            eq('', vim.bo[buf].buftype)
            vim.cmd('normal! 3G0ciwunsaved' .. vim.keycode('<Esc>'))
            eq('unsaved', api.nvim_buf_get_lines(api.nvim_win_get_buf(one), 2, 3, false)[1])
            eq(true, vim.bo[buf].modified)
            api.nvim_set_current_win(one)
            vim.cmd.undo()
            eq('NEW', api.nvim_buf_get_lines(api.nvim_win_get_buf(two), 2, 3, false)[1])
        end)
    end)

    it('does not join or clear an unrelated diff in the review tab', function()
        fixture(function(s)
            local renderer = require('redline.render.split')
            renderer.toggle(s)
            vim.cmd.split(s.root .. '/helper.lua')
            local a = api.nvim_get_current_win()
            vim.cmd('vertical diffsplit ' .. vim.fn.fnameescape(s.root .. '/f12.lua'))
            local b = api.nvim_get_current_win()
            local comparison = vim.wo[b].winhighlight
            local scrollopt = vim.o.scrollopt
            renderer.toggle(s)
            sessions.goto_file(3)
            eq(nil, s.layout.left_win)
            eq(false, vim.wo[s.layout.right_win].diff)
            eq(true, vim.wo[a].diff)
            eq(true, vim.wo[b].diff)
            eq(comparison, vim.wo[b].winhighlight)
            eq(scrollopt, vim.o.scrollopt)
            api.nvim_win_call(a, vim.cmd.diffoff)
            api.nvim_win_call(b, vim.cmd.diffoff)
            sessions.goto_file(4)
            assert_pair(s)
        end)
    end)

    it('suspends an already active pair when the user starts another comparison', function()
        fixture(function(s)
            vim.cmd.split(s.root .. '/helper.lua')
            local other = api.nvim_get_current_win()
            assert_pair(s)
            vim.cmd.diffthis()
            -- -l runs tests during startup, when OptionSet isn't emitted.
            api.nvim_exec_autocmds('OptionSet', { pattern = 'diff' })
            assert(vim.wait(500, function()
                return not s.layout.left_win
            end, 5))
            eq(true, vim.wo[other].diff)
            eq(false, vim.wo[s.layout.right_win].diff)
            vim.cmd.diffoff()
            api.nvim_exec_autocmds('OptionSet', { pattern = 'diff' })
            assert(vim.wait(500, function()
                return s.layout.left_win ~= nil
            end, 5))
            assert_pair(s)
        end)
    end)

    it('uses directional backgrounds and restores window settings without changing global diff options', function()
        fixture(function(s)
            local l = s.layout
            local style = require('redline.render.split')
            local global = vim.o.diffopt
            local original = api.nvim_get_hl(0, { name = 'DiffAdd', link = false })
            assert(vim.wo[l.left_win].winhighlight:find('DiffChange:RedlineSplitRemove', 1, true))
            assert(vim.wo[l.right_win].winhighlight:find('DiffChange:RedlineSplitAdd', 1, true))
            eq(
                ' ',
                api.nvim_win_call(l.right_win, function()
                    return vim.opt_local.fillchars:get().diff
                end)
            )
            eq(true, vim.wo[l.right_win].scrollbind)
            local add = api.nvim_get_hl(0, { name = 'RedlineSplitAdd', link = false })
            local del = api.nvim_get_hl(0, { name = 'RedlineSplitRemove', link = false })
            assert(add.bg ~= del.bg and not add.fg and not del.fg)
            eq('lua', vim.bo[l.left_buf].filetype)
            eq('lua', vim.bo[l.right_buf].filetype)
            style.toggle(s)
            eq(false, vim.wo[l.right_win].diff)
            assert(not vim.wo[l.right_win].winhighlight:find('RedlineSplit', 1, true))
            eq(global, vim.o.diffopt)
            eq(original, api.nvim_get_hl(0, { name = 'DiffAdd', link = false }))
        end)
    end)

    it('removes the old comparison before jumping to an ordinary source buffer', function()
        fixture(function(s)
            local win, before = s.layout.right_win, s.layout.right_buf
            vim.cmd.edit(s.root .. '/helper.lua')
            assert(vim.wait(500, function()
                return not s.layout.left_win
            end, 5))
            eq(false, vim.wo[win].diff)
            vim.cmd.buffer(before)
            assert(vim.wait(500, function()
                return s.layout.left_win ~= nil
            end, 5))
            assert_pair(s)
        end)
    end)
end)
