local api = vim.api
local sessions = require('redline.session')
local panel = require('redline.ui.panel')
local renderer = require('redline.render.split')
local cfg = require('redline.config')

local function press(keys)
    api.nvim_feedkeys(vim.keycode(keys), 'xt', false)
end

local function fixture(opts, fn)
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, 'p')
    root = vim.uv.fs_realpath(root)
    local files = {}
    for i = 1, 70 do
        local path = ('file_%02d.txt'):format(i)
        files[i] = { path = path, status = 'M', additions = 1, deletions = 1 }
        vim.fn.writefile({ 'same', 'updated' }, root .. '/' .. path)
    end
    local origin, options = api.nvim_get_current_tabpage(), cfg.get()
    local cols, rows = vim.o.columns, vim.o.lines
    vim.o.columns, vim.o.lines = opts.columns or 156, 52
    vim.cmd('runtime plugin/redline.lua')
    cfg.setup(opts.config or {})
    local s
    local ok, err = xpcall(function()
        sessions.start({
            title = 'Footer fixture',
            list_files = function(cb)
                cb(files)
            end,
            get_content = function(_, cb)
                cb({ 'same', 'original' }, { 'same', 'updated' })
            end,
        }, root)
        s = assert(sessions.current)
        fn(s)
    end, debug.traceback)
    if s then
        sessions.stop(s)
    end
    if api.nvim_tabpage_is_valid(origin) then
        api.nvim_set_current_tabpage(origin)
    end
    for _, buf in ipairs(api.nvim_list_bufs()) do
        if vim.startswith(api.nvim_buf_get_name(buf), root .. '/') then
            api.nvim_buf_delete(buf, { force = true })
        end
    end
    cfg.setup(options)
    vim.o.columns, vim.o.lines = cols, rows
    vim.fn.delete(root, 'rf')
    assert(ok, err)
end

local function footer_text(s)
    local win = assert(s.layout.panel_footer_win, 'footer missing')
    return table.concat(api.nvim_buf_get_lines(api.nvim_win_get_buf(win), 0, -1, false), '\n')
end

local function fits(s)
    local win = assert(s.layout.panel_footer_win)
    for _, line in ipairs(api.nvim_buf_get_lines(api.nvim_win_get_buf(win), 0, -1, false)) do
        assert(vim.fn.strdisplaywidth(line) <= api.nvim_win_get_width(win), 'clipped footer line: ' .. line)
    end
end

