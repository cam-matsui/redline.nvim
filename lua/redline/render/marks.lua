-- Full virtual deletion rows and discussion cards are window-scoped, so the
-- same native buffer can appear in multiple review panes and outside Redline.
local api = vim.api
local fallback_ns = api.nvim_create_namespace('redline.inline')
local set_scope = api.nvim__ns_set -- Experimental, available since our 0.11 floor.
local presentations, free = {}, {}
local M = {}

local function clear(p)
    if p and (p.ns or p.persistent) and api.nvim_buf_is_valid(p.buf) then
        api.nvim_buf_clear_namespace(p.buf, p.ns or fallback_ns, 0, -1)
    end
end

function M.clear(win)
    local p = presentations[win]
    if not p then
        return
    end
    clear(p)
    if p.ns then
        -- Scope is reassigned (after clearing all decorations) on reuse.
        free[#free + 1] = p.ns
    end
    presentations[win] = nil
end

local function namespace(win)
    if set_scope then
        local ns = table.remove(free) or api.nvim_create_namespace('')
        if pcall(set_scope, ns, { wins = { win } }) then
            return ns
        end
        set_scope = nil -- A future editor may change or remove the API.
    end
end

-- Without scoped namespaces, keep the original compatibility behavior:
-- persistent rows only in an exclusive buffer, ephemeral overlays otherwise.
api.nvim_set_decoration_provider(fallback_ns, {
    on_win = function(_, win, buf, top, bottom)
        local p = presentations[win]
        if p and not p.ns and p.buf == buf then
            for _, mark in ipairs(p.overlays) do
                if mark.row >= top and mark.row < bottom then
                    api.nvim_buf_set_extmark(buf, fallback_ns, mark.row, mark.col or 0, mark.opts)
                end
            end
        end
        return false
    end,
})

function M.draw(win, buf, marks)
    local p = presentations[win]
    local ns = p and p.ns or namespace(win)
    clear(p)
    local exclusive = not ns and #vim.fn.win_findbuf(buf) == 1
    p = { ns = ns, buf = buf, overlays = {} }
    presentations[win] = p
    for _, mark in ipairs(marks) do
        local opts = mark.overlay
        if mark.virtual then
            if ns or exclusive then
                api.nvim_buf_set_extmark(buf, ns or fallback_ns, mark.row, 0, mark.virtual)
                p.persistent = true
            elseif mark.fallback then
                opts = { virt_text = { { '  ' .. mark.fallback[1], mark.fallback[2] } }, virt_text_pos = 'eol' }
            end
        end
        if opts then
            if ns then
                api.nvim_buf_set_extmark(buf, ns, mark.row, mark.col or 0, opts)
            else
                opts.ephemeral = true
                p.overlays[#p.overlays + 1] = { row = mark.row, col = mark.col, opts = opts }
            end
        end
    end
end

return M
