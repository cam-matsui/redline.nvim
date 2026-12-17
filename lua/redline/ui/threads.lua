---Inline discussions show either an end-of-line summary or a bordered card
---with replies ordered oldest-first. Expansion belongs to the review, not
---to a particular window or a copy of a comment from GitHub.

local config = require('redline.config')
local util = require('redline.ui.util')

local M = {}

vim.api.nvim_set_hl(0, 'RedlineSign', { link = 'DiagnosticSignInfo', default = true })
vim.api.nvim_set_hl(0, 'RedlineSignDraft', { link = 'DiagnosticSignHint', default = true })
vim.api.nvim_set_hl(0, 'RedlineCommentRange', { link = 'CursorLine', default = true })
-- Card pieces.
vim.api.nvim_set_hl(0, 'RedlineCardBorder', { link = 'FloatBorder', default = true })
vim.api.nvim_set_hl(0, 'RedlineCardBody', { link = 'NormalFloat', default = true })
vim.api.nvim_set_hl(0, 'RedlineCardAuthor', { link = 'Title', default = true })
vim.api.nvim_set_hl(0, 'RedlineCardBadge', { link = 'Special', default = true })
vim.api.nvim_set_hl(0, 'RedlineCardReply', { link = 'Function', default = true })
vim.api.nvim_set_hl(0, 'RedlineCardMeta', { link = 'Comment', default = true })
vim.api.nvim_set_hl(0, 'RedlineCardSuggest', { link = 'DiffAdd', default = true })
vim.api.nvim_set_hl(0, 'RedlineCardOutdated', { link = 'DiagnosticVirtualTextWarn', default = true })

local MIN_W, MAX_W = 34, 74

---Absolute epoch seconds for a UTC calendar date (Howard Hinnant's
---days-from-civil algorithm). Timezone/DST independent, unlike os.time, which
---interprets its table as local time.
local function utc_epoch(y, mo, d, h, mi, s)
    y = y - (mo <= 2 and 1 or 0)
    local era = math.floor((y >= 0 and y or y - 399) / 400)
    local yoe = y - era * 400
    local doy = math.floor((153 * (mo > 2 and mo - 3 or mo + 9) + 2) / 5) + d - 1
    local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
    local days = era * 146097 + doe - 719468
    return days * 86400 + h * 3600 + mi * 60 + s
end

---Seconds between now and an ISO 8601 UTC timestamp (GitHub returns UTC).
---`os.time()` with no argument is already an absolute epoch, so no timezone
---conversion is involved.
---@param iso string
---@return integer|nil
local function seconds_ago(iso)
    local y, mo, d, h, mi, s = iso:match('(%d+)-(%d+)-(%d+)T(%d+):(%d+):?(%d*)')
    if not y then
        return nil
    end
    local t = utc_epoch(tonumber(y), tonumber(mo), tonumber(d), tonumber(h), tonumber(mi), tonumber(s) or 0)
    return os.time() - t
end

---Relative age like "3d" / "5h" / "2m" from an ISO 8601 UTC timestamp.
local function ago(iso)
    if type(iso) ~= 'string' then
        return nil
    end
    local diff = seconds_ago(iso)
    if not diff then
        return nil
    end
    if diff < 60 then
        return 'now'
    elseif diff < 3600 then
        return math.floor(diff / 60) .. 'm'
    elseif diff < 86400 then
        return math.floor(diff / 3600) .. 'h'
    else
        return math.floor(diff / 86400) .. 'd'
    end
end

---Identity of the thread a comment belongs to: replies share their root's id
---so an original comment and all its replies land in one thread.
---@param c redline.Comment
---@return string
local function thread_key(c)
    if c.remote then
        return 'r' .. tostring(c.remote.thread_id or c.remote.in_reply_to or c.remote.gh_id or c.remote.node_id)
    elseif c.pending_thread or c.reply_to then
        return 'r' .. tostring(c.pending_thread or c.reply_to)
    end
    return 'd' .. (c.local_thread or c.sync_key or c.id)
end

