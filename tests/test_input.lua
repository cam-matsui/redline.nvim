local api = vim.api
local input = require('redline.ui.input')

local function press(keys)
    api.nvim_feedkeys(vim.keycode(keys), 'xt', false)
end

local function fixture(fn)
    local origin = api.nvim_get_current_tabpage()
    vim.cmd.tabnew()
    local win, buf = api.nvim_get_current_win(), api.nvim_get_current_buf()
    vim.wo[win].scrolloff, vim.wo[win].number, vim.wo[win].winbar = 0, true, ' SOURCE '
    local ok, err = xpcall(function()
        fn(win, buf)
    end, debug.traceback)
    vim.cmd('tabclose!') -- The only modified buffers are fixtures in this tab.
    if api.nvim_buf_is_valid(buf) then
        api.nvim_buf_delete(buf, { force = true })
    end
    api.nvim_set_current_tabpage(origin)
    assert(ok, err)
end

local function screen(win, line, col)
    local pos = vim.fn.screenpos(win, line, col or 1).row
    assert(pos > 0, 'test anchor must be visible before composing')
    return pos
end

local function footprint(win)
    local conf = api.nvim_win_get_config(win)
    local top = api.nvim_win_get_position(win)[1] + 1
    local frame = conf.border and conf.border ~= 'none' and 2 or 0
    return top, top + conf.height + frame - 1
end

local function outside(win, first, last)
    local top, bot = footprint(win)
    assert(bot < first or last < top, ('composer %d…%d covers source %d…%d'):format(top, bot, first, last))
end

local function open(win, buf, first, last, decorations, confirm)
    vim.cmd.redraw()
    return assert(input.open({
        title = 'Review fixture',
        initial = { 'A draft body' },
        anchor = { win = win, buf = buf, line = first, last = last, decorations = decorations },
        on_confirm = confirm or function()
            error('cancelled composer confirmed')
        end,
    }))
end

describe('review composer geometry', function()
    it('keeps the target visible at EOF, near the viewport bottom, and in a short split', function()
        fixture(function(src, buf)
            local lines = vim.tbl_map(tostring, vim.fn.range(1, 90))
            api.nvim_buf_set_lines(buf, 0, -1, false, lines)
            for i, line in ipairs({ 90, 48, 60 }) do
                if i == 3 then
                    vim.cmd('leftabove split')
                    api.nvim_set_current_win(src)
                    api.nvim_win_set_height(src, 6)
                end
                api.nvim_win_set_cursor(src, { line, 0 })
                vim.cmd('normal! zb')
                local win = open(src, buf, line, line)
                local row = screen(src, line)
                outside(win, row, row)
                press('q')
                eq(src, api.nvim_get_current_win())
                eq({ line, 0 }, api.nvim_win_get_cursor(src))
            end
        end)
    end)

    it('protects wrapped selections and the virtual rows of an expanded reply', function()
        fixture(function(src, buf)
            vim.wo[src].wrap, vim.wo[src].linebreak = true, false
            vim.wo[src].breakindent = false
            local text = string.rep('ABCDEFG ', 19) .. 'end'
            api.nvim_buf_set_lines(buf, 0, -1, false, { 'lead', text, 'anchor', 'following' })
            local ns = api.nvim_create_namespace('redline.test.reply')
            api.nvim_buf_set_extmark(buf, ns, 2, 0, {
                virt_lines = { { { 'Thread root' } }, { { 'Expanded reply' } }, { { 'End of thread' } } },
            })
            api.nvim_win_set_cursor(src, { 2, 0 })
            local win = open(src, buf, 2, 3)
            assert(screen(src, 2, #text) > screen(src, 2), 'fixture did not wrap')
            outside(win, screen(src, 2), screen(src, 3))
            press('q')
            win = open(src, buf, 2, 3, true)
            outside(win, screen(src, 2), screen(src, 4) - 1)
            press('q')
        end)
    end)

    it('repositions on resize and preserves confirm, cancel, and source focus', function()
        fixture(function(src, buf)
            api.nvim_buf_set_lines(buf, 0, -1, false, vim.tbl_map(tostring, vim.fn.range(1, 60)))
            vim.cmd('leftabove split')
            api.nvim_set_current_win(src)
            api.nvim_win_set_height(src, 10)
            api.nvim_win_set_cursor(src, { 30, 0 })
            vim.cmd('normal! zt')
            local result
            local win = open(src, buf, 30, 30, false, function(lines)
                result = lines
            end)
            local before = api.nvim_win_get_config(win).row
            api.nvim_win_set_height(src, 4)
            api.nvim_win_call(src, function()
                vim.cmd('normal! zt')
            end)
            vim.cmd.redraw()
            api.nvim_exec_autocmds('VimResized', {}) -- Headless redraw need not emit a resize event.
            local row = screen(src, 30)
            outside(win, row, row)
            assert(api.nvim_win_get_config(win).row ~= before, 'composer was not repositioned after resize')
            press('A changed<Esc>')
            assert(api.nvim_win_is_valid(win), 'one insert-mode Escape cancelled the draft')
            eq(nil, result)
            press('<C-s>')
            eq({ 'A draft body changed' }, result)
            eq(src, api.nvim_get_current_win())
            eq({ 30, 0 }, api.nvim_win_get_cursor(src))
            win = open(src, buf, 30, 30, false, function(lines)
                result = lines
            end)
            press('<CR>')
            eq({ 'A draft body' }, result)
            win = open(src, buf, 30, 30)
            press('<Esc><Esc>')
            eq(false, api.nvim_win_is_valid(win))
            win = open(src, buf, 30, 30)
            api.nvim_win_close(win, false)
            eq(src, api.nvim_get_current_win())
        end)
    end)
end)
