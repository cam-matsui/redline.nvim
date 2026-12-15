local git = require('redline.git')
local native = require('redline.native')
local save = require('redline.save')
local M = {}

local function migration(old, new)
    local lines = {
        'Previous workspace and pending drafts have been retained.',
        old.root,
        '',
        'Cleanly transferable edits can be opened in the new buffer. Nothing is saved or uploaded automatically.',
        '',
    }
    local candidates, rows = {}, {}
    git.raw({ 'diff', '--name-only', '-z', '--no-renames', old.pr.head_oid, '--' }, { cwd = old.root }, function(out)
        if out.code ~= 0 or new.closed then
            return
        end
        local paths = vim.split(out.stdout, '\0', { plain = true, trimempty = true })
        for _, p in ipairs(vim.tbl_keys(old.writer and old.writer.data.saved or {})) do
            if not vim.list_contains(paths, p) then
                paths[#paths + 1] = p
            end
        end
        local function show()
            if new.closed or vim.api.nvim_get_current_tabpage() ~= new.layout.tabpage then
                return
            end
            if #lines == 5 then
                lines[6] = 'No saved tracked reviewer edits to carry forward.'
            end
            local buf, win = require('redline.ui.overview').show(lines, {}, ' Review latest · carry forward edits ')
            vim.keymap.set('n', '<CR>', function()
                local c = candidates[rows[vim.api.nvim_win_get_cursor(win)[1]]]
                if not c then
                    return
                end
                local target = native.path(new.root, c.path)
                if not target or save.read(target) ~= c.head then
                    vim.notify('redline: new worktree file already differs')
                    return
                end
                local existing = vim.fn.bufnr(target)
                if existing > 0 and vim.bo[existing].modified then
                    vim.notify('redline: buffer already has edits')
                    return
                end
                vim.api.nvim_win_close(win, false)
                local code = native.open(new.layout.right_win, new.root, c.path)
                if not code then
                    return
                end
                vim.api.nvim_set_current_win(new.layout.right_win)
                vim.api.nvim_buf_set_lines(code, 0, -1, false, c.lines)
                vim.notify('redline: edits carried forward in buffer; inspect and save to sync')
            end, { buffer = buf })
        end
        local function step(i)
            if new.closed then
                return
            end
            local path = paths[i]
            if not path then
                show()
                return
            end
            local abs = native.path(old.root, path)
            local disk = abs and save.read(abs)
            local edited, edited_style
            if disk then
                edited, edited_style = save.decode(disk)
            end
            local function skip(why)
                lines[#lines + 1] = '! ' .. path .. ' · ' .. why
                step(i + 1)
            end
            if not edited then
                skip('Inspect manually in the old workspace')
                return
            end
            git.raw({ 'show', old.pr.head_oid .. ':' .. path }, { cwd = old.root }, function(a)
                git.raw({ 'show', new.pr.head_oid .. ':' .. path }, { cwd = new.root }, function(b)
                    local base, style, head, latest_style
                    if a.code == 0 then
                        base, style = save.decode(a.stdout)
                    end
                    if b.code == 0 then
                        head, latest_style = save.decode(b.stdout)
                    end
                    if not base or not head or style ~= edited_style or latest_style ~= style then
                        skip('File or line endings changed; resolve manually')
                        return
                    end
                    local result, err = require('redline.suggestions').merge(base, head, edited)
                    if not result then
                        skip(err)
                        return
                    end
                    candidates[path] = { path = path, head = b.stdout, lines = result }
                    lines[#lines + 1] = '↵ ' .. path .. ' · open and inspect translated edits'
                    rows[#lines] = path
                    step(i + 1)
                end)
            end)
        end
        step(1)
    end)
end

function M.open(s)
    require('redline.sync').refresh(s, function(state)
        if state.head_oid == s.pr.head_oid and state.base_oid == s.pr.base_oid then
            vim.notify('redline: already reviewing the current PR revision')
            return
        end
        require('redline.source.pr').start(s.pr.url, {
            on_loaded = function(next_session)
                migration(s, next_session)
            end,
        })
    end)
end

return M