---Chronological order within a thread: existing (remote) comments first, in
---posted order; then local drafts in creation order. Oldest ends up on top,
---the newest reply at the bottom — matching GitHub.
---@param a redline.Comment
---@param b redline.Comment
---@return boolean
local function thread_order(a, b)
    local ar, br = a.remote ~= nil, b.remote ~= nil
    if ar ~= br then
        return ar
    end
    if ar then
        if a.remote.created_at ~= b.remote.created_at then
            return a.remote.created_at < b.remote.created_at -- ISO 8601 sorts lexically
        end
        return tostring(a.remote.gh_id or a.remote.node_id) < tostring(b.remote.gh_id or b.remote.node_id)
    end
    if type(a.id) ~= type(b.id) then
        return tostring(a.id) < tostring(b.id)
    end
    return a.id < b.id
end

local function expanded(s, key, root)
    -- A manual collapse (false) is distinct from following the default (nil).
    local overrides = s.expanded
    if overrides and overrides[key] ~= nil then
        return overrides[key]
    end
    -- A draft can acquire a GitHub thread ID between two redraws. Keep its
    -- earlier choice until a toggle on the server thread supersedes it.
    if overrides and root.pending_thread and root.sync_key and not root.reply_to then
        local draft = overrides['d' .. root.sync_key]
        if draft ~= nil then
            return draft
        end
    end
    local mode = config.get().threads.expanded
    return mode == 'all' or (mode == 'unresolved' and not root.is_resolved)
end

