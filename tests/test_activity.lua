local activity = require('redline.activity')
local api = vim.api

local function chip()
    for _, w in ipairs(api.nvim_tabpage_list_wins(0)) do
        local config = api.nvim_win_get_config(w)
        if config.zindex == 160 then
            return w, config
        end
    end
end

describe('GitHub activity', function()
    it('uses a nonfocusable startup chip, follows the panel and modal, and releases it on completion', function()
        local current = api.nvim_get_current_win()
        local first = activity.begin('open', 'Opening PR')
        local secondary = activity.begin('metadata', 'Loading checks')
        local submit = activity.begin('submit', 'Submitting review')
        assert(vim.wait(400, function()
            return chip() ~= nil
        end))
        local w, config = chip()
        eq('editor', config.relative)
        eq(false, config.focusable)
        eq(current, api.nvim_get_current_win())
        assert(api.nvim_buf_get_lines(api.nvim_win_get_buf(w), 0, 1, false)[1]:find('Submitting review', 1, true))
        submit()
        vim.cmd.vsplit()
        local panel = api.nvim_get_current_win()
        local panel_buf = api.nvim_create_buf(false, true)
        api.nvim_win_set_buf(panel, panel_buf)
        vim.b[panel_buf].redline_panel = true
        assert(vim.wait(400, function()
            local _, c = chip()
            return c and c.win == panel
        end))
        local modal_buf, modal = require('redline.ui.overview').show({ 'Loading threads' }, {}, ' PR details ')
        assert(vim.wait(400, function()
            local _, c = chip()
            return c and c.win == modal
        end))
        api.nvim_win_close(modal, false)
        if api.nvim_buf_is_valid(modal_buf) then
            api.nvim_buf_delete(modal_buf, { force = true })
        end
        api.nvim_win_close(panel, false)
        api.nvim_buf_delete(panel_buf, { force = true })
        assert(vim.wait(400, function()
            local _, c = chip()
            return c and c.relative == 'editor'
        end))
        first()
        secondary()
        eq(0, activity.count())
        eq(nil, chip())
    end)
end)
