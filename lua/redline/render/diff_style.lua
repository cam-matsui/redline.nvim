-- Directional diff backgrounds, local to review windows. Neovim still owns
-- alignment, scrolling and word/character alignment, and the theme owns syntax.
local api = vim.api
local M = {}
local groups = { 'DiffAdd', 'DiffChange', 'DiffText', 'DiffTextAdd', 'DiffDelete' }
local saved = {}

local function mix(a, b, alpha)
    local result = 0
    for _, shift in ipairs({ 16, 8, 0 }) do
        local from = math.floor(a / 2 ^ shift) % 256
        local to = math.floor(b / 2 ^ shift) % 256
        result = result + math.floor(from + (to - from) * alpha + 0.5) * 2 ^ shift
    end
    return result
end

function M.refresh()
    local light = vim.o.background == 'light'
    local normal = api.nvim_get_hl(0, { name = 'Normal', link = false })
    local bg = normal.bg or (light and 0xfaf9f8 or 0x222326)
    local red = light and 0xc22748 or 0xe46478
    local green = light and 0x268346 or 0x65bd79
    for name, value in pairs({
        Remove = mix(bg, red, 0.13),
        Add = mix(bg, green, 0.15),
        RemoveText = mix(bg, red, 0.34),
        AddText = mix(bg, green, 0.35),
        Filler = mix(bg, normal.fg or (light and 0x242424 or 0xffffff), 0.045),
    }) do
        api.nvim_set_hl(0, 'RedlineSplit' .. name, { bg = value, default = true })
    end
end

function M.apply(win, side)
    local opts = require('redline.config').get().diff
    if opts.style == 'native' then
        return
    end
    M.refresh()
    local role = side == 'LEFT' and 'Remove' or 'Add'
    local accent = role .. (opts.word_highlight and 'Text' or '')
    local replace = { role, role, accent, accent, 'Filler' }
    local wo = vim.wo[win]
    local state = { winhighlight = wo.winhighlight, fillchars = wo.fillchars, winbar = wo.winbar }
    if wo.winbar == '' then
        wo.winbar = side == 'LEFT' and ' Original ' or ' Updated '
    end
    state.applied_bar = wo.winbar
    local entries = {}
    for _, entry in ipairs(vim.split(state.winhighlight, ',', { plain = true, trimempty = true })) do
        if not vim.list_contains(groups, entry:match('^[^:]+')) then
            entries[#entries + 1] = entry
        end
    end
    for i, g in ipairs(groups) do
        entries[#entries + 1] = g .. ':RedlineSplit' .. replace[i]
    end
    wo.winhighlight = table.concat(entries, ',')
    api.nvim_win_call(win, function()
        vim.opt_local.fillchars:append({ diff = ' ' })
    end)
    state.applied_hl, state.applied_fill = wo.winhighlight, wo.fillchars
    saved[win] = state
end

function M.restore(win, from)
    local state = saved[from or win]
    if not from then
        saved[win] = nil
    end
    if not state or not api.nvim_win_is_valid(win) then
        return
    end
    local wo = vim.wo[win]
    if wo.winhighlight == state.applied_hl then
        wo.winhighlight = state.winhighlight
    end
    if wo.fillchars == state.applied_fill then
        wo.fillchars = state.fillchars
    end
    if wo.winbar == state.applied_bar then
        wo.winbar = state.winbar
    end
end

return M