-- Only anchored discussions have an inline presentation. Ignore file-level
-- and outdated discussions even when deciding whether everything is open.
local function group_threads(s, path, side)
    local threads, order = {}, {}
    for _, c in ipairs(s.comments) do
        if
            c.line
            and c.subject_type ~= 'FILE'
            and not c.is_outdated
            and c.state ~= 'outdated'
            and (not path or c.path == path and c.side == side)
        then
            local key = thread_key(c)
            if not threads[key] then
                threads[key] = {}
                order[#order + 1] = key
            end
            table.insert(threads[key], c)
        end
    end
    for _, list in pairs(threads) do
        table.sort(list, thread_order)
    end
    return threads, order
end

function M.toggle()
    local sessions = require('redline.session')
    local s = sessions.current
    local c = s and require('redline.comments').at_cursor()
    if not c then
        return
    end
    local key = thread_key(c)
    local threads = group_threads(s, c.path, c.side)
    if not threads[key] then
        return
    end
    s.expanded = s.expanded or {}
    s.expanded[key] = not expanded(s, key, threads[key][1])
    sessions.redraw(s)
end

function M.toggle_all()
    local sessions = require('redline.session')
    local s = sessions.current
    if not s then
        return
    end
    local threads = group_threads(s)
    local expand = false
    for key, list in pairs(threads) do
        if not expanded(s, key, list[1]) then
            expand = true
            break
        end
    end
    s.expanded = s.expanded or {}
    for key in pairs(threads) do
        s.expanded[key] = expand
    end
    sessions.redraw(s)
end

---Trim a header chunk list (author + badges + meta) to fit inside `avail`
---display cells: drop trailing chunks first, then truncate the name.
---@param header table[] { {text, hl}, ... }; header[1] is the author/name
---@param avail integer
local function fit_header(header, avail)
    local function width()
        local w = 0
        for _, chunk in ipairs(header) do
            w = w + vim.fn.strdisplaywidth(chunk[1])
        end
        return w
    end
    while #header > 1 and width() > avail do
        table.remove(header)
    end
    if width() > avail then
        header[1][1] = util.truncate(header[1][1], avail)
    end
end

---Header/divider chunks for one comment in a thread (without border pieces).
---@param c redline.Comment
---@param is_root boolean first (oldest) comment in the thread
---@return table[] chunks
local function comment_header(c, is_root)
    local header = {}
    if not is_root then
        table.insert(header, { '↳ ', 'RedlineCardReply' })
    end
    if c.remote then
        table.insert(header, { '@' .. c.remote.author, 'RedlineCardAuthor' })
    else
        table.insert(header, { 'you', 'RedlineCardAuthor' })
    end
    if is_root and c.is_resolved then
        table.insert(header, { ' · resolved', 'RedlineCardBadge' })
    end
    if c.state == 'pending' then
        table.insert(header, { ' · pending on GitHub', 'RedlineCardBadge' })
    elseif not c.remote then
        table.insert(header, { ' (draft)', 'RedlineCardBadge' })
    end
    if c.kind == 'suggestion' then
        table.insert(header, { ' · suggestion', 'RedlineCardBadge' })
    end
    if c.state == 'outdated' then
        table.insert(header, { ' · outdated', 'RedlineCardOutdated' })
    end
    if is_root then
        local loc = not c.line and 'file'
            or c.start_line and ('L%d-%d'):format(c.start_line, c.line)
            or ('L%d'):format(c.line)
        table.insert(header, { ' · ' .. loc, 'RedlineCardMeta' })
    end
    if c.remote and ago(c.remote.created_at) then
        table.insert(header, { ' · ' .. ago(c.remote.created_at), 'RedlineCardMeta' })
    end
    return header
end

---Build the virt_lines for a whole thread as one connected card. `comments`
---is oldest-first; each after the first is drawn as a `├─ ↳ … ┤` divider so
---the box reads as a single thread.
---@param comments redline.Comment[]
---@param width integer total card width in cells
---@return string[][][] virt_lines
local function thread_card(comments, width)
    local border = 'RedlineCardBorder'
    local inner = width - 4 -- "│ " + " │"
    local lines = {}

    for i, c in ipairs(comments) do
        local is_root = i == 1
        local header = comment_header(c, is_root)
        fit_header(header, width - 6) -- "╭─ " + " " + at least one "─" + corner

        local fill = math.max(1, width - 4 - (function()
            local w = 0
            for _, chunk in ipairs(header) do
                w = w + vim.fn.strdisplaywidth(chunk[1])
            end
            return w
        end)())
        local corner_l = is_root and '╭─ ' or '├─ '
        local corner_r = is_root and '╮' or '┤'
        local top = { { corner_l, border } }
        vim.list_extend(top, header)
        table.insert(top, { ' ' .. ('─'):rep(fill) .. corner_r, border })
        table.insert(lines, top)

        -- Body: prose is word-wrapped; ```suggestion (or any fenced) lines are
        -- preserved verbatim so indentation survives, highlighted like a diff.
        for _, wl in ipairs(util.wrap_markdown(c.body, inner)) do
            local body_hl = 'RedlineCardBody'
            if wl.kind == 'fence' then
                body_hl = 'RedlineCardMeta'
            elseif wl.kind == 'code' then
                body_hl = 'RedlineCardSuggest'
            end
            table.insert(lines, {
                { '│ ', border },
                { util.pad(wl.text, inner), body_hl },
                { ' │', border },
            })
        end
    end

    table.insert(lines, { { '╰' .. ('─'):rep(width - 2) .. '╯', border } })
    return lines
end

---@param session redline.Session
function M.marks(session, side, buf, win, shown)
    if not shown then
        return {}
    end
    local threads, order = group_threads(session, shown.entry.path, side)
    if #order == 0 then
        return {}
    end
    local marks = {}
    local info = vim.fn.getwininfo(win)[1]
    local width = math.min(MAX_W, vim.api.nvim_win_get_width(win) - (info and info.textoff or 0) - 2)
    for _, key in ipairs(order) do
        local list = threads[key]
        local root = list[1]
        local _, line = require('redline.session').display(session, root, shown, buf)
        if line and line >= 1 and line <= vim.api.nvim_buf_line_count(buf) then
            local label = root.is_resolved and 'resolved'
                or root.state == 'pending' and 'pending on GitHub'
                or root.remote and '@' .. root.remote.author
                or 'draft'
            local summary = config.get().signs.comment .. ' ' .. label .. ' · ' .. (root.body:match('[^\n]+') or '')
            if #list > 1 then
                summary = summary .. (#list == 2 and ' · 1 reply' or (' · %d replies'):format(#list - 1))
            end
            summary = util.truncate(summary, math.max(1, width))
            local hl_name = root.remote and 'RedlineSign' or 'RedlineSignDraft'
            local mark = { row = line - 1 }
            if width >= MIN_W and expanded(session, key, root) then
                mark.virtual = { virt_lines = thread_card(list, width) }
                mark.fallback = { summary, hl_name }
            else
                mark.overlay = {
                    virt_text = { { '  ' .. summary, hl_name } },
                    virt_text_pos = 'eol',
                }
            end
            marks[#marks + 1] = mark
        end
    end
    return marks
end

function M.decorate(session)
    require('redline.render.split').draw(session)
end

-- Exposed for tests.
M._thread_key = thread_key
M._thread_order = thread_order

return M