describe('changed files shortcut footer', function()
    it('stays below the scrollable list and does not get in the way of the last file', function()
        fixture({}, function(s)
            local l = s.layout
            local footer = assert(l.panel_footer_win)
            local pos, footer_pos = api.nvim_win_get_position(l.panel_win), api.nvim_win_get_position(footer)
            eq(pos[2], footer_pos[2])
            assert(footer_pos[1] >= pos[1] + api.nvim_win_get_height(l.panel_win))
            eq(api.nvim_win_get_width(l.panel_win), api.nvim_win_get_width(footer))
            eq(false, api.nvim_win_get_config(footer).focusable)
            eq(false, api.nvim_win_get_config(footer).mouse)
            eq(l.right_win, api.nvim_get_current_win())
            api.nvim_set_current_win(l.panel_win)
            vim.cmd.wincmd('j')
            eq(l.panel_win, api.nvim_get_current_win())
            press('Gzt')
            local last = api.nvim_buf_line_count(l.panel_buf)
            eq(last, api.nvim_win_get_cursor(l.panel_win)[1])
            eq(70, s.panel_rows[last].index)
            assert(vim.fn.winsaveview().topline > 1, 'expected the file list to scroll')
            eq(footer_pos, api.nvim_win_get_position(footer))
            press('<CR>')
            eq('file_70.txt', s.shown.entry.path)
            eq(footer, l.panel_footer_win)
            eq(l.right_win, api.nvim_get_current_win())

            s.filter_path = 'file_31'
            panel.render(s)
            eq(4, api.nvim_buf_line_count(l.panel_buf))
            eq(31, s.panel_rows[4].index)
            eq(footer_pos, api.nvim_win_get_position(footer))
            eq(l.right_win, api.nvim_get_current_win())
        end)
    end)

    it('shows only the active help chord for both local reviews and PRs', function()
        local leader = vim.g.mapleader or string.char(92)
        local shown_leader = leader == ' ' and 'Space ' or leader
        fixture({ config = { keymaps = { help = '<leader>oh' } } }, function(s)
            local expected = shown_leader .. 'oh All shortcuts'
            eq(expected, vim.trim(footer_text(s)))
            press(leader .. 'oh')
            eq('Active review shortcuts', api.nvim_buf_get_lines(0, 0, 1, false)[1])
            press('q')
            s.pr = { url = 'https://github.com/test/test/pull/1' }
            panel.render(s)
            eq(expected, vim.trim(footer_text(s)))
            fits(s)
            s.pr = nil
            vim.keymap.set('n', '<leader>oh', function() end, { buffer = s.layout.right_buf })
            panel.render(s)
            eq(nil, s.layout.panel_footer_win, 'do not advertise a shadowed shortcut')
        end)
    end)

    it('leaves no empty footer when the default mappings are disabled', function()
        fixture({ config = { keymaps = { enabled = false } } }, function(s)
            eq(nil, s.layout.panel_footer_win)
            eq(73, api.nvim_buf_line_count(s.layout.panel_buf))
        end)
    end)

    it('stays one row through resize, split toggles, hide and reopen', function()
        fixture({}, function(s)
            local l = s.layout
            local footer = assert(l.panel_footer_win)
            eq(1, api.nvim_win_get_height(footer))
            local buf = api.nvim_win_get_buf(footer)
            vim.o.lines = 17
            api.nvim_exec_autocmds('VimResized', {})
            eq(1, api.nvim_win_get_height(footer))
            assert(api.nvim_win_get_height(l.panel_win) >= 5)
            assert(footer_text(s):find('All shortcuts', 1, true))
            fits(s)
            vim.o.lines = 52
            api.nvim_exec_autocmds('VimResized', {})
            renderer.toggle(s)
            assert(l.left_win and vim.wo[l.right_win].diff)
            eq(footer, l.panel_footer_win)
            eq(false, vim.wo[footer].diff)
            renderer.toggle(s)
            eq(nil, l.left_win)
            api.nvim_set_current_win(l.panel_win)
            press('q')
            eq(false, api.nvim_win_is_valid(footer))
            eq(false, api.nvim_buf_is_valid(buf))
            renderer.panel(s)
            local reopened = assert(l.panel_footer_win)
            eq(l.panel_win, api.nvim_get_current_win())
            assert(footer_text(s):find('All shortcuts', 1, true))
            api.nvim_win_close(l.panel_win, false)
            assert(vim.wait(300, function()
                return not api.nvim_win_is_valid(reopened)
            end))
        end)
    end)

    it('uses the local status row without overriding it, and reserves a row with global status', function()
        local status = vim.o.laststatus
        local ok, err = xpcall(function()
            vim.o.laststatus = 2
            fixture({}, function(s)
                local l = s.layout
                local hint = footer_text(s)
                vim.wo[l.panel_win].statusline = 'custom panel status'
                panel.render(s)
                local footer = l.panel_footer_win
                local conf = api.nvim_win_get_config(footer)
                eq('win', conf.relative)
                eq(l.panel_win, conf.win)
                eq(api.nvim_win_get_height(l.panel_win), conf.row)
                eq('', api.nvim_get_option_value('statusline', { scope = 'local', win = footer }))
                eq('custom panel status', vim.wo[l.panel_win].statusline)
                vim.o.laststatus = 3
                panel.render(s)
                eq(false, api.nvim_win_is_valid(footer))
                eq('', api.nvim_win_get_config(l.panel_footer_win).relative)
                eq(1, api.nvim_win_get_height(l.panel_footer_win))
                eq(hint, footer_text(s))
                api.nvim_set_current_win(l.panel_win)
                press('G')
                eq(70, s.panel_rows[api.nvim_win_get_cursor(l.panel_win)[1]].index)
                vim.cmd.wincmd('j')
                eq(l.panel_win, api.nvim_get_current_win())
            end)
        end, debug.traceback)
        vim.o.laststatus = status
        assert(ok, err)
    end)

    it('uses a compact border legend in the floating files panel', function()
        fixture({ columns = 64 }, function(s)
            local l = s.layout
            local config = api.nvim_win_get_config(l.panel_win)
            eq('editor', config.relative)
            eq(nil, l.panel_footer_win)
            local chunks = vim.tbl_map(function(chunk)
                return chunk[1]
            end, config.footer)
            local text = table.concat(chunks)
            local leader = vim.g.mapleader or string.char(92)
            eq((leader == ' ' and 'Space ' or leader) .. 'r? All shortcuts', vim.trim(text))
            eq(l.right_win, api.nvim_get_current_win())
        end)
    end)
end)
