-- One scrollable review form. Navigation and publication use row identities,
-- never text parsed out of a user's Markdown or a GitHub comment.
local api = vim.api
local overview = require('redline.ui.overview')
local M = {}
local labels = { COMMENT = 'Comment', APPROVE = 'Approve', REQUEST_CHANGES = 'Request changes' }
local verdicts = { COMMENTED = 'Commented', APPROVED = 'Approved', CHANGES_REQUESTED = 'Requested changes' }
local help = ' Tab Move · Enter Select · i Summary · e Edit · q Close '

local function lines(text)
    return vim.split(text, '\n', { plain = true })
end

local function render(s, view, width)
    local state, b = view.state, overview.builder()
    local targets, stops = {}, {}
    local function action(row, target, last)
        stops[#stops + 1] = row
        for i = row, last or row do
            targets[i] = target
        end
    end
    local count = vim.tbl_count(state.comments)
    local excluded = vim.tbl_keys(s.writer.data.blocked)
    b.line(('#%s  %s'):format(s.pr.number or '', s.pr.title or ''), 'Title')
    local meta = ('@%s · %s · %d pending GitHub comment%s'):format(
        state.viewer.login,
        s.pr.head_oid:sub(1, 8),
        count,
        count == 1 and '' or 's'
    )
    if #excluded > 0 then
        meta = meta .. (' · %d local-only file%s excluded'):format(#excluded, #excluded == 1 and '' or 's')
    end
    b.line(meta, 'Comment')
    if view.previous then
        b.line('Your last review on this revision: ' .. view.previous, 'DiagnosticWarn')
    end
    overview.section(b, 'Verdict', width)
    local events = { 'COMMENT' }
    if not state.author or state.viewer.login ~= state.author.login then
        vim.list_extend(events, { 'APPROVE', 'REQUEST_CHANGES' })
    end
    for _, event in ipairs(events) do
        local selected = view.event == event
        b.line((selected and '  ●  ' or '  ○  ') .. labels[event], selected and 'Special' or nil)
        action(#b.lines, { event = event })
    end
    overview.section(b, 'Summary', width)
    local first = #b.lines + 1
    if view.body == '' then
        b.line('  i  Add a summary', 'Comment')
    else
        vim.list_extend(b.lines, lines(view.body))
    end
    local summary = { first = first, last = #b.lines }
    action(first, summary, summary.last)
    b.line('')
    if view.status then
        b.line(view.status, 'DiagnosticWarn')
    else
        b.line(('  [ Publish review · %s ]  Enter to publish'):format(labels[view.event]), 'Special')
        action(#b.lines, { publish = true })
    end
    if count > 0 then
        overview.section(b, ('Pending comments (%d)'):format(count), width)
        local ordered = vim.tbl_values(state.comments)
        table.sort(ordered, function(a, c)
            return (a.path or '') .. a.id < (c.path or '') .. c.id
        end)
        for _, c in ipairs(ordered) do
            local start = type(c.startLine) == 'number' and c.startLine .. '–' or ''
            local badge = type(c.replyTo) == 'table' and ' · reply' or ''
            local path = (c.path or 'Review'):gsub('[\r\n]', ' ')
            local line = type(c.line) == 'number' and c.line or 'file'
            b.line(('%s:%s%s%s%s'):format(path, start, line, badge, c.outdated and ' · outdated' or ''), 'Identifier')
            local row = #b.lines
            vim.list_extend(b.lines, lines(c.body))
            action(row, { comment = c, first = row + 1, last = #b.lines }, #b.lines)
            b.line('')
        end
    end
    if #excluded > 0 then
        overview.section(b, 'Local-only changes (not included)', width)
        table.sort(excluded)
        for _, path in ipairs(excluded) do
            b.line((path .. ': ' .. s.writer.data.blocked[path]):gsub('[\r\n]', ' '), 'Comment')
        end
    end
    b.targets, b.stops, b.summary = targets, stops, summary
    return b
end

-- Only the selected field is input. Even while modifiable, changing anything
-- else must not turn headings, exclusions or other drafts into review text.
local function field_text(buf, original, field)
    local current = api.nvim_buf_get_lines(buf, 0, -1, false)
    local delta = #current - #original
    for i, line in ipairs(original) do
        if (i < field.first and line ~= current[i]) or (i > field.last and line ~= current[i + delta]) then
            return
        end
    end
    return vim.list_slice(current, field.first, field.last + delta)
end

function M.open(s)
    local view = { event = 'COMMENT' }
    local model, editor, buf, win
    local function draw()
        if not editor and view.state and view.valid() then
            model = render(s, view, math.max(1, api.nvim_win_get_width(win) - 3))
            overview.update(buf, model.lines, model.marks, win)
        end
    end
    local opts = { large = true, footer = ' q Close ', on_resize = draw }
    buf, win = overview.show({ 'Checking pending review…' }, {}, ' Submit review ', opts)
    view.win = win
    function view.valid()
        return api.nvim_win_is_valid(win) and api.nvim_win_get_buf(win) == buf
    end
    function view.close()
        if view.valid() then
            api.nvim_win_close(win, true)
        end
    end
    api.nvim_create_autocmd('WinClosed', {
        pattern = tostring(win),
        once = true,
        callback = function()
            view.on_close()
        end,
    })
    local function jump(row)
        api.nvim_win_set_cursor(win, { row, 0 })
    end
    local function footer(text)
        opts.footer = text
        api.nvim_win_set_config(
            win,
            { footer = require('redline.ui.util').truncate(text, api.nvim_win_get_width(win)) }
        )
    end
    function view.show(state, previous)
        footer(help)
        local initial = not view.state
        if initial then
            view.body = state.review and state.review.body or ''
        end
        view.state, view.previous, view.status = state, verdicts[previous], nil
        draw()
        if initial then
            jump(model.stops[1])
        end
    end
    function view.wait(text)
        view.status = text
        footer(' q Close · ' .. text .. ' ')
        draw()
    end

    local function edit(field, input)
        local initial = input and input.initial or lines(view.body)
        local cursor = api.nvim_win_get_cursor(win)
        editor = { field = field, input = input }
        vim.bo[buf].modifiable = true
        api.nvim_buf_set_lines(buf, field.first - 1, field.last, false, initial)
        footer(input and (' Ctrl-s Save · q Cancel · ' .. vim.trim(input.title) .. ' ') or ' Summary · Esc Done ')
        if cursor[1] >= field.first and cursor[1] <= field.last and #initial == field.last - field.first + 1 then
            api.nvim_win_set_cursor(win, cursor)
            vim.cmd.startinsert()
        else
            jump(field.first + #initial - 1)
            vim.cmd.startinsert({ bang = true })
        end
    end
    local function finish_edit(save)
        local e = editor
        editor = nil
        vim.bo[buf].modifiable = false
        footer(help)
        local text = save and field_text(buf, model.lines, e.field)
        if text and not e.input then
            view.body = table.concat(text, '\n')
        end
        draw()
        if save and not text then
            vim.notify('redline: only the selected field can be edited; changes not applied', vim.log.levels.WARN)
        elseif text and e.input then
            e.input.on_confirm(text)
        end
    end
    api.nvim_create_autocmd('InsertLeave', {
        buffer = buf,
        callback = function()
            if editor and view.valid() and (not editor.input or editor.save) then
                finish_edit(true)
            end
        end,
    })
    vim.keymap.set('i', '<C-s>', function()
        if editor then
            editor.save = true
        end
        return '<Esc>'
    end, { buffer = buf, expr = true })
    vim.keymap.set('i', '<C-c>', '<Esc>', { buffer = buf })
    local function map(key, fn)
        vim.keymap.set('n', key, function()
            if model and not s.closed and not view.status and not editor then
                local row = api.nvim_win_get_cursor(win)[1]
                fn(model.targets[row], row)
            end
        end, { buffer = buf, nowait = true, silent = true })
    end
    local function move(direction)
        return function(_, row)
            local stops = model.stops
            for i = 1, #stops do
                local next_row = stops[direction > 0 and i or #stops - i + 1]
                if (next_row - row) * direction > 0 then
                    return jump(next_row)
                end
            end
            jump(stops[direction > 0 and 1 or #stops])
        end
    end
    map('<Tab>', move(1))
    map('<S-Tab>', move(-1))
    map('e', function(target)
        if target and target.comment then
            view.on_edit(target.comment, function(input)
                edit(target, input)
            end)
        elseif target == model.summary then
            edit(target)
        else
            vim.notify('redline: select a pending comment or summary')
        end
    end)
    map('<CR>', function(target)
        if not target then
            return
        end
        if target.event then
            view.event = target.event
            draw()
        elseif target == model.summary then
            edit(target)
        elseif target.publish then
            view.on_publish(view.event, view.body)
        end
    end)
    vim.keymap.set('n', 'i', function()
        if editor then
            vim.cmd.startinsert()
        elseif model and not s.closed and not view.status then
            edit(model.summary)
        end
    end, { buffer = buf })
    vim.keymap.set('n', '<C-s>', function()
        if editor then
            finish_edit(true)
        end
    end, { buffer = buf })
    for _, key in ipairs({ 'q', '<Esc>' }) do
        vim.keymap.set('n', key, function()
            if editor then
                finish_edit(false)
            else
                view.close()
            end
        end, { buffer = buf, nowait = true })
    end
    return view
end

return M
